import Foundation
import Testing
@testable import VoiceNoteCore

@Suite("ModifierChordDetector")
struct ModifierChordDetectorTests {
    private let rCmd = ModifierChordDetector.rightCommandMask
    private let rShift = ModifierChordDetector.rightShiftMask
    private let rAlt = ModifierChordDetector.rightOptionMask
    private let lCmd = ModifierChordDetector.leftCommandMask
    private let lShift = ModifierChordDetector.leftShiftMask
    private let lCtrl = ModifierChordDetector.leftControlMask
    private let capsLock: UInt64 = 0x00010000

    @Test("Clean single Right Cmd + Right Shift tap queues single tap and fires toggle on timeout")
    func cleanSingleTap() {
        var d = ModifierChordDetector(doubleTapWindow: 0.32)
        #expect(d.handleFlagsChanged(rawFlags: rCmd, now: 1.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 1.02) == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd, now: 1.10) == .singleTapPending)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.12) == nil)
        #expect(d.handleSingleTapTimeout() == .toggleRecordPause)
        #expect(d.handleSingleTapTimeout() == nil)
    }

    @Test("Double-tap Right Cmd + Right Shift fires finishAndCopy even when Tap 2 finishes after 320ms")
    func relaxedDoubleTap() {
        var d = ModifierChordDetector(doubleTapWindow: 0.32)
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 1.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.10) == .singleTapPending)

        #expect(d.handleFlagsChanged(rawFlags: rCmd, now: 1.33) == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 1.35) == .secondTapStarted)
        #expect(d.handleSingleTapTimeout() == nil)

        #expect(d.handleFlagsChanged(rawFlags: rShift, now: 1.50) == .fire(.finishAndCopy))
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.52) == nil)
        #expect(d.handleSingleTapTimeout() == nil)
    }

    @Test("Two slow taps separated by more than doubleTapWindow produce two separate toggles")
    func twoSeparateSingleTaps() {
        var d = ModifierChordDetector(doubleTapWindow: 0.32)
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 1.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.10) == .singleTapPending)
        #expect(d.handleSingleTapTimeout() == .toggleRecordPause)

        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 2.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 2.10) == .singleTapPending)
        #expect(d.handleSingleTapTimeout() == .toggleRecordPause)
    }

    @Test("Pressing a regular key cancels the chord (e.g. Right Cmd+Shift+Z)")
    func cancelledByRegularKey() {
        var d = ModifierChordDetector()
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 1.00) == nil)
        #expect(d.handleInterruptingInput() == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd, now: 1.10) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.12) == nil)

        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 2.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 2.08) == .singleTapPending)
    }

    @Test("Right Option (Superwhisper) and left modifiers never arm or trigger")
    func ignoresRightOptionAndLeftModifiers() {
        var d = ModifierChordDetector()
        #expect(d.handleFlagsChanged(rawFlags: rAlt, now: 1.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.10) == nil)

        #expect(d.handleFlagsChanged(rawFlags: rCmd | rAlt, now: 2.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 2.10) == nil)

        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift | rAlt, now: 3.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 3.10) == nil)

        #expect(d.handleFlagsChanged(rawFlags: lCmd | lShift, now: 4.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 4.10) == nil)

        #expect(d.handleFlagsChanged(rawFlags: lCmd | rShift, now: 5.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 5.10) == nil)

        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 6.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift | lCtrl, now: 6.05) == nil)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 6.10) == nil)
    }

    @Test("Normal typing or clicking before pressing chord does not cancel the next chord")
    func normalTypingBeforeChord() {
        var d = ModifierChordDetector()
        #expect(d.handleInterruptingInput() == nil)
        #expect(d.handleInterruptingInput() == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd, now: 1.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd | rShift, now: 1.02) == nil)
        #expect(d.handleFlagsChanged(rawFlags: rCmd, now: 1.08) == .singleTapPending)
        #expect(d.handleFlagsChanged(rawFlags: 0, now: 1.10) == nil)
    }

    @Test("Caps Lock being active does not block Right Cmd + Right Shift")
    func capsLockSafe() {
        var d = ModifierChordDetector()
        #expect(d.handleFlagsChanged(rawFlags: capsLock | rCmd, now: 1.00) == nil)
        #expect(d.handleFlagsChanged(rawFlags: capsLock | rCmd | rShift, now: 1.02) == nil)
        #expect(d.handleFlagsChanged(rawFlags: capsLock, now: 1.08) == .singleTapPending)
    }
}

@Suite("RecordingProfile & Studio 24-bit WAV")
struct RecordingProfileAndWavTests {
    @Test("Voice Note profile creates valid 16kHz 16-bit multi-segment WAV")
    func multiSegmentVoiceNote() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicenote-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = VoiceNoteStore(baseDirectory: tmpDir)
        let wavURL = store.makeSessionFileURL(profile: .voiceNote)

        do {
            let appender = try WavAppender(fileURL: wavURL, profile: .voiceNote)
            try appender.appendPCMData(Data(repeating: 0x11, count: 16_000))
            try appender.close()
        }

