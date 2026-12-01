import AppKit

/// Background colour of a folder icon, like the folder tints on iOS.
enum FolderTint: String, Codable, CaseIterable, Identifiable {
    case graphite, blue, teal, green, yellow, orange, red, pink, purple

    var id: String { rawValue }

    /// Top and bottom colour of the icon gradient.
    var colors: (top: NSColor, bottom: NSColor) {
        switch self {
        case .graphite: return (rgb(0xE4E6EB), rgb(0xA9ADB6))
        case .blue: return (rgb(0x7CC4FF), rgb(0x2F7BF5))
        case .teal: return (rgb(0x7FE3E0), rgb(0x1FA8B8))
        case .green: return (rgb(0x9BE88A), rgb(0x34B04A))
        case .yellow: return (rgb(0xFFE58A), rgb(0xF5B724))
        case .orange: return (rgb(0xFFC27A), rgb(0xF57C1F))
        case .red: return (rgb(0xFF9A8F), rgb(0xE8383D))
        case .pink: return (rgb(0xFFA6CF), rgb(0xE84A8E))
        case .purple: return (rgb(0xC9A6FF), rgb(0x8A4BE8))
        }
    }
}

private func rgb(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
}

struct DockFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var apps: [String] = []
    var tint: FolderTint = .graphite
}

/// Folders are stored as JSON so the manager and every folder launcher read the same list.
enum FolderStore {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DockFolders", isDirectory: true)
    }

    static var fileURL: URL { directory.appendingPathComponent("folders.json") }

    static func load() -> [DockFolder] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([DockFolder].self, from: data)) ?? []
    }

    static func save(_ folders: [DockFolder]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(folders) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

enum AppInfo {
    static func name(for path: String) -> String {
        let name = FileManager.default.displayName(atPath: path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private static let iconCache = NSCache<NSString, NSImage>()

    /// Icon lookups are slow, and folder icons redraw on every keystroke, so they're cached.
    static func icon(for path: String) -> NSImage {
        if let cached = iconCache.object(forKey: path as NSString) { return cached }
        // Resolve symlinks (e.g. /Applications/Safari.app) so the icon has no alias badge.
        let icon = NSWorkspace.shared.icon(forFile: (path as NSString).resolvingSymlinksInPath)
        iconCache.setObject(icon, forKey: path as NSString)
        return icon
    }

    /// A bitmap of the icon at an exact pixel size, so SwiftUI never scales up a small representation.
    static func bitmapIcon(for path: String, pixels: Int) -> CGImage? {
        var rect = NSRect(x: 0, y: 0, width: pixels, height: pixels)
        return icon(for: path).cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    static func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }
}

enum Shell {
    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw InstallError.command("\((executable as NSString).lastPathComponent) failed: \(output)")
        }
        return output
    }
}
