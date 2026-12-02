import AppKit
import SwiftUI

/// Runs when a folder is clicked in the Dock. It stays running in the background (without a
/// Dock dot), so later clicks open the folder instantly: the popup is hidden, not quit.
final class LauncherDelegate: NSObject, NSApplicationDelegate {
    /// Passed when the manager pre-starts a launcher: start hidden, show nothing.
    static let backgroundArgument = "--background"
    /// Passed when the hover helper starts a launcher: show without taking focus.
    static let hoverArgument = "--hover"

    /// How long a hidden launcher stays running before it quits to free memory.
    /// Override for testing: `defaults write <launcher bundle ID> DFIdleQuitSeconds -int 5`.
    private static var idleQuitDelay: TimeInterval {
        let custom = UserDefaults.standard.double(forKey: "DFIdleQuitSeconds")
        return custom > 0 ? custom : 10 * 60
    }
    private var idleQuit: DispatchWorkItem?

    private let folderID: String
    private var window: FolderWindow?
    private var model: PopupModel?
    private var placement: Placement?
    private var clickMonitor: Any?
    private var justAdded: Set<String> = []
    private var didLaunch = false
    private let iconQueue = DispatchQueue(label: "dockfolders.launcher.icon")

    /// Shown by hovering: no focus, and it closes when the mouse moves away.
    private var hoverMode = false
    private var hoverTimer: Timer?
    private var outsideSince: Date?

    init(folderID: String) {
        self.folderID = folderID
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didLaunch = true
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(hoverShow(_:)), name: Hover.showNotification, object: nil)

