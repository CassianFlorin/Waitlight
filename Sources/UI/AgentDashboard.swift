import SwiftUI

/// One row of the Agent 总览: an agent, the pane it runs in, and that pane's session.
@MainActor
struct AgentEntry: Identifiable {
    let session: AgentSession
    let pane: PaneView
    let agent: PaneAgent

    var id: String { pane.terminal.paneID }
    /// A remote task's folder is on the server (`RemoteRef.directory`). The
    /// pane's own directory is the local shell that is running ssh.
    var directory: String {
        if let path = session.remote?.directory, !path.isEmpty { return path }
        return pane.terminal.currentDirectory ?? session.directory
    }

    /// The session's name when the agent is all there is to it, else the
    /// agent's own title (its current task, or its name).
    var title: String {
        if session.hasOnlyPrimaryAgent { return session.displayName }
        return session.agentLabel(for: pane)
    }

    var state: AgentDashboardState {
        // Disconnected: the pty is a local shell again. Don't keep the row
        // under 运行中 / 等你, or a reply would be offered for a dead ssh.
        if session.isDisconnected { return .idle }
        switch agent.activity {
        case .waiting: return .waiting
        case .working: return .working
        case .exited: return .exited
        default: return .idle
        }
    }

    /// Search: the words you would look for it by.
    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return [title, agent.kind.name, directory, session.displayName, session.git?.branch ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }
}

/// The dashboard's sections, in the order you'd want to look at them.
enum AgentDashboardState: Int, CaseIterable {
    case waiting, working, idle, exited

    var title: String {
        switch self {
        case .waiting: return "等你"
        case .working: return "运行中"
        case .idle: return "空闲"
        case .exited: return "已退出"
        }
    }
}

extension Workspace {
    /// Every agent in every session, in sidebar order.
    var agentEntries: [AgentEntry] {
        orderedSessions.flatMap { session in
            session.agentPanes.compactMap { pane in
                pane.agent.map { AgentEntry(session: session, pane: pane, agent: $0) }
            }
        }
    }
}

/// Every agent on one screen, grouped by what it is doing. Select one to peek
/// at its terminal and answer it; open it to go to its session. New work can
/// be handed out from here without leaving.
struct AgentDashboard: View {
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var catalog: AgentCatalog
    @AppStorage("dashboard.groupByDirectory") private var groupByDirectory = false
    @State private var selection: String?
    @State private var query = ""
    @FocusState private var listFocused: Bool

    private struct Group: Identifiable {
        let id: String
        let title: String
        let entries: [AgentEntry]
    }

    private var groups: [Group] {
        let all = workspace.agentEntries.filter { $0.matches(query) }
        // Pinned ones stay on top, whatever they are doing.
        let pinned = all.filter { $0.session.pinned }
        let rest = all.filter { !$0.session.pinned }
        var result: [Group] = pinned.isEmpty ? [] : [Group(id: "pinned", title: "置顶", entries: pinned)]
        if groupByDirectory {
            var order: [String] = []
            var byDir: [String: [AgentEntry]] = [:]
            for e in rest {
                if byDir[e.directory] == nil { order.append(e.directory) }
                byDir[e.directory, default: []].append(e)
            }
            result += order.map { Group(id: $0, title: $0.abbreviatingHome, entries: byDir[$0] ?? []) }
        } else {
            result += AgentDashboardState.allCases.compactMap { state in
                // Within a state, whatever changed most recently comes first.
                let entries = rest.filter { $0.state == state }.sorted { $0.agent.since > $1.agent.since }
                return entries.isEmpty ? nil : Group(id: "\(state.rawValue)", title: state.title, entries: entries)
            }
        }
        return result
    }

    private func selected(in groups: [Group]) -> AgentEntry? {
        guard let selection else { return nil }
        for group in groups {
            if let entry = group.entries.first(where: { $0.id == selection }) { return entry }
        }
        return nil
    }

