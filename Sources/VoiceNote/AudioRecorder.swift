import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import VoiceNoteCore

public enum AudioRecorderError: LocalizedError {
    case microphonePermissionDenied
    case pinnedDeviceDisconnected
    case noInputDevice
    case deviceSelectionFailed(OSStatus)
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission is required. Enable VoiceNote in System Settings → Privacy & Security → Microphone."
        case .pinnedDeviceDisconnected:
            return "Your selected external microphone is unplugged. Reconnect it or switch input mic in the VoiceNote menu."
        case .noInputDevice:
            return "No active microphone input device found."
        case .deviceSelectionFailed(let status):
            return "Could not select the requested microphone (OSStatus \(status))."
        case .engineStartFailed(let detail):
            return "Could not start audio capture: \(detail)"
        }
    }
}

/// Owns the WAV file handle and AVAudioConverter strictly on a private serial DispatchQueue
/// so audio-thread taps never race with main-thread pause/stop transitions.
private final class PCMStreamWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.skye.voicenote.audio", qos: .userInitiated)
    private var appender: WavAppender?
    private var activeProfile: RecordingProfile = .voiceNote
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?
    private var lastFlushDate = Date.distantPast

    func open(appender: WavAppender, profile: RecordingProfile) {
        let fmt: AVAudioFormat
        switch profile {
        case .voiceNote:
            fmt = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: Double(profile.sampleRate),
                channels: AVAudioChannelCount(profile.channels),
                interleaved: true
            )!
        case .studio:
            // Capture at 48 kHz Float32 mono then pack losslessly into 24-bit little-endian PCM.
            fmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(profile.sampleRate),
                channels: AVAudioChannelCount(profile.channels),
                interleaved: false
            )!
        }

        queue.sync {
            self.appender = appender
            self.activeProfile = profile
            self.targetFormat = fmt
            self.converter = nil
            self.lastInputFormat = nil
            self.lastFlushDate = Date()
        }
    }

    func enqueue(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        guard let copied = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return
        }
        copied.frameLength = buffer.frameLength
        if let src = buffer.floatChannelData, let dst = copied.floatChannelData {
            let channels = Int(buffer.format.channelCount)
            let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
            for ch in 0..<channels {
                memcpy(dst[ch], src[ch], bytes)
            }
        } else if let src = buffer.int16ChannelData, let dst = copied.int16ChannelData {
            let channels = Int(buffer.format.channelCount)
            let bytes = Int(buffer.frameLength) * MemoryLayout<Int16>.size
            for ch in 0..<channels {
                memcpy(dst[ch], src[ch], bytes)
            }
        } else {
            return
        }

        nonisolated(unsafe) let sendableBuffer = copied
        queue.async {
            self.writeOnQueue(sendableBuffer)
        }
    }

    func closeAndFlush() -> Double {
        queue.sync {
            let duration = self.appender?.durationSeconds ?? 0
            try? self.appender?.close()
            self.appender = nil
            self.targetFormat = nil
            self.converter = nil
            self.lastInputFormat = nil
            return duration
        }
    }

    private func writeOnQueue(_ inputBuffer: AVAudioPCMBuffer) {
        guard let appender, let targetFormat else { return }

        let pcmData: Data
        if activeProfile == .studio,
           inputBuffer.format == targetFormat,
           let floatChannels = inputBuffer.floatChannelData {
            // Bit-exact direct path when hardware is already 48 kHz mono Float32 (zero resampling).
            pcmData = RecordingProfile.packFloat32ToInt24LE(floatChannels[0], count: Int(inputBuffer.frameLength))
        } else {
            let activeConverter: AVAudioConverter
            if let existing = converter, let lastFmt = lastInputFormat, lastFmt == inputBuffer.format {
                activeConverter = existing
            } else {
                guard let created = AVAudioConverter(from: inputBuffer.format, to: targetFormat) else {
                    return
                }
                created.sampleRateConverterQuality = AVAudioQuality.max.rawValue
                converter = created
                lastInputFormat = inputBuffer.format
                activeConverter = created
            }

            let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
            let outputCapacity = max(1, AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32)
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
                return
            }

            var provided = false
            var convertError: NSError?
            let status = activeConverter.convert(to: outBuffer, error: &convertError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return inputBuffer
            }

            guard convertError == nil,
                  (status == .haveData || status == .inputRanDry),
                  outBuffer.frameLength > 0 else {
                return
            }

            switch activeProfile {
            case .voiceNote:
                guard let channelData = outBuffer.int16ChannelData else { return }
                let byteCount = Int(outBuffer.frameLength) * Int(activeProfile.bytesPerSample)
                pcmData = Data(bytes: channelData[0], count: byteCount)
            case .studio:
                guard let channelData = outBuffer.floatChannelData else { return }
                pcmData = RecordingProfile.packFloat32ToInt24LE(channelData[0], count: Int(outBuffer.frameLength))
            }
        }

        try? appender.appendPCMData(pcmData)

        let now = Date()
        if now.timeIntervalSince(lastFlushDate) >= 2.0 {
            try? appender.flushHeader()
            lastFlushDate = now
        }
    }
}

/// Captures microphone audio via AVAudioEngine and appends directly into a single WAV file
/// across pause/resume cycles (16 kHz/16-bit in Voice Note mode, 48 kHz/24-bit in Studio mode).
/// Releases the microphone completely while paused so Bluetooth/video playback stays unaffected.
@MainActor
final class AudioRecorder {
    private static let profileDefaultsKey = "recordingProfile"

    private let store: VoiceNoteStore
    private let devices: AudioDeviceMonitor
    private let writer = PCMStreamWriter()

    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?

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

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if let explicitID = devices.explicitDeviceIDForCapture,
           let audioUnit = inputNode.audioUnit {
            var devID = explicitID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                try? appender.close()
                throw AudioRecorderError.deviceSelectionFailed(status)
            }
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            try? appender.close()
            throw AudioRecorderError.noInputDevice
        }

        let initialDuration = appender.durationSeconds
        writer.open(appender: appender, profile: profile)

        let streamWriter = self.writer
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { buffer, _ in
            streamWriter.enqueue(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            _ = writer.closeAndFlush()
            throw AudioRecorderError.engineStartFailed(error.localizedDescription)
        }

        self.engine = engine
        self.segments += 1
        self.accumulatedDuration = initialDuration
        self.segmentStartDate = Date()
        self.state = .recording

        installConfigObserver(for: engine)
        onStateChanged?()
    }

    /// Pauses capture, completely releases the microphone, and flushes a valid WAV header to disk.
    func pause() {
        guard state == .recording else { return }
        teardownEngineAndFlush()
        state = .paused
        segmentStartDate = nil
        onStateChanged?()
    }

    /// Finishes and seals the current session (stopping recording if active) and returns its file URL.
    @discardableResult
    func finishSession() -> URL? {
        if state == .recording {
            teardownEngineAndFlush()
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
            teardownEngineAndFlush()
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

    private func teardownEngineAndFlush() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }

        if let engine = engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }

        accumulatedDuration = writer.closeAndFlush()
    }

    private func installConfigObserver(for engine: AVAudioEngine) {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state == .recording else { return }
                self.teardownEngineAndFlush()
                self.state = .paused
                self.devices.refresh()
                do {
                    try self.startOrResume()
                } catch {
                    self.onError?("Audio device changed: \(error.localizedDescription)")
                    self.onStateChanged?()
                }
            }
        }
    }
}