        let arguments = CommandLine.arguments
        if arguments.contains(Self.hoverArgument) && justAdded.isEmpty {
            show(hover: true)
        } else if arguments.contains(Self.backgroundArgument) && justAdded.isEmpty {
            scheduleIdleQuit()
        } else {
            show(hover: false)
        }
    }

    /// Clicking the Dock tile: opens the folder, or closes it. A folder that is open because of
    /// hovering is kept open and focused instead, since the click was aimed at it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if window?.isVisible == true {
            if hoverMode { pin() } else { dismiss() }
        } else {
            show(hover: false)
        }
        return false
    }

    func applicationDidResignActive(_ notification: Notification) {
        if !hoverMode { dismiss() }
    }

    @objc private func hoverShow(_ notification: Notification) {
        let target = notification.object as? String
        if target == Bundle.main.bundleIdentifier {
            show(hover: true)
        } else if hoverMode {
            dismiss()  // another folder is being hovered
        }
    }

    /// Apps dropped onto the folder's Dock tile arrive here (before launch finishes on a cold start).
    func application(_ application: NSApplication, open urls: [URL]) {
        guard var folder = currentFolder() else { return }
        for url in urls where url.pathExtension == "app" {
            let path = url.standardizedFileURL.path
            guard path != Bundle.main.bundleURL.standardizedFileURL.path else { continue }
            justAdded.insert(path)
            if !folder.contains(path: path) { folder.apps.append(AppRef(path: path)) }
        }
        save(folder)
        if didLaunch { rebuildWindow(hover: false) }
    }

    // MARK: Showing and hiding

    private func currentFolder() -> DockFolder? {
        FolderStore.load().first { $0.id.uuidString == folderID }
    }

    private func save(_ folder: DockFolder) {
        var folders = FolderStore.load()
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders[index] = folder
        FolderStore.save(folders)
        refreshOwnIcon(folder)
    }

    /// Rebuilds this launcher's icon in place after a drop or removal; no Dock restart needed.
    private func refreshOwnIcon(_ folder: DockFolder) {
        guard Installer.needsUpdate(folder), !Installer.needsRename(folder) else { return }
        iconQueue.async { try? Installer.install(folder, fromLauncher: true) }
    }

    /// Quits after a while hidden; any show cancels it.
    private func scheduleIdleQuit() {
        idleQuit?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard self?.window == nil else { return }
            NSApp.terminate(nil)
        }
        idleQuit = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleQuitDelay, execute: work)
    }

    /// Shows the folder. If it is already showing, a click pins it; a hover leaves it alone.
    private func show(hover: Bool) {
        if window?.isVisible == true {
            if !hover && hoverMode { pin() }
            return
        }
        rebuildWindow(hover: hover)
    }

    private func rebuildWindow(hover: Bool) {
        idleQuit?.cancel()
        idleQuit = nil
        let folder = currentFolder()
        let placement = Placement.current()
        self.placement = placement
        let model = PopupModel(
            name: folder?.name ?? "Folder not found",
            refs: folder?.apps ?? [],
            highlighted: justAdded
        )
        model.onLaunch = { [weak self] item in self?.launch(item) }
        model.onEdit = { [weak self] in self?.openManager() }
        model.onRemove = { [weak self] item in self?.remove(item) }
        model.onDismiss = { [weak self] in self?.dismiss() }
        self.model = model

        let hosting = FirstMouseHostingView(rootView: FolderPopover(model: model, anchor: placement.anchor))
        let size = hosting.fittingSize
        hosting.sizingOptions = []  // measured first; then keep the size fixed while filtering
        hosting.frame = NSRect(origin: .zero, size: size)

        window?.orderOut(nil)
        let window = FolderWindow(contentRect: NSRect(origin: placement.origin(for: size, inset: FolderPopover.shadowInset),
                                                      size: size))
        window.contentView = hosting
        window.onKey = { [weak model] event in model?.handle(event) ?? false }
        window.onBecomeKey = { [weak self] in self?.endHoverMode() }  // clicked into it
        self.window = window

        hoverMode = hover
        if hover {
            window.orderFrontRegardless()  // visible, but the current app keeps focus
            startHoverTracking()
        } else {
            window.makeKeyAndOrderFront(nil)
            activate()
        }

        // Any click outside the folder (and its Dock icon) closes it.
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self, !self.isInSafeZone(NSEvent.mouseLocation) else { return }
                self.dismiss()
            }
        }
    }

    private func activate() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Turns a hover-opened folder into a normal one: focused, and it stays open.
    private func pin() {
        endHoverMode()
        window?.makeKeyAndOrderFront(nil)
        activate()
    }

    private func endHoverMode() {
        hoverMode = false
        hoverTimer?.invalidate()
        hoverTimer = nil
        outsideSince = nil
    }

    private func startHoverTracking() {
        hoverTimer?.invalidate()
        outsideSince = nil
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.hoverMode else { return }
            if self.isInSafeZone(NSEvent.mouseLocation) {
                self.outsideSince = nil
            } else if let since = self.outsideSince {
                if Date().timeIntervalSince(since) > 0.4 { self.dismiss() }
            } else {
                self.outsideSince = Date()
            }
        }
    }

    /// The popup plus the strip between it and its Dock icon, so the mouse can travel from the
    /// icon up into the folder without closing it.
    private func isInSafeZone(_ point: NSPoint) -> Bool {
        guard let window, let placement else { return false }
        // The window has a transparent margin for the shadow; measure from the visible popup.
        let frame = window.frame.insetBy(dx: FolderPopover.shadowInset, dy: FolderPopover.shadowInset)
        if NSMouseInRect(point, frame.insetBy(dx: -12, dy: -12), false) { return true }
        let half: CGFloat = 45
        let screen = placement.screen
        let corridor: NSRect
        switch placement.edge {
        case "left":
            corridor = NSRect(x: screen.minX, y: placement.mouse.y - half, width: frame.minX - screen.minX, height: half * 2)
        case "right":
            corridor = NSRect(x: frame.maxX, y: placement.mouse.y - half, width: screen.maxX - frame.maxX, height: half * 2)
        default:
            corridor = NSRect(x: placement.mouse.x - half, y: screen.minY, width: half * 2, height: frame.minY - screen.minY)
        }
        return NSMouseInRect(point, corridor, false)
    }

    private func dismiss() {
        guard window != nil else { return }
        let wasHover = hoverMode
        endHoverMode()
        window?.orderOut(nil)
        window = nil
        model = nil
        justAdded = []
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        if !wasHover { NSApp.hide(nil) }  // hands focus back to the previous app
        scheduleIdleQuit()
    }

    // MARK: Actions

    private func launch(_ item: PopupModel.Item) {
        dismiss()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: item.path), configuration: configuration)
    }

    private func remove(_ item: PopupModel.Item) {
        guard var folder = currentFolder() else { return }
        folder.apps.removeAll { $0 == item.ref }
        save(folder)
        rebuildWindow(hover: hoverMode)
    }

    private func openManager() {
        dismiss()
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Installer.managerBundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// A panel that can show without activating its app, so hovering never steals focus.
final class FolderWindow: NSPanel {
    /// Key handler; returns true when the key was used.
    var onKey: ((NSEvent) -> Bool)?
    var onBecomeKey: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false  // the popup draws its own shadow (the system one adds an edge line)
        level = .popUpMenu
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}

/// Lets the first click on an app work even when the folder isn't focused (hover mode).
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) { super.init(rootView: rootView) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// State of an open folder popup, including type-to-filter and keyboard selection.
final class PopupModel: ObservableObject {
    struct Item: Identifiable, Hashable {
        let ref: AppRef
        let path: String
        let name: String
        var id: String { path }
    }

    let name: String
    let items: [Item]
    let highlighted: Set<String>
    /// Grid shape for the full list, so the popup keeps its size while filtering.
    let columns: Int
    let rows: Int
    let runningIDs: Set<String>

    @Published var query = "" {
        didSet { selection = filtered.isEmpty ? nil : 0 }
    }
    @Published var selection: Int?

    var onLaunch: (Item) -> Void = { _ in }
    var onEdit: () -> Void = {}
    var onRemove: (Item) -> Void = { _ in }
    var onDismiss: () -> Void = {}

    init(name: String, refs: [AppRef], highlighted: Set<String> = []) {
        self.name = name
        self.items = refs.compactMap { ref in
            ref.resolvedPath.map { Item(ref: ref, path: $0, name: AppInfo.name(for: $0)) }
        }
        self.highlighted = highlighted
        let count = max(items.count, 1)
        columns = count <= 3 ? count : Int(Double(count).squareRoot().rounded(.up))
        rows = Int((Double(count) / Double(columns)).rounded(.up))
        runningIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    var filtered: [Item] {
        guard !query.isEmpty else { return items }
        return items.filter { $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    func isRunning(_ item: Item) -> Bool {
        item.ref.bundleID.map(runningIDs.contains) ?? false
    }

    func quit(_ item: Item) {
        guard let id = item.ref.bundleID else { return }
        NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach { $0.terminate() }
    }

    /// Esc clears the filter or closes, Return opens, arrows move, typing filters.
    func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) {
            if event.charactersIgnoringModifiers == "w" { onDismiss(); return true }
            return false
        }
        let list = filtered
        switch event.keyCode {
        case 53:  // Esc
            if query.isEmpty { onDismiss() } else { query = "" }
        case 36, 76:  // Return, Enter
            if let index = selection ?? (list.isEmpty ? nil : 0), list.indices.contains(index) { onLaunch(list[index]) }
        case 51:  // Delete
            if !query.isEmpty { query.removeLast() }
        case 123: move(by: -1, in: list)
        case 124: move(by: 1, in: list)
        case 125: move(by: columns, in: list)
        case 126: move(by: -columns, in: list)
        default:
            guard let characters = event.characters, !characters.isEmpty,
                  characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { return false }
            query += characters
        }
        return true
    }

    private func move(by offset: Int, in list: [Item]) {
        guard !list.isEmpty else { return }
        guard let current = selection else { selection = 0; return }
        let next = current + offset
        if list.indices.contains(next) { selection = next }
    }
}

/// Where to put the popup: just above (or beside) the Dock tile that was clicked.
struct Placement {
    let mouse: NSPoint
    let visible: NSRect
    let screen: NSRect
    let edge: String

    static func current() -> Placement {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        return Placement(mouse: mouse, visible: screen?.visibleFrame ?? .zero,
                         screen: screen?.frame ?? .zero, edge: Dock.orientation)
    }

    var anchor: UnitPoint {
        switch edge {
        case "left": return .leading
        case "right": return .trailing
        default: return .bottom
        }
    }

    /// Window origin for a window of `size` whose visible popup sits `inset` in from its edges.
    func origin(for size: NSSize, inset: CGFloat) -> NSPoint {
        let visible = NSSize(width: size.width - 2 * inset, height: size.height - 2 * inset)
        let origin = origin(for: visible)
        return NSPoint(x: origin.x - inset, y: origin.y - inset)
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
    @ObservedObject var model: PopupModel
    let anchor: UnitPoint
    /// Offscreen rendering (README screenshots) can't draw the glass/blur or run the intro animation.
    var forScreenshot = false

    @State private var appeared = false
    private var visible: Bool { appeared || forScreenshot }

    private let tileSize = CGSize(width: 88, height: 104)
    private let spacing: CGFloat = 6
    private let cornerRadius: CGFloat = 26
    /// Transparent margin around the popup for its shadow.
    static let shadowInset: CGFloat = 32

    var body: some View {
        content
            .padding(14)
            .background(background)
            .scaleEffect(visible ? 1 : 0.88, anchor: anchor)
            .opacity(visible ? 1 : 0)
            .padding(forScreenshot ? 0 : Self.shadowInset)
            .onAppear {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) { appeared = true }
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.items.isEmpty {
                Text("This folder is empty.\nDrop apps on its Dock icon, or add them in Dock Folders.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(width: 260, height: 90)
            } else {
                grid
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(model.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 12)
            if !model.query.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                    Text(model.query).lineLimit(1).truncationMode(.head)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.1)))
                .frame(maxWidth: 160, alignment: .trailing)
            }
            Button(action: model.onEdit) {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Edit folders")
        }
        .padding(.horizontal, 6)
    }

    private var grid: some View {
        let list = model.filtered
        let gridWidth = CGFloat(model.columns) * tileSize.width + CGFloat(model.columns - 1) * spacing
        let gridHeight = CGFloat(model.rows) * tileSize.height + CGFloat(model.rows - 1) * spacing
        let rows = stride(from: 0, to: list.count, by: model.columns).map { start in
            Array(start..<min(start + model.columns, list.count))
        }
        return ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: spacing) {
                        ForEach(row, id: \.self) { index in
                            AppTile(item: list[index], model: model,
                                    isSelected: model.selection == index,
                                    isNew: model.highlighted.contains(list[index].path),
                                    size: tileSize)
                        }
                    }
                }
            }
            if list.isEmpty {
                Text("No apps match “\(model.query)”")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: gridWidth, height: gridHeight, alignment: .topLeading)
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if forScreenshot {
            ZStack {
                OutsideShadow(shape: shape)  // same shadow as the real popup
                shape.fill(Color(white: 0.97).opacity(0.9))
            }
        } else if #available(macOS 26.0, *) {
            ZStack {
                OutsideShadow(shape: shape)
                Color.clear.glassEffect(.regular, in: shape)
            }
        } else {
            ZStack {
                OutsideShadow(shape: shape)
                VisualEffect()
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
            }
        }
    }
}

