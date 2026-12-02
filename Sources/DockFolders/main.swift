import AppKit

// Build-time helper: `DockFolders --write-app-icon <path.icns>`
let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "--write-app-icon" {
    do {
        try FolderIcon.writeAppIcon(to: URL(fileURLWithPath: arguments[2]))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// Maintenance: `DockFolders --rebuild-all` rebuilds every folder launcher and refreshes the Dock.
if arguments.count >= 2, arguments[1] == "--rebuild-all" {
    do {
        try Installer.rebuildAll(FolderStore.load())
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// Docs: `DockFolders --render-screenshots <dir>` draws the README images offscreen.
if arguments.count >= 3, arguments[1] == "--render-screenshots" {
    let ok = MainActor.assumeIsolated { Screenshots.render(to: URL(fileURLWithPath: arguments[2], isDirectory: true)) }
    exit(ok ? 0 : 1)
}

// The same binary runs in three roles: the hover helper, folder launchers (with a folder ID in
// their Info.plist), and the manager.
if Bundle.main.object(forInfoDictionaryKey: Hover.roleKey) as? String == Hover.role {
    let app = NSApplication.shared
    let agent = HoverAgent()
    app.delegate = agent
    app.setActivationPolicy(.accessory)
    app.run()
} else if let folderID = Bundle.main.object(forInfoDictionaryKey: Installer.folderKey) as? String {
    let app = NSApplication.shared
    let delegate = LauncherDelegate(folderID: folderID)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
} else {
    ManagerApp.main()
}
