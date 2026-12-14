//
//  OpenSuperWhisperApp.swift
//  OpenSuperWhisper
//
//  Created by user on 05.02.2025.
//

import AVFoundation
import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

@main
struct OpenSuperWhisperApp: App {
    static let isRunningTests = NSClassFromString("XCTestCase") != nil

    @StateObject private var appState = AppState()
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            Group {
                if Self.isRunningTests {
                    EmptyView()
                } else if !appState.hasCompletedOnboarding {
                    OnboardingView()
                } else {
                    LibraryView()
                }
            }
            .environmentObject(appState)
        }
        .defaultSize(width: 1080, height: 720)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Recording") {
                    let model = ContentViewModel.shared
                    model.hasActiveSession ? model.startDecoding() : model.startRecording()
                }
                .keyboardShortcut("n", modifiers: .command)
                Button("Pause or Resume Recording") { ContentViewModel.shared.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Show Mini Recorder") { MiniRecorder.shared.toggle() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Search Notes") {
                    (NSApplication.shared.delegate as? AppDelegate)?.showMainWindow()
                    NotificationCenter.default.post(name: .focusNoteSearch, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)
                Divider()
                Button("Import Audio or Transcripts…") { LibraryImporter.presentOpenPanel() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            TextEditingCommands()
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    if let delegate = NSApplication.shared.delegate as? AppDelegate {
                        delegate.showMainWindow()
                    }
                    NotificationCenter.default.post(name: .openSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "openMainWindow"))
    }

    init() {
        guard !Self.isRunningTests else { return }
        _ = ShortcutManager.shared
        _ = MicrophoneService.shared
        WhisperModelManager.shared.ensureDefaultModelPresent()
    }
}

extension OpenSuperWhisperApp {
    static func startTranscriptionQueue() {
        Task { @MainActor in
            TranscriptionQueue.shared.startProcessingQueue()
        }
    }
}

class AppState: ObservableObject {
    @Published var hasCompletedOnboarding: Bool {
        didSet {
            AppPreferences.shared.hasCompletedOnboarding = hasCompletedOnboarding
        }
    }

    init() {
        var onboarding = AppPreferences.shared.hasCompletedOnboarding
        #if DEBUG
        if let force = DevConfig.shared.forceShowOnboarding {
            onboarding = !force
        }
        #endif
        self.hasCompletedOnboarding = onboarding
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, ObservableObject {
    private var statusItem: NSStatusItem?
    private var mainWindow: NSWindow?
    private var languageSubmenu: NSMenu?
    private var copyTranscriptionItem: NSMenuItem?
    private var microphoneService = MicrophoneService.shared
    private var microphoneObserver: AnyCancellable?
    private var recordingRetentionTimer: Timer?
    private var hideMainWindowAtLaunch = false
    
    private var terminationTask: Task<Void, Never>?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationTask == nil else { return .terminateLater }
        terminationTask = Task { @MainActor in
            // What was typed in the last second is saved first.
            await NoteEditorModel.saveAllOpen()
            // Notes deleted in the last few seconds (Undo window) are deleted now.
            await DeletionCenter.shared.commitAll()
            await TranscriptionService.shared.shutdown()
            await TranscriptionQueue.shared.stopProcessingQueue()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Clicking the Dock icon brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !OpenSuperWhisperApp.isRunningTests else { return }

        AppAppearance.apply()
        setupStatusBarItem()

        // The WindowGroup window usually does not exist yet at this point:
        // SwiftUI creates it after applicationDidFinishLaunching, so it is
        // adopted lazily from windowDidBecomeKey instead.
        if let window = Self.resolveMainWindow() {
            adoptMainWindow(window)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(anyWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )

        // SwiftUI owns the WindowGroup window and can replace its delegate,
        // so windowWillClose on AppDelegate is not guaranteed to fire. The
        // notification is delivered regardless of who the delegate is.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(anyWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )

        let prefs = AppPreferences.shared
        if prefs.startHiddenInMenuBar && prefs.hasCompletedOnboarding {
            hideMainWindowAtLaunch = true
            mainWindow?.orderOut(nil)
            NSApplication.shared.setActivationPolicy(.accessory)
        }

        OpenSuperWhisperApp.startTranscriptionQueue()
        observeMicrophoneChanges()
        
        
        startRecordingRetentionSchedule()

        #if DEBUG
        // Test hook: import a file or folder at launch (screenshots, manual QA).
        if let path = ProcessInfo.processInfo.environment["LITESCRIBE_DEBUG_IMPORT"] {
            Task { @MainActor in _ = await LibraryImporter.importURLs([URL(fileURLWithPath: path)]) }
        }
        #endif

        Task { @MainActor in
            await RecordingStore.shared.backfillMissingDurations()
        }

        // Ahead of the first recording: microphone permission, the capture
        // path and the mini recorder panel, so pressing Record answers at once.
        MicrophoneAccess.shared.refresh()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationBecameActive(_:)),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard AppPreferences.shared.hasCompletedOnboarding else { return }
            MainActor.assumeIsolated { MiniRecorder.shared.prepare() }
            AudioRecorder.shared.warmUp()
        }

        #if DEBUG
        PerfProbe.runIfRequested()
        MainActor.assumeIsolated { LiveDebug.runIfRequested() }
        #endif
    }

    @objc private func applicationBecameActive(_ notification: Notification) {
        MicrophoneAccess.shared.refresh()
        guard AppPreferences.shared.hasCompletedOnboarding else { return }
        AudioRecorder.shared.warmUp()
    }

    private func startRecordingRetentionSchedule() {
        cleanupOutdatedRecordings()
        
        let timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            self?.cleanupOutdatedRecordings()
        }
        timer.tolerance = 60 * 60
        recordingRetentionTimer = timer
    }

