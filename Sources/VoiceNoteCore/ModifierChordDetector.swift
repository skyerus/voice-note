import Foundation

/// Pure state machine for detecting `Right ⌘ + Right ⇧` modifier-only taps:
/// - Single tap `Right ⌘ + Right ⇧` -> `.toggleRecordPause`
/// - Double tap `Right ⌘ + Right ⇧` -> `.finishAndCopy`
///
/// Explicitly ignores `Right ⌥` (so it never conflicts with Superwhisper),
/// cancels cleanly when combined with any regular key or mouse click, and
/// measures the double-tap window from Tap 1's release to Tap 2's press so
/// relaxed two-finger double-taps feel effortless.
public struct ModifierChordDetector: Sendable {
    public enum Action: Equatable, Sendable {
        case toggleRecordPause
        case finishAndCopy
    }

    public enum Event: Equatable, Sendable {
        /// A clean single tap occurred; start a timer for `doubleTapWindow` unless a second tap begins.
        case singleTapPending
        /// A second tap began in time; cancel the pending single-tap timer while waiting for Tap 2's release.
        case secondTapStarted
        /// A second tap was cancelled (e.g. user pressed a regular key during Tap 2); fire or clear pending tap.
        case secondTapCancelled
        /// Immediately fire an action (e.g. `.finishAndCopy` on clean second tap release).
        case fire(Action)
    }

    // IOKit device-dependent modifier masks (<IOKit/hidsystem/IOLLEvent.h>)
    public static let rightCommandMask: UInt64 = 0x00000010 // NX_DEVICERCMDKEYMASK
    public static let rightShiftMask: UInt64   = 0x00000004 // NX_DEVICERSHIFTKEYMASK

    public static let rightOptionMask: UInt64  = 0x00000040 // NX_DEVICERALTKEYMASK (kept free for Superwhisper)
    public static let leftCommandMask: UInt64  = 0x00000008 // NX_DEVICELCMDKEYMASK
    public static let leftOptionMask: UInt64   = 0x00000020 // NX_DEVICELALTKEYMASK
    public static let leftShiftMask: UInt64    = 0x00000002 // NX_DEVICELSHIFTKEYMASK
    public static let leftControlMask: UInt64  = 0x00000001 // NX_DEVICELCTLKEYMASK
    public static let rightControlMask: UInt64 = 0x00002000 // NX_DEVICERCTLKEYMASK

    public static let forbiddenMask: UInt64 =
        rightOptionMask | leftCommandMask | leftOptionMask | leftShiftMask | leftControlMask | rightControlMask

    public static let trackedRightMask: UInt64 =
        rightCommandMask | rightShiftMask

    public let doubleTapWindow: TimeInterval

    private var chordArmed = false
    private var anyRightHeld = false
    private var cancelled = false
    private var waitForAllRelease = false

    private var awaitingSecondTap = false
    private var secondTapInProgress = false
    private var lastTapReleaseTime: TimeInterval?

    public init(doubleTapWindow: TimeInterval = 0.32) {
        self.doubleTapWindow = doubleTapWindow
    }

    /// Call whenever any non-modifier key or mouse button is pressed.
    /// Only cancels an in-progress modifier gesture (never blocks a future chord).
    public mutating func handleInterruptingInput() -> Event? {
        guard anyRightHeld else { return nil }
        chordArmed = false
        cancelled = true
        if secondTapInProgress {
            secondTapInProgress = false
            awaitingSecondTap = false
            lastTapReleaseTime = nil
            return .secondTapCancelled
        }
        return nil
    }

    /// Call when the single-tap timer expires without a second tap starting.
    public mutating func handleSingleTapTimeout() -> Action? {
        guard awaitingSecondTap && !secondTapInProgress else { return nil }
        awaitingSecondTap = false
        lastTapReleaseTime = nil
        return .toggleRecordPause
    }

    /// Call on every `.flagsChanged` event with `CGEventFlags.rawValue` and monotonic timestamp `now`.
    public mutating func handleFlagsChanged(rawFlags: UInt64, now: TimeInterval) -> Event? {
        let rCmd = (rawFlags & Self.rightCommandMask) != 0
        let rShift = (rawFlags & Self.rightShiftMask) != 0
        let hasForbidden = (rawFlags & Self.forbiddenMask) != 0
        let anyRightDown = (rawFlags & Self.trackedRightMask) != 0
        anyRightHeld = anyRightDown

        if !anyRightDown {
            let cleanTap = chordArmed && !cancelled && !waitForAllRelease
            let wasSecond = secondTapInProgress
            chordArmed = false
            cancelled = false
            waitForAllRelease = false

            if cleanTap {
                return completeCleanTap(now: now)
            }
            if wasSecond {
                secondTapInProgress = false
                awaitingSecondTap = false
                lastTapReleaseTime = nil
                return .secondTapCancelled
            }
            return nil
        }

        if hasForbidden {
            chordArmed = false
            cancelled = true
            if secondTapInProgress {
                secondTapInProgress = false
                awaitingSecondTap = false
                lastTapReleaseTime = nil
                return .secondTapCancelled
            }
            return nil
        }

        if cancelled || waitForAllRelease {
            return nil
        }

        if rCmd && rShift {
            if !chordArmed {
                chordArmed = true
                if awaitingSecondTap,
                   let prev = lastTapReleaseTime,
                   (now - prev) <= doubleTapWindow {
                    secondTapInProgress = true
                    return .secondTapStarted
                }
            }
            return nil
        }

        // One of the two chord keys was released while the other is still held.
        if chordArmed {
            chordArmed = false
            waitForAllRelease = true
            return completeCleanTap(now: now)
        }

        return nil
    }

    private mutating func completeCleanTap(now: TimeInterval) -> Event {
        if secondTapInProgress {
            secondTapInProgress = false
            awaitingSecondTap = false
            lastTapReleaseTime = nil
            return .fire(.finishAndCopy)
        }
        if awaitingSecondTap,
           let prev = lastTapReleaseTime,
           (now - prev) <= doubleTapWindow {
            awaitingSecondTap = false
            lastTapReleaseTime = nil
            return .fire(.finishAndCopy)
        }
        awaitingSecondTap = true
        lastTapReleaseTime = now
        return .singleTapPending
    }

    /// Reset internal state (e.g. if the CGEventTap was temporarily disabled by macOS).
    public mutating func reset() {
        chordArmed = false
        anyRightHeld = false
        cancelled = false
        waitForAllRelease = false
        awaitingSecondTap = false
        secondTapInProgress = false
        lastTapReleaseTime = nil
    }
}
