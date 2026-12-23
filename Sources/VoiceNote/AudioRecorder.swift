import AVFoundation
import CoreMedia
import Foundation
import VoiceNoteCore

public enum AudioRecorderError: LocalizedError {
    case microphonePermissionDenied
    case pinnedDeviceDisconnected
    case noInputDevice
    case sessionSetupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission is required. Enable VoiceNote in System Settings → Privacy & Security → Microphone."
        case .pinnedDeviceDisconnected:
            return "Your selected external microphone is unplugged. Reconnect it or switch input mic in the VoiceNote menu."
        case .noInputDevice:
            return "No active microphone input device found."
        case .sessionSetupFailed(let detail):
            return "Could not start audio capture: \(detail)"
        }
    }
}

/// Receives CoreAudio-converted Linear PCM CMSampleBuffers on a dedicated serial queue
/// and appends them directly into a `WavAppender`.
private final class SampleBufferWriter: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.skye.voicenote.capture", qos: .userInitiated)

    private var appender: WavAppender?
    private var lastFlushDate = Date.distantPast

    func open(appender: WavAppender) {
        queue.sync {
            self.appender = appender
            self.lastFlushDate = Date()
        }
    }

    func closeAndFlush() -> Double {
        queue.sync {
            let duration = self.appender?.durationSeconds ?? 0
            try? self.appender?.close()
            self.appender = nil
            return duration
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let appender else { return }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return }

        var pcmData = Data(count: totalLength)
        let copyStatus = pcmData.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let dst = rawBuf.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: dst
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        try? appender.appendPCMData(pcmData)

        let now = Date()
        if now.timeIntervalSince(lastFlushDate) >= 2.0 {
            try? appender.flushHeader()
            lastFlushDate = now
        }
    }
}

/// Captures microphone audio via `AVCaptureSession` + `AVCaptureAudioDataOutput` and appends
/// directly into a single WAV file across pause/resume cycles (16 kHz/16-bit in Voice Note mode,
/// 48 kHz/24-bit in Studio mode). Supports capturing from any pinned external microphone
/// independently of macOS System Default, and releases the microphone completely while paused.
@MainActor
final class AudioRecorder {
    private static let profileDefaultsKey = "recordingProfile"

    private let store: VoiceNoteStore
    private let devices: AudioDeviceMonitor
    private let writer = SampleBufferWriter()

    private var captureSession: AVCaptureSession?
    private var runtimeErrorObserver: NSObjectProtocol?

    private(set) var profile: RecordingProfile
    private(set) var state: VoiceNoteStatus.RecorderState = .idle
    private(set) var currentFileURL: URL?
    private(set) var segments: Int = 0
    private(set) var accumulatedDuration: Double = 0
    private var segmentStartDate: Date?

    var onStateChanged: (() -> Void)?
    var onError: ((String) -> Void)?

    init(store: VoiceNoteStore, devices: AudioDeviceMonitor) {
        self.store = store
        self.devices = devices
        if let raw = UserDefaults.standard.string(forKey: Self.profileDefaultsKey),
           let saved = RecordingProfile(rawValue: raw) {
            self.profile = saved
        } else {
            self.profile = .voiceNote
        }
    }

    var liveDurationSeconds: Double {
        if state == .recording, let started = segmentStartDate {
            return accumulatedDuration + max(0, Date().timeIntervalSince(started))
        }
        return accumulatedDuration
    }

    var isMicrophoneAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Switches between Voice Note and Studio mode. Seals any active/paused session first
    /// so files never mix sample rates or bit depths.
    func setProfile(_ newProfile: RecordingProfile) {
        guard newProfile != profile else { return }
        if state != .idle {
            _ = finishSession()
        }
        profile = newProfile
        UserDefaults.standard.set(newProfile.rawValue, forKey: Self.profileDefaultsKey)
        onStateChanged?()
    }

