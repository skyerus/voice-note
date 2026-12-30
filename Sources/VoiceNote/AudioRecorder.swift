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

    private static let maxBufferedBytes = 2 * 1024 * 1024

    private var appender: WavAppender?
    private var isBuffering = false
    private var pendingBuffers: [Data] = []
    private var pendingByteCount = 0
    private var lastFlushDate = Date.distantPast

    func beginBuffering() {
        queue.sync {
            self.appender = nil
            self.isBuffering = true
            self.pendingBuffers.removeAll(keepingCapacity: false)
            self.pendingByteCount = 0
        }
    }

    func discardBuffered() {
        queue.sync {
            self.isBuffering = false
            self.pendingBuffers.removeAll(keepingCapacity: false)
            self.pendingByteCount = 0
            self.appender = nil
        }
    }

    func openAndDrain(appender: WavAppender) throws -> Double {
        try queue.sync {
            self.isBuffering = false
            let buffered = self.pendingBuffers
            self.pendingBuffers.removeAll(keepingCapacity: false)
            self.pendingByteCount = 0

            for chunk in buffered {
                try appender.appendPCMData(chunk)
            }
            if !buffered.isEmpty {
                try appender.flushHeader()
            }
            self.appender = appender
            self.lastFlushDate = Date()
            return appender.durationSeconds
        }
    }

    func closeAndFlush() -> Double {
        queue.sync {
            self.isBuffering = false
            self.pendingBuffers.removeAll(keepingCapacity: false)
            self.pendingByteCount = 0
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
        guard isBuffering || appender != nil else { return }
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

        if let appender {
            try? appender.appendPCMData(pcmData)

            let now = Date()
            if now.timeIntervalSince(lastFlushDate) >= 2.0 {
                try? appender.flushHeader()
                lastFlushDate = now
            }
        } else if isBuffering {
            if pendingByteCount + pcmData.count <= Self.maxBufferedBytes {
                pendingBuffers.append(pcmData)
                pendingByteCount += pcmData.count
            }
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

        // Refresh live CoreAudio device list before checking whether a pinned mic is connected.
        devices.refresh()
        if devices.isPinnedDeviceDisconnected {
            throw AudioRecorderError.pinnedDeviceDisconnected
        }

        let captureDevice = try resolveCaptureDevice()

        // Configure and start AVCaptureSession before creating a new WAV file, appending
        // pause silence, updating latest.wav, or mutating currentFileURL/recorder state.
        let session = AVCaptureSession()
        session.beginConfiguration()

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: captureDevice)
        } catch {
            session.commitConfiguration()
            throw AudioRecorderError.sessionSetupFailed(error.localizedDescription)
        }

        guard session.canAddInput(input) else {
            session.commitConfiguration()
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
            throw AudioRecorderError.sessionSetupFailed("Cannot attach audio data output.")
        }
        session.addOutput(output)
        session.commitConfiguration()

        writer.beginBuffering()
        installRuntimeErrorObserver(for: session)

        session.startRunning()
        guard session.isRunning else {
            removeRuntimeErrorObserver()
            session.stopRunning()
            writer.discardBuffered()
            throw AudioRecorderError.sessionSetupFailed("Capture session did not start.")
        }

        let isResuming: Bool
        let targetURL: URL
        if state == .paused, let existing = currentFileURL {
            isResuming = true
            targetURL = existing
        } else {
            isResuming = false
            targetURL = store.makeSessionFileURL(profile: profile)
        }

        let latestLinkURL = store.latestSymlinkURL(for: profile)
        let previousLatestDestination = try? FileManager.default.destinationOfSymbolicLink(atPath: latestLinkURL.path)

        var openedAppender: WavAppender?
        var createdNewFile = false
        var updatedSymlink = false

        do {
            try store.ensureDirectory(for: profile)
            let fileExistedBefore = FileManager.default.fileExists(atPath: targetURL.path)
            let appender = try WavAppender(fileURL: targetURL, profile: profile)
            openedAppender = appender
            createdNewFile = !isResuming && !fileExistedBefore

            try store.updateLatestSymlink(to: targetURL, profile: profile)
            updatedSymlink = true

            if isResuming && appender.dataByteCount > 0 {
                try appender.appendSilence(milliseconds: 250)
                try appender.flushHeader()
            }

            let initialDuration = try writer.openAndDrain(appender: appender)

            self.captureSession = session
            if isResuming {
                self.segments += 1
            } else {
                self.currentFileURL = targetURL
                self.segments = 1
            }
            self.accumulatedDuration = initialDuration
            self.segmentStartDate = Date()
            self.state = .recording
            onStateChanged?()
        } catch {
            removeRuntimeErrorObserver()
            session.stopRunning()
            writer.discardBuffered()
            try? openedAppender?.close()
            if createdNewFile {
                try? FileManager.default.removeItem(at: targetURL)
            }
            if updatedSymlink {
                restoreLatestSymlink(to: previousLatestDestination, profile: profile)
            }
            throw error
        }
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

    private func resolveCaptureDevice() throws -> AVCaptureDevice {
        if let pinnedUID = devices.pinnedDeviceUID {
            // Never silently fall back to Built-in/System Default when a specific mic is pinned.
            guard !devices.isPinnedDeviceDisconnected,
                  let matched = AVCaptureDevice(uniqueID: pinnedUID) else {
                throw AudioRecorderError.pinnedDeviceDisconnected
            }
            return matched
        }
        if let uid = devices.activeDevice?.uid, let matched = AVCaptureDevice(uniqueID: uid) {
            return matched
        }
        if let fallback = AVCaptureDevice.default(for: .audio) {
            return fallback
        }
        throw AudioRecorderError.noInputDevice
    }

    private func restoreLatestSymlink(to previousDestination: String?, profile: RecordingProfile) {
        let fm = FileManager.default
        let dir = store.directory(for: profile)
        let linkURL = store.latestSymlinkURL(for: profile)
        guard let dest = previousDestination else {
            try? fm.removeItem(at: linkURL)
            return
        }
        let tmpLink = dir.appendingPathComponent(".latest.wav.restore.\(UUID().uuidString)")
        do {
            try fm.createSymbolicLink(atPath: tmpLink.path, withDestinationPath: dest)
            if rename(tmpLink.path, linkURL.path) != 0 {
                try? fm.removeItem(at: tmpLink)
            }
        } catch {
            try? fm.removeItem(at: tmpLink)
        }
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
