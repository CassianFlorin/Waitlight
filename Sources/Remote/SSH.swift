import AppKit
import Security

/// Builds ssh invocations for a RemoteHost.
enum SSH {
    /// Single-quote for a POSIX shell and strip ASCII control characters
    /// (which could otherwise be interpreted by a local PTY line discipline).
    static func quote(_ s: String) -> String {
        let clean = String(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f })
        if !clean.isEmpty, clean.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || "@%+:.,/-_".contains($0) }) {
            return clean
        }
        return "'" + clean.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Shell-style tokenizer for user-supplied extra ssh arguments.
    static func splitArguments(_ raw: String) -> [String] {
        var args: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaping = false
        for ch in raw {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaping = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if (ch == " " || ch == "\t") && !inSingle && !inDouble {
                if !current.isEmpty { args.append(current); current = "" }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { args.append(current) }
        return args
    }

    /// tmux/zellij-safe session name. The default, "agentdeck", dates from when
    /// the app had that name; it stays so sessions already running on servers
    /// are reattached.
    static func sessionName(_ s: String) -> String {
        let cleaned = s.lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" }
        let name = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return name.isEmpty ? "agentdeck" : String(name.prefix(40))
    }

    /// Arguments common to interactive and background use (no destination).
    static func options(for host: RemoteHost, interactive: Bool) -> [String] {
        var a: [String] = []
        if let port = host.port, port != 22 { a += ["-p", String(port)] }
        if let user = host.user, !user.isEmpty { a += ["-l", user] }
        if host.auth == .key, let key = host.identityFile, !key.isEmpty {
            a += ["-i", (key as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"]
        }
        if host.auth == .password {
            a += ["-o", "PreferredAuthentications=password,keyboard-interactive"]
        }
        if let jump = host.jumpHost, !jump.isEmpty { a += ["-J", jump] }
        // Notice dead connections instead of hanging forever.
        a += ["-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3"]
        if interactive { a.append("-t") }
        if let extra = host.extraArguments, !extra.isEmpty {
            a += splitArguments(extra)
        }
        return a
    }

    /// The command run on the server for an interactive session, in
    /// `directory` (else the host's folder). With `startLine`, a new session
    /// starts by running it, as if typed: a task's agent. Only tmux can be
    /// handed one; elsewhere the line runs in a plain shell that won't
    /// survive a disconnect.
    static func remoteCommand(for host: RemoteHost, sessionName: String?,
                              directory: String? = nil, startLine: String? = nil) -> String? {
        let dir = directory ?? host.remoteDirectory
        let cd = dir.flatMap { $0.isEmpty ? nil : "cd \(RemoteGit.shellPath($0)) 2>/dev/null; " } ?? ""
        let name = quote(sessionName ?? "agentdeck")
        if let startLine {
            // A login, interactive shell: the agent is on the PATH it is on when you type it.
            let plain = "\"$SHELL\" -lic \(quote(startLine)); exec \"$SHELL\" -l"
            let note = "echo '[Waitlight] 服务器上没有 tmux，这个任务断线后无法恢复。'; "
            switch host.persistence {
            case .tmux, .auto:
                // Typed into the session's own shell, so its rc files are read first.
                let target = quote("=" + (sessionName ?? "agentdeck") + ":")
                let start = "tmux has-session -t \(quote("=" + (sessionName ?? "agentdeck"))) 2>/dev/null || "
                    + "{ tmux new-session -d -s \(name) && tmux send-keys -t \(target) -l \(quote(startLine)) "
                    + "&& tmux send-keys -t \(target) Enter; }; "
                return cd + "if command -v tmux >/dev/null 2>&1; then \(start)exec \(tmuxAttach(name)); "
                    + "else \(note)\(plain); fi"
            case .zellij:
                return cd + "echo '[Waitlight] zellij 不能代为开始任务，这个任务用普通 shell，断线后无法恢复。'; " + plain
            case .none:
                return cd + plain
            }
        }
        switch host.persistence {
        case .tmux:
            // Fall back to a plain shell if tmux isn't installed, and say so.
            return cd + "if command -v tmux >/dev/null 2>&1; then exec \(tmuxAttach(name)); "
                + "else echo '[Waitlight] 服务器上没有 tmux，断线后无法恢复。'; exec \"$SHELL\" -l; fi"
        case .zellij:
            return cd + "if command -v zellij >/dev/null 2>&1; then exec zellij attach -c \(name); "
                + "else echo '[Waitlight] 服务器上没有 zellij，断线后无法恢复。'; exec \"$SHELL\" -l; fi"
        case .auto:
            // Whatever the server has; silently a plain shell if neither.
            return cd + "if command -v tmux >/dev/null 2>&1; then exec \(tmuxAttach(name)); "
                + "elif command -v zellij >/dev/null 2>&1; then exec zellij attach -c \(name); "
                + "else exec \"$SHELL\" -l; fi"
        case .none:
            return cd.isEmpty ? nil : cd + "exec \"$SHELL\" -l"
        }
    }

    /// Attach (or create) a tmux session with mouse mode on for that session.
    /// With tmux's default `mouse off` it sits on the alternate screen and the
    /// terminal turns the scroll wheel into ↑/↓, so scrolling walks the shell
    /// history instead of the output. `-q` keeps very old tmux quiet.
    private static func tmuxAttach(_ name: String) -> String {
        "tmux new-session -A -s \(name) \\; set-option -q mouse on"
    }

    /// The full line typed into the local shell to connect.
    static func commandLine(for host: RemoteHost, sessionName: String?,
                            directory: String? = nil, startLine: String? = nil,
                            preview: Bool = false) -> String {
        commandLine(for: host, remoteCommand: remoteCommand(for: host, sessionName: sessionName,
                                                             directory: directory, startLine: startLine),
                    preview: preview)
    }

    /// Same, running `remoteCommand` (nil = the login shell) on the server.
    static func commandLine(for host: RemoteHost, remoteCommand: String?, preview: Bool = false) -> String {
        var env = ["TERM=\(quote(host.term.isEmpty ? "xterm-256color" : host.term))"]
        if host.auth == .password, let exe = Bundle.main.executablePath {
            if preview {
                env += ["SSH_ASKPASS=\(quote(exe))", "SSH_ASKPASS_REQUIRE=force", "\(Askpass.modeEnv)=1"]
            } else if let pw = HostKeychain.password(for: host.id),
                      let ticket = AskpassBroker.shared.issue(password: pw, targetHost: host.host, jumpHost: host.jumpHost, uses: 2, ttl: 120) {
                env += ["SSH_ASKPASS=\(quote(exe))", "SSH_ASKPASS_REQUIRE=force", "\(Askpass.modeEnv)=1",
                        "\(AskpassBroker.socketEnv)=\(quote(ticket.socket))",
                        "\(AskpassBroker.tokenEnv)=\(quote(ticket.token))"]
            } else {
                env += ["SSH_ASKPASS=\(quote(exe))", "SSH_ASKPASS_REQUIRE=force", "\(Askpass.modeEnv)=1"]
            }
        }
        // `command` skips shell-integration's ssh wrapper (ghostty +ssh), so the
        // host's own TERM setting is what the server sees.
        #if DEBUG
        if isFaked { return "sh -c " + quote(remoteCommand ?? "exec \"$SHELL\" -l") }
        #endif
        var parts = env + ["command", "ssh"] + options(for: host, interactive: true).map(quote) + ["--", quote(host.host)]
        // Wrap POSIX remote scripts in `sh -c` so fish/tcsh login shells still work.
        if let remoteCommand { parts.append(quote("sh -c " + quote(remoteCommand))) }
        return parts.joined(separator: " ") + "; printf " + quote(terminalReset)
    }

    /// Printed by the local shell once ssh exits. When the connection drops,
    /// whatever ran on the server (tmux, an agent, vim) never gets to undo the
    /// modes it turned on, and clicks and keys then arrive at the local prompt
    /// as `0;19;32M0;5u`. Turns off mouse reporting (9, 1000-1003, 1005/1006,
    /// 1015/1016), focus events (1004) and application cursor keys (1), shows
    /// the cursor, resets modifyOtherKeys, leaves a stuck alternate screen
    /// (1047, not 1049: that would also restore a stale saved cursor) and
    /// clears the kitty keyboard stacks of both screens.
    static let terminalReset =
        #"\033[?9;1000;1002;1003;1004;1005;1006;1015;1016;1l\033[?25h\033[>4m\033[<99u\033[?1047l\033[<99u"#

    #if DEBUG
    /// Test instances only (WAITLIGHT_FAKE_SSH=1): every server is this Mac,
    /// its commands run in a local sh, so server features can be tried
    /// without a server. Never set for the instance you use.
    static let isFaked = ProcessInfo.processInfo.environment["WAITLIGHT_FAKE_SSH"] == "1"
    #endif

    // MARK: Background probes

    struct ProbeResult {
        var ok: Bool
        var output: String
    }

    /// Run a non-interactive command on the host (connection test, listing sessions).
    /// With `input`, that file is the command's stdin.
    static func run(_ host: RemoteHost, command: String, timeout: TimeInterval = 15,
                    verbose: Bool = false, input: URL? = nil,
                    passwordOverride: String? = nil) async -> ProbeResult {
        await withCheckedContinuation { cont in
            let p = backgroundProcess(host, command: command, verbose: verbose, passwordOverride: passwordOverride)
            let openedInput: FileHandle?
            if let input {
                guard let fh = try? FileHandle(forReadingFrom: input) else {
                    cont.resume(returning: ProbeResult(ok: false, output: "读不了 \(input.path)"))
                    return
                }
                openedInput = fh
                p.standardInput = fh
            } else {
                openedInput = nil
                p.standardInput = FileHandle.nullDevice
            }
            let inputHandle = openedInput
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe

            // Drain stdout+stderr concurrently to avoid deadlocking on the 64 KB pipe buffer.
            final class State: @unchecked Sendable {
                private let lock = NSLock()
                private var data = Data()
                private var exited = false
                private var eof = false
                private var status: Int32 = -1
                private var resumed = false
                var timeoutWork: DispatchWorkItem?
                func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
                func markEOF() -> (Bool, Int32, Data) {
                    lock.lock(); defer { lock.unlock() }
                    eof = true
                    if exited && !resumed { resumed = true; return (true, status, data) }
                    return (false, 0, Data())
                }
                func markExited(_ code: Int32) -> (Bool, Int32, Data) {
                    lock.lock(); defer { lock.unlock() }
                    exited = true; status = code
                    if eof && !resumed { resumed = true; return (true, status, data) }
                    return (false, 0, Data())
                }
                func claimFailure() -> Bool {
                    lock.lock(); defer { lock.unlock() }
                    if resumed { return false }
                    resumed = true
                    return true
                }
            }
            let state = State()
            let readHandle = pipe.fileHandleForReading
            let finish: @Sendable (ProbeResult) -> Void = { r in
                state.timeoutWork?.cancel()
                state.timeoutWork = nil
                readHandle.readabilityHandler = nil
                try? inputHandle?.close()
                cont.resume(returning: r)
            }
            readHandle.readabilityHandler = { h in
                let chunk = h.availableData
                if chunk.isEmpty {
                    h.readabilityHandler = nil
                    let (ready, code, data) = state.markEOF()
                    if ready { finish(ProbeResult(ok: code == 0, output: String(decoding: data, as: UTF8.self))) }
                } else {
                    state.append(chunk)
                }
            }
            p.terminationHandler = { proc in
                state.timeoutWork?.cancel()
                let (ready, code, data) = state.markExited(proc.terminationStatus)
                if ready { finish(ProbeResult(ok: code == 0, output: String(decoding: data, as: UTF8.self))) }
            }
            do { try p.run() } catch {
                if state.claimFailure() { finish(ProbeResult(ok: false, output: error.localizedDescription)) }
                return
            }
            let work = DispatchWorkItem {
                if p.isRunning {
                    let pid = p.processIdentifier
                    p.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                        if p.isRunning { kill(pid, SIGKILL) }
                    }
                }
                if state.claimFailure() { finish(ProbeResult(ok: false, output: "超时（\(Int(timeout)) 秒）")) }
            }
            state.timeoutWork = work
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: work)
        }
    }

    /// Copy a local file to the server, into ~/.cache/waitlight/pastes, and
    /// return its path there. This is how a screenshot or a file pasted into
    /// a server session reaches the server: a path on this Mac means nothing
    /// to it.
    static func upload(_ file: URL, to host: RemoteHost) async -> Result<String, ProbeError> {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let base = String(file.lastPathComponent.map { $0.isLetter || $0.isNumber || ".-_".contains($0) ? $0 : "_" })
        let name = base.hasPrefix("paste-") ? base : "\(fmt.string(from: Date()))-\(base)"
        let script = "umask 077; d=\"$HOME/.cache/waitlight/pastes\"; mkdir -p \"$d\" && cat > \"$d\"/\(quote(name)) "
            + "&& printf '@path %s\\n' \"$d\"/\(quote(name))"
        // Through sh: the login shell may be fish, where `d=…` is no assignment.
        let r = await run(host, command: "sh -c " + quote(script), timeout: 60, input: file)
        let path = r.output.components(separatedBy: .newlines)
            .last { $0.hasPrefix("@path ") }.map { String($0.dropFirst(6)) }
        guard r.ok, let path, !path.isEmpty else {
            let message = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(ProbeError(message: message.isEmpty ? "上传失败" : message))
        }
        return .success(path)
    }

    /// A non-interactive ssh to `host` running `command`, not yet started.
    /// Never prompts in a terminal: passwords come from the Keychain through
    /// SSH_ASKPASS, everything else runs in BatchMode.
    static func backgroundProcess(_ host: RemoteHost, command: String, verbose: Bool = false,
                                  passwordOverride: String? = nil) -> Process {
        let p = Process()
        #if DEBUG
        if isFaked {
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command]
            return p
        }
        #endif
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = options(for: host, interactive: false)
        args += ["-o", "ConnectTimeout=8"]
        if verbose { args.append("-v") }
        var env = ProcessInfo.processInfo.environment
        if host.auth == .password, let exe = Bundle.main.executablePath {
            args += ["-o", "NumberOfPasswordPrompts=1"]
            env["SSH_ASKPASS"] = exe
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env[Askpass.modeEnv] = "1"
            if let pw = passwordOverride ?? HostKeychain.password(for: host.id),
               let ticket = AskpassBroker.shared.issue(password: pw, targetHost: host.host, jumpHost: host.jumpHost, uses: 1, ttl: 30) {
                env[AskpassBroker.socketEnv] = ticket.socket
                env[AskpassBroker.tokenEnv] = ticket.token
            }
        } else {
            // Never hang on a prompt nobody can see.
            args += ["-o", "BatchMode=yes"]
        }
        args += ["--", host.host, command]
        p.arguments = args
        p.environment = env
        return p
    }

    struct ServerInfo {
        var system: String
        var hasTmux: Bool
        var hasZellij: Bool
        var sessions: [String]
        /// "tmux 3.3a", "zellij 0.40.1" when the server says.
        var tmuxVersion: String?
        var zellijVersion: String?

        /// Which multiplexer a host with this setting ends up using here.
        func multiplexer(for p: RemoteHost.Persistence) -> String? {
            switch p {
            case .tmux: return hasTmux ? "tmux" : nil
            case .zellij: return hasZellij ? "zellij" : nil
            case .auto: return hasTmux ? "tmux" : (hasZellij ? "zellij" : nil)
            case .none: return nil
            }
        }
    }

    /// One round trip: OS, which multiplexers exist, and their sessions.
    static func inspect(_ host: RemoteHost, passwordOverride: String? = nil) async -> Result<ServerInfo, ProbeError> {
        let script = """
        echo "@sys $(uname -sr 2>/dev/null)"; \
        echo "@os $(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"; \
        command -v tmux >/dev/null 2>&1 && echo "@tmux $(tmux -V 2>/dev/null)" && tmux ls -F '@t #S' 2>/dev/null; \
        command -v zellij >/dev/null 2>&1 && echo "@zellij $(zellij --version 2>/dev/null)" && zellij ls -n -s 2>/dev/null | sed 's/^/@z /'; \
        true
        """
        let r = await run(host, command: "sh -c " + quote(script), passwordOverride: passwordOverride)
        guard r.ok else {
            var message = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hint = await diagnose(host, failure: message, passwordOverride: passwordOverride) {
                message += "\n\n" + hint
            }
            return .failure(ProbeError(message: message))
        }
        var info = ServerInfo(system: "", hasTmux: false, hasZellij: false, sessions: [])
        var tmuxSessions: [String] = [], zellijSessions: [String] = []
        var osName = ""
        func rest(_ line: String, _ tag: String) -> String? {
            let v = line.dropFirst(tag.count).trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        func cleanSession(_ s: String) -> String? {
            let cleaned = String(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f })
            return cleaned.isEmpty ? nil : cleaned
        }
        for line in r.output.components(separatedBy: .newlines) {
            if line.hasPrefix("@sys ") { info.system = String(line.dropFirst(5)) }
            else if line.hasPrefix("@os") { osName = rest(line, "@os") ?? "" }
            else if line.hasPrefix("@tmux") { info.hasTmux = true; info.tmuxVersion = rest(line, "@tmux") }
            else if line.hasPrefix("@zellij") { info.hasZellij = true; info.zellijVersion = rest(line, "@zellij") }
            else if line.hasPrefix("@t "), let s = cleanSession(String(line.dropFirst(3))) { tmuxSessions.append(s) }
            else if line.hasPrefix("@z "), let s = cleanSession(String(line.dropFirst(3))) { zellijSessions.append(s) }
        }
        // "Ubuntu 22.04.4 LTS" reads better than "Linux 5.15.0-…".
        if !osName.isEmpty { info.system = osName }
        // Sessions of the multiplexer this host will actually use.
        switch host.persistence {
        case .tmux: info.sessions = tmuxSessions
        case .zellij: info.sessions = zellijSessions
        case .auto: info.sessions = info.hasTmux ? tmuxSessions : zellijSessions
        case .none: info.sessions = []
        }
        return .success(info)
    }

    /// "Connection closed" during key exchange is opaque; look at what the
    /// other end actually sent. A proxy/TUN in the path often answers port 22
    /// with an HTTP error instead of an SSH banner.
    private static func diagnose(_ host: RemoteHost, failure: String,
                                 passwordOverride: String? = nil) async -> String? {
        guard failure.contains("Connection closed") || failure.contains("kex_exchange_identification") else { return nil }
        let v = await run(host, command: "true", timeout: 12, verbose: true, passwordOverride: passwordOverride)
        // e.g. "debug1: kex_exchange_identification: banner line 0: HTTP/1.1 403 Forbidden"
        // ssh -v output uses \r\n, which Swift treats as one Character.
        let banner = v.output.components(separatedBy: .newlines).compactMap { line -> String? in
            guard let r = line.range(of: #"banner line \d+: "#, options: .regularExpression) else { return nil }
            return String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard let status = banner.first, status.hasPrefix("HTTP/") else { return nil }
        return "对方返回的不是 SSH，而是 HTTP 响应（\(status)）：这条连接被代理拦下了，没有到达服务器。"
            + "常见原因是 Clash 等代理把它交给了代理节点，而节点不放行 22 端口。"
            + "可以给这台服务器加直连规则（如 IP-CIDR,<IP>/32,DIRECT），换一个放行 SSH 的节点，"
            + "或让 sshd 监听代理放行的端口。"
    }

    struct ProbeError: Error {
        var message: String
    }
}

/// Passwords for hosts, in the login Keychain.
enum HostKeychain {
    /// Named after the bundle id (see AppPaths), so passwords saved before the rename still work.
    private static let service = "\(AppPaths.bundleID).ssh"

    static func password(for id: UUID) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: id.uuidString,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasPassword(for id: UUID) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: id.uuidString]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    static func setPassword(_ password: String, for id: UUID, label: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: id.uuidString]
        let attrs: [String: Any] = [kSecValueData as String: Data(password.utf8),
                                    kSecAttrLabel as String: "Waitlight SSH: \(label)"]
        var status = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            for (k, v) in attrs { add[k] = v }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            NSLog("Waitlight: Keychain setPassword failed with OSStatus %d", status)
        }
    }

    static func deletePassword(for id: UUID) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: id.uuidString]
        SecItemDelete(q as CFDictionary)
    }
}

