import Foundation

/// Recording quality and destination profile.
public enum RecordingProfile: String, Codable, Sendable, CaseIterable {
    /// Compact 16 kHz / 16-bit mono WAV (~1.9 MB/min) for AI prompts (`~/voice-notes/`).
    case voiceNote = "voice_note"
    /// Lossless broadcast 48 kHz / 24-bit mono WAV (~8.6 MB/min) for scripts (`~/voice-notes/scripts/`).
    case studio = "studio"

    public var displayName: String {
        switch self {
        case .voiceNote: return "Voice Note (16 kHz · 16-bit)"
        case .studio:    return "Studio (48 kHz · 24-bit)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .voiceNote: return "Voice Note"
        case .studio:    return "Studio"
        }
    }

    public var sampleRate: UInt32 {
        switch self {
        case .voiceNote: return 16_000
        case .studio:    return 48_000
        }
    }

    public var channels: UInt16 { 1 }

    public var bitsPerSample: UInt16 {
        switch self {
        case .voiceNote: return 16
        case .studio:    return 24
        }
    }

    public var bytesPerSample: UInt32 {
        UInt32(bitsPerSample / 8)
    }

    /// Optional subdirectory inside `~/voice-notes/`.
    public var subdirectoryName: String? {
        switch self {
        case .voiceNote: return nil
        case .studio:    return "scripts"
        }
    }

    /// Packs Float32 PCM samples in [-1.0, 1.0] into tightly packed 24-bit signed little-endian PCM bytes.
    public static func packFloat32ToInt24LE(_ samples: UnsafePointer<Float>, count: Int) -> Data {
        guard count > 0 else { return Data() }
        var out = Data(count: count * 3)
        out.withUnsafeMutableBytes { rawBuf in
            guard let dst = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<count {
                let s = Double(samples[i])
                let clamped = max(-1.0, min(1.0, s))
                let scaled = clamped < 0 ? (clamped * 8_388_608.0) : (clamped * 8_388_607.0)
                let v = Int32(max(-8_388_608.0, min(8_388_607.0, scaled.rounded())))
                let offset = i * 3
                dst[offset]     = UInt8(truncatingIfNeeded: v)
                dst[offset + 1] = UInt8(truncatingIfNeeded: v >> 8)
                dst[offset + 2] = UInt8(truncatingIfNeeded: v >> 16)
            }
        }
        return out
    }

    /// Produces a compact, menu-bar-friendly label for an audio input device name.
    public static func shortMicDisplayName(_ fullName: String, isBuiltIn: Bool, maxLength: Int = 16) -> String {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        if isBuiltIn || trimmed.localizedCaseInsensitiveContains("MacBook") && trimmed.localizedCaseInsensitiveContains("Microphone") {
            return "Built-in"
        }
        if trimmed.isEmpty {
            return "No Mic"
        }

        var name = trimmed
        // Strip possessive owner prefix like "Skye's " or "Skye’s "
        if let range = name.range(of: #"^[^\s]+[’']s\s+"#, options: .regularExpression) {
            let stripped = String(name[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty {
                name = stripped
            }
        }

        // Strip trailing generic words if meaningful text remains
        let suffixes = [" USB Audio", " Digital Audio", " Audio", " Microphone"]
        for suffix in suffixes {
            if name.lowercased().hasSuffix(suffix.lowercased()),
               name.count > suffix.count + 2 {
                name = String(name.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        if name.count > maxLength {
            let idx = name.index(name.startIndex, offsetBy: max(1, maxLength - 1))
            return String(name[..<idx]).trimmingCharacters(in: .whitespaces) + "…"
        }
        return name
    }
}