    var body: some View {
        let groups = groups
        let selectedEntry = selected(in: groups)
        VStack(spacing: 0) {
            header
            // A task's worktree is that task's; the next task starts from the main checkout.
            // Never pass a remote Linux path as a local macOS directory.
            AgentDispatchBar(suggestedDirectory: selectedEntry.flatMap {
                $0.session.remote == nil ? ($0.session.worktree?.repo ?? $0.directory) : nil
            })
            if groups.isEmpty {
                empty
            } else {
                List(selection: $selection) {
                    ForEach(groups) { group in
                        Section("\(group.title)  \(group.entries.count)") {
                            ForEach(group.entries) { entry in
                                AgentDashboardRow(entry: entry, showsFolder: !groupByDirectory).tag(entry.id)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .focused($listFocused)
                // Return and double-click open the agent.
                .contextMenu(forSelectionType: String.self) { ids in
                    if let entry = workspace.agentEntries.first(where: { ids.contains($0.id) }) {
                        Button("打开") { open(entry) }
                        Button(entry.session.pinned ? "取消置顶" : "置顶") { workspace.togglePinned(entry.session) }
                        if entry.agent.activity == .working, !entry.session.isDisconnected {
                            Button("停止这一轮") { entry.session.interrupt(entry.pane) }
                        }
                        if entry.session.remote == nil, entry.agent.activity == .exited {
                            Button("重新启动 \(entry.agent.kind.name)") {
                                workspace.restartAgent(entry.session, pane: entry.pane)
                            }
                        }
                        Divider()
                        Button("重命名会话…") { workspace.renaming = entry.session }
                        Button("关闭会话", role: .destructive) { workspace.close(entry.session) }
                        if entry.session.worktree != nil {
                            Button("关闭会话并删除 worktree…", role: .destructive) {
                                workspace.closeRemovingWorktree(entry.session)
                            }
                        }
                    }
                } primaryAction: { ids in
                    if let entry = workspace.agentEntries.first(where: { ids.contains($0.id) }) { open(entry) }
                }
                if let entry = selectedEntry {
                    Divider()
                    AgentPeek(entry: entry, open: { open(entry) })
                        .id(entry.id)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onExitCommand { workspace.showingDashboard = false }
        .onAppear {
            // Start on what most needs you (the first row), like the sidebar's ⌘⇧J.
            if selectedEntry == nil { selection = groups.first?.entries.first?.id }
            listFocused = true
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(catalog.available.filter(\.isAgent)) { kind in
                    Button { NewSessionPanel.present(kind: kind, in: workspace) } label: {
                        Label(kind.name, systemImage: kind.symbol)
                    }
                }
                Divider()
                Button("恢复之前的对话…") { workspace.showResume() }
            } label: {
                Label("新建 Agent", systemImage: "plus")
            }
            .fixedSize()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选：名称、Agent、文件夹、分支", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: 280)
            Spacer()
            Picker("分组", selection: $groupByDirectory) {
                Text("按状态").tag(false)
                Text("按文件夹").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            if query.isEmpty {
                Text("还没有正在运行的 Agent").font(.title3)
                Text("在上面写一个任务派给 Agent，或者用“新建 Agent”开一个。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("没有匹配“\(query)”的 Agent").font(.title3)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open(_ entry: AgentEntry) {
        workspace.show(entry.pane, in: entry.session)
    }
}

/// Hand a task to a new agent: pick the agent and the folder, write the task,
/// Return. You stay on the list, so several can go out in a row. In a git
/// repository the task can get a worktree of its own (on by default), so
/// agents working side by side never touch each other's files. The folder
/// can be on a server: the worktree is made there, and the agent runs there
/// in a tmux session, over ssh alone.
private struct AgentDispatchBar: View {
    /// The selected row's folder: the likeliest place for the next task.
    let suggestedDirectory: String?
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var catalog: AgentCatalog
    @AppStorage("dashboard.dispatchAgent") private var agentID = ""
    @AppStorage("dashboard.isolate") private var isolate = true
    @State private var directory: String?
    /// A folder on a server, when that is where the task goes.
    @State private var serverFolder: RemoteFolder?
    @State private var choosingServerFolder = false
    @State private var probing = false
    @State private var prompt = ""
    /// Typed by you; empty means the one made from the task.
    @State private var branch = ""
    /// The folder's checkout, if it is in a git repository.
    @State private var repo: RepoInfo?
    @State private var busy = false
    @State private var failure: String?
    /// What the last worktree got copied from .worktreeinclude, or skipped.
    @State private var note: String?

    private struct RepoInfo: Equatable {
        var branch: String
        /// Where worktrees go, as shown (`~/…`).
        var container: String
    }

    /// The server folder's host, while it still exists.
    private var server: RemoteHost? {
        serverFolder.flatMap { f in workspace.hosts.first { $0.id == f.hostID } }
    }

    /// What `.task` watches: a change of folder, here or on a server.
    private var placeKey: String {
        if let serverFolder, let server { return server.id.uuidString + ":" + serverFolder.path }
        return folder
    }

    /// Only agents that can be started with a prompt.
    private var agents: [AgentKind] { catalog.available.filter(\.canTakePrompt) }
    private var agent: AgentKind? { agents.first { $0.id == agentID } ?? agents.first }
    private var folder: String {
        directory ?? suggestedDirectory ?? workspace.recentDirectories.first ?? NSHomeDirectory()
    }
    private var typedBranch: String { branch.trimmingCharacters(in: .whitespaces) }
    private var autoBranch: String { Git.branchName(for: prompt) }
    private var effectiveBranch: String { typedBranch.isEmpty ? autoBranch : typedBranch }

    var body: some View {
        if let agent {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Picker("Agent", selection: Binding(get: { agent.id }, set: { agentID = $0 })) {
                        ForEach(agents) { a in Label(a.name, systemImage: a.symbol).tag(a.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Menu {
                        ForEach(workspace.recentDirectories, id: \.self) { dir in
                            Button(dir.abbreviatingHome) { directory = dir; serverFolder = nil }
                        }
                        if !workspace.recentDirectories.isEmpty { Divider() }
                        Button("选择文件夹…", action: pickFolder)
                        Divider()
                        Section("服务器") {
                            ForEach(recentServerFolders, id: \.folder) { item in
                                Button("\(item.host.name)：\(item.folder.path)") { serverFolder = item.folder }
                            }
                            Button("服务器上的文件夹…") { choosingServerFolder = true }
                        }
                    } label: {
                        if let server, let serverFolder {
                            Label("\(server.name)：\((serverFolder.path as NSString).lastPathComponent)",
                                  systemImage: "server.rack")
                        } else {
                            Label((folder as NSString).lastPathComponent, systemImage: "folder")
                        }
                    }
                    .fixedSize()
                    .help(server.map { "\($0.name)（\($0.address)）上的 \(serverFolder?.path ?? "")" } ?? folder.abbreviatingHome)
                    .popover(isPresented: $choosingServerFolder, arrowEdge: .bottom) {
                        ServerFolderPicker(initial: serverFolder) { picked in
                            serverFolder = picked
                            choosingServerFolder = false
                        }
                        .environmentObject(workspace)
                    }
                    TextField("派一个新任务给 \(agent.name)，回车开始", text: $prompt)
                        .textFieldStyle(.plain)
                        .onSubmit(send)
                        .disabled(busy)
                    if busy {
                        ProgressView().controlSize(.small)
                        Text(isolating ? (server != nil ? "正在服务器上建 worktree…" : "正在建 worktree…") : "正在启动…")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if probing {
                        ProgressView().controlSize(.small)
                        Text("正在看服务器上的文件夹…").font(.caption).foregroundStyle(.secondary)
                    }
                    // Installed here says nothing about the server.
                    if server == nil, catalog.isInstalled(agent) == false {
                        Label("未安装", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                if let repo {
                    Divider()
                    worktreeRow(repo)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                if let note, failure == nil {
                    Label(note, systemImage: note.contains("跳过") ? "exclamationmark.triangle" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(note.contains("跳过") ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .onChange(of: workspace.debugDispatchFolder) { _, f in
                guard let f else { return }
                if f.path == "?" { choosingServerFolder = true } else { serverFolder = f }
                workspace.debugDispatchFolder = nil
            }
            .task(id: placeKey) {
                failure = nil
                note = nil
                repo = nil
                if let server, let serverFolder {
                    // One ssh: does the folder exist, and is it in a repository?
                    probing = true
                    defer { probing = false }
                    do {
                        let p = try await RemoteGit.probe(server, directory: serverFolder.path)
                        if let branch = p.branch, let container = p.container {
                            repo = RepoInfo(branch: branch, container: p.abbreviating(container))
                        }
                    } catch {
                        failure = error.localizedDescription
                    }
                    return
                }
                let dir = folder
                repo = await Task.detached(priority: .utility) { () -> RepoInfo? in
                    guard let main = Git.mainCheckout(of: dir), let branch = Git.branch(in: dir) else { return nil }
                    return RepoInfo(branch: branch, container: (main + ".worktrees").abbreviatingHome)
                }.value
            }
        }
    }

    private var isolating: Bool { isolate && repo != nil }

    private func worktreeRow(_ repo: RepoInfo) -> some View {
        HStack(spacing: 10) {
            Toggle("独立 worktree", isOn: $isolate)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("在新分支的 git worktree 里干活，不碰这个文件夹现在的工作区")
            if isolate {
                HStack(spacing: 4) {
                    Text("分支").foregroundStyle(.secondary)
                    TextField("分支", text: $branch, prompt: Text(autoBranch))
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .frame(minWidth: 140, maxWidth: 240)
                        .onSubmit(send)
                }
                Text("基于 \(repo.branch)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("→ " + (server.map { "\($0.name)：" } ?? "")
                     + (repo.container as NSString).appendingPathComponent(Git.folderName(for: effectiveBranch)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help("从主仓库复制 .worktreeinclude 里列出的、被 git 忽略的文件（和 Orca 同一个格式）；没有这个文件时复制根目录的 .env*")
            } else {
                Text("直接在 \(((serverFolder?.path ?? folder) as NSString).lastPathComponent) 现在的工作区里改（\(repo.branch)）")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
    }

    private func send() {
        guard !busy, let agent, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = prompt, dir = folder
        let worktree = isolating ? effectiveBranch : nil
        let remote = server.flatMap { host in serverFolder.map { (host, $0.path) } }
        busy = true
        failure = nil
        note = nil
        Task {
            defer { busy = false }
            do {
                let session: AgentSession?
                if let (host, path) = remote {
                    session = try await workspace.dispatch(text, to: agent, on: host, in: path, worktree: worktree)
                } else {
                    session = try await workspace.dispatch(text, to: agent, in: dir, worktree: worktree)
                }
                if let session {
                    prompt = ""
                    branch = ""
                    note = session.setupNote
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: folder)
        panel.prompt = "在此派发"
        if panel.runModal() == .OK, let url = panel.url {
            directory = url.path
            serverFolder = nil
        }
    }

    private var recentServerFolders: [(host: RemoteHost, folder: RemoteFolder)] {
        workspace.recentRemoteFolders.compactMap { f in
            workspace.hosts.first { $0.id == f.hostID }.map { (host: $0, folder: f) }
        }
    }
}

/// Which server, and which folder on it, a task goes to.
private struct ServerFolderPicker: View {
    let initial: RemoteFolder?
    let done: (RemoteFolder) -> Void
    @EnvironmentObject private var workspace: Workspace
    /// A saved server's id, or "alias:<name>" for an ~/.ssh/config entry.
    @State private var choice = ""
    @State private var path = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("派到服务器上的文件夹").font(.headline)
            Picker("服务器", selection: $choice) {
                ForEach(workspace.hosts) { h in Text(h.name).tag(h.id.uuidString) }
                let aliases = workspace.sshConfigAliases.filter { !workspace.gitHostingAliases.contains($0) }
                if !aliases.isEmpty {
                    Divider()
                    ForEach(aliases, id: \.self) { a in Text("\(a)（~/.ssh/config）").tag("alias:" + a) }
                }
            }
            TextField("文件夹", text: $path, prompt: Text("~/src/project"))
                .font(.body.monospaced())
                .onSubmit(confirm)
            Text("在服务器上用 git 建 worktree，Agent 在 tmux 会话里跑；服务器上不装任何东西。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if workspace.hosts.isEmpty && workspace.sshConfigAliases.filter({ !workspace.gitHostingAliases.contains($0) }).isEmpty {
                Text("还没有可用的服务器，请先在「管理服务器」里添加。")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("确定", action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice.isEmpty || path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            let aliases = workspace.sshConfigAliases.filter { !workspace.gitHostingAliases.contains($0) }
            let host = initial.flatMap { f in workspace.hosts.first { $0.id == f.hostID } } ?? workspace.hosts.first
            choice = host?.id.uuidString ?? aliases.first.map { "alias:" + $0 } ?? ""
            path = initial?.path ?? host?.remoteDirectory.flatMap { $0.isEmpty ? nil : $0 } ?? "~"
        }
    }

    private func confirm() {
        let p = path.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty else { return }
        let host: RemoteHost
        if choice.hasPrefix("alias:") {
            let alias = String(choice.dropFirst(6))
            // Saved like connecting to it does, so the task's session can reconnect.
            host = workspace.hosts.first { $0.host == alias } ?? {
                let h = RemoteHost.fromSSHConfig(alias: alias)
                workspace.saveHost(h)
                return h
            }()
        } else if let h = workspace.hosts.first(where: { $0.id.uuidString == choice }) {
            host = h
        } else { return }
        done(RemoteFolder(hostID: host.id, path: p))
    }
}

private struct AgentDashboardRow: View {
    let entry: AgentEntry
    let showsFolder: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var visibility = AppVisibility.shared

    var body: some View {
        HStack(spacing: 8) {
            stateIcon.frame(width: 12)
            Image(systemName: entry.agent.kind.symbol)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(entry.title).lineLimit(1)
            if entry.title != entry.agent.kind.name {
                Text(entry.agent.kind.name).foregroundStyle(.secondary).lineLimit(1)
            }
            if showsFolder {
                Text((entry.directory as NSString).lastPathComponent)
                    .foregroundStyle(.tertiary).lineLimit(1)
            }
            if let git = entry.session.git {
                GitLine(git: git, isWorktree: entry.session.worktree != nil)
                    .fixedSize()
            }
            if entry.session.pinned {
                Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 12)
            Text(detail)
                .foregroundStyle(detailColor)
                .lineLimit(1)
                .truncationMode(.tail)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(Self.age(from: entry.agent.since, to: context.date))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, alignment: .trailing)
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder private var stateIcon: some View {
        switch entry.session.isDisconnected ? AgentActivity.ready : entry.agent.activity {
        case .waiting:
            PulsingDot(color: .orange, size: 7)
        case .working:
            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.blue)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && visibility.isVisible)
        case .done:
            Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.green)
        default:
            Image(systemName: "circle").font(.system(size: 7)).foregroundStyle(.secondary)
        }
    }

    /// What it is waiting for, if it said; else the state in a word.
    private var detail: String {
        if entry.session.isDisconnected { return "已断开" }
        if case .waiting(let message?) = entry.agent.activity { return message }
        return entry.agent.activity.label ?? ""
    }

    private var detailColor: Color {
        if entry.session.isDisconnected { return .secondary }
        switch entry.agent.activity {
        case .waiting: return .orange
        case .working: return .blue
        default: return .secondary
        }
    }

    /// "刚刚", "5 分", "2 时", "3 天": how long the agent has been in this state.
    static func age(from start: Date, to now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(start)))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s / 60) 分" }
        if s < 86400 { return "\(s / 3600) 时" }
        return "\(s / 86400) 天"
    }
}

/// The selected agent's terminal at a glance, with what you need to answer
/// it without leaving the dashboard: a reply field, the keys a prompt takes,
/// and a way to stop it.
private struct AgentPeek: View {
    let entry: AgentEntry
    let open: () -> Void
    @EnvironmentObject private var workspace: Workspace
    @State private var lines: [String] = []
    @State private var reply = ""
    @ObservedObject private var visibility = AppVisibility.shared

    private static let shownLines = 10
    /// What an agent's own prompts are answered with: an option's number,
    /// Return for the highlighted one, Escape to back out.
    private static let quickKeys: [(label: String, keys: String, help: String)] = [
        ("1", "1", "选第 1 项"), ("2", "2", "选第 2 项"), ("3", "3", "选第 3 项"),
        ("↩", "\r", "回车：确认当前选中的那一项"), ("esc", "\u{1b}", "Esc：取消"),
    ]

    private var isWaiting: Bool {
        if entry.session.isDisconnected { return false }
        if case .waiting = entry.agent.activity { return true }
        return false
    }

    /// What decides whether the preview keeps copying the viewport.
    private struct PeekWatch: Equatable {
        var disconnected: Bool
        var activity: AgentActivity
        var visible: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: entry.agent.kind.symbol).foregroundStyle(.secondary)
                Text(entry.agent.kind.name).fontWeight(.medium)
                Text(entry.directory.abbreviatingHome)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer()
                if entry.agent.activity == .working, !entry.session.isDisconnected {
                    Button("停止") { entry.session.interrupt(entry.pane) }
                        .help("停止这一轮（向它发送 Esc）")
                }
                if entry.session.remote == nil, entry.agent.activity == .exited {
                    Button("重新启动") { workspace.restartAgent(entry.session, pane: entry.pane) }
                }
                Button("打开", action: open)
            }
            .font(.callout)

            Text(lines.isEmpty ? " " : lines.joined(separator: "\n"))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(Self.shownLines, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    TextField("回复 \(entry.agent.kind.name)，回车发送", text: $reply)
                        .textFieldStyle(.plain)
                        .onSubmit(send)
                        .disabled(entry.agent.activity == .exited || entry.session.isDisconnected)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                // A prompt with options is answered with a key, not a sentence.
                if isWaiting {
                    ForEach(Self.quickKeys, id: \.label) { key in
                        Button(key.label) { entry.session.press(key.keys, in: entry.pane) }
                            .help(key.help)
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        // One copy on selection. Keep copying only while the agent is working
        // or waiting; an idle viewport does not change, and each copy asks
        // libghostty for the whole screen.
        .task(id: PeekWatch(disconnected: entry.session.isDisconnected, activity: entry.agent.activity, visible: visibility.isVisible)) {
            let busy = visibility.isVisible && !entry.session.isDisconnected && entry.agent.activity.isBusy
            func capture() {
                let next = Self.tail(entry.pane.terminal.visibleText())
                if next != lines { lines = next }
            }
            capture()
            guard busy else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                capture()
            }
        }
    }

    private func send() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        entry.session.send(text, to: entry.pane)
        reply = ""
    }

    /// The last few lines with something on them.
    private static func tail(_ screen: String) -> [String] {
        var all = screen.components(separatedBy: "\n")
        while let last = all.last, last.trimmingCharacters(in: .whitespaces).isEmpty { all.removeLast() }
        return Array(all.suffix(shownLines))
    }
}
