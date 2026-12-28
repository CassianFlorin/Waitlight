import Foundation

/// Turns URLs handed to Waitlight by macOS (Finder "Open With",
/// `open -a Waitlight …`, Dock drag-and-drop, or `ssh://` links) into a
/// session action.
enum ExternalOpen {
    enum Action: Equatable {
        case shell(directory: String)
        case command(command: String, title: String, directory: String)
    }

    static func action(for url: URL, fileManager: FileManager = .default) -> Action? {
        if url.scheme?.lowercased() == "ssh" {
            return sshAction(for: url)
        }

        guard url.isFileURL else { return nil }
        let standardized = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDirectory) else {
            return nil
        }

        if isDirectory.boolValue {
            return .shell(directory: standardized.path)
        }

        let parent = standardized.deletingLastPathComponent().path
        if fileManager.isExecutableFile(atPath: standardized.path) {
            return .command(
                command: SSH.quote(standardized.path),
                title: standardized.lastPathComponent,
                directory: parent
            )
        }
        return .shell(directory: parent)
    }

    static func sshAction(for url: URL) -> Action? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "ssh",
              let host = components.host,
              isSafeToken(host, allowAt: false) else {
            return nil
        }

        let user: String?
        if let rawUser = components.user, !rawUser.isEmpty {
            guard isSafeToken(rawUser, allowAt: false) else { return nil }
            user = rawUser
        } else {
            user = nil
        }

        var args = ["ssh"]
        if let port = components.port {
            guard (1...65535).contains(port) else { return nil }
            args += ["-p", String(port)]
        }

        let target = user.map { "\($0)@\(host)" } ?? host
        args += ["--", target]

        return .command(
            command: args.map(SSH.quote).joined(separator: " "),
            title: target,
            directory: NSHomeDirectory()
        )
    }

    private static func isSafeToken(_ value: String, allowAt: Bool) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-") else { return false }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f { return false }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
            if !allowAt && scalar == "@" { return false }
        }
        return true
    }
}
