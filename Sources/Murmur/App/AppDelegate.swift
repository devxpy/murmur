import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var controller: DictationController!
    private var historyWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var usageWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("launch pid=\(ProcessInfo.processInfo.processIdentifier) accessibility=\(Permissions.accessibilityGranted) inputMonitoring=\(Permissions.inputMonitoringGranted) mic=\(Permissions.microphoneStatus.rawValue) hotkey=\(AppSettings.shared.hotkey.rawValue)")
        installMainMenu()
        controller = DictationController(settings: .shared)
        controller.onStateChange = { [weak self] state in self?.updateIcon(state) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon(.idle)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        if !Permissions.accessibilityGranted { Permissions.promptForAccessibility() }
        if Permissions.microphoneStatus == .notDetermined { Permissions.requestMicrophone() }
        controller.start()
        if CommandLine.arguments.contains("--show-history") { showHistory() }
        if CommandLine.arguments.contains("--show-usage") { showUsage() }
    }

    private func updateIcon(_ state: DictationController.State) {
        let name: String
        switch state {
        case .recording: name = "waveform.circle.fill"
        case .finalizing: name = "ellipsis.circle"
        case .pending: name = "doc.on.clipboard"
        case .idle: name = "waveform"
        }
        statusItem?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Murmur")
    }

    // Rebuilt each time it opens so permission warnings stay current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: "Hold \(AppSettings.shared.hotkey.shortName) to dictate · double-tap for hands-free", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        var warnings: [NSMenuItem] = []
        if !Permissions.accessibilityGranted {
            warnings.append(item("⚠︎ Grant Accessibility access…", #selector(openAccessibility)))
        }
        if !controller.inputMonitorRunning || !Permissions.inputMonitoringGranted {
            warnings.append(item("⚠︎ Key listener off — grant Input Monitoring…", #selector(openInputMonitoring)))
        }
        if Permissions.microphoneStatus != .authorized {
            warnings.append(item("⚠︎ Grant Microphone access…", #selector(openMicrophone)))
        }
        if AppSettings.shared.hotkey == .fn && Permissions.globeKeyConflicts {
            warnings.append(item("⚠︎ Set “Press 🌐 key to” → Do Nothing…", #selector(openKeyboard)))
        }
        if !warnings.isEmpty {
            menu.addItem(.separator())
            warnings.forEach(menu.addItem)
        }

        menu.addItem(.separator())
        menu.addItem(item("History…", #selector(showHistory), key: "y"))
        menu.addItem(item("Usage…", #selector(showUsage), key: "u"))
        let fillers = item("Remove Filler Words", #selector(toggleFillerWords))
        fillers.state = AppSettings.shared.removeFillerWords ? .on : .off
        fillers.isEnabled = ["elevenlabs", "grok"].contains(ProviderRegistry.effectiveID(settings: AppSettings.shared))
        fillers.toolTip = "Drops “um”, “uh” and false starts (ElevenLabs no-verbatim mode)"
        menu.addItem(fillers)
        let media = item("Pause Media While Dictating", #selector(togglePauseMedia))
        media.state = AppSettings.shared.pauseMedia ? .on : .off
        media.toolTip = "Pauses Spotify, Music, videos… while recording and resumes them afterwards"
        menu.addItem(media)

        let outputItem = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        let outputMenu = NSMenu()
        for mode in OutputMode.allCases {
            let option = item(mode.sarvamMode == nil ? mode.menuTitle : "\(mode.menuTitle) · Sarvam", #selector(selectOutputMode(_:)))
            option.representedObject = mode.rawValue
            option.state = AppSettings.shared.outputMode == mode ? .on : .off
            outputMenu.addItem(option)
        }
        outputItem.submenu = outputMenu
        menu.addItem(outputItem)

        let modelItem = NSMenuItem(title: "Transcription Model", action: nil, keyEquivalent: "")
        let modelMenu = NSMenu()
        if let mode = AppSettings.shared.outputMode.sarvamMode {
            let note = NSMenuItem(title: "\(mode == .translit ? "Hinglish" : "English") output uses Sarvam; this applies to As Spoken",
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            modelMenu.addItem(note)
            modelMenu.addItem(.separator())
        }
        var currentGroup: String?
        for d in ProviderRegistry.all {
            if d.group != currentGroup {
                currentGroup = d.group
                if let group = d.group {
                    modelMenu.addItem(.separator())
                    let header = NSMenuItem(title: "Via \(group)", action: nil, keyEquivalent: "")
                    header.isEnabled = false
                    modelMenu.addItem(header)
                }
            }
            let ready = d.isConfigured(AppSettings.shared.secrets)
            let name = d.group == nil ? d.displayName : d.displayName.replacingOccurrences(of: " (Vercel)", with: "")
            let option = item(ready ? name : "\(name) — Set Up…", #selector(selectModel(_:)))
            option.representedObject = d.id
            option.state = AppSettings.shared.providerID == d.id ? .on : .off
            modelMenu.addItem(option)
        }
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        let hotkeyItem = NSMenuItem(title: "Push-to-Talk Key", action: nil, keyEquivalent: "")
        let hotkeyMenu = NSMenu()
        for group in Hotkey.groups {
            hotkeyMenu.addItem(.sectionHeader(title: group.title))
            for key in group.keys {
                let option = item(key.displayName, #selector(selectHotkey(_:)))
                option.representedObject = key.rawValue
                option.state = AppSettings.shared.hotkey == key ? .on : .off
                hotkeyMenu.addItem(option)
            }
        }
        hotkeyItem.submenu = hotkeyMenu
        menu.addItem(hotkeyItem)
        menu.addItem(item("Settings…", #selector(showSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit Murmur", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func openAccessibility() { Permissions.promptForAccessibility(); Permissions.openAccessibilitySettings() }
    @objc private func openInputMonitoring() { Permissions.requestInputMonitoring(); Permissions.openInputMonitoringSettings() }
    @objc private func openMicrophone() { Permissions.openMicrophoneSettings() }
    @objc private func openKeyboard() { Permissions.openKeyboardSettings() }
    @objc private func quit() { NSApp.terminate(nil) }


    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let d = ProviderRegistry.descriptor(for: id) else { return }
        AppSettings.shared.providerID = id
        if !d.isConfigured(AppSettings.shared.secrets) { showSettings() }
    }

    @objc private func selectOutputMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = OutputMode(rawValue: raw) else { return }
        AppSettings.shared.outputMode = mode
        // Hinglish/English run on Sarvam; ask for its key if it isn't set up.
        if mode.sarvamMode != nil,
           ProviderRegistry.descriptor(for: ProviderRegistry.sarvamID)?.isConfigured(AppSettings.shared.secrets) == false {
            showSettings()
        }
    }

    @objc private func showUsage() {
        if usageWindow == nil {
            let host = NSHostingController(rootView: UsageView(store: .shared))
            host.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: host)
            window.title = "Murmur Usage"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 820, height: 700))
            window.setFrameAutosaveName("MurmurUsageWindow")
            window.isReleasedWhenClosed = false
            window.center()
            usageWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        usageWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Murmur Settings"
            window.contentView = NSHostingView(rootView: SettingsView(settings: .shared))
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleFillerWords() { AppSettings.shared.removeFillerWords.toggle() }
    @objc private func togglePauseMedia() {
        AppSettings.shared.pauseMedia.toggle()
        if AppSettings.shared.pauseMedia { MediaController.shared.warmUp() }
    }

    @objc private func selectHotkey(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let key = Hotkey(rawValue: raw) {
            AppSettings.shared.hotkey = key
        }
    }

    @objc private func showHistory() {
        if historyWindow == nil {
            let host = NSHostingController(rootView: HistoryView(store: .shared))
            // Let SwiftUI's .toolbar / .searchable / .navigationTitle drive a real NSToolbar.
            if #available(macOS 14.0, *) { host.sceneBridgingOptions = [.toolbars, .title] }
            host.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: host)
            window.title = "Murmur"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.setContentSize(NSSize(width: 1000, height: 760))
            window.setFrameAutosaveName("MurmurHistoryWindow")
            window.isReleasedWhenClosed = false
            window.center()
            historyWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        historyWindow?.makeKeyAndOrderFront(nil)
    }

    /// Accessory apps have no visible menu bar, but text fields still need the Edit
    /// menu's key equivalents (⌘C, ⌘V, ⌘A, ⌘Z) to work.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Quit Murmur", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}
