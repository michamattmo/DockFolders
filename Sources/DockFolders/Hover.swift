import AppKit
import ApplicationServices

/// Opening folders when the mouse rests on them in the Dock.
///
/// macOS can only tell which Dock icon is under the mouse through Accessibility, so this runs in
/// a small helper ("Dock Folders Hover", a copy of this app) that has Accessibility permission
/// and is started at login by a LaunchAgent. When the mouse rests on a folder's Dock icon, the
/// helper tells that folder's launcher to show its popup without taking focus.
enum Hover {
    static let bundleID = "\(Installer.managerBundleID).hover"

    /// Bump only when the helper's own code (HoverAgent) changes. Rebuilding the helper makes
    /// macOS forget its Accessibility permission, so app updates don't rebuild it otherwise.
    static let version = 1
    private static let versionKey = "DFHoverVersion"
    static let roleKey = "DFRole"
    static let role = "hover"

    /// Distributed notification: object = bundle ID of the launcher that should show (hover mode).
    /// Other launchers that are showing because of hover close themselves.
    static let showNotification = Notification.Name("\(Installer.managerBundleID).hover.show")

    /// Manager settings (domain local.dockfolders), read by the helper.
    static let enabledKey = "hoverEnabled"
    static let delayKey = "hoverDelay"
    static let defaultDelay = 0.3

    /// The helper writes whether it has Accessibility permission into its own defaults domain.
    static let trustedKey = "trusted"

    static var helperURL: URL {
        Installer.launchersDirectory.appendingPathComponent("Dock Folders Hover.app", isDirectory: true)
    }

