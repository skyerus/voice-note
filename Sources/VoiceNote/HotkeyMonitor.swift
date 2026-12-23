import ApplicationServices
import Cocoa
import Foundation
import VoiceNoteCore

/// Listens globally for `Right ⌘ + Right ⇧` taps (single tap = toggle, double tap = finish & copy)
/// via a `.listenOnly` CGEventTap. Automatically re-attaches once Input Monitoring or Accessibility
/// permission is granted.
@MainActor
final class HotkeyMonitor {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionTimer: Timer?
    private var singleTapTimer: Timer?
    private var detector = ModifierChordDetector()

    private(set) var isListening = false

    var onAction: ((ModifierChordDetector.Action) -> Void)?
    var onListeningStateChanged: ((Bool) -> Void)?

    var hasListenPermission: Bool {
        CGPreflightListenEventAccess() || AXIsProcessTrusted()
    }

    func start() {
        if tryAttachTap() {
            stopPermissionPolling()
        } else {
            startPermissionPolling()
        }
    }

    func stop() {
        stopPermissionPolling()
        cancelSingleTapTimer()
        detachTap()
    }

    func requestPermissionAndOpenSettings() {
        _ = CGRequestListenEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    private func startPermissionPolling() {
        guard permissionTimer == nil else { return }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.tryAttachTap() {
                    self.stopPermissionPolling()
                }
            }
        }
    }

    private func stopPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    private func cancelSingleTapTimer() {
        singleTapTimer?.invalidate()
        singleTapTimer = nil
    }

    private func scheduleSingleTapTimer() {
        cancelSingleTapTimer()
        let window = detector.doubleTapWindow
        singleTapTimer = Timer.scheduledTimer(withTimeInterval: window, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.singleTapTimer = nil
                if let action = self.detector.handleSingleTapTimeout() {
                    self.onAction?(action)
                }
            }
        }
    }

    @discardableResult
    private func tryAttachTap() -> Bool {
        if eventTap != nil { return true }
        guard hasListenPermission else {
            updateListeningState(false)
            return false
        }

        let eventsMask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventsMask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                let rawFlags = event.flags.rawValue
                MainActor.assumeIsolated {
                    monitor.handleTapEvent(type: type, rawFlags: rawFlags)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            updateListeningState(false)
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        updateListeningState(true)
        return true
    }

    private func detachTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        detector.reset()
        updateListeningState(false)
    }

    private func handleTapEvent(type: CGEventType, rawFlags: UInt64) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            cancelSingleTapTimer()
            detector.reset()
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if let event = detector.handleInterruptingInput() {
                processDetectorEvent(event)
            }
        case .flagsChanged:
            let now = ProcessInfo.processInfo.systemUptime
            if let event = detector.handleFlagsChanged(rawFlags: rawFlags, now: now) {
                processDetectorEvent(event)
            }
        default:
            break
        }
    }

    private func processDetectorEvent(_ event: ModifierChordDetector.Event) {
        switch event {
        case .singleTapPending:
            scheduleSingleTapTimer()
        case .secondTapStarted:
            cancelSingleTapTimer()
        case .secondTapCancelled:
            cancelSingleTapTimer()
        case .fire(let action):
            cancelSingleTapTimer()
            onAction?(action)
        }
    }

    private func updateListeningState(_ listening: Bool) {
        if isListening != listening {
            isListening = listening
            onListeningStateChanged?(listening)
        }
    }
}