        do {
            let appender = try WavAppender(fileURL: wavURL, profile: .voiceNote)
            #expect(appender.dataByteCount == 16_000)
            try appender.appendSilence(milliseconds: 250)
            try appender.appendPCMData(Data(repeating: 0x22, count: 16_000))
            try appender.close()
            #expect(appender.dataByteCount == 40_000)
            #expect(abs(appender.durationSeconds - 1.25) < 0.001)
        }

        #expect(abs(WavAppender.readDurationSeconds(url: wavURL) - 1.25) < 0.001)

        try store.updateLatestSymlink(to: wavURL, profile: .voiceNote)
        #expect(store.resolveLatestFile(for: .voiceNote)?.standardizedFileURL == wavURL.standardizedFileURL)
    }

    @Test("Studio profile packs Float32 to 24-bit LE PCM and writes CoreAudio-valid 48kHz/24-bit WAV")
    func studio24BitWavAndAfinfo() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicenote-studio-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Test boundary Float32 -> Int24 LE packing: 0.0, +1.0 (0x7FFFFF), -1.0 (0x800000)
        let boundary: [Float] = [0.0, 1.0, -1.0]
        let packed = boundary.withUnsafeBufferPointer { buf in
            RecordingProfile.packFloat32ToInt24LE(buf.baseAddress!, count: buf.count)
        }
        #expect(packed == Data([
            0x00, 0x00, 0x00,
            0xFF, 0xFF, 0x7F,
            0x00, 0x00, 0x80
        ]))

        // Generate a 1.0s 440 Hz sine wave at 48 kHz + 250ms silence + 0.5s sine wave -> 1.75s total
        let store = VoiceNoteStore(baseDirectory: tmpDir)
        let wavURL = store.makeSessionFileURL(profile: .studio)
        #expect(wavURL.deletingLastPathComponent().lastPathComponent == "scripts")

        func sineSamples(seconds: Double) -> Data {
            let count = Int(Double(RecordingProfile.studio.sampleRate) * seconds)
            var floats = [Float](repeating: 0, count: count)
            for i in 0..<count {
                floats[i] = Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0))
            }
            return floats.withUnsafeBufferPointer { buf in
                RecordingProfile.packFloat32ToInt24LE(buf.baseAddress!, count: buf.count)
            }
        }

        do {
            let appender = try WavAppender(fileURL: wavURL, profile: .studio)
            try appender.appendPCMData(sineSamples(seconds: 1.0))
            try appender.close()
        }
        do {
            let appender = try WavAppender(fileURL: wavURL, profile: .studio)
            try appender.appendSilence(milliseconds: 250)
            try appender.appendPCMData(sineSamples(seconds: 0.5))
            try appender.close()
            #expect(abs(appender.durationSeconds - 1.75) < 0.001)
        }

        #expect(abs(WavAppender.readDurationSeconds(url: wavURL) - 1.75) < 0.001)

        // Verify macOS CoreAudio afinfo parses our 48 kHz / 24-bit WAV cleanly
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/afinfo")
        proc.arguments = [wavURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(out.contains("48000 Hz"))
        #expect(out.contains("24-bit little-endian signed integer"))
        #expect(out.contains("source bit depth: I24"))
        #expect(out.contains("1.750000 sec"))

        // Verify scripts/latest.wav stays separate from voice-notes/latest.wav
        try store.updateLatestSymlink(to: wavURL, profile: .studio)
        #expect(store.resolveLatestFile(for: .studio)?.standardizedFileURL == wavURL.standardizedFileURL)
        #expect(store.resolveLatestFile(for: .voiceNote) == nil)
    }

    @Test("Short mic display names are concise and readable for the menu bar")
    func shortMicDisplayNames() {
        #expect(RecordingProfile.shortMicDisplayName("MacBook Pro Microphone", isBuiltIn: true) == "Built-in")
        #expect(RecordingProfile.shortMicDisplayName("Shure MV7", isBuiltIn: false) == "Shure MV7")
        #expect(RecordingProfile.shortMicDisplayName("RØDE NT-USB+ Microphone", isBuiltIn: false) == "RØDE NT-USB+")
        #expect(RecordingProfile.shortMicDisplayName("Alex’s AirPods Pro", isBuiltIn: false) == "AirPods Pro")
        #expect(RecordingProfile.shortMicDisplayName("Focusrite Scarlett 2i2 USB Audio", isBuiltIn: false) == "Focusrite Scarl…")
    }
}

@Suite("SoundSynthesizer")
struct SoundSynthesizerTests {
    @Test("All 4 custom cues render valid click-free 48kHz 16-bit WAV buffers")
    func allCuesValid() {
        for kind in SoundCueKind.allCases {
            let samples = SoundSynthesizer.renderSamples(kind)
            #expect(samples.count > 4000)
            // Zero click at start and end edges
            #expect(abs(samples.first ?? 1) < 0.005)
            #expect(abs(samples.last ?? 1) < 0.005)
            // Audible peak without clipping
            let peak = samples.map { abs($0) }.max() ?? 0
            #expect(peak > 0.45 && peak < 0.90)

            let wav = SoundSynthesizer.renderWAV(kind)
            #expect(wav.count == 44 + samples.count * 2)
            #expect(String(data: wav[0..<4], encoding: .ascii) == "RIFF")
            #expect(String(data: wav[8..<12], encoding: .ascii) == "WAVE")
        }
    }
}