private struct AppTile: View {
    let item: PopupModel.Item
    @ObservedObject var model: PopupModel
    let isSelected: Bool
    let isNew: Bool
    let size: CGSize
    @State private var hovering = false

    private var iconImage: Image {
        if let bitmap = AppInfo.bitmapIcon(for: item.path, pixels: 256) {
            return Image(decorative: bitmap, scale: 4)
        }
        return Image(nsImage: AppInfo.icon(for: item.path))
    }

    private var fill: Color {
        if isSelected { return Color.accentColor.opacity(0.28) }
        if isNew { return Color.accentColor.opacity(0.18) }
        return Color.primary.opacity(hovering ? 0.1 : 0)
    }

    var body: some View {
        VStack(spacing: 4) {
            iconImage
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .scaleEffect(hovering ? 1.06 : 1)
            Text(item.name)
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: size.width - 8)
            Circle()
                .fill(Color.primary.opacity(model.isRunning(item) ? 0.55 : 0))
                .frame(width: 4, height: 4)
        }
        .frame(width: size.width, height: size.height)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(fill))
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { self.hovering = hovering }
        }
        .onTapGesture { model.onLaunch(item) }
        .contextMenu {
            Button("Open") { model.onLaunch(item) }
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
            if model.isRunning(item) {
                Button("Quit \(item.name)") { model.quit(item) }
            }
            Divider()
            Button("Remove from Folder") { model.onRemove(item) }
        }
        .help(item.name)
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

/// A soft shadow drawn only outside the shape, so it never darkens the glass on top.
private struct OutsideShadow<S: Shape>: View {
    let shape: S
    private let margin: CGFloat = 40

    var body: some View {
        // A mask only covers its own frame, so widen the frame to hold the blur, cut out the
        // popup's shape (the glass shows through there), then give the space back.
        shape
            .fill(Color.black.opacity(0.28))
            .blur(radius: 14)
            .offset(y: 6)
            .padding(margin)
            .mask(
                GeometryReader { geometry in
                    let bounds = CGRect(origin: .zero, size: geometry.size)
                    Path { path in
                        path.addRect(bounds)
                        path.addPath(shape.path(in: bounds.insetBy(dx: margin, dy: margin)))
                    }
                    .fill(style: FillStyle(eoFill: true))
                }
            )
            .padding(-margin)
    }
}