    func requestMicrophonePermissionIfNeeded(completion: @escaping @MainActor (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    completion(granted)
                }
            }
        case .denied, .restricted:
            completion(false)
        @unknown default:
            completion(false)
        }
    }

    /// Starts a new session (if idle) or resumes appending to the current paused session.
    func startOrResume() throws {
        guard state != .recording else { return }
        guard isMicrophoneAuthorized else {
            throw AudioRecorderError.microphonePermissionDenied
        }
        if devices.isPinnedDeviceDisconnected {
            throw AudioRecorderError.pinnedDeviceDisconnected
        }

        devices.refresh()
        guard let captureDevice = resolveCaptureDevice() else {
            throw AudioRecorderError.noInputDevice
        }

        try store.ensureDirectory(for: profile)

        let isResuming: Bool
        let targetURL: URL
        if state == .paused, let existing = currentFileURL {
            isResuming = true
            targetURL = existing
        } else {
            isResuming = false
            targetURL = store.makeSessionFileURL(profile: profile)
            currentFileURL = targetURL
            segments = 0
            accumulatedDuration = 0
        }

        let appender = try WavAppender(fileURL: targetURL, profile: profile)
        if isResuming && appender.dataByteCount > 0 {
            try appender.appendSilence(milliseconds: 250)
            try appender.flushHeader()
        }
        try store.updateLatestSymlink(to: targetURL, profile: profile)

        let session = AVCaptureSession()
        session.beginConfiguration()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: captureDevice)
        } catch {
            session.commitConfiguration()
            try? appender.close()
            throw AudioRecorderError.sessionSetupFailed(error.localizedDescription)
        }

        guard session.canAddInput(input) else {
            session.commitConfiguration()
            try? appender.close()
            throw AudioRecorderError.sessionSetupFailed("Cannot attach microphone \(captureDevice.localizedName).")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Int(profile.sampleRate),
            AVNumberOfChannelsKey: Int(profile.channels),
            AVLinearPCMBitDepthKey: Int(profile.bitsPerSample),
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(writer, queue: writer.queue)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            try? appender.close()
            throw AudioRecorderError.sessionSetupFailed("Cannot attach audio data output.")
        }
        session.addOutput(output)
        session.commitConfiguration()

        let initialDuration = appender.durationSeconds
        writer.open(appender: appender)
        installRuntimeErrorObserver(for: session)

        session.startRunning()
        guard session.isRunning else {
            removeRuntimeErrorObserver()
            _ = writer.closeAndFlush()
            throw AudioRecorderError.sessionSetupFailed("Capture session did not start.")
        }

        self.captureSession = session
        self.segments += 1
        self.accumulatedDuration = initialDuration
        self.segmentStartDate = Date()
        self.state = .recording
        onStateChanged?()
    }

    /// Pauses capture, completely releases the microphone, and flushes a valid WAV header to disk.
    func pause() {
        guard state == .recording else { return }
        teardownSessionAndFlush()
        state = .paused
        segmentStartDate = nil
        onStateChanged?()
    }

    /// Finishes and seals the current session (stopping recording if active) and returns its file URL.
    @discardableResult
    func finishSession() -> URL? {
        if state == .recording {
            teardownSessionAndFlush()
        }
        let finishedURL = currentFileURL ?? store.resolveLatestFile(for: profile)
        if let url = finishedURL, FileManager.default.fileExists(atPath: url.path) {
            try? store.updateLatestSymlink(to: url, profile: profile)
        }
        currentFileURL = nil
        segments = 0
        accumulatedDuration = 0
        segmentStartDate = nil
        state = .idle
        onStateChanged?()
        return finishedURL
    }

    /// Discards an active (recording or paused) unsealed session, removing its file and repairing `latest.wav`.
    func discardCurrentSession() {
        guard state != .idle else { return }
        if state == .recording {
            teardownSessionAndFlush()
        }
        if let url = currentFileURL {
            try? FileManager.default.removeItem(at: url)
            store.repairLatestSymlink(for: profile, excluding: url)
        }
        currentFileURL = nil
        segments = 0
        accumulatedDuration = 0
        segmentStartDate = nil
        state = .idle
        onStateChanged?()
    }

    private func resolveCaptureDevice() -> AVCaptureDevice? {
        if let uid = devices.activeDevice?.uid, let matched = AVCaptureDevice(uniqueID: uid) {
            return matched
        }
        return AVCaptureDevice.default(for: .audio)
    }

    private func teardownSessionAndFlush() {
        removeRuntimeErrorObserver()
        if let session = captureSession {
            session.stopRunning()
            self.captureSession = nil
        }
        accumulatedDuration = writer.closeAndFlush()
    }

    private func installRuntimeErrorObserver(for session: AVCaptureSession) {
        removeRuntimeErrorObserver()
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let errMessage = (notification.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription
                ?? "Capture session interrupted."
            Task { @MainActor [weak self] in
                guard let self, self.state == .recording else { return }
                self.teardownSessionAndFlush()
                self.state = .paused
                self.segmentStartDate = nil
                self.devices.refresh()
                self.onError?(errMessage)
                self.onStateChanged?()
            }
        }
    }

    private func removeRuntimeErrorObserver() {
        if let obs = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(obs)
            runtimeErrorObserver = nil
        }
    }
}
