import AppKit
import SwiftUI

/// Renders the README screenshots from the app's real views, using stock macOS apps.
/// Run: `"build/Dock Folders.app/Contents/MacOS/DockFolders" --render-screenshots docs`
/// (The README uses popup.png converted to a smaller JPEG.)
enum Screenshots {
    private static func app(_ name: String) -> String {
        ["/System/Applications/\(name).app", "/Applications/\(name).app", "/System/Library/CoreServices/\(name).app"]
            .first(where: AppInfo.exists) ?? "/System/Applications/\(name).app"
    }

    private static var demoFolders: [DockFolder] {
        [
            DockFolder(name: "Productivity", apps: ["Notes", "Calendar", "Reminders", "Mail", "Freeform", "TextEdit"].map(app).map(AppRef.init(path:)), tint: .blue),
            DockFolder(name: "Media", apps: ["Music", "Photos", "Podcasts", "TV"].map(app).map(AppRef.init(path:)), tint: .pink),
            DockFolder(name: "Utilities", apps: ["Calculator", "Preview", "Weather", "Clock", "Maps"].map(app).map(AppRef.init(path:)), tint: .graphite),
        ]
    }

    @MainActor
    static func render(to directory: URL) -> Bool {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let folders = demoFolders
        let popup = renderView(DockScene(folders: folders, openIndex: 0), to: directory.appendingPathComponent("popup.png"))
        let editor = renderEditor(folders: folders, to: directory.appendingPathComponent("editor.png"))
        return popup && editor
    }

    @MainActor
    private static func renderView<V: View>(_ view: V, to url: URL) -> Bool {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, .light))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return false }
        return writePNG(image, to: url)
    }

    /// The folder editor uses AppKit-backed lists, so it is drawn through an offscreen window.
    /// (The sidebar's translucent material doesn't render offscreen, so only the editor is shown.)
    @MainActor
    private static func renderEditor(folders: [DockFolder], to url: URL) -> Bool {
        guard let first = folders.first else { return false }
        let model = ManagerModel(demo: folders, selection: first.id)
        let size = NSSize(width: 680, height: 500)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        window.contentView = NSHostingView(rootView: FolderDetail(id: first.id)
            .environmentObject(model)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        for _ in 0..<6 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            window.display()
        }

        guard let frameView = window.contentView,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return false }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        window.orderOut(nil)
        let image = NSImage(size: frameView.bounds.size)
        image.addRepresentation(rep)
        return writePNG(image, to: url)
    }

    private static func writePNG(_ image: NSImage, to url: URL) -> Bool {
        guard let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}

/// A desktop with a Dock of folders, one of them open.
private struct DockScene: View {
    let folders: [DockFolder]
    let openIndex: Int

    private let tile: CGFloat = 62
    private let spacing: CGFloat = 10
    private var regularApps: [String] { ["Finder", "Safari", "Messages", "Maps"].map(Screenshots.appPath) }

    var body: some View {
        let open = folders[openIndex]
        let count = regularApps.count + folders.count
        let openPosition = regularApps.count + openIndex
        let offset = (CGFloat(openPosition) - CGFloat(count - 1) / 2) * (tile + spacing) + 9

        ZStack(alignment: .bottom) {
            LinearGradient(colors: [Color(red: 0.36, green: 0.48, blue: 0.86),
                                    Color(red: 0.70, green: 0.52, blue: 0.86),
                                    Color(red: 0.96, green: 0.66, blue: 0.62)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)

            VStack(spacing: 14) {
                FolderPopover(model: PopupModel(name: open.name, refs: open.apps), anchor: .bottom, forScreenshot: true)
                    .fixedSize()
                    .offset(x: offset)

                HStack(spacing: spacing) {
                    ForEach(regularApps, id: \.self) { path in
                        Image(nsImage: AppInfo.icon(for: path)).resizable().frame(width: tile, height: tile)
                    }
                    Rectangle().fill(Color.black.opacity(0.18)).frame(width: 1, height: tile * 0.8)
                    ForEach(folders) { folder in
                        Image(nsImage: FolderIcon.image(apps: folder.paths, tint: folder.tint, size: 256))
                            .resizable().frame(width: tile, height: tile)
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.38))
                        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.5), lineWidth: 1))
                )
            }
            .padding(.bottom, 10)
        }
        .frame(width: 1000, height: 600)
    }
}

extension Screenshots {
    static func appPath(_ name: String) -> String { app(name) }
}
