import AppKit
import Foundation
import VoiceNoteCore

@MainActor
final class SoundCues {
    private static let defaultsKey = "soundCuesEnabled"

    private let renderedWAVs: [SoundCueKind: Data]
    private var activeSound: NSSound?
    private var previewTask: Task<Void, Never>?

    init() {
        var cache: [SoundCueKind: Data] = [:]
        for kind in SoundCueKind.allCases {
            cache[kind] = SoundSynthesizer.renderWAV(kind)
        }
        self.renderedWAVs = cache
    }

    var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.defaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.defaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.defaultsKey)
        }
    }

    func playStart()  { play(.start,  volume: 0.72) }
    func playPause()  { play(.pause,  volume: 0.68) }
    func playFinish() { play(.finish, volume: 0.74) }
    func playError()  { play(.error,  volume: 0.68) }

    /// Auditions Start -> Pause -> Finish -> Error in sequence (works even if cues are toggled off).
    func previewAll() {
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            let steps: [(SoundCueKind, Float, UInt64)] = [
                (.start,  0.72, 420_000_000),
                (.pause,  0.68, 420_000_000),
                (.finish, 0.74, 580_000_000),
                (.error,  0.68, 0)
            ]
            for (kind, vol, pauseNs) in steps {
                guard let self, !Task.isCancelled else { return }
                self.playUnchecked(kind, volume: vol)
                if pauseNs > 0 {
                    try? await Task.sleep(nanoseconds: pauseNs)
                }
            }
        }
    }

    private func play(_ kind: SoundCueKind, volume: Float) {
        guard isEnabled else { return }
        playUnchecked(kind, volume: volume)
    }

    private func playUnchecked(_ kind: SoundCueKind, volume: Float) {
        guard let data = renderedWAVs[kind], let sound = NSSound(data: data) else { return }
        sound.volume = volume
        activeSound?.stop()
        activeSound = sound
        sound.play()
    }
}
