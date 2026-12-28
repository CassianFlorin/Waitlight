import Darwin
import Foundation

/// Single-use, peer-verified Unix-domain broker for `SSH_ASKPASS` passwords.
///
/// Replaces the static `WAITLIGHT_ASKPASS_HOST=<uuid>` Keychain oracle: each
/// SSH invocation gets an ephemeral random token valid only for a specific
/// target host (and short TTL/use count). `Askpass` redeems the token over a
/// `0600` socket owned by the current user, and verifies its parent process
/// is `ssh`.
final class AskpassBroker: @unchecked Sendable {
    static let shared = AskpassBroker()

    static let socketEnv = "WAITLIGHT_ASKPASS_SOCKET"
    static let tokenEnv = "WAITLIGHT_ASKPASS_TOKEN"

    private struct Entry {
        let password: String
        let targetHost: String
        let jumpHost: String?
        let expiresAt: Date
        var remainingUses: Int
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "waitlight.askpass-broker", qos: .userInitiated)
    private var entries: [String: Entry] = [:]
    private var listenFD: Int32 = -1
    private var socketPath: String?
    private var running = false

    private init() {}

    deinit { stop() }

    func issue(
        password: String,
        targetHost: String,
        jumpHost: String?,
        uses: Int = 2,
        ttl: TimeInterval = 120
    ) -> (socket: String, token: String)? {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked()

        guard ensureListeningLocked(), let socketPath else { return nil }
        let token = Self.randomHex(bytes: 24)
        entries[token] = Entry(
            password: password,
            targetHost: targetHost,
            jumpHost: jumpHost,
            expiresAt: Date().addingTimeInterval(ttl),
            remainingUses: max(uses, 1)
        )
        return (socketPath, token)
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        let path = socketPath
        listenFD = -1
        socketPath = nil
        running = false
        entries.removeAll()
        lock.unlock()

        if fd >= 0 { close(fd) }
        if let path { unlink(path) }
    }

    private func pruneLocked() {
        let now = Date()
        entries = entries.filter { $0.value.expiresAt > now && $0.value.remainingUses > 0 }
    }

    private func ensureListeningLocked() -> Bool {
        if listenFD >= 0, socketPath != nil, running { return true }

        let path = "/tmp/wl-ap-\(getpid())-\(Self.randomHex(bytes: 4)).sock"
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<pathBytes.count { raw[i] = pathBytes[i] }
            raw[pathBytes.count] = 0
        }

        let oldMask = umask(0o177)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bound == 0 else {
            close(fd)
            return false
        }
        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(path)
            return false
        }

        listenFD = fd
        socketPath = path
        running = true
        queue.async { [weak self] in self?.acceptLoop(fd: fd) }
        return true
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var client = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let conn = withUnsafeMutablePointer(to: &client) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &len)
                }
            }
            if conn < 0 {
                if errno == EINTR { continue }
                break
            }
            handle(clientFD: conn)
        }
    }

    private func handle(clientFD: Int32) {
        defer { close(clientFD) }
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(clientFD, &euid, &egid) == 0, euid == geteuid() else { return }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < 8192 {
            let n = recv(clientFD, &buf, buf.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buf.prefix(n))
            if data.contains(0x0A), data.filter({ $0 == 0x0A }).count >= 2 { break }
        }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        guard lines.count >= 2 else {
            Self.writeAll(fd: clientFD, "NO\n")
            return
        }
        let token = lines[0]
        let prompt = lines[1]

        guard let password = validateAndConsume(token: token, prompt: prompt) else {
            Self.writeAll(fd: clientFD, "NO\n")
            return
        }
        Self.writeAll(fd: clientFD, "OK\n\(password)\n")
    }

    private func validateAndConsume(token: String, prompt: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked()
        guard var entry = entries[token] else { return nil }
        let lower = prompt.lowercased()
        guard lower.contains("password"), !lower.contains("passphrase") else { return nil }
        if !Self.promptMatchesTarget(prompt: lower, targetHost: entry.targetHost, jumpHost: entry.jumpHost) {
            return nil
        }
        entry.remainingUses -= 1
        if entry.remainingUses <= 0 {
            entries.removeValue(forKey: token)
        } else {
            entries[token] = entry
        }
        return entry.password
    }

    static func promptMatchesTarget(prompt lowerPrompt: String, targetHost: String, jumpHost: String?) -> Bool {
        guard let jumpHost, !jumpHost.isEmpty else { return true }
        let target = targetHost.lowercased()
        // Refuse if the prompt clearly names the jump host (and not the target).
        // Otherwise allow it so ~/.ssh/config aliases that resolve to IPs in
        // OpenSSH prompts still work.
        let jumpHostOnly = jumpHost.lowercased()
            .split(separator: "@").last.map(String.init)?
            .split(separator: ":").first.map(String.init) ?? jumpHost.lowercased()
        if !jumpHostOnly.isEmpty, jumpHostOnly != target, lowerPrompt.contains(jumpHostOnly), !lowerPrompt.contains(target) {
            return false
        }
        return true
    }

    static func redeem(socketPath: String, token: String, prompt: String, verifyParentIsSSH: Bool = true) -> String? {
        if verifyParentIsSSH {
            var pathBuf = [CChar](repeating: 0, count: 4096)
            let len = proc_pidpath(getppid(), &pathBuf, UInt32(pathBuf.count))
            guard len > 0 else { return nil }
            let parentPath = String(cString: pathBuf)
            guard (parentPath as NSString).lastPathComponent == "ssh" else { return nil }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0..<pathBytes.count { raw[i] = pathBytes[i] }
            raw[pathBytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        let safePrompt = prompt.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        writeAll(fd: fd, "\(token)\n\(safePrompt)\n")

        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while reply.count < 8192 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            reply.append(contentsOf: buf.prefix(n))
        }
        let lines = String(decoding: reply, as: UTF8.self).components(separatedBy: "\n")
        guard lines.count >= 2, lines[0] == "OK" else { return nil }
        return lines[1]
    }

    private static func writeAll(fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let n = send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private static func randomHex(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