/// When ssh runs Waitlight as SSH_ASKPASS, we answer its prompt and exit
/// without ever starting the UI.
///
/// - Password prompts are answered from the Keychain.
/// - Anything else (host-key confirmation, key passphrase, OTP) gets a small
///   native dialog, so first connections and 2FA still work.
enum Askpass {
    static let modeEnv = "WAITLIGHT_ASKPASS"

    /// Call first thing at launch.
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard env[modeEnv] == "1", env["SSH_ASKPASS"] != nil else { return }
        let socket = env[AskpassBroker.socketEnv]
        let token = env[AskpassBroker.tokenEnv]
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let lower = prompt.lowercased()

        if let socket, let token,
           lower.contains("password"), !lower.contains("passphrase"),
           let pw = AskpassBroker.redeem(socketPath: socket, token: token, prompt: prompt) {
            FileHandle.standardOutput.write(Data((pw + "\n").utf8))
            exit(0)
        }

        // Fall back to asking the user.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "SSH"
        alert.informativeText = prompt
        let secret = lower.contains("password") || lower.contains("passphrase")
            || lower.contains("verification") || lower.contains("code")
        let field: NSTextField = secret ? NSSecureTextField() : NSTextField()
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        if lower.contains("yes/no") { field.stringValue = "yes" }
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
        FileHandle.standardOutput.write(Data((field.stringValue + "\n").utf8))
        exit(0)
    }
}
