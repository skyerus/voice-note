import AppKit
import Foundation

@MainActor
final class SoundCues {
    private static let defaultsKey = "soundCuesEnabled"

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

    private var activeSound: NSSound?

    func playStart() { play(named: "Tink", volume: 0.30) }
    func playPause() { play(named: "Pop", volume: 0.28) }
    func playFinish() { play(named: "Glass", volume: 0.30) }
    func playError() { play(named: "Basso", volume: 0.25) }

    private func play(named name: String, volume: Float) {
        guard isEnabled else { return }
        let path = "/System/Library/Sounds/\(name).aiff"
        guard let sound = NSSound(contentsOfFile: path, byReference: true) else { return }
        sound.volume = volume
        activeSound?.stop()
        activeSound = sound
        sound.play()
    }
}
