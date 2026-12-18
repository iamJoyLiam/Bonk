import AppKit
import os.log
import SwiftData
import SwiftUI

@main
struct BonkApp: App {
    @NSApplicationDelegateAdaptor(BonkAppDelegate.self) private var appDelegate
    @State private var i18n = I18n()
    @State private var updater = UpdaterManager.shared
    @State private var shortcutManager = ShortcutManager.shared
    #if os(macOS)
        @State private var quakeController = QuakeController()
    #endif

    init() {
        let saved = UserDefaults.standard.string(forKey: "app_language") ?? "system"
        if saved == "system" {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([saved], forKey: "AppleLanguages")
        }
        // One-time move off the collision-prone `default.store` path. Must
        // happen before the guard and the container: they both target the new
        // path. The migration verifies data before installing it.
        switch BonkStore.migrateLegacyStoreIfNeeded() {
        case .notNeeded: break
        case .migrated(let hosts):
            Log.app.notice("Store migrated to a unique path with \(hosts, privacy: .public) hosts")
        case .failed(let why):
            Log.app.fault("Store migration failed: \(why, privacy: .public) — legacy file left intact")
        }
        // Forensics first: freeze any wipe scene BEFORE the container opens
        // (never auto-restore — that would destroy evidence). Then force
        // store init at launch (fail fast on corruption instead of trapping
        // mid-session), snapshot it, and watch the live file for external
        // interference.
        // Schema preflight BEFORE the container opens: a store written by a
        // foreign schema is frozen and recovered/quarantined, never handed to
        // SwiftData migration. When the schema is intact, fall through to the
        // marker-based wipe check as before.
        switch StoreHealthGuard.preflightStoreSchema() {
        case .healthy:
            StoreHealthGuard.freezeIncidentIfWiped()
        case .recovered(let incident, let snapshot):
            Log.app.notice("Store preflight recovered from snapshot \(snapshot, privacy: .public); scene frozen at \(incident, privacy: .public)")
        case .quarantined(let incident):
            Log.app.fault("Store preflight quarantined a damaged store (\(incident, privacy: .public)); journal recovery will run after the container opens")
        }
        // Remove credential temp files a previous crash left behind. Nothing
        // can clean up at the instant the process dies, so recovery is on the
        // next launch.
        SecureTempFileSweeper.sweepStale()
        _ = Self.sharedModelContainer
        // Append-only recovery journal: if the store is empty but the journal
        // has data (wipe, or snapshot restore unavailable), rebuild from it.
        // Otherwise record a baseline entry and keep appending after saves.
        BonkJournal.recoverOnLaunch(container: Self.sharedModelContainer)
        StoreBackupManager.backupIfNeeded()
        StoreHealthGuard.startWatching()
        // Carry any pre-canonical host-key trust into the canonical store.
        //
        // Before the canonical store existed, pins lived in `com.bonk.hostKeys` as
        // bare fingerprints. Leaving them behind would silently re-authorise first
        // contact for every host the user had already pinned, which is the exact
        // downgrade AUDIT-FIND-001 exists to end. Runs here, once, before any
        // connection can resolve trust.
        HostKeyTrustMigration.runAtLaunch()
    }

    /// The production store. Construction is delegated to `BonkStore` so this
    /// file is not a second place a container can be built — see that type's
    /// comment for the incident that made this a rule.
    static let sharedModelContainer: ModelContainer = {
        do {
            return try BonkStore.makeProduction()
        } catch {
            // `makeProduction` already fails fast; unreachable in practice, but
            // keeps this call site's contract explicit.
            fatalError("Database initialization failed: \(error)")
        }
    }()

