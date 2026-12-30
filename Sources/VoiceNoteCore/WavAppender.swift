import Foundation

/// Writes and incrementally appends canonical mono PCM WAV files (16 kHz/16-bit or 48 kHz/24-bit)
/// with a standard 44-byte RIFF/WAVE header.
///
/// The header is updated on `flushHeader()`, keeping the WAV valid and immediately readable
/// whenever recording is paused or stopped (no re-encoding or temp-file concatenation).
public final class WavAppender {
    public static let headerSize: UInt64 = 44

    // Convenience defaults for 16 kHz / 16-bit Voice Note profile
    public static let sampleRate: UInt32 = RecordingProfile.voiceNote.sampleRate
    public static let channels: UInt16 = RecordingProfile.voiceNote.channels
    public static let bitsPerSample: UInt16 = RecordingProfile.voiceNote.bitsPerSample
    public static let bytesPerSample: UInt32 = RecordingProfile.voiceNote.bytesPerSample

    public let fileURL: URL
    public let profile: RecordingProfile
    public private(set) var dataByteCount: UInt64 = 0

    private var fileHandle: FileHandle?

    public init(fileURL: URL, profile: RecordingProfile = .voiceNote) throws {
        self.fileURL = fileURL
        self.profile = profile
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if fm.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forUpdating: fileURL)
            let fileSize = try handle.seekToEnd()
            if fileSize >= Self.headerSize {
                self.dataByteCount = fileSize - Self.headerSize
            } else {
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Self.makeHeader(dataByteCount: 0, profile: profile))
                self.dataByteCount = 0
            }
            self.fileHandle = handle
        } else {
            fm.createFile(atPath: fileURL.path, contents: nil)
            let handle = try FileHandle(forUpdating: fileURL)
            try handle.write(contentsOf: Self.makeHeader(dataByteCount: 0, profile: profile))
            self.dataByteCount = 0
            self.fileHandle = handle
        }
    }

    deinit {
        try? close()
    }

    public var durationSeconds: Double {
        let bytesPerSecond = Double(profile.sampleRate) * Double(profile.channels) * Double(profile.bytesPerSample)
        return Double(dataByteCount) / bytesPerSecond
    }

    public func appendPCMData(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard let handle = fileHandle else {
            throw NSError(domain: "WavAppender", code: 1, userInfo: [NSLocalizedDescriptionKey: "WAV file is closed"])
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        dataByteCount += UInt64(data.count)
    }

    /// Appends silent PCM frames (useful as a brief pause separator between resumed segments).
    public func appendSilence(milliseconds: Int) throws {
        guard milliseconds > 0 else { return }
        let frames = Int(profile.sampleRate) * milliseconds / 1000
        let byteCount = frames * Int(profile.bytesPerSample) * Int(profile.channels)
        try appendPCMData(Data(count: byteCount))
    }

    /// Clamps a PCM payload byte count to the maximum 32-bit RIFF/WAVE `data` chunk size
    /// aligned down to a whole PCM frame (`blockAlign`), preventing odd/fractional frames at >4 GiB.
    public static func clampDataByteCount(_ byteCount: UInt64, profile: RecordingProfile = .voiceNote) -> UInt32 {
        let blockAlign = UInt64(max(1, UInt32(profile.channels) * profile.bytesPerSample))
        let maxRiffData = UInt64(UInt32.max - 36)
        let maxAligned = maxRiffData - (maxRiffData % blockAlign)
        let clamped = min(byteCount, maxAligned)
        return UInt32(clamped - (clamped % blockAlign))
    }

    /// Rewrites the 44-byte RIFF/WAVE header in place and syncs to disk so the file is valid immediately.
    public func flushHeader() throws {
        guard let handle = fileHandle else { return }
        let clampedDataBytes = Self.clampDataByteCount(dataByteCount, profile: profile)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.makeHeader(dataByteCount: clampedDataBytes, profile: profile))
        try handle.seekToEnd()
        try handle.synchronize()
    }

    public func close() throws {
        guard let handle = fileHandle else { return }
        defer { fileHandle = nil }
        try flushHeader()
        try handle.close()
    }

    public static func makeHeader(dataByteCount: UInt32, profile: RecordingProfile = .voiceNote) -> Data {
        var header = Data(capacity: Int(headerSize))
        let riffChunkSize: UInt32 = 36 &+ dataByteCount
        let byteRate: UInt32 = profile.sampleRate * UInt32(profile.channels) * profile.bytesPerSample
        let blockAlign: UInt16 = profile.channels * UInt16(profile.bytesPerSample)

        header.append(contentsOf: "RIFF".utf8)
        header.appendLittleEndian(riffChunkSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.appendLittleEndian(UInt32(16))         // Subchunk1Size (PCM)
        header.appendLittleEndian(UInt16(1))          // AudioFormat (1 = PCM)
        header.appendLittleEndian(profile.channels)
        header.appendLittleEndian(profile.sampleRate)
        header.appendLittleEndian(byteRate)
        header.appendLittleEndian(blockAlign)
        header.appendLittleEndian(profile.bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.appendLittleEndian(dataByteCount)
        return header
    }

    /// Reads duration directly from a WAV file by walking RIFF chunks (`fmt ` and `data`),
    /// supporting `LIST`, `JUNK`, `FLLR`, extended `fmt ` headers, and odd-size chunk padding.
    public static func readDurationSeconds(url: URL) -> Double {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize >= 12 else { return 0 }
        guard (try? handle.seek(toOffset: 0)) != nil else { return 0 }
        guard let riffHeader = try? handle.read(upToCount: 12), riffHeader.count == 12 else {
            return 0
        }

        let riffTag = Data("RIFF".utf8)
        let waveTag = Data("WAVE".utf8)
        guard riffHeader.prefix(4) == riffTag, riffHeader.dropFirst(8).prefix(4) == waveTag else {
            return 0
        }

        let fmtTag = Data("fmt ".utf8)
        let dataTag = Data("data".utf8)

        var byteRate: UInt32?
        var dataSize: UInt64?
        var offset: UInt64 = 12

        while offset + 8 <= fileSize {
            guard (try? handle.seek(toOffset: offset)) != nil else { break }
            guard let chunkHeader = try? handle.read(upToCount: 8), chunkHeader.count == 8 else {
                break
            }

            let chunkID = chunkHeader.prefix(4)
            let chunkSize = chunkHeader.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
            }
            let payloadOffset = offset + 8

            if chunkID == fmtTag, chunkSize >= 16, payloadOffset + 16 <= fileSize {
                if let fmtPayload = try? handle.read(upToCount: 16), fmtPayload.count == 16 {
                    let parsedByteRate = fmtPayload.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
                    }
                    if parsedByteRate > 0 {
                        byteRate = parsedByteRate
                    } else {
                        let sampleRate = fmtPayload.withUnsafeBytes {
                            $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
                        }
                        let blockAlign = fmtPayload.withUnsafeBytes {
                            $0.loadUnaligned(fromByteOffset: 12, as: UInt16.self).littleEndian
                        }
                        let computed = UInt64(sampleRate) * UInt64(blockAlign)
                        if computed > 0 && computed <= UInt64(UInt32.max) {
                            byteRate = UInt32(computed)
                        }
                    }
                }
            } else if chunkID == dataTag {
                let remaining = fileSize >= payloadOffset ? (fileSize - payloadOffset) : 0
                dataSize = min(UInt64(chunkSize), remaining)
            }

            if byteRate != nil && dataSize != nil {
                break
            }

            // RIFF chunks are word-aligned (even byte boundaries): odd chunk sizes include 1 pad byte.
            let paddedSize = UInt64(chunkSize) + (UInt64(chunkSize) & 1)
            let (nextOffset, overflow) = payloadOffset.addingReportingOverflow(paddedSize)
            if overflow || nextOffset <= offset || nextOffset > fileSize {
                break
            }
            offset = nextOffset
        }

        guard let validByteRate = byteRate, validByteRate > 0, let validDataSize = dataSize else {
            return 0
        }
        return Double(validDataSize) / Double(validByteRate)
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
