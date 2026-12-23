import Foundation

/// Pure-Swift acoustic synthesizer for VoiceNote's custom sound cues.
///
/// Combines a subtle precision-switch transient with warm struck-glass harmonic
/// resonances in the D-major family so every cue feels like one dedicated studio
/// instrument and never collides with macOS notification sounds:
/// - `start`:  precision click + ascending glass fifth (`D5 → A5`, ~135 ms) — mic live
/// - `pause`:  soft release click + descending warm fifth (`A5 → D5`, ~165 ms) — mic paused
/// - `finish`: luminous 3-note crystal triad (`F#5 → A5 → D6`, ~340 ms) — sealed & copied
/// - `error`:  muted low wooden double-knock (`A3 → D3`, ~190 ms) — error / discard
public enum SoundCueKind: String, CaseIterable, Sendable {
    case start
    case pause
    case finish
    case error
}

public enum SoundSynthesizer {
    public static let sampleRate: Int = 48_000

    private struct Voice {
        let frequency: Double
        let startSeconds: Double
        let durationSeconds: Double
        let decayTau: Double
        let gain: Double
        let brightness: Double   // 0.0 = warm/woody, 1.0 = glassy/bright
        let attackSeconds: Double
        let clickFreq: Double    // 0 = no switch transient; >0 = subtle micro-transient frequency
        let clickGain: Double
    }

    /// Renders a cue into a complete canonical 48 kHz, 16-bit signed mono WAV byte buffer.
    public static func renderWAV(_ kind: SoundCueKind) -> Data {
        let samples = renderSamples(kind)
        return encodeMonoInt16WAV(samples: samples, sampleRate: UInt32(sampleRate))
    }

    /// Renders normalized Float samples in `[-1, 1]` for testing and WAV encoding.
    public static func renderSamples(_ kind: SoundCueKind) -> [Float] {
        let (totalSeconds, voices, targetPeak) = recipe(for: kind)
        let frameCount = max(1, Int((totalSeconds * Double(sampleRate)).rounded()))
        var mix = [Double](repeating: 0.0, count: frameCount)
        let sr = Double(sampleRate)
        let twoPi = 2.0 * Double.pi

        for v in voices {
            let startIdx = max(0, Int((v.startSeconds * sr).rounded()))
            let len = Int((v.durationSeconds * sr).rounded())
            let endIdx = min(frameCount, startIdx + len)
            guard endIdx > startIdx else { continue }

            let attackSamples = max(1.0, v.attackSeconds * sr)
            let releaseSamples = min(Double(endIdx - startIdx) * 0.28, 0.012 * sr)
            let totalVoiceSamples = Double(endIdx - startIdx)

            // Warm acoustic struck-glass / marimba overtone balance
            let h1 = 0.78
            let h2 = 0.17 * v.brightness
            let h3 = 0.05 * v.brightness
            // Subtle struck-bar harmonic shimmer (~2.756x fundamental, very fast decay)
            let pingAmp = 0.045 * v.brightness

            for idx in startIdx..<endIdx {
                let localSample = Double(idx - startIdx)
                let t = localSample / sr

                // Smooth raised-cosine attack (zero DC pop)
                let attackEnv: Double
                if localSample < attackSamples {
                    attackEnv = 0.5 * (1.0 - cos(Double.pi * localSample / attackSamples))
                } else {
                    attackEnv = 1.0
                }

                // Smooth raised-cosine tail fade-out
                let remaining = totalVoiceSamples - 1.0 - localSample
                let releaseEnv: Double
                if remaining < releaseSamples && releaseSamples > 0 {
                    releaseEnv = 0.5 * (1.0 - cos(Double.pi * max(0.0, remaining) / releaseSamples))
                } else {
                    releaseEnv = 1.0
                }

                // Subtle acoustic pitch settle on strike (+0.6% decaying in 12 ms like a real bar/string)
                let pitchBend = 1.0 + 0.006 * exp(-t / 0.012)
                let f = v.frequency * pitchBend

                let e1 = exp(-t / v.decayTau)
                let e2 = exp(-t / (v.decayTau * 0.45))
                let e3 = exp(-t / (v.decayTau * 0.25))
                let ePing = exp(-t / 0.009)

                var sig =
                    h1 * e1 * sin(twoPi * f * t) +
                    h2 * e2 * sin(twoPi * f * 2.0 * t) +
                    h3 * e3 * sin(twoPi * f * 3.0 * t) +
                    pingAmp * ePing * sin(twoPi * v.frequency * 2.756 * t)

                // Optional precision hardware switch micro-click (~3 ms damped resonant impulse)
                if v.clickFreq > 0 && v.clickGain > 0 && t < 0.014 {
                    let clickAttack = min(1.0, t / 0.0008)
                    let clickEnv = clickAttack * exp(-t / 0.0022)
                    sig += v.clickGain * clickEnv * sin(twoPi * v.clickFreq * t)
                }

                mix[idx] += v.gain * attackEnv * releaseEnv * sig
            }
        }

        // Peak-normalize to targetPeak (crisp, warm, zero clipping)
        let maxAbs = mix.reduce(0.0) { max($0, abs($1)) }
        let scale = maxAbs > 1e-9 ? (targetPeak / maxAbs) : 1.0

        return mix.map { Float(max(-1.0, min(1.0, $0 * scale))) }
    }