    private static var agentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(bundleID).plist")
    }

    private static var launchdTarget: String { "gui/\(getuid())" }

    // MARK: Install / uninstall (called from the manager)

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: agentPlistURL.path) }

    static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

    /// Nil until the helper has reported in.
    static var isTrusted: Bool? {
        CFPreferencesAppSynchronize(bundleID as CFString)
        return CFPreferencesCopyAppValue(trustedKey as CFString, bundleID as CFString) as? Bool
    }

    static var isOutdated: Bool {
        guard let info = NSDictionary(contentsOf: helperURL.appendingPathComponent("Contents/Info.plist")) else { return true }
        return (info[versionKey] as? Int ?? 1) != version  // helpers from before versioning are version 1
    }

    /// Builds the helper bundle, registers the LaunchAgent and starts it.
    static func install() throws {
        guard let source = Installer.managerURL else { throw InstallError.notBundled }
        let fm = FileManager.default
        try fm.createDirectory(at: Installer.launchersDirectory, withIntermediateDirectories: true)

        let staging = Installer.launchersDirectory
            .appendingPathComponent(".staging-hover-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: source, to: staging)

        let plistURL = staging.appendingPathComponent("Contents/Info.plist")
        var info = (NSDictionary(contentsOf: plistURL) as? [String: Any]) ?? [:]
        info["CFBundleIdentifier"] = bundleID
        info["CFBundleName"] = "Dock Folders Hover"
        info["CFBundleDisplayName"] = "Dock Folders Hover"
        info["LSUIElement"] = true
        info[roleKey] = role
        info[versionKey] = version
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plistURL)
        try? fm.removeItem(at: staging.appendingPathComponent("Contents/_CodeSignature"))
        try Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", staging.path])

        stopAgent()
        try? fm.removeItem(at: helperURL)
        try fm.moveItem(at: staging, to: helperURL)
        LSRegisterURL(helperURL as CFURL, true)

        let agent: [String: Any] = [
            "Label": bundleID,
            "ProgramArguments": [helperURL.appendingPathComponent("Contents/MacOS/DockFolders").path],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
        ]
        try fm.createDirectory(at: agentPlistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0).write(to: agentPlistURL)
        try Shell.run("/bin/launchctl", ["bootstrap", launchdTarget, agentPlistURL.path])
    }

    static func uninstall() {
        stopAgent()
        try? FileManager.default.removeItem(at: agentPlistURL)
        try? FileManager.default.removeItem(at: helperURL)
        CFPreferencesSetAppValue(trustedKey as CFString, nil, bundleID as CFString)
        CFPreferencesAppSynchronize(bundleID as CFString)
    }

    private static func stopAgent() {
        _ = try? Shell.run("/bin/launchctl", ["bootout", "\(launchdTarget)/\(bundleID)"])
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        running.forEach { $0.forceTerminate() }
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The running helper: watches the mouse near the Dock and opens folders on hover.
final class HoverAgent: NSObject, NSApplicationDelegate {
    private var timer: Timer?
    private var trusted = false
    private var candidate: String?          // launcher bundle path under the mouse
    private var candidateSince = Date()
    private var triggered = false
    private var delay = Hover.defaultDelay
    private var settingsReadAt = Date.distantPast
    private let systemWide = AXUIElementCreateSystemWide()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        trusted = AXIsProcessTrustedWithOptions(options)
        report()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func report() {
        UserDefaults.standard.set(trusted, forKey: Hover.trustedKey)
        UserDefaults.standard.synchronize()
    }

    private func readSettings() {
        guard Date().timeIntervalSince(settingsReadAt) > 3 else { return }
        settingsReadAt = Date()
        let domain = Installer.managerBundleID as CFString
        CFPreferencesAppSynchronize(domain)
        let value = CFPreferencesCopyAppValue(Hover.delayKey as CFString, domain) as? Double
        delay = min(max(value ?? Hover.defaultDelay, 0.05), 2)
        // Pick up a permission granted (or revoked) while running.
        let nowTrusted = AXIsProcessTrusted()
        if nowTrusted != trusted { trusted = nowTrusted; report() }
    }

    private func tick() {
        readSettings()
        guard trusted, NSEvent.pressedMouseButtons == 0 else { return reset() }
        let mouse = NSEvent.mouseLocation
        guard isNearDock(mouse), let path = launcherPath(at: mouse) else { return reset() }

        if path != candidate {
            candidate = path
            candidateSince = Date()
            triggered = false
            return
        }
        guard !triggered, Date().timeIntervalSince(candidateSince) >= delay else { return }
        triggered = true
        open(launcherAt: path)
    }

    private func reset() {
        candidate = nil
        triggered = false
    }

    /// Cheap pre-check so Accessibility is only asked when the mouse is near the Dock's edge.
    private func isNearDock(_ point: NSPoint) -> Bool {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) else { return false }
        let reach: CGFloat = 160
        switch Dock.orientation {
        case "left": return point.x - screen.frame.minX < reach
        case "right": return screen.frame.maxX - point.x < reach
        default: return point.y - screen.frame.minY < reach
        }
    }

    /// The Dock Folders launcher whose Dock icon is under the point, if any.
    private func launcherPath(at point: NSPoint) -> String? {
        guard let primary = NSScreen.screens.first else { return nil }
        // Accessibility uses top-left-origin coordinates.
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(primary.frame.maxY - point.y), &element) == .success,
              let element else { return nil }

        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock" else { return nil }

        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFURLGetTypeID() else { return nil }
        let url = (value as! CFURL) as URL
        let path = url.standardizedFileURL.path
        let folderDirectory = Installer.launchersDirectory.standardizedFileURL.path
        guard path.hasPrefix(folderDirectory + "/"), url.pathExtension == "app",
              path != Hover.helperURL.standardizedFileURL.path else { return nil }
        return path
    }

    private func open(launcherAt path: String) {
        guard let bundleID = Bundle(path: path)?.bundleIdentifier else { return }
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            configuration.arguments = [LauncherDelegate.hoverArgument]
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration)
        }
        // Running launchers show on this; the others (if showing because of hover) close.
        DistributedNotificationCenter.default().postNotificationName(
            Hover.showNotification, object: bundleID, userInfo: nil, deliverImmediately: true)
    }
}
