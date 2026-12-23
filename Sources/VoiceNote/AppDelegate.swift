import AppKit
import Foundation
import VoiceNoteCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = VoiceNoteStore()
    private let devices = AudioDeviceMonitor()
    private lazy var recorder = AudioRecorder(store: store, devices: devices)
    private let hotkeys = HotkeyMonitor()
    private let sounds = SoundCues()

    private var statusItem: NSStatusItem!
    private var uiTimer: Timer?
    private var lastErrorMessage: String?
    private var ipcObserver: NSObjectProtocol?
    private var pendingStartTask: Task<Void, Never>?

    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Keep single running instance.
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        try? store.ensureDirectory(for: .voiceNote)
        try? store.ensureDirectory(for: .studio)
        setupStatusItem()
        setupCallbacks()
        setupIPC()

        devices.start()
        hotkeys.start()
        updateUIAndStateFile()

        recorder.requestMicrophonePermissionIfNeeded { [weak self] _ in
            self?.updateUIAndStateFile()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingStartTask?.cancel()
        if recorder.state == .recording {
            recorder.pause()
        }
        devices.stop()
        hotkeys.stop()
        uiTimer?.invalidate()
        if let obs = ipcObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        writeStateFile()
    }

    // MARK: - Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        renderMenuBarButton()
    }

    private func setupCallbacks() {
        devices.onDevicesChanged = { [weak self] in
            self?.updateUIAndStateFile()
        }
        recorder.onStateChanged = { [weak self] in
            self?.handleRecorderStateChanged()
        }
        recorder.onError = { [weak self] message in
            self?.lastErrorMessage = message
            self?.sounds.playError()
            self?.updateUIAndStateFile()
        }
        hotkeys.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleRecordPause:
                self.toggleRecordPause()
            case .finishAndCopy:
                self.finishAndCopy()
            }
        }
        hotkeys.onListeningStateChanged = { [weak self] _ in
            self?.updateUIAndStateFile()
        }
    }

    private func setupIPC() {
        ipcObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.skye.voicenote.command"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let command = note.object as? String ?? ""
            Task { @MainActor [weak self] in
                self?.handleIPCCommand(command)
            }
        }
    }

    private func handleIPCCommand(_ command: String) {
        switch command {
        case "toggle":
            toggleRecordPause()
        case "pause":
            if recorder.state == .recording { toggleRecordPause() }
        case "resume", "start":
            if recorder.state != .recording { toggleRecordPause() }
        case "finish":
            finishAndCopy()
        case "copy":
            copyLatestFileToClipboard()
        case "discard":
            discardCurrentNote()
        case "open":
            openNotesFolder()
        case "studio":
            lastErrorMessage = nil
            recorder.setProfile(.studio)
        case "voicenote":
            lastErrorMessage = nil
            recorder.setProfile(.voiceNote)
        case "preview-sounds":
            sounds.previewAll()
        default:
            break
        }
    }

    // MARK: - Core Actions

    @objc private func toggleRecordPause() {
        lastErrorMessage = nil

        if recorder.state == .recording {
            pendingStartTask?.cancel()
            pendingStartTask = nil
            recorder.pause()
            sounds.playPause()
            return
        }

        if pendingStartTask != nil { return }

        recorder.requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastErrorMessage = AudioRecorderError.microphonePermissionDenied.localizedDescription
                self.sounds.playError()
                self.updateUIAndStateFile()
                return
            }

            let delayNs: UInt64 = self.sounds.isEnabled ? 145_000_000 : 0
            self.sounds.playStart()

            self.pendingStartTask = Task { @MainActor [weak self] in
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                guard let self, !Task.isCancelled else { return }
                self.pendingStartTask = nil
                do {
                    try self.recorder.startOrResume()
                } catch {
                    self.lastErrorMessage = error.localizedDescription
                    self.sounds.playError()
                    self.updateUIAndStateFile()
                }
            }
        }
    }

    @objc private func finishAndCopy() {
        lastErrorMessage = nil
        pendingStartTask?.cancel()
        pendingStartTask = nil

        if let finishedURL = recorder.finishSession(),
           FileManager.default.fileExists(atPath: finishedURL.path) {
            copyFileURLToPasteboard(finishedURL)
            sounds.playFinish()
        } else {
            sounds.playError()
        }
        updateUIAndStateFile()
    }

    @objc private func copyLatestFileToClipboard() {
        if recorder.state == .recording {
            recorder.pause()
        }
        if let url = recorder.currentFileURL ?? store.resolveLatestFile(for: recorder.profile),
           FileManager.default.fileExists(atPath: url.path) {
            copyFileURLToPasteboard(url)
            sounds.playFinish()
        } else {
            sounds.playError()
        }
    }

    @objc private func copyLatestPathToClipboard() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(store.latestSymlinkURL(for: recorder.profile).path, forType: .string)
    }

    @objc private func discardCurrentNote() {
        pendingStartTask?.cancel()
        pendingStartTask = nil
        recorder.discardCurrentSession()
        sounds.playError()
        updateUIAndStateFile()
    }

    @objc private func selectVoiceNoteMode() {
        lastErrorMessage = nil
        recorder.setProfile(.voiceNote)
    }

    @objc private func selectStudioMode() {
        lastErrorMessage = nil
        recorder.setProfile(.studio)
    }

    @objc private func selectSystemDefaultMic() {
        lastErrorMessage = nil
        devices.pinnedDeviceUID = nil
    }

    @objc private func selectSpecificMic(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        lastErrorMessage = nil
        devices.pinnedDeviceUID = uid
    }

    @objc private func openNotesFolder() {
        let dir = store.directory(for: recorder.profile)
        try? store.ensureDirectory(for: recorder.profile)
        NSWorkspace.shared.open(dir)
    }

    @objc private func toggleSoundCues() {
        sounds.isEnabled.toggle()
    }

    @objc private func previewSoundCues() {
        sounds.previewAll()
    }

    @objc private func grantInputMonitoring() {
        hotkeys.requestPermissionAndOpenSettings()
    }

    @objc private func grantMicrophone() {
        recorder.requestMicrophonePermissionIfNeeded { [weak self] granted in
            guard let self else { return }
            self.updateUIAndStateFile()
            if !granted,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    @objc private func copySpecificNote(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        copyFileURLToPasteboard(url)
        sounds.playFinish()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func copyFileURLToPasteboard(_ url: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
    }

    // MARK: - State & Menu Bar Rendering

    private func handleRecorderStateChanged() {
        if recorder.state == .recording {
            if uiTimer == nil {
                uiTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.renderMenuBarButton()
                    }
                }
            }
        } else {
            uiTimer?.invalidate()
            uiTimer = nil
        }
        updateUIAndStateFile()
    }

    private func updateUIAndStateFile() {
        renderMenuBarButton()
        writeStateFile()
    }

    private func writeStateFile() {
        let latest = store.resolveLatestFile(for: recorder.profile)?.path
        let status = VoiceNoteStatus(
            state: recorder.state,
            mode: recorder.profile,
            currentFile: recorder.currentFileURL?.path,
            latestFile: latest,
            latestSymlink: store.latestSymlinkURL(for: .voiceNote).path,
            latestStudioSymlink: store.latestSymlinkURL(for: .studio).path,
            activeMicName: devices.activeDeviceFullName,
            activeMicShortName: devices.menuBarMicLabel,
            activeMicIsExternal: devices.activeDeviceIsExternal,
            durationSeconds: round(recorder.liveDurationSeconds * 10) / 10,
            segments: recorder.segments,
            hotkeyReady: hotkeys.isListening,
            micAuthorized: recorder.isMicrophoneAuthorized,
            updatedAt: isoFormatter.string(from: Date())
        )
        store.writeStatus(status)
    }

    private func renderMenuBarButton() {
        guard let button = statusItem.button else { return }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let micFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let isStudio = (recorder.profile == .studio)
        let micTag = devices.menuBarMicLabel
        let externalMic = devices.activeDeviceIsExternal
        let micDisconnected = devices.isPinnedDeviceDisconnected

        switch recorder.state {
        case .idle:
            if !isStudio {
                // Clean, minimal monochrome icon in Voice Note mode.
                let symbolName = hotkeys.isListening ? "mic" : "mic.slash"
                let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "VoiceNote Idle")
                img?.isTemplate = true
                button.image = img
                button.attributedTitle = NSAttributedString(string: "")
                button.toolTip = hotkeys.isListening
                    ? "VoiceNote (16 kHz) — Tap Right ⌘+⇧ to record, double-tap to finish & copy"
                    : "VoiceNote — Grant Input Monitoring permission for global hotkey"
            } else {
                // Studio mode: show short active mic name in the top bar for instant verification.
                let tint: NSColor = micDisconnected ? .systemRed : (externalMic ? .systemGreen : .systemOrange)
                let symbolName = micDisconnected ? "mic.slash.fill" : "mic.fill"
                let config = NSImage.SymbolConfiguration(paletteColors: [tint])
                let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Studio Mic")?
                    .withSymbolConfiguration(config)
                img?.isTemplate = false
                button.image = img
                button.imagePosition = .imageLeading

                let textColor: NSColor = micDisconnected ? .systemRed : (externalMic ? .labelColor : .systemOrange)
                button.attributedTitle = NSAttributedString(
                    string: " \(micTag)",
                    attributes: [.font: micFont, .foregroundColor: textColor]
                )
                button.toolTip = "VoiceNote Studio (48 kHz · 24-bit) — Mic: \(devices.activeDeviceFullName)"
            }

        case .recording:
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")?
                .withSymbolConfiguration(config)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            let elapsed = formatDuration(recorder.liveDurationSeconds)
            let label = isStudio ? " \(elapsed) · \(micTag)" : " \(elapsed)"
            button.attributedTitle = NSAttributedString(
                string: label,
                attributes: [.font: font, .foregroundColor: NSColor.systemRed]
            )
            button.toolTip = "Recording \(recorder.profile.shortLabel) (\(elapsed)) on \(devices.activeDeviceFullName) — Tap Right ⌘+⇧ to pause"

        case .paused:
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
            let img = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "Paused")?
                .withSymbolConfiguration(config)
            img?.isTemplate = false
            button.image = img
            button.imagePosition = .imageLeading
            let elapsed = formatDuration(recorder.liveDurationSeconds)
            let label = isStudio ? " \(elapsed) · \(micTag)" : " \(elapsed)"
            button.attributedTitle = NSAttributedString(
                string: label,
                attributes: [.font: font, .foregroundColor: NSColor.systemOrange]
            )
            button.toolTip = "Paused \(recorder.profile.shortLabel) (\(elapsed)) — Tap Right ⌘+⇧ to resume, double-tap to finish & copy"
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        devices.refresh()
        menu.removeAllItems()

        // Status Header
        let headerText: String
        switch recorder.state {
        case .idle:
            headerText = "VoiceNote — \(recorder.profile.displayName)"
        case .recording:
            headerText = "Recording \(recorder.profile.shortLabel) — \(formatDuration(recorder.liveDurationSeconds)) (clip \(recorder.segments))"
        case .paused:
            headerText = "Paused \(recorder.profile.shortLabel) — \(formatDuration(recorder.liveDurationSeconds)) (\(recorder.segments) clips, saved)"
        }
        let headerItem = NSMenuItem(title: headerText, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let micStatusPrefix = devices.isPinnedDeviceDisconnected ? "⚠ " : (devices.activeDeviceIsExternal ? "● " : "○ ")
        let micSummary = NSMenuItem(
            title: "Mic: \(micStatusPrefix)\(devices.activeDeviceFullName)",
            action: nil,
            keyEquivalent: ""
        )
        micSummary.isEnabled = false
        menu.addItem(micSummary)

        if let err = lastErrorMessage {
            let errItem = NSMenuItem(title: "⚠ \(err)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }

        // Permission banners (only when missing)
        if !hotkeys.isListening {
            let perm = NSMenuItem(
                title: "⚠ Grant Input Monitoring for Right ⌘+⇧…",
                action: #selector(grantInputMonitoring),
                keyEquivalent: ""
            )
            perm.target = self
            menu.addItem(perm)

            let relaunch = NSMenuItem(
                title: "↻ Relaunch VoiceNote (after granting permission)",
                action: #selector(relaunchApp),
                keyEquivalent: ""
            )
            relaunch.target = self
            menu.addItem(relaunch)
        }
        if !recorder.isMicrophoneAuthorized {
            let mic = NSMenuItem(
                title: "⚠ Grant Microphone Permission…",
                action: #selector(grantMicrophone),
                keyEquivalent: ""
            )
            mic.target = self
            menu.addItem(mic)
        }

        menu.addItem(.separator())

        // Mode Toggle (Voice Note vs Studio)
        let vnMode = NSMenuItem(
            title: "Voice Note  (16 kHz · 16-bit → ~/voice-notes)",
            action: #selector(selectVoiceNoteMode),
            keyEquivalent: ""
        )
        vnMode.target = self
        vnMode.state = (recorder.profile == .voiceNote) ? .on : .off
        menu.addItem(vnMode)

        let studioMode = NSMenuItem(
            title: "Studio Script  (48 kHz · 24-bit → ~/voice-notes/scripts)",
            action: #selector(selectStudioMode),
            keyEquivalent: ""
        )
        studioMode.target = self
        studioMode.state = (recorder.profile == .studio) ? .on : .off
        menu.addItem(studioMode)

        // Input Mic Picker Submenu
        let micRoot = NSMenuItem(title: "Input Microphone", action: nil, keyEquivalent: "")
        let micSub = NSMenu()

        let defaultTitle = "System Default (\(devices.defaultInputDevice?.name ?? "None"))"
        let defaultItem = NSMenuItem(title: defaultTitle, action: #selector(selectSystemDefaultMic), keyEquivalent: "")
        defaultItem.target = self
        defaultItem.state = (devices.pinnedDeviceUID == nil) ? .on : .off
        micSub.addItem(defaultItem)

        if !devices.inputDevices.isEmpty {
            micSub.addItem(.separator())
            for dev in devices.inputDevices {
                let rateKHz = Int((dev.sampleRate / 1000.0).rounded())
                let tag = dev.isExternal ? "External" : (dev.isBuiltIn ? "Built-in" : "Virtual")
                let item = NSMenuItem(
                    title: "\(dev.name)  [\(tag) · \(rateKHz) kHz]",
                    action: #selector(selectSpecificMic(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = dev.uid
                item.state = (devices.pinnedDeviceUID == dev.uid) ? .on : .off
                micSub.addItem(item)
            }
        }
        micRoot.submenu = micSub
        menu.addItem(micRoot)

        menu.addItem(.separator())

        // Primary actions
        let toggleTitle: String
        switch recorder.state {
        case .idle:      toggleTitle = "Start Recording  (Right ⌘⇧)"
        case .recording: toggleTitle = "Pause Recording  (Right ⌘⇧)"
        case .paused:    toggleTitle = "Resume Recording  (Right ⌘⇧)"
        }
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleRecordPause), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let finishItem = NSMenuItem(
            title: "Finish & Copy .wav  (2× Right ⌘⇧)",
            action: #selector(finishAndCopy),
            keyEquivalent: ""
        )
        finishItem.target = self
        finishItem.isEnabled = (recorder.state != .idle) || (store.resolveLatestFile(for: recorder.profile) != nil)
        menu.addItem(finishItem)

        if recorder.state != .idle {
            let discardItem = NSMenuItem(
                title: "Discard Current Recording",
                action: #selector(discardCurrentNote),
                keyEquivalent: ""
            )
            discardItem.target = self
            menu.addItem(discardItem)
        }

        menu.addItem(.separator())

        let copyFile = NSMenuItem(
            title: "Copy Latest \(recorder.profile.shortLabel) .wav",
            action: #selector(copyLatestFileToClipboard),
            keyEquivalent: ""
        )
        copyFile.target = self
        copyFile.isEnabled = store.resolveLatestFile(for: recorder.profile) != nil
        menu.addItem(copyFile)

        let latestPathHint = recorder.profile == .studio ? "~/voice-notes/scripts/latest.wav" : "~/voice-notes/latest.wav"
        let copyPath = NSMenuItem(
            title: "Copy Path (\(latestPathHint))",
            action: #selector(copyLatestPathToClipboard),
            keyEquivalent: ""
        )
        copyPath.target = self
        menu.addItem(copyPath)

        // Recent recordings submenu (for active mode)
        let recentFiles = recentNoteFiles(for: recorder.profile, limit: 5)
        if !recentFiles.isEmpty {
            let recentRoot = NSMenuItem(
                title: "Recent \(recorder.profile.shortLabel)s (Click to Copy .wav)",
                action: nil,
                keyEquivalent: ""
            )
            let sub = NSMenu()
            for url in recentFiles {
                let sizeKB = ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) / 1024
                let dur = WavAppender.readDurationSeconds(url: url)
                let sizeStr = sizeKB >= 1024 ? String(format: "%.1f MB", Double(sizeKB) / 1024.0) : "\(sizeKB) KB"
                let label = "\(url.deletingPathExtension().lastPathComponent)  (\(formatDuration(dur)), \(sizeStr))"
                let item = NSMenuItem(title: label, action: #selector(copySpecificNote(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
                sub.addItem(item)
            }
            recentRoot.submenu = sub
            menu.addItem(recentRoot)
        }

        let folderLabel = recorder.profile == .studio ? "~/voice-notes/scripts" : "~/voice-notes"
        let openItem = NSMenuItem(title: "Open \(folderLabel) in Finder", action: #selector(openNotesFolder), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        let soundItem = NSMenuItem(title: "Sound Cues", action: #selector(toggleSoundCues), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = sounds.isEnabled ? .on : .off
        menu.addItem(soundItem)

        let previewSoundsItem = NSMenuItem(title: "Preview Sound Cues", action: #selector(previewSoundCues), keyEquivalent: "")
        previewSoundsItem.target = self
        menu.addItem(previewSoundsItem)

        let quitItem = NSMenuItem(title: "Quit VoiceNote", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func recentNoteFiles(for profile: RecordingProfile, limit: Int) -> [URL] {
        let dir = store.directory(for: profile)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter { $0.pathExtension.lowercased() == "wav" && $0.lastPathComponent != "latest.wav" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            .prefix(limit)
            .map { $0 }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
