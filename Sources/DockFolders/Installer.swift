import AppKit
import CoreServices

enum InstallError: LocalizedError {
    case notBundled
    case command(String)

    var errorDescription: String? {
        switch self {
        case .notBundled:
            return "Dock Folders must run as an .app bundle to create Dock folders. Build it with ./build.sh."
        case .command(let message):
            return message
        }
    }
}

/// Each folder becomes a small launcher app in ~/Applications/Dock Folders. The launcher is a copy
/// of this app with its own bundle ID, name and icon; when clicked in the Dock it shows the folder.
enum Installer {
    static let managerBundleID = "local.dockfolders"
    static let folderKey = "DFFolderID"
    static let signatureKey = "DFIconSignature"

    static var launchersDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Dock Folders", isDirectory: true)
    }

    static func bundleID(for folder: DockFolder) -> String {
        "\(managerBundleID).folder.\(folder.id.uuidString.lowercased())"
    }

    static func installedBundles(for id: UUID) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: launchersDirectory, includingPropertiesForKeys: nil)) ?? []
        return contents.filter { url in
            guard url.pathExtension == "app", !url.lastPathComponent.hasPrefix("."),
                  let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
            else { return false }
            return info[folderKey] as? String == id.uuidString
        }
    }

    static func isInDock(_ folder: DockFolder) -> Bool {
        Dock.contains(bundleID: bundleID(for: folder))
    }

    /// The installed manager app that launchers are copied from (never a launcher itself).
    private static var managerURL: URL? {
        let candidates = [NSWorkspace.shared.urlForApplication(withBundleIdentifier: managerBundleID), Bundle.main.bundleURL]
        return candidates.compactMap { $0 }.first { url in
            url.pathExtension == "app" && Bundle(url: url)?.object(forInfoDictionaryKey: folderKey) == nil
        }
    }

    private static func build(of bundle: URL) -> String? {
        NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String
    }

    /// Builds or refreshes the folder's launcher and makes sure it is in the Dock.
    /// The launcher keeps its path when the name is unchanged, so the Dock tile stays valid and
    /// the Dock doesn't need a restart. Only a rename (new path) or a new tile restarts the Dock.
    /// - Parameter fromLauncher: true when a running launcher refreshes its own icon.
    static func install(_ folder: DockFolder, fromLauncher: Bool = false) throws {
        let launcher = try buildLauncher(for: folder, quitRunning: !fromLauncher)
        if Dock.tilePath(bundleID: bundleID(for: folder)) != launcher.standardizedFileURL.path {
            try Dock.upsert([(launcher, folder.name, bundleID(for: folder))])
        }
        if !fromLauncher { startInBackground(launcher, bundleID: bundleID(for: folder)) }
    }

    /// Rebuilds every folder that is in the Dock or has a launcher. The Dock only restarts
    /// if a tile has to change.
    static func rebuildAll(_ folders: [DockFolder]) throws {
        var tiles: [(URL, String, String)] = []
        var launchers: [(URL, String)] = []
        for folder in folders where isInDock(folder) || !installedBundles(for: folder.id).isEmpty {
            let launcher = try buildLauncher(for: folder, quitRunning: true)
            launchers.append((launcher, bundleID(for: folder)))
            if Dock.tilePath(bundleID: bundleID(for: folder)) != launcher.standardizedFileURL.path {
                tiles.append((launcher, folder.name, bundleID(for: folder)))
            }
        }
        if !tiles.isEmpty { try Dock.upsert(tiles) }
        for (launcher, id) in launchers { startInBackground(launcher, bundleID: id) }
    }

    /// Folders whose launcher was built by an older version of this app.
    static func outdated(_ folders: [DockFolder]) -> [DockFolder] {
        guard let manager = managerURL, let current = build(of: manager) else { return [] }
        return folders.filter { folder in
            guard let bundle = installedBundles(for: folder.id).first else { return false }
            return build(of: bundle) != current
        }
    }

    /// Name the launcher bundle would get for this folder name.
    static func bundleName(for name: String) -> String {
        var base = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base.hasPrefix(".") { base = "Folder" + base }
        return base
    }

    /// True when applying this folder means renaming its launcher, which needs a Dock restart.
    static func needsRename(_ folder: DockFolder) -> Bool {
        guard let bundle = installedBundles(for: folder.id).first else { return false }
        return bundle.deletingPathExtension().lastPathComponent != bundleName(for: folder.name)
    }

    private static func buildLauncher(for folder: DockFolder, quitRunning: Bool) throws -> URL {
        guard let source = managerURL else { throw InstallError.notBundled }
        let fm = FileManager.default
        try fm.createDirectory(at: launchersDirectory, withIntermediateDirectories: true)

        let existing = installedBundles(for: folder.id)
        let wanted = bundleName(for: folder.name)
        let destination = existing.first { $0.deletingPathExtension().lastPathComponent == wanted }
            ?? freeBundleURL(for: wanted)

        // Build in a hidden staging bundle first, then swap its Contents into place.
        let staging = launchersDirectory.appendingPathComponent(".staging-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: source, to: staging)

        let plistURL = staging.appendingPathComponent("Contents/Info.plist")
        var info = (NSDictionary(contentsOf: plistURL) as? [String: Any]) ?? [:]
        info["CFBundleIdentifier"] = bundleID(for: folder)
        info["CFBundleName"] = folder.name
        info["CFBundleDisplayName"] = folder.name
        info["CFBundleIconFile"] = "FolderIcon"
        info.removeValue(forKey: "CFBundleIconName")
        info["LSUIElement"] = true
        info[folderKey] = folder.id.uuidString
        info[signatureKey] = iconSignature(for: folder)
        // Lets you drop apps from Finder onto the folder's Dock tile. Rank "None" keeps the
        // launcher from ever becoming the default way to open apps.
        info["CFBundleDocumentTypes"] = [[
            "CFBundleTypeName": "Application",
            "CFBundleTypeRole": "Viewer",
            "LSHandlerRank": "None",
            "LSItemContentTypes": ["com.apple.application-bundle", "com.apple.application"],
        ]]
        let plistData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plistData.write(to: plistURL)

        let resources = staging.appendingPathComponent("Contents/Resources", isDirectory: true)
        try? fm.removeItem(at: resources.appendingPathComponent("AppIcon.icns"))
        try FolderIcon.writeICNS(apps: folder.paths, tint: folder.tint,
                                 to: resources.appendingPathComponent("FolderIcon.icns"))

        // The Info.plist changed, so the bundle has to be signed again (ad-hoc is enough locally).
        try? fm.removeItem(at: staging.appendingPathComponent("Contents/_CodeSignature"))
        try Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", staging.path])

        if quitRunning { quitRunningLauncher(bundleID: bundleID(for: folder)) }
        if fm.fileExists(atPath: destination.path) {
            // Swapping Contents keeps the bundle folder itself, which the Dock tile points at.
            _ = try fm.replaceItemAt(destination.appendingPathComponent("Contents", isDirectory: true),
                                     withItemAt: staging.appendingPathComponent("Contents", isDirectory: true))
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        for old in existing where old.standardizedFileURL != destination.standardizedFileURL {
            try? fm.removeItem(at: old)
        }

        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
        LSRegisterURL(destination as CFURL, true)
        NSWorkspace.shared.noteFileSystemChanged(destination.path)
        return destination
    }

    /// Quits a running (resident) launcher so the next click runs the new build.
    private static func quitRunningLauncher(bundleID id: String) {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard !running.isEmpty else { return }
        running.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, running.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    /// Starts a launcher hidden, so the first click on its Dock tile opens the folder instantly.
    private static func startInBackground(_ launcher: URL, bundleID id: String) {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = [LauncherDelegate.backgroundArgument]
        NSWorkspace.shared.openApplication(at: launcher, configuration: configuration)
    }

    static func uninstall(_ folder: DockFolder) throws {
        if Dock.contains(bundleID: bundleID(for: folder)) {
            try Dock.remove(bundleID: bundleID(for: folder))
        }
        quitRunningLauncher(bundleID: bundleID(for: folder))
        for bundle in installedBundles(for: folder.id) {
            try? FileManager.default.removeItem(at: bundle)
        }
    }

    /// Everything the Dock tile shows: when this changes, the launcher needs rebuilding.
    static func iconSignature(for folder: DockFolder) -> String {
        ([folder.name, folder.tint.rawValue] + folder.paths.prefix(9)).joined(separator: "\n")
    }

    /// True when the folder's Dock tile shows an old name/icon or points at a missing launcher.
    static func needsUpdate(_ folder: DockFolder) -> Bool {
        guard let tilePath = Dock.tilePath(bundleID: bundleID(for: folder)) else { return false }
        guard let bundle = installedBundles(for: folder.id).first,
              bundle.standardizedFileURL.path == tilePath,
              let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        else { return true }
        return info[signatureKey] as? String != iconSignature(for: folder)
    }

    private static func freeBundleURL(for base: String) -> URL {
        var candidate = base
        var counter = 2
        while FileManager.default.fileExists(
            atPath: launchersDirectory.appendingPathComponent(candidate + ".app").path) {
            candidate = "\(base) \(counter)"
            counter += 1
        }
        return launchersDirectory.appendingPathComponent(candidate + ".app", isDirectory: true)
    }
}

/// Reads and writes the Dock's `persistent-apps` list, the same way `dockutil` does.
/// Every change is verified after the Dock restarts and retried if the Dock overwrote it.
enum Dock {
    private static let domain = "com.apple.dock" as CFString
    private static let appsKey = "persistent-apps" as CFString
    private static let lock = NSLock()

    static var orientation: String {
        CFPreferencesCopyAppValue("orientation" as CFString, domain) as? String ?? "bottom"
    }

    private static func tiles() -> [[String: Any]] {
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(appsKey, domain) as? [[String: Any]] ?? []
    }

    private static func save(_ tiles: [[String: Any]]) {
        CFPreferencesSetAppValue(appsKey, tiles as CFArray, domain)
        CFPreferencesAppSynchronize(domain)
    }

    private static func bundleID(of tile: [String: Any]) -> String? {
        (tile["tile-data"] as? [String: Any])?["bundle-identifier"] as? String
    }

    private static func path(of tile: [String: Any]) -> String? {
        let fileData = (tile["tile-data"] as? [String: Any])?["file-data"] as? [String: Any]
        guard let string = fileData?["_CFURLString"] as? String, let url = URL(string: string) else { return nil }
        return url.standardizedFileURL.path
    }

    static func contains(bundleID id: String) -> Bool {
        tiles().contains { bundleID(of: $0) == id }
    }

    /// Path of the app the Dock tile with this bundle ID points to, if there is one.
    static func tilePath(bundleID id: String) -> String? {
        tiles().first { bundleID(of: $0) == id }.flatMap(path(of:))
    }

    /// Adds or updates tiles (url, label, bundle ID), keeping existing tiles where they are.
    static func upsert(_ items: [(url: URL, label: String, bundleID: String)]) throws {
        try apply(
            change: { current in
                var current = current
                for item in items {
                    let tile: [String: Any] = [
                        "tile-type": "file-tile",
                        "tile-data": [
                            "file-label": item.label,
                            "bundle-identifier": item.bundleID,
                            "file-type": 41,
                            "file-data": ["_CFURLString": item.url.absoluteString, "_CFURLStringType": 15],
                        ] as [String: Any],
                    ]
                    if let index = current.firstIndex(where: { bundleID(of: $0) == item.bundleID }) {
                        current[index] = tile
                    } else {
                        current.append(tile)
                    }
                }
                return current
            },
            isDone: { current in
                items.allSatisfy { item in
                    current.contains { bundleID(of: $0) == item.bundleID && path(of: $0) == item.url.standardizedFileURL.path }
                }
            }
        )
    }

    static func remove(bundleID id: String) throws {
        try apply(
            change: { $0.filter { bundleID(of: $0) != id } },
            isDone: { !$0.contains { bundleID(of: $0) == id } }
        )
    }

    private static func apply(change: ([[String: Any]]) -> [[String: Any]],
                              isDone: ([[String: Any]]) -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        for _ in 0..<3 {
            save(change(tiles()))
            restart()
            if isDone(tiles()) { return }
        }
        throw InstallError.command("The Dock kept overwriting the change. Try again in a few seconds.")
    }

    /// Force-quits the Dock so it can't write its old tile list back on the way out,
    /// then waits until launchd has started it again and it has settled.
    static func restart() {
        let old = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        _ = try? Shell.run("/usr/bin/killall", ["-KILL", "Dock"])
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            let current = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
            if let current, current != old { break }
        }
        Thread.sleep(forTimeInterval: 1.5)
    }
}
