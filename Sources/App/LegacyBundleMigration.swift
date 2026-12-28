import AppKit
import CoreServices

/// Finishes migrating installs from the app's former name (`AgentDeck.app`).
///
/// Sparkle 2.x is built with `SPARKLE_NORMALIZE_INSTALLED_APPLICATION_NAME = 0`
/// by default, so in-place updates overwrite the contents of `AgentDeck.app`
/// without renaming the `.app` directory. On macOS, when the filename on disk
/// differs from `CFBundleDisplayName`, Finder and the Dock ignore the bundle's
/// display name and show the filename instead; pinned Dock tiles also cache
/// `file-label` and the old bundle URL.
///
/// Run once at startup before Ghostty, Workspace, or Sparkle initialize.
enum LegacyBundleMigration {
    static let legacyAppName = "AgentDeck.app"
    static let currentAppName = "Waitlight.app"
    static let legacyDisplayName = "AgentDeck"
    static let currentDisplayName = "Waitlight"

    private static let relaunchGuardEnv = "WAITLIGHT_DID_RENAME"
    private static let dockDomain = "com.apple.dock" as CFString
    private static let dockBundleID = "com.apple.dock"

    static func runIfNeeded() {
        // Never touch isolated test instances or builds with a different bundle id.
        guard AppPaths.override == nil,
              Bundle.main.bundleIdentifier == AppPaths.bundleID else {
            return
        }

        let bundleURL = Bundle.main.bundleURL.standardizedFileURL

        // Branch A: still running from `.../AgentDeck.app`.
        if ProcessInfo.processInfo.environment[relaunchGuardEnv] == nil,
           let targetURL = legacyRenameTarget(for: bundleURL) {
            let fm = FileManager.default
            do {
                try fm.moveItem(at: bundleURL, to: targetURL)
            } catch {
                NSLog("Waitlight: failed to rename %@ to %@: %@",
                      bundleURL.path, targetURL.path, error.localizedDescription)
                return
            }

            LSRegisterURL(targetURL as CFURL, true)
            updateDockTilesIfNeeded(for: targetURL)

            if relaunch(at: targetURL) {
                exit(0)
            }

            NSLog("Waitlight: failed to relaunch from %@; rolling back rename", targetURL.path)
            try? fm.moveItem(at: targetURL, to: bundleURL)
            return
        }

        // Branch B: already running from an installed `Waitlight.app` whose
        // pinned or recent Dock tile may still be cached as "AgentDeck".
        if isInstalledCurrentBundle(bundleURL) {
            updateDockTilesIfNeeded(for: bundleURL)
        }
    }

    static func legacyRenameTarget(
        for bundleURL: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.lastPathComponent.caseInsensitiveCompare(legacyAppName) == .orderedSame else {
            return nil
        }
        guard !standardized.path.contains("/AppTranslocation/") else {
            return nil
        }
        let isReadOnly = (try? standardized.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
        guard !isReadOnly else {
            return nil
        }

        let parent = standardized.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parent.path) else {
            return nil
        }

        let target = parent.appendingPathComponent(currentAppName, isDirectory: true)
        guard !fileManager.fileExists(atPath: target.path) else {
            return nil
        }
        return target
    }

    static func isInstalledCurrentBundle(
        _ bundleURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.lastPathComponent.caseInsensitiveCompare(currentAppName) == .orderedSame else {
            return false
        }

        let parentPath = standardized.deletingLastPathComponent().path
        let userAppsPath = homeDirectory.appendingPathComponent("Applications").standardizedFileURL.path
        return parentPath == "/Applications" || parentPath == userAppsPath
    }

    static func isLegacyDockURL(_ urlString: String) -> Bool {
        let trimmed = urlString.hasSuffix("/") ? String(urlString.dropLast()) : urlString
        if let url = URL(string: trimmed), url.isFileURL {
            return url.lastPathComponent.caseInsensitiveCompare(legacyAppName) == .orderedSame
        }
        return (trimmed as NSString).lastPathComponent.caseInsensitiveCompare(legacyAppName) == .orderedSame
    }

    static func rewrittenDockTiles(
        _ tiles: [[String: Any]],
        targetURL: URL,
        bookmark: Data?
    ) -> (tiles: [[String: Any]], changed: Bool) {
        let dirURL = URL(fileURLWithPath: targetURL.standardizedFileURL.path, isDirectory: true)
        var updated = tiles
        var changed = false

        for index in updated.indices {
            guard var tileData = updated[index]["tile-data"] as? [String: Any] else {
                continue
            }

            let bundleID = tileData["bundle-identifier"] as? String
            let currentLabel = tileData["file-label"] as? String
            var fileData = tileData["file-data"] as? [String: Any] ?? [:]
            let currentURLString = fileData["_CFURLString"] as? String

            let matchesApp: Bool
            if let bundleID {
                matchesApp = bundleID == AppPaths.bundleID
            } else {
                matchesApp = currentURLString.map(isLegacyDockURL) ?? false
            }

            let labelNeedsUpdate = currentLabel?.caseInsensitiveCompare(legacyDisplayName) == .orderedSame
            let urlNeedsUpdate = currentURLString.map(isLegacyDockURL) ?? false

            guard matchesApp && (labelNeedsUpdate || urlNeedsUpdate) else {
                continue
            }

            tileData["file-label"] = currentDisplayName
            fileData["_CFURLString"] = dirURL.absoluteString
            fileData["_CFURLStringType"] = 15
            tileData["file-data"] = fileData

            if let bookmark {
                tileData["book"] = bookmark
            } else {
                tileData.removeValue(forKey: "book")
            }

            updated[index]["tile-data"] = tileData
            changed = true
        }

        return (updated, changed)
    }

    static func updateDockTilesIfNeeded(for targetURL: URL) {
        let dirURL = URL(fileURLWithPath: targetURL.standardizedFileURL.path, isDirectory: true)
        let bookmark = try? dirURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        var anyChanged = false
        for key in ["persistent-apps", "recent-apps"] {
            guard let tiles = CFPreferencesCopyAppValue(key as CFString, dockDomain) as? [[String: Any]] else {
                continue
            }
            let result = rewrittenDockTiles(tiles, targetURL: dirURL, bookmark: bookmark)
            if result.changed {
                CFPreferencesSetAppValue(key as CFString, result.tiles as CFPropertyList, dockDomain)
                anyChanged = true
            }
        }

        guard anyChanged else { return }

        CFPreferencesAppSynchronize(dockDomain)
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: dockBundleID) {
            kill(app.processIdentifier, SIGTERM)
        }
    }

    private static func relaunch(at targetURL: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "i=0; while kill -0 \"$1\" 2>/dev/null && [ \"$i\" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done; exec /usr/bin/open --env \(relaunchGuardEnv)=1 \"$2\"",
            "_",
            String(ProcessInfo.processInfo.processIdentifier),
            targetURL.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            return true
        } catch {
            NSLog("Waitlight: failed to spawn relaunch helper: %@", error.localizedDescription)
            return false
        }
    }
}
