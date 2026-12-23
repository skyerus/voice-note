import Foundation

public struct VoiceNoteStatus: Codable, Equatable, Sendable {
    public enum RecorderState: String, Codable, Sendable {
        case idle
        case recording
        case paused
    }

    public var state: RecorderState
    public var mode: RecordingProfile
    public var currentFile: String?
    public var latestFile: String?
    public var latestSymlink: String
    public var latestStudioSymlink: String
    public var activeMicName: String
    public var activeMicShortName: String
    public var activeMicIsExternal: Bool
    public var durationSeconds: Double
    public var segments: Int
    public var hotkeyReady: Bool
    public var micAuthorized: Bool
    public var updatedAt: String

    public init(
        state: RecorderState,
        mode: RecordingProfile = .voiceNote,
        currentFile: String?,
        latestFile: String?,
        latestSymlink: String,
        latestStudioSymlink: String,
        activeMicName: String = "",
        activeMicShortName: String = "",
        activeMicIsExternal: Bool = false,
        durationSeconds: Double,
        segments: Int,
        hotkeyReady: Bool,
        micAuthorized: Bool,
        updatedAt: String
    ) {
        self.state = state
        self.mode = mode
        self.currentFile = currentFile
        self.latestFile = latestFile
        self.latestSymlink = latestSymlink
        self.latestStudioSymlink = latestStudioSymlink
        self.activeMicName = activeMicName
        self.activeMicShortName = activeMicShortName
        self.activeMicIsExternal = activeMicIsExternal
        self.durationSeconds = durationSeconds
        self.segments = segments
        self.hotkeyReady = hotkeyReady
        self.micAuthorized = micAuthorized
        self.updatedAt = updatedAt
    }
}

/// Manages session files, atomic `latest.wav` symlink updates, and `.state.json` persistence
/// across `~/voice-notes/` (Voice Note mode) and `~/voice-notes/scripts/` (Studio mode).
public final class VoiceNoteStore {
    public let baseDirectory: URL
    public var stateFileURL: URL { baseDirectory.appendingPathComponent(".state.json") }

    private let fm = FileManager.default

    public init(baseDirectory: URL? = nil) {
        if let dir = baseDirectory {
            self.baseDirectory = dir
        } else {
            self.baseDirectory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("voice-notes", isDirectory: true)
        }
    }

    public func directory(for profile: RecordingProfile = .voiceNote) -> URL {
        if let sub = profile.subdirectoryName {
            return baseDirectory.appendingPathComponent(sub, isDirectory: true)
        }
        return baseDirectory
    }

    public func latestSymlinkURL(for profile: RecordingProfile = .voiceNote) -> URL {
        directory(for: profile).appendingPathComponent("latest.wav")
    }

    public var latestSymlinkURL: URL { latestSymlinkURL(for: .voiceNote) }

    public func ensureDirectory(for profile: RecordingProfile = .voiceNote) throws {
        try fm.createDirectory(at: directory(for: profile), withIntermediateDirectories: true)
    }

    public func makeSessionFileURL(profile: RecordingProfile = .voiceNote, date: Date = Date()) -> URL {
        let dir = directory(for: profile)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let baseName = formatter.string(from: date)
        var candidate = dir.appendingPathComponent("\(baseName).wav")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName)-\(suffix).wav")
            suffix += 1
        }
        return candidate
    }

    /// Atomically points `<dir>/latest.wav` at `targetURL` (relative filename inside that directory).
    public func updateLatestSymlink(to targetURL: URL, profile: RecordingProfile = .voiceNote) throws {
        try ensureDirectory(for: profile)
        let dir = directory(for: profile)
        let linkURL = latestSymlinkURL(for: profile)
        let tmpLink = dir.appendingPathComponent(".latest.wav.tmp.\(UUID().uuidString)")
        let destination: String
        if targetURL.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL {
            destination = targetURL.lastPathComponent
        } else {
            destination = targetURL.path
        }
        try fm.createSymbolicLink(atPath: tmpLink.path, withDestinationPath: destination)
        if rename(tmpLink.path, linkURL.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tmpLink)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    /// Resolves `latest.wav` for `profile` to an existing `.wav` file if present, or falls back to newest file.
    public func resolveLatestFile(for profile: RecordingProfile = .voiceNote) -> URL? {
        let dir = directory(for: profile)
        let linkURL = latestSymlinkURL(for: profile)
        if let dest = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) {
            let resolved: URL
            if dest.hasPrefix("/") {
                resolved = URL(fileURLWithPath: dest)
            } else {
                resolved = dir.appendingPathComponent(dest)
            }
            if fm.fileExists(atPath: resolved.path) {
                return resolved
            }
        }
        return newestSessionFile(for: profile)
    }

    public func newestSessionFile(for profile: RecordingProfile = .voiceNote, excluding excludedURL: URL? = nil) -> URL? {
        let dir = directory(for: profile)
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let excludedPath = excludedURL?.standardizedFileURL.path
        let wavs = items.filter { url in
            guard url.pathExtension.lowercased() == "wav" else { return false }
            guard url.lastPathComponent != "latest.wav" else { return false }
            if let ex = excludedPath, url.standardizedFileURL.path == ex { return false }
            return true
        }

        return wavs.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }.first
    }

    public func repairLatestSymlink(for profile: RecordingProfile = .voiceNote, excluding excludedURL: URL? = nil) {
        if let next = newestSessionFile(for: profile, excluding: excludedURL) {
            try? updateLatestSymlink(to: next, profile: profile)
        } else {
            try? fm.removeItem(at: latestSymlinkURL(for: profile))
        }
    }

    public func writeStatus(_ status: VoiceNoteStatus) {
        try? ensureDirectory(for: .voiceNote)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(status) else { return }
        try? data.write(to: stateFileURL, options: .atomic)
    }
}
