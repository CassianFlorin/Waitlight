import Foundation

/// A task's own checkout: a git worktree on a branch of its own, so agents
/// working in parallel never touch each other's files or your main checkout.
struct WorktreeRef: Codable, Equatable {
    /// The main checkout the worktree belongs to.
    var repo: String
    /// The worktree's folder.
    var path: String
    var branch: String
    /// What the branch started from; changes are counted against it.
    var base: String
    /// The server it is on (see `RemoteGit`); nil on this Mac.
    var hostID: UUID?
}

/// A folder's branch and what changed in it, at a glance.
struct GitSnapshot: Equatable {
    var branch: String
    var files = 0
    var added = 0
    var removed = 0

    var hasChanges: Bool { files > 0 }
}

/// The few git commands Waitlight runs. All of them block: call off the main thread.
enum Git {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// A git that won't pop up the Command Line Tools installer when it is
    /// missing: /usr/bin/git is only a shim that asks to install them.
    static let executable: String? = {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where fm.isExecutableFile(atPath: path) {
            return path
        }
        let developerGits = ["/Library/Developer/CommandLineTools/usr/bin/git",
                             "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]
        return developerGits.contains(where: fm.isExecutableFile(atPath:)) ? "/usr/bin/git" : nil
    }()

    /// Run git in `dir`; its output, trimmed, if it succeeded.
    @discardableResult
    static func run(_ args: [String], in dir: String) throws -> String {
        guard let exe = executable else {
            throw Failure(message: "找不到 git。装上 Xcode 命令行工具（xcode-select --install）或 Homebrew 的 git 后再试。")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-C", dir] + args
        p.standardInput = FileHandle.nullDevice
        p.environment = environment
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: message.isEmpty ? "git \(args.first ?? "") 失败（\(p.terminationStatus)）" : message)
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The top of the checkout `dir` is in, or nil outside a repository.
    static func checkoutRoot(of dir: String) -> String? {
        try? run(["rev-parse", "--show-toplevel"], in: dir)
    }

    /// The branch checked out in `dir`; a short commit id when detached.
    static func branch(in dir: String) -> String? {
        guard let name = try? run(["rev-parse", "--abbrev-ref", "HEAD"], in: dir) else { return nil }
        if name != "HEAD" { return name }
        return try? run(["rev-parse", "--short", "HEAD"], in: dir)
    }

    /// The main checkout of the repository `dir` is in, even when `dir` is
    /// itself a linked worktree, so new worktrees sit next to the real repo.
    static func mainCheckout(of dir: String) -> String? {
        guard let top = checkoutRoot(of: dir) else { return nil }
        guard let common = try? run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: dir),
              (common as NSString).lastPathComponent == ".git" else { return top }
        return (common as NSString).deletingLastPathComponent
    }

    /// Branch, files changed, lines added and removed in `dir`. With `base`,
    /// counted from where the branch left it, so the agent's commits count
    /// too; else against HEAD. New files count in full.
    /// One process: several `git` invocations were most of the cost when every
    /// session refreshed on coming back to Waitlight.
    static func snapshot(of dir: String, base: String?) -> GitSnapshot? {
        guard let exe = executable else { return nil }
        guard let text = runShell(snapshotScript(git: exe, dir: dir, base: base)) else { return nil }
        return parseSnapshot(text, dir: dir)
    }

    /// Record separator between the branch header, numstat, untracked paths
    /// and the toplevel. It does not occur in a path or a diff line.
    private static let sectionMark = "\u{1e}"

    private static func snapshotScript(git: String, dir: String, base: String?) -> String {
        let g = SSH.quote(git)
        let d = SSH.quote(dir)
        let baseStep: String
        if let base {
            baseStep = """
            fork=$(\(g) -C \(d) merge-base \(SSH.quote(base)) HEAD 2>/dev/null)
            if [ -n "$fork" ]; then from=$fork; fi
            """
        } else {
            baseStep = ":"
        }
        // No `set -e`: `git diff` exits 1 when there are changes.
        return """
        branch=$(\(g) -C \(d) rev-parse --abbrev-ref HEAD 2>/dev/null) || exit 2
        printf '@branch %s\\n' "$branch"
        if [ "$branch" = HEAD ]; then
          printf '@short %s\\n' "$(\(g) -C \(d) rev-parse --short HEAD 2>/dev/null)"
        fi
        from=HEAD
        \(baseStep)
        printf '\(sectionMark)numstat\\n'
        \(g) -C \(d) diff --numstat --no-renames "$from" 2>/dev/null
        top=$(\(g) -C \(d) rev-parse --show-toplevel 2>/dev/null)
        printf '\(sectionMark)top\\n%s\\n' "$top"
        printf '\(sectionMark)files\\n'
        \(g) -C "${top:-\(d)}" -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null
        exit 0
        """
    }

    private static func parseSnapshot(_ text: String, dir: String) -> GitSnapshot? {
        let parts = text.components(separatedBy: sectionMark)
        guard let head = parts.first else { return nil }
        guard var name = headerField("@branch ", in: head), !name.isEmpty else { return nil }
        if name == "HEAD" {
            guard let short = headerField("@short ", in: head), !short.isEmpty else { return nil }
            name = short
        }
        var snap = GitSnapshot(branch: name)
        let numstat = section(parts, label: "numstat")
        for line in numstat.split(separator: "\n") {
            let cols = line.split(separator: "\t", maxSplits: 2)
            guard cols.count == 3 else { continue }
            snap.files += 1
            snap.added += Int(cols[0]) ?? 0     // "-" for binary files
            snap.removed += Int(cols[1]) ?? 0
        }
        let listed = section(parts, label: "files")
        let top = section(parts, label: "top").trimmingCharacters(in: .whitespacesAndNewlines)
        let root = top.isEmpty ? dir : top
        for path in listed.split(separator: "\n").prefix(500) {
            snap.files += 1
            snap.added += lineCount(of: (root as NSString).appendingPathComponent(String(path)))
        }
        return snap
    }

    private static func headerField(_ prefix: String, in head: String) -> String? {
        for line in head.split(separator: "\n") where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count))
        }
        return nil
    }

    private static func section(_ parts: [String], label: String) -> String {
        let prefix = label + "\n"
        guard let part = parts.first(where: { $0.hasPrefix(prefix) }) else { return "" }
        return String(part.dropFirst(prefix.count))
    }

    /// stdout of a shell script, nil if it did not exit 0. Same git env as `run`.
    private static func runShell(_ script: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.standardInput = FileHandle.nullDevice
        p.environment = environment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Looking must never take index.lock from under an agent that is committing.
    private static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        return env
    }

    private static let lineCacheLock = NSLock()
    /// path → (mtime, size, line count). A second refresh of an unchanged
    /// untracked file does not read it again. Process-local.
    private static var lineCache: [String: (mtime: TimeInterval, size: Int64, lines: Int)] = [:]

    private static func lineCount(of path: String) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        lineCacheLock.lock()
        if lineCache.count > 2000 { lineCache.removeAll(keepingCapacity: true) }
        if let hit = lineCache[path], hit.mtime == mtime, hit.size == size {
            lineCacheLock.unlock()
            return hit.lines
        }
        lineCacheLock.unlock()
        let lines = uncachedLineCount(of: path)
        lineCacheLock.lock()
        lineCache[path] = (mtime, size, lines)
        lineCacheLock.unlock()
        return lines
    }

    private static func uncachedLineCount(of path: String) -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              (attrs[.size] as? Int ?? 0) < 1_000_000,
              let data = FileManager.default.contents(atPath: path),
              !data.contains(0) else { return 0 }   // binary
        let newlines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return data.last == 0x0A || data.isEmpty ? newlines : newlines + 1
    }

    // MARK: Worktrees

    /// A branch name for a task: its Latin words, else the time.
    static func branchName(for task: String, now: Date = Date()) -> String {
        var words: [String] = []
        var word = ""
        for scalar in task.lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                word.unicodeScalars.append(scalar)
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        var slug = ""
        for w in words {
            let next = slug.isEmpty ? w : slug + "-" + w
            if next.count > 32 { break }
            slug = next
        }
        if slug.isEmpty {
            let f = DateFormatter()
            f.dateFormat = "MMdd-HHmm"
            slug = "task-" + f.string(from: now)
        }
        return "wl/" + slug
    }

    /// The worktree folder for a branch: `wl/fix-tax` → `fix-tax`.
    static func folderName(for branch: String) -> String {
        (branch.hasPrefix("wl/") ? String(branch.dropFirst(3)) : branch).replacingOccurrences(of: "/", with: "-")
    }

    /// Whether `name` can be a branch.
    static func isValidBranchName(_ name: String, in dir: String) -> Bool {
        (try? run(["check-ref-format", "--branch", name], in: dir)) != nil
    }

    /// Make a worktree of the repository `dir` is in, on a new branch from
    /// what `dir` has checked out. It goes in `<repo>.worktrees/` next to the
    /// main checkout. If the branch or folder is taken, a number is added.
    /// Gitignored files the agent will likely need (`.env`…) are copied in
    /// from the main checkout, see `WorktreeInclude`; the note says what was.
    static func addWorktree(from dir: String, branch wanted: String) throws -> (worktree: WorktreeRef, note: String?) {
        guard let top = checkoutRoot(of: dir), let repo = mainCheckout(of: dir) else {
            throw Failure(message: "“\((dir as NSString).lastPathComponent)”不在 git 仓库里，没法建 worktree。")
        }
        guard isValidBranchName(wanted, in: top) else {
            throw Failure(message: "“\(wanted)”不能用作分支名。")
        }
        let base = branch(in: top) ?? "HEAD"
        let container = repo + ".worktrees"
        let fm = FileManager.default

        var branch = wanted
        var path = ""
        for n in 1...99 {
            branch = n == 1 ? wanted : "\(wanted)-\(n)"
            path = (container as NSString).appendingPathComponent(folderName(for: branch))
            let taken = (try? run(["rev-parse", "--verify", "--quiet", "refs/heads/" + branch], in: top)) != nil
            if !taken && !fm.fileExists(atPath: path) { break }
        }
        try fm.createDirectory(atPath: container, withIntermediateDirectories: true)
        try run(["worktree", "add", "-b", branch, path, base], in: top)

        let note = WorktreeInclude.apply(from: repo, to: path)
        return (WorktreeRef(repo: repo, path: path, branch: branch, base: base), note)
    }

    /// Whether the worktree has changes that removing it would lose.
    static func hasUncommittedChanges(_ worktree: WorktreeRef) -> Bool {
        guard let status = try? run(["status", "--porcelain"], in: worktree.path) else { return false }
        return !status.isEmpty
    }

    /// Remove the worktree's folder. Its branch stays, with every commit on it.
    static func removeWorktree(_ worktree: WorktreeRef, force: Bool) throws {
        var args = ["worktree", "remove"]
        if force { args.append("--force") }
        args.append(worktree.path)
        try run(args, in: worktree.repo)
    }
}