    private static func recipe(for kind: SoundCueKind) -> (Double, [Voice], Double) {
        switch kind {
        case .start:
            // Precision switch tick + warm rising fifth: D5 (587.33 Hz) -> A5 (880.00 Hz)
            return (
                0.140,
                [
                    Voice(frequency: 587.33, startSeconds: 0.000, durationSeconds: 0.088, decayTau: 0.032, gain: 0.72, brightness: 0.75, attackSeconds: 0.0030, clickFreq: 2400, clickGain: 0.22),
                    Voice(frequency: 880.00, startSeconds: 0.046, durationSeconds: 0.094, decayTau: 0.042, gain: 1.00, brightness: 0.90, attackSeconds: 0.0035, clickFreq: 0, clickGain: 0)
                ],
                0.62
            )

        case .pause:
            // Soft damped release tick + downward warm fifth: A5 (880.00 Hz) -> D5 (587.33 Hz)
            return (
                0.175,
                [
                    Voice(frequency: 880.00, startSeconds: 0.000, durationSeconds: 0.086, decayTau: 0.030, gain: 0.74, brightness: 0.62, attackSeconds: 0.0035, clickFreq: 1650, clickGain: 0.16),
                    Voice(frequency: 587.33, startSeconds: 0.052, durationSeconds: 0.122, decayTau: 0.048, gain: 0.92, brightness: 0.42, attackSeconds: 0.0040, clickFreq: 0, clickGain: 0)
                ],
                0.58
            )

        case .finish:
            // Tactile click + luminous rising D-major triad: F#5 -> A5 -> D6
            return (
                0.350,
                [
                    Voice(frequency: 739.99,  startSeconds: 0.000, durationSeconds: 0.160, decayTau: 0.055, gain: 0.68, brightness: 0.78, attackSeconds: 0.0035, clickFreq: 2200, clickGain: 0.14),
                    Voice(frequency: 880.00,  startSeconds: 0.052, durationSeconds: 0.185, decayTau: 0.068, gain: 0.80, brightness: 0.86, attackSeconds: 0.0035, clickFreq: 0, clickGain: 0),
                    Voice(frequency: 1174.66, startSeconds: 0.104, durationSeconds: 0.244, decayTau: 0.092, gain: 1.00, brightness: 0.92, attackSeconds: 0.0040, clickFreq: 0, clickGain: 0)
                ],
                0.64
            )

        case .error:
            // Muted low wooden double-knock: A3 (220 Hz) -> D3 (146.83 Hz)
            return (
                0.195,
                [
                    Voice(frequency: 220.00, startSeconds: 0.000, durationSeconds: 0.080, decayTau: 0.026, gain: 0.80, brightness: 0.16, attackSeconds: 0.0035, clickFreq: 900, clickGain: 0.14),
                    Voice(frequency: 146.83, startSeconds: 0.072, durationSeconds: 0.122, decayTau: 0.040, gain: 0.96, brightness: 0.10, attackSeconds: 0.0040, clickFreq: 700, clickGain: 0.12)
                ],
                0.62
            )
        }
    }

    private static func encodeMonoInt16WAV(samples: [Float], sampleRate: UInt32) -> Data {
        let dataByteCount = UInt32(samples.count * 2)
        var out = Data(capacity: 44 + Int(dataByteCount))
        let riffSize: UInt32 = 36 &+ dataByteCount
        let byteRate: UInt32 = sampleRate * 2
        let blockAlign: UInt16 = 2

        out.append(contentsOf: "RIFF".utf8)
        out.appendLE(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        out.appendLE(UInt32(16))
        out.appendLE(UInt16(1))
        out.appendLE(UInt16(1))
        out.appendLE(sampleRate)
        out.appendLE(byteRate)
        out.appendLE(blockAlign)
        out.appendLE(UInt16(16))
        out.append(contentsOf: "data".utf8)
        out.appendLE(dataByteCount)

        for s in samples {
            let clamped = max(-1.0, min(1.0, Double(s)))
            let scaled = clamped < 0 ? clamped * 32768.0 : clamped * 32767.0
            let i16 = Int16(max(-32768.0, min(32767.0, scaled.rounded())))
            out.appendLE(i16)
        }
        return out
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
