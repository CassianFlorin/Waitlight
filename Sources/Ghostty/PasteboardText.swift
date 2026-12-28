import AppKit

/// Turns whatever is on a pasteboard into text a terminal can take.
///
/// - Files (copied in Finder, or dragged in) become shell-escaped paths.
/// - Images (screenshots, copied images) are saved as PNG and pasted as a path.
///   Claude Code, Codex & co. pick up image paths typed into their prompt,
///   so this is how you hand an agent a screenshot.
/// - Otherwise plain text.
enum PasteboardText {
    static func read(_ pb: NSPasteboard) -> String? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map { shellEscape($0.path) }.joined(separator: " ")
        }
        if let text = pb.string(forType: .string) {
            return text
        }
        if let path = saveImage(from: pb) {
            return shellEscape(path)
        }
        return nil
    }

    /// What a paste into a server session has to send there first: copied
    /// files, or an image (saved locally as PNG). nil when the pasteboard
    /// holds text, or anything that isn't a plain file (folders stay paths).
    static func filesToUpload(_ pb: NSPasteboard) -> [URL]? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let plain = urls.allSatisfy {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            }
            return plain ? urls : nil
        }
        if pb.string(forType: .string) != nil { return nil }
        return saveImage(from: pb).map { [URL(fileURLWithPath: $0)] }
    }

    /// Writes an image on the pasteboard to ~/Library/Caches/Waitlight/pastes.
    static func saveImage(from pb: NSPasteboard) -> String? {
        let png: Data?
        if let data = pb.data(forType: .png) {
            png = data
        } else if let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff) {
            png = rep.representation(using: .png, properties: [:])
        } else if let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff) {
            png = rep.representation(using: .png, properties: [:])
        } else {
            png = nil
        }
        guard let png else { return nil }

        let dir = AppPaths.cache.appendingPathComponent("pastes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let url = dir.appendingPathComponent("paste-\(fmt.string(from: Date())).png")
        do {
            try png.write(to: url, options: .atomic)
            pruneCache(in: dir)
            return url.path
        } catch {
            NSLog("Waitlight: failed to save pasted image: %@", error.localizedDescription)
            return nil
        }
    }

    private static func pruneCache(in dir: URL, maxAge: TimeInterval = 7 * 86_400, maxFiles: Int = 100) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        let dated = urls.map { url -> (url: URL, date: Date) in
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, d)
        }.sorted { $0.date > $1.date }
        for (idx, item) in dated.enumerated() where idx >= maxFiles || item.date < cutoff {
            try? fm.removeItem(at: item.url)
        }
    }

    /// Shell-escape a path or text fragment. Paths containing newlines or
    /// control characters fall back to POSIX single-quoting so they can't
    /// execute trailing lines when bracketed paste is off.
    static func shellEscape(_ s: String) -> String {
        if s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
            return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let special: Set<Character> = [" ", "\\", "(", ")", "[", "]", "{", "}", "<", ">", "'", "\"",
                                       "`", "!", "#", "$", "&", ";", "|", "*", "?", "\t", "~"]
        var out = ""
        for c in s {
            if special.contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }
}
