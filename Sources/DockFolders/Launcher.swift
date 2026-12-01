import AppKit
import SwiftUI

/// Runs when a folder is clicked in the Dock: shows the app grid next to the Dock, launches the
/// picked app, and quits as soon as it loses focus so no running indicator stays behind.
final class LauncherDelegate: NSObject, NSApplicationDelegate {
    private let folderID: String
    private var window: FolderWindow?
    private var clickMonitor: Any?

    init(folderID: String) {
        self.folderID = folderID
    }

    private var didLaunch = false
    private var justAdded: Set<String> = []
    private var placement = Placement.current()

    /// Apps dropped onto the folder's Dock tile arrive here (before launch finishes on a cold start).
    func application(_ application: NSApplication, open urls: [URL]) {
        var folders = FolderStore.load()
        guard let index = folders.firstIndex(where: { $0.id.uuidString == folderID }) else { return }
        for url in urls where url.pathExtension == "app" {
            let path = url.standardizedFileURL.path
            guard path != Bundle.main.bundleURL.standardizedFileURL.path else { continue }
            justAdded.insert(path)
            if !folders[index].apps.contains(path) { folders[index].apps.append(path) }
        }
        FolderStore.save(folders)
        if didLaunch { showFolder() }
    }

    private func showFolder() {
        let folder = FolderStore.load().first { $0.id.uuidString == folderID }
        let apps = folder?.apps.filter(AppInfo.exists) ?? []

        let view = FolderPopover(
            name: folder?.name ?? "Folder not found",
            apps: apps,
            highlighted: justAdded,
            anchor: placement.anchor,
            onLaunch: { [weak self] path in self?.launch(path) },
            onEdit: { [weak self] in self?.openManager() }
        )
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)

        window?.orderOut(nil)
        let window = FolderWindow(contentRect: NSRect(origin: placement.origin(for: size), size: size))
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        self.window = window
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { window.invalidateShadow() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didLaunch = true
        showFolder()

        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        // Safety net in case activation is refused: any click in another app closes the folder.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Clicking the Dock tile again closes the folder, like toggling a stack.
        NSApp.terminate(nil)
        return false
    }

    func applicationDidResignActive(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    private func launch(_ path: String) {
        window?.orderOut(nil)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private func openManager() {
        window?.orderOut(nil)
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Installer.managerBundleID) else {
            NSApp.terminate(nil)
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

final class FolderWindow: NSWindow {
    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { NSApp.terminate(nil) } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) {
        NSApp.terminate(nil)
    }
}

/// Where to put the popup: just above (or beside) the Dock tile that was clicked.
struct Placement {
    let mouse: NSPoint
    let visible: NSRect
    let edge: String

    static func current() -> Placement {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        return Placement(mouse: mouse, visible: screen?.visibleFrame ?? .zero, edge: Dock.orientation)
    }

    var anchor: UnitPoint {
        switch edge {
        case "left": return .leading
        case "right": return .trailing
        default: return .bottom
        }
    }

    func origin(for size: NSSize) -> NSPoint {
        let gap: CGFloat = 10
        let tile: CGFloat = 36
        var origin = NSPoint.zero
        switch edge {
        case "left":
            origin.x = max(visible.minX, mouse.x + tile) + gap
            origin.y = mouse.y - size.height / 2
        case "right":
            origin.x = min(visible.maxX, mouse.x - tile) - gap - size.width
            origin.y = mouse.y - size.height / 2
        default:
            origin.x = mouse.x - size.width / 2
            origin.y = max(visible.minY, mouse.y + tile) + gap
        }
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - size.height - 8)
        return origin
    }
}

struct FolderPopover: View {
    let name: String
    let apps: [String]
    var highlighted: Set<String> = []
    let anchor: UnitPoint
    let onLaunch: (String) -> Void
    let onEdit: () -> Void
    /// Offscreen rendering (README screenshots) can't draw the window blur or run the intro animation.
    var forScreenshot = false

    @State private var appeared = false
    private var visible: Bool { appeared || forScreenshot }

    private var columns: Int {
        apps.count <= 3 ? max(apps.count, 1) : Int(Double(apps.count).squareRoot().rounded(.up))
    }

    private var rows: [[String]] {
        stride(from: 0, to: apps.count, by: columns).map { Array(apps[$0..<min($0 + columns, apps.count)]) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 16)
                Button(action: onEdit) {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Edit folders")
            }
            .padding(.horizontal, 6)

            if apps.isEmpty {
                Text("This folder is empty.\nAdd apps in Dock Folders.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(width: 240, height: 90)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rows.indices, id: \.self) { index in
                        HStack(spacing: 6) {
                            ForEach(rows[index], id: \.self) { path in
                                AppTile(path: path, isNew: highlighted.contains(path), onLaunch: onLaunch)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            Group {
                if forScreenshot {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color(white: 0.97).opacity(0.9))
                        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
                } else {
                    VisualEffect()
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .scaleEffect(visible ? 1 : 0.88, anchor: anchor)
        .opacity(visible ? 1 : 0)
        .onAppear {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) { appeared = true }
        }
    }
}

private struct AppTile: View {
    let path: String
    var isNew = false
    let onLaunch: (String) -> Void
    @State private var hovering = false

    private var iconImage: Image {
        if let bitmap = AppInfo.bitmapIcon(for: path, pixels: 256) {
            return Image(decorative: bitmap, scale: 4)
        }
        return Image(nsImage: AppInfo.icon(for: path))
    }

    var body: some View {
        VStack(spacing: 5) {
            iconImage
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .scaleEffect(hovering ? 1.06 : 1)
            Text(AppInfo.name(for: path))
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 80)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isNew ? Color.accentColor.opacity(0.22) : Color.primary.opacity(hovering ? 0.1 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { self.hovering = hovering }
        }
        .onTapGesture { onLaunch(path) }
        .contextMenu {
            Button("Open") { onLaunch(path) }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        .help(AppInfo.name(for: path))
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