    var body: some Scene {
        #if os(macOS)
            Settings {
                SettingsContainerView(quakeController: quakeController).environment(i18n)
            }
            .modelContainer(Self.sharedModelContainer)
            .commands {
                CommandGroup(replacing: .appInfo) {
                    Button { NSApp.orderFrontStandardAboutPanel(nil) } label: {
                        Label(i18n.t(.about) + " Bonk", systemImage: "info.circle")
                    }
                    Divider()
                    Button { updater.checkForUpdates() } label: {
                        Label(i18n.t(.checkUpdates), systemImage: "arrow.triangle.2.circlepath")
                    }
                    .keyboardShortcut("u", modifiers: [.command, .option])
                }
                FileMenuCommands(i18n: i18n, shortcutManager: shortcutManager)
                EditMenuCommands(i18n: i18n, shortcutManager: shortcutManager)
                ViewMenuCommands(i18n: i18n, shortcutManager: shortcutManager)
                ConnectionMenuCommands(i18n: i18n, shortcutManager: shortcutManager)
                AIMenuCommands(i18n: i18n, shortcutManager: shortcutManager)
                TeamMenuCommands(i18n: i18n)
                HelpMenuCommands(i18n: i18n)
            }
        #endif
    }
}

// MARK: - Menu Commands (Direct — not FocusedValue; main window is AppKit-owned)

// AppKit-owned main window (BonkAppDelegate) hosts SwiftUI via NSHostingController,
// so FocusedValue providers in ContentView are not resolved by SwiftUI's Scene
// focus system (Settings is the only SwiftUI Scene). Commands that depend on
// @FocusedValue appear disabled. These commands call the shared managers directly
// and are always enabled — the focused providers remain as a fallback.

