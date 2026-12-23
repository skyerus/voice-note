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

    /// Rewrites the 44-byte RIFF/WAVE header in place and syncs to disk so the file is valid immediately.
    public func flushHeader() throws {
        guard let handle = fileHandle else { return }
        let clampedDataBytes = UInt32(min(dataByteCount, UInt64(UInt32.max - 36)))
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

    /// Reads duration directly from a WAV file's RIFF header (works for both 16 kHz/16-bit and 48 kHz/24-bit).
    public static func readDurationSeconds(url: URL) -> Double {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: Int(headerSize)), header.count == Int(headerSize) else {
            return 0
        }
        let byteRate = header.subdata(in: 28..<32).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let dataSize = header.subdata(in: 40..<44).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        guard byteRate > 0 else { return 0 }
        return Double(dataSize) / Double(byteRate)
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
