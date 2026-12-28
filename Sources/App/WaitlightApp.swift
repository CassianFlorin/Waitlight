import SwiftUI

@main
struct WaitlightApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Held, not observed: the scene itself doesn't depend on what's in the
    /// workspace, and re-evaluating it rebuilds the window's root and the menu
    /// bar. ContentView and AppCommands observe what they need.
    @State private var workspace: Workspace

    init() {
        // When an agent hook runs us (WAITLIGHT_HOOK), forward the event and exit.
        AgentHook.runIfRequested()
        // When ssh runs us as SSH_ASKPASS, answer and exit before any UI.
        Askpass.runIfRequested()
        // Finish renaming legacy AgentDeck.app bundles (and pinned Dock tiles)
        // left behind by in-place Sparkle updates before Ghostty or Sparkle start.
        LegacyBundleMigration.runIfNeeded()
        // libghostty must be initialised before any surface exists.
        GhosttyRuntime.shared.start()
        _workspace = State(initialValue: Workspace())
        // After the hook/askpass early exits: those runs must not touch Sparkle.
        _ = AppUpdater.shared
    }

    var body: some Scene {
        Window("Waitlight", id: "main") {
            ContentView()
                .environmentObject(workspace)
                .environmentObject(workspace.catalog)
                .frame(minWidth: 720, minHeight: 420)
                .onAppear {
                    AppUpdater.shared.workspace = workspace
                    #if DEBUG
                    DebugHooks.install(workspace)
                    #endif
                    if workspace.sessions.isEmpty { workspace.restore() }
                    appDelegate.attach(workspace)
                }
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands { AppCommands(workspace: workspace, menu: workspace.menuState, catalog: workspace.catalog) }

        Settings {
            TabView {
                AppearanceSettingsView()
                    .tabItem { Label("外观", systemImage: "paintbrush") }
                TerminalSettingsView()
                    .tabItem { Label("终端", systemImage: "terminal") }
            }
            .preferredColorScheme(.dark)
        }
    }
}

/// Menu bar. Terminal-ish commands are sent to the focused pane as Ghostty
/// binding actions, so menu and keyboard (incl. the user's own Ghostty
/// keybinds) go through exactly the same path.
struct AppCommands: Commands {
    /// Not observed: the menus only read the few values in `menu`, and
    /// rebuilding them on every session change is expensive.
    let workspace: Workspace
    @ObservedObject var menu: Workspace.MenuState
    @ObservedObject var catalog: AgentCatalog
    @ObservedObject private var updater = AppUpdater.shared
    @AppStorage(MonitorSettings.visibleKey) private var showMonitor = false

    /// Terminal commands need a terminal on screen.
    private var hasSession: Bool { menu.hasSession }

    private func act(_ action: String) {
        workspace.selected?.focusedPane?.terminal.performBindingAction(action)
    }

    private func isMainWindow(_ window: NSWindow) -> Bool {
        guard let raw = window.identifier?.rawValue else { return false }
        return raw == "main" || raw.hasPrefix("main-")
    }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if updater.isEnabled {
                Button("检查更新…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
        }

        CommandGroup(replacing: .newItem) {
            // ⌃⌘1…9 avoid macOS system Screenshot hotkeys (⌘⇧3/4/5).
            ForEach(Array(catalog.available.prefix(9).enumerated()), id: \.element.id) { i, kind in
                Button("新建 \(kind.name)…") { NewSessionPanel.present(kind: kind, in: workspace) }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .control])
            }
            Divider()
            Button("恢复之前的对话…") { workspace.showResume() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("管理 Agent…") { workspace.managingAgents = true }
        }