#if os(macOS)
    private struct FileMenuCommands: Commands {
        let i18n: I18n
        let shortcutManager: ShortcutManager
        var body: some Commands {
            let newTerminalShortcut = shortcutManager.shortcut(for: .newTerminal)
            let closeTabShortcut = shortcutManager.shortcut(for: .closeTab)
            CommandGroup(after: .newItem) {
                Button(i18n.t(.newTerminal)) {
                    Task { @MainActor in
                        if let coordinator = BonkAppDelegate.shared?.coordinator {
                            coordinator.showAddHostSheet = true
                        } else {
                            NotificationCenter.default.post(name: .terminalNewTab, object: nil)
                        }
                    }
                }
                .keyboardShortcut(newTerminalShortcut.key, modifiers: newTerminalShortcut.modifiers)
                Button(i18n.t(.closeTab)) {
                    Task { @MainActor in
                        if let sessionManager = BonkAppDelegate.shared?.sessionManager, let id = sessionManager.activeTabID {
                            await sessionManager.closeTab(id)
                        } else {
                            // Fallback via focused provider if AppKit bridge not ready (e.g. preview)
                            NotificationCenter.default.post(name: .init("BonkCloseTab"), object: nil)
                        }
                    }
                }
                .keyboardShortcut(closeTabShortcut.key, modifiers: closeTabShortcut.modifiers)
                Divider()
                Button(i18n.t(.workspaces) + "...") {
                    Task { @MainActor in BonkAppDelegate.shared?.coordinator?.showWorkspaces = true }
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                Divider()
                Button(i18n.t(.importSessions)) {
                    Task { @MainActor in BonkAppDelegate.shared?.coordinator?.showUnifiedImport = true }
                }
            }
        }
    }

    private struct EditMenuCommands: Commands {
        let i18n: I18n
        let shortcutManager: ShortcutManager
        var body: some Commands {
            let findShortcut = shortcutManager.shortcut(for: .find)
            CommandGroup(after: .pasteboard) {
                Divider()
                Button(i18n.t(.find)) {
                    Task { @MainActor in
                        AppStore.shared.toggleSearch()
                        // ContentView keeps a local @State showTerminalSearch; keep it in sync via notification
                        NotificationCenter.default.post(name: .init("BonkToggleFind"), object: nil, userInfo: ["show": AppStore.shared.showSearch])
                    }
                }
                .keyboardShortcut(findShortcut.key, modifiers: findShortcut.modifiers)
            }
        }
    }

    private struct ViewMenuCommands: Commands {
        let i18n: I18n
        let shortcutManager: ShortcutManager
        var body: some Commands {
            let splitHorizontalShortcut = shortcutManager.shortcut(for: .splitHorizontal)
            let splitVerticalShortcut = shortcutManager.shortcut(for: .splitVertical)
            let closePaneShortcut = shortcutManager.shortcut(for: .closePane)
            let sftpBrowserShortcut = shortcutManager.shortcut(for: .sftpBrowser)
            CommandMenu(i18n.t(.menuView)) {
                Button(i18n.t(.splitHorizontal)) {
                    Task { @MainActor in BonkAppDelegate.shared?.sessionManager?.splitHorizontal() }
                }
                .keyboardShortcut(splitHorizontalShortcut.key, modifiers: splitHorizontalShortcut.modifiers)
                Button(i18n.t(.splitVertical)) {
                    Task { @MainActor in BonkAppDelegate.shared?.sessionManager?.splitVertical() }
                }
                .keyboardShortcut(splitVerticalShortcut.key, modifiers: splitVerticalShortcut.modifiers)
                Button(i18n.t(.closePane)) {
                    Task { @MainActor in BonkAppDelegate.shared?.sessionManager?.closePane() }
                }
                .keyboardShortcut(closePaneShortcut.key, modifiers: closePaneShortcut.modifiers)
                Divider()
                Button(i18n.t(.sftpBrowser)) {
                    Task { @MainActor in
                        if let workspace = BonkAppDelegate.shared?.workspace {
                            workspace.toggleSFTPWindow()
                        } else {
                            NotificationCenter.default.post(name: .toggleSFTP, object: nil)
                        }
                    }
                }
                .keyboardShortcut(sftpBrowserShortcut.key, modifiers: sftpBrowserShortcut.modifiers)
                Divider()
                Button(i18n.t(.recording)) {
                    Task { @MainActor in await ViewMenuCommands.toggleRecording(coordinator: BonkAppDelegate.shared?.coordinator) }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                Button(i18n.t(.showRecordings)) {
                    Task { @MainActor in BonkAppDelegate.shared?.coordinator?.showRecordings = true }
                }
                Divider()
                Menu(i18n.t(.theme)) {
                    Button(i18n.t(.system)) { Task { @MainActor in TerminalThemeManager.shared.setActive("system") } }
                    ForEach(ThemeRegistry.all, id: \.id) { theme in
                        Button(theme.name) { Task { @MainActor in TerminalThemeManager.shared.setActive(theme.id) } }
                    }
                }
            }
        }

        @MainActor static func toggleRecording(coordinator: ToolbarCoordinator?) async {
            guard let coordinator, let tab = coordinator.sessionManager.activeTab else { return }
            let paneID: UUID = FocusManager.shared.focusedPaneID ?? tab.activePaneID ?? tab.layout.activePaneID
            guard let pane = tab.layout.findPane(id: paneID) else { return }
            let isRec = await SessionRecordingService.shared.isRecording(paneID: paneID)
            if isRec {
                await SessionRecordingService.shared.stop(paneID: paneID)
                pane.ptySession?.recordingPaneID = nil
            } else {
                _ = try? await SessionRecordingService.shared.start(host: tab.hostItem.name, tabID: tab.id, paneID: paneID)
                pane.ptySession?.recordingPaneID = paneID
            }
        }
    }

    private struct ConnectionMenuCommands: Commands {
        let i18n: I18n
        let shortcutManager: ShortcutManager
        var body: some Commands {
            let reconnectShortcut = shortcutManager.shortcut(for: .reconnect)
            CommandMenu(i18n.t(.menuConnection)) {
                Button(i18n.t(.connect)) {
                    Task { @MainActor in BonkAppDelegate.shared?.coordinator?.showAddHostSheet = true }
                }
                Button(i18n.t(.disconnect)) {
                    Task { @MainActor in
                        if let sessionManager = BonkAppDelegate.shared?.sessionManager, let id = sessionManager.activeTabID {
                            await sessionManager.disconnectTab(id)
                        }
                    }
                }
                Button(i18n.t(.reconnect)) {
                    Task { @MainActor in
                        if let sessionManager = BonkAppDelegate.shared?.sessionManager, let id = sessionManager.activeTabID {
                            await sessionManager.reconnectTab(id)
                        }
                    }
                }
                .keyboardShortcut(reconnectShortcut.key, modifiers: reconnectShortcut.modifiers)
                Divider()
                Button(i18n.t(.snippets)) {
                    Task { @MainActor in
                        if let coordinator = BonkAppDelegate.shared?.coordinator {
                            coordinator.showSnippets()
                        } else {
                            NotificationCenter.default.post(name: .init("BonkShowSnippets"), object: nil)
                        }
                    }
                }
                Button(i18n.t(.commandHistory)) {
                    Task { @MainActor in
                        if let workspace = BonkAppDelegate.shared?.workspace {
                            workspace.snippetsHistoryTab = .history
                            workspace.activeRightPanel = .snippetsHistory
                        }
                    }
                }
                Divider()
                Button(i18n.t(.portForwarding)) {
                    Task { @MainActor in BonkAppDelegate.shared?.workspace?.isPortForwardingPresented = true }
                }
                Button(i18n.t(.serialPort)) {
                    Task { @MainActor in BonkAppDelegate.shared?.workspace?.isSerialPortPresented = true }
                }
            }
        }
    }

    private struct AIMenuCommands: Commands {
        let i18n: I18n
        let shortcutManager: ShortcutManager
        var body: some Commands {
            let aiAssistantShortcut = shortcutManager.shortcut(for: .aiAssistant)
            CommandMenu(i18n.t(.menuAI)) {
                Button(i18n.t(.aiAssistant)) {
                    Task { @MainActor in
                        if let workspace = BonkAppDelegate.shared?.workspace {
                            workspace.toggleRightPanel(.ai)
                        } else {
                            NotificationCenter.default.post(name: .toggleAIChat, object: nil)
                        }
                    }
                }
                .keyboardShortcut(aiAssistantShortcut.key, modifiers: aiAssistantShortcut.modifiers)
            }
        }
    }

    private struct TeamMenuCommands: Commands {
        let i18n: I18n
        var body: some Commands {
            CommandMenu(i18n.t(.team)) {
                Button(i18n.t(.team)) {
                    Task { @MainActor in BonkAppDelegate.shared?.coordinator?.showTeam = true }
                }
                Button(i18n.t(.liveTerminal)) {
                    Task { @MainActor in
                        if TeamRelay.shared.isConnected, let workspace = BonkAppDelegate.shared?.workspace {
                            workspace.toggleTeamWindow()
                        } else {
                            BonkAppDelegate.shared?.coordinator?.showTeam = true
                        }
                    }
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            }
        }
    }

    private struct HelpMenuCommands: Commands {
        let i18n: I18n
        var body: some Commands {
            // Apple's recommended approach: replace the default Help menu (which otherwise
            // shows only a search field / unavailable placeholder).
            // All three entries just open external links in the browser — no FocusedValue
            // dependency, unaffected by the AppKit-owned main window.
            CommandGroup(replacing: .help) {
                Button {
                    SupportLinks.open(SupportLinks.newIssue)
                } label: {
                    Label(i18n.t(.reportIssue), systemImage: "exclamationmark.bubble")
                }
                Button {
                    SupportLinks.open(SupportLinks.website)
                } label: {
                    Label(i18n.t(.bonkWebsite), systemImage: "globe")
                }
                Divider()
                Button {
                    SupportLinks.open(SupportLinks.supportPage)
                } label: {
                    Label(i18n.t(.supportBonk), systemImage: "heart")
                }
            }
        }
    }
#endif

#if os(macOS)
    private struct SettingsContainerView: View {
        @Query private var allPreferences: [UserPreferences]
        @Environment(\.modelContext) private var modelContext
        @Environment(\.scenePhase) private var scenePhase
        @Bindable var quakeController: QuakeController

        private var preferences: UserPreferences {
            allPreferences.first ?? UserPreferences()
        }

        private func ensurePreferences() {
            if allPreferences.isEmpty {
                modelContext.insert(UserPreferences())
                try? modelContext.save()
            }
        }

        var body: some View {
            SettingsView(preferences: preferences, quakeController: quakeController)
                .onAppear {
                    ensurePreferences()
                    LogProfileStore.shared.configure(container: modelContext.container)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    // Safety net: flush any pending change when leaving the app.
                    if newPhase == .background {
                        try? modelContext.save()
                        let count = (try? modelContext.fetchCount(FetchDescriptor<HostItem>())) ?? 0
                        StoreHealthGuard.recordHostCount(count)
                    }
                }
        }
    }
#endif