    private func cleanupOutdatedRecordings() {
        let prefs = AppPreferences.shared
        guard prefs.autoDeleteRecordingsEnabled else { return }
        let days = prefs.autoDeleteRecordingsAfterDays
        Task { @MainActor in
            try? await RecordingStore.shared.deleteRecordings(olderThanDays: days)
        }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        guard isAudioFile(url) else {
            return false
        }

        queueAudioURLs([url])
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let audioURLs = filenames
            .map { URL(fileURLWithPath: $0) }
            .filter { isAudioFile($0) }

        sender.reply(toOpenOrPrint: audioURLs.isEmpty ? .failure : .success)
        queueAudioURLs(audioURLs)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let audioURLs = urls.filter { isAudioFile($0) }
        queueAudioURLs(audioURLs)
    }

    private func queueAudioURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }

        Task { @MainActor in
            showMainWindow()

            for url in urls {
                await TranscriptionQueue.shared.addFileToQueue(url: url)
            }
        }
    }

    private func isAudioFile(_ url: URL) -> Bool {
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return contentType.conforms(to: .audio)
        }
        return UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) ?? false
    }
    
    private func observeMicrophoneChanges() {
        microphoneObserver = microphoneService.$availableMicrophones
            .sink { [weak self] _ in
                self?.updateStatusBarMenu()
            }
    }
    
    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        
        if let button = statusItem?.button {
            if let iconImage = NSImage(named: "tray_icon") {
                iconImage.size = NSSize(width: 48, height: 48)
                iconImage.isTemplate = true
                button.image = iconImage
            } else {
                button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "LiteScribe")
            }
            
            button.action = #selector(statusBarButtonClicked(_:))
            button.target = self
        }
        
        updateStatusBarMenu()
    }
    
    private func updateStatusBarMenu() {
        let menu = NSMenu()
        menu.delegate = self
        
        menu.addItem(NSMenuItem(title: String(localized: "Open LiteScribe"), action: #selector(openApp), keyEquivalent: "o"))
        // Titles are refreshed in menuNeedsUpdate.
        let recordItem = NSMenuItem(
            title: String(localized: "New Recording"),
            action: #selector(toggleRecordingFromMenu), keyEquivalent: "r")
        recordItem.target = self
        menu.addItem(recordItem)
        let miniItem = NSMenuItem(
            title: String(localized: "Show Mini Recorder"),
            action: #selector(toggleMiniRecorder), keyEquivalent: "m")
        miniItem.target = self
        menu.addItem(miniItem)
        menu.addItem(NSMenuItem.separator())
        let notesItem = NSMenuItem(title: String(localized: "Open Notes Folder"), action: #selector(openNotesFolder), keyEquivalent: "n")
        notesItem.target = self
        menu.addItem(notesItem)
        let importItem = NSMenuItem(title: String(localized: "Import Audio or Transcripts…"), action: #selector(importFiles), keyEquivalent: "i")
        importItem.target = self
        menu.addItem(importItem)

        let transcriptionLanguageItem = NSMenuItem(title: String(localized: "Transcription Language"), action: nil, keyEquivalent: "")
        languageSubmenu = NSMenu()
        
        if let languageSubmenu {
            populateLanguageSubmenu(languageSubmenu)
        }
        
        transcriptionLanguageItem.submenu = languageSubmenu
        menu.addItem(transcriptionLanguageItem)

        let copyItem = NSMenuItem(title: String(localized: "Copy"), action: #selector(copyLastTranscription(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.isHidden = true
        copyTranscriptionItem = copyItem
        menu.addItem(copyItem)
        
        // Listen for language preference changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(languagePreferenceChanged),
            name: .appPreferencesLanguageChanged,
            object: nil
        )
        
        menu.addItem(NSMenuItem.separator())
        
        let microphoneMenu = NSMenuItem(title: String(localized: "Microphone"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        
        let microphones = microphoneService.availableMicrophones
        let currentMic = microphoneService.currentMicrophone
        
        if microphones.isEmpty {
            let noDeviceItem = NSMenuItem(title: String(localized: "No microphones available"), action: nil, keyEquivalent: "")
            noDeviceItem.isEnabled = false
            submenu.addItem(noDeviceItem)
        } else {
            let builtInMicrophones = microphones.filter { $0.isBuiltIn }
            let externalMicrophones = microphones.filter { !$0.isBuiltIn }
            
            for microphone in builtInMicrophones {
                let item = NSMenuItem(
                    title: microphone.displayName,
                    action: #selector(selectMicrophone(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = microphone
                
                if let current = currentMic, current.id == microphone.id {
                    item.state = .on
                }
                
                submenu.addItem(item)
            }
            
            if !builtInMicrophones.isEmpty && !externalMicrophones.isEmpty {
                submenu.addItem(NSMenuItem.separator())
            }
            
            for microphone in externalMicrophones {
                let item = NSMenuItem(
                    title: microphone.displayName,
                    action: #selector(selectMicrophone(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = microphone
                
                if let current = currentMic, current.id == microphone.id {
                    item.state = .on
                }
                
                submenu.addItem(item)
            }
        }
        
        microphoneMenu.submenu = submenu
        menu.addItem(microphoneMenu)

        let interfaceLanguageItem = NSMenuItem(title: String(localized: "Interface Language"), action: nil, keyEquivalent: "")
        let interfaceLanguageMenu = NSMenu()
        for language in InterfaceLanguage.allCases {
            let item = NSMenuItem(title: language.displayName, action: #selector(selectInterfaceLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.rawValue
            item.state = language == InterfaceLanguage.current ? .on : .off
            interfaceLanguageMenu.addItem(item)
        }
        interfaceLanguageItem.submenu = interfaceLanguageMenu
        menu.addItem(interfaceLanguageItem)
        
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit"), action: #selector(quitApp), keyEquivalent: "q"))
        
        statusItem?.menu = menu
    }
    
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusItem?.menu {
            MainActor.assumeIsolated {
                for item in menu.items {
                    if item.action == #selector(toggleRecordingFromMenu) {
                        item.title = ContentViewModel.shared.hasActiveSession
                            ? String(localized: "Stop and Save Recording") : String(localized: "New Recording")
                    } else if item.action == #selector(toggleMiniRecorder) {
                        item.title = MiniRecorder.shared.isVisible
                            ? String(localized: "Hide Mini Recorder") : String(localized: "Show Mini Recorder")
                    }
                }
            }
        }
        guard menu === statusItem?.menu, let item = copyTranscriptionItem else { return }
        item.isHidden = true
        item.representedObject = nil
        do {
            // (The words alone: a note is stored with the `==` and `**` of its marks.)
            guard let transcription = try RecordingStore.shared.latestSuccessfulTranscription().map(NoteMarkup.stripped) else { return }
            let words = transcription.split(whereSeparator: { $0.isWhitespace })
            let beginning = words.prefix(6).joined(separator: " ")
            let preview = String(beginning.prefix(32))
                + (words.count > 6 || beginning.count > 32 ? "…" : "")
            let title = NSMutableAttributedString(string: String(localized: "Copy"))
            title.append(NSAttributedString(string: "\n\(preview)", attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize)
            ]))
            item.attributedTitle = title
            item.representedObject = transcription
            item.isHidden = false
        } catch {
            AppErrorCenter.shared.report(String(localized: "Last transcription could not be loaded"), error: error)
        }
    }

    @objc private func copyLastTranscription(_ sender: NSMenuItem) {
        guard let transcription = sender.representedObject as? String else { return }
        ClipboardUtil.copyToClipboard(transcription)
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let device = sender.representedObject as? MicrophoneService.AudioDevice else { return }
        microphoneService.selectMicrophone(device)
        updateStatusBarMenu()
    }
    
    @objc private func statusBarButtonClicked(_ sender: Any) {
        statusItem?.button?.performClick(nil)
    }
    
    @objc private func openApp() {
        showMainWindow()
    }

    @MainActor @objc private func toggleRecordingFromMenu() {
        let model = ContentViewModel.shared
        model.hasActiveSession ? model.startDecoding() : model.startRecording()
    }

    @MainActor @objc private func toggleMiniRecorder() {
        MiniRecorder.shared.toggle()
    }

    @MainActor @objc private func openNotesFolder() {
        NoteExporter.openFolder()
    }

    @MainActor @objc private func importFiles() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        LibraryImporter.presentOpenPanel()
    }
    
    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
    
    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let languageCode = sender.representedObject as? String else { return }
        
        // Update preferences
        AppPreferences.shared.whisperLanguage = languageCode
        
        // Update menu item states
        if let submenu = sender.menu {
            for item in submenu.items {
                item.state = .off
            }
            sender.state = .on
        }
    }
    
    @MainActor @objc private func selectInterfaceLanguage(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let language = InterfaceLanguage(rawValue: raw) else { return }
        InterfaceLanguage.choose(language)
        for item in sender.menu?.items ?? [] {
            item.state = (item.representedObject as? String) == InterfaceLanguage.current.rawValue ? .on : .off
        }
    }

    @objc private func languagePreferenceChanged() {
        updateLanguageMenuSelection()
    }
    
    private func updateLanguageMenuSelection() {
        guard let languageSubmenu = languageSubmenu else { return }
        populateLanguageSubmenu(languageSubmenu)
    }
    
    private func populateLanguageSubmenu(_ submenu: NSMenu) {
        submenu.removeAllItems()
        
        let supportedLanguages = LanguageUtil.supportedLanguages(
            engine: AppPreferences.shared.selectedEngine,
            fluidAudioModelVersion: AppPreferences.shared.fluidAudioModelVersion
        )
        let currentLanguage = AppPreferences.shared.whisperLanguage
        
        for languageCode in supportedLanguages {
            let languageName = LanguageUtil.languageNames[languageCode] ?? languageCode
            let languageItem = NSMenuItem(title: languageName, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            languageItem.target = self
            languageItem.representedObject = languageCode
            languageItem.state = (currentLanguage == languageCode) ? .on : .off
            submenu.addItem(languageItem)
        }
    }
    
    /// The WindowGroup window must be told apart from the other windows the
    /// app creates: the status item's NSStatusBarWindow, the borderless
    /// indicator NSPanel and SwiftUI sheet host windows.
    static func isMainAppWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && !(window is NoteEditorWindow) && !window.isSheet && window.styleMask.contains(.titled)
    }

    private static func resolveMainWindow() -> NSWindow? {
        NSApplication.shared.windows.first(where: isMainAppWindow)
    }

    /// SwiftUI creates the WindowGroup window after applicationDidFinishLaunching
    /// and can recreate it later, so the reference is (re)captured whenever a
    /// main-type window becomes key.
    @objc private func anyWindowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              Self.isMainAppWindow(window),
              window !== mainWindow
        else { return }
        adoptMainWindow(window)
    }

    private func adoptMainWindow(_ window: NSWindow) {
        mainWindow = window
        window.minSize = NSSize(width: 760, height: 480)
        window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        if hideMainWindowAtLaunch {
            hideMainWindowAtLaunch = false
            window.orderOut(nil)
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }

    @objc private func anyWindowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow,
              Self.isMainAppWindow(closing) || closing is NoteEditorWindow else { return }
        // Deferred so the check runs after the window has actually closed.
        // Open editor windows keep the app a regular app (menu bar, ⌘ shortcuts).
        DispatchQueue.main.async {
            let anyMainWindowVisible = NSApplication.shared.windows.contains {
                $0 !== closing && (Self.isMainAppWindow($0) || $0 is NoteEditorWindow) && $0.isVisible
            }
            // LiteScribe stays in the Dock (ordinary users look for it there)
            // unless "Start hidden in menu bar" was chosen.
            if !anyMainWindowVisible && AppPreferences.shared.startHiddenInMenuBar {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
        }
    }

    func showMainWindow() {
        NSApplication.shared.setActivationPolicy(.regular)

        if mainWindow == nil {
            mainWindow = Self.resolveMainWindow()
        }

        if let window = mainWindow {
            if !window.isVisible {
                window.makeKeyAndOrderFront(nil)
            }
            window.orderFrontRegardless()
            NSApplication.shared.activate(ignoringOtherApps: true)
        } else {
            let url = URL(string: "openSuperWhisper://openMainWindow")!
            NSWorkspace.shared.open(url)
        }
    }
}

// The main window keeps SwiftUI's own window delegate: upstream replaced it
// with one that clamped the width to 450 pt, which blocked resizing and full
// screen layouts.