        CommandGroup(after: .sidebar) {
            Button(showMonitor ? "隐藏性能监视器" : "显示性能监视器") { showMonitor.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
        }

        CommandGroup(after: .textEditing) {
            Divider()
            Button("查找…") { act("start_search") }
                .keyboardShortcut("f", modifiers: .command).disabled(!hasSession)
            Button("查找下一个") { act("navigate_search:next") }
                .keyboardShortcut("g", modifiers: .command).disabled(!hasSession)
            Button("查找上一个") { act("navigate_search:previous") }
                .keyboardShortcut("g", modifiers: [.command, .shift]).disabled(!hasSession)
            Button("用所选内容查找") { act("search_selection") }
                .keyboardShortcut("e", modifiers: .command).disabled(!hasSession)
            Divider()
            Button("滚动到顶部") { act("scroll_to_top") }
                .keyboardShortcut(.home, modifiers: .command).disabled(!hasSession)
            Button("滚动到底部") { act("scroll_to_bottom") }
                .keyboardShortcut(.end, modifiers: .command).disabled(!hasSession)
            Button("上一个提示符") { act("jump_to_prompt:-1") }
                .keyboardShortcut(.upArrow, modifiers: .command).disabled(!hasSession)
            Button("下一个提示符") { act("jump_to_prompt:1") }
                .keyboardShortcut(.downArrow, modifiers: .command).disabled(!hasSession)
            Button("清屏") { act("clear_screen") }
                .keyboardShortcut("k", modifiers: .command).disabled(!hasSession)
        }

        CommandMenu("窗格") {
            Group {
            Button("向右分屏") { act("new_split:right") }
                .keyboardShortcut("d", modifiers: .command)
            Button("向下分屏") { act("new_split:down") }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Divider()
            Button("上一个窗格") { act("goto_split:previous") }
                .keyboardShortcut("[", modifiers: .command)
            Button("下一个窗格") { act("goto_split:next") }
                .keyboardShortcut("]", modifiers: .command)
            Button("放大 / 还原窗格") { act("toggle_split_zoom") }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
            Button("均分窗格") { act("equalize_splits") }
                .keyboardShortcut("=", modifiers: [.command, .control])
            }
            .disabled(!hasSession)
            Divider()
            Button("关闭窗格") {
                if let key = NSApp.keyWindow, !isMainWindow(key) {
                    key.performClose(nil)
                } else if hasSession {
                    act("close_surface")
                }
            }
            .keyboardShortcut("w", modifiers: .command)
            .disabled(!hasSession && (NSApp.keyWindow.map(isMainWindow) ?? true))
        }

        // ⌘P is 跳转或新建 here, not Print.
        CommandGroup(replacing: .printItem) {}

        CommandMenu("会话") {
            Button("跳转或新建…") { workspace.showingQuickOpen.toggle() }
                .keyboardShortcut("p", modifiers: .command)
            Divider()
            Button(menu.showingDashboard ? "回到会话" : "Agent 总览") { workspace.showingDashboard.toggle() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Button("下一个 Agent") { workspace.cycleAgent(1) }
                .keyboardShortcut("]", modifiers: [.command, .option])
            Button("上一个 Agent") { workspace.cycleAgent(-1) }
                .keyboardShortcut("[", modifiers: [.command, .option])
            Divider()
            Button("下一个会话") { workspace.gotoSession(-2) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("上一个会话") { workspace.gotoSession(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Menu("切换会话") {
                ForEach(1...9, id: \.self) { i in
                    Button("第 \(i) 个会话") { workspace.gotoSession(Int32(i)) }
                        .keyboardShortcut(KeyEquivalent(Character("\(i)")), modifiers: .command)
                }
            }
            Button("跳到等待中的会话") { workspace.selectNextNeedingAttention() }
                .keyboardShortcut("j", modifiers: [.command, .shift])
            Divider()
            Button("重新连接") { workspace.selected.map(workspace.reconnect) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!menu.selectedDisconnected)
            Button("添加服务器…") { workspace.editingHost = RemoteHost.new() }
            Button("管理服务器…") { workspace.managingServers = true }
            Divider()
            Button("重命名会话…") { workspace.renaming = workspace.selected }
                .disabled(!hasSession)
            Button("关闭会话") { workspace.selected.map(workspace.close) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!hasSession)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: Workspace?
    private var pendingOpenURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Waitlight is always dark: it sits on a (translucent) terminal background.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.servicesProvider = self
        stripSystemCloseShortcut()
        updateColorScheme()
        DistributedNotificationCenter.default().addObserver(
            forName: .init("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in self?.updateColorScheme() }
    }

    private func stripSystemCloseShortcut() {
        // Prevent File → Close (⌘W) from closing the main window and quitting
        // Waitlight when focus is in the sidebar, dashboard, or monitor panel.
        guard let mainMenu = NSApp.mainMenu else { return }
        for item in mainMenu.items {
            guard let submenu = item.submenu else { continue }
            for sub in submenu.items where sub.action == #selector(NSWindow.performClose(_:)) && sub.keyEquivalent == "w" {
                sub.keyEquivalent = ""
            }
        }
    }

    @objc func openFolderService(_ pboard: NSPasteboard, userData: String?,
                                 error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        var urls: [URL] = []
        if let fileURLs = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !fileURLs.isEmpty {
            urls = fileURLs
        } else if let text = pboard.string(forType: .string) {
            for line in text.components(separatedBy: .newlines) {
                let path = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty { urls.append(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) }
            }
        }
        guard !urls.isEmpty else { return }
        application(NSApp, open: urls)
    }

    @MainActor
    func attach(_ workspace: Workspace) {
        self.workspace = workspace
        let urls = pendingOpenURLs
        pendingOpenURLs.removeAll()
        for url in urls { workspace.openExternal(url) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            guard !urls.isEmpty else { return }
            NSApp.activate(ignoringOtherApps: true)
            if let workspace {
                for url in urls { workspace.openExternal(url) }
            } else {
                pendingOpenURLs.append(contentsOf: urls)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { workspace?.persist() }
        AskpassBroker.shared.stop()
    }

    private func updateColorScheme() {
        let dark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        GhosttyRuntime.shared.setColorScheme(dark: dark)
    }
}
