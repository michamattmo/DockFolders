import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ManagerApp: App {
    @StateObject private var model = ManagerModel()

    var body: some Scene {
        WindowGroup("Dock Folders") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 780, minHeight: 500)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Folder") { model.addFolder() }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .newItem) {
                Button("Rebuild All Dock Folders") { model.rebuildAll() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Restart Dock") { model.restartDock() }
                    .help("Use this if a folder icon in the Dock still looks old")
            }
        }

        Settings {
            HoverSettings()
                .environmentObject(model)
        }
    }
}

final class ManagerModel: ObservableObject {
    @Published var folders: [DockFolder] {
        didSet { FolderStore.save(folders) }
    }
    @Published var selection: UUID?
    @Published var errorMessage: String?
    /// Folders currently in the Dock.
    @Published private(set) var inDock: Set<UUID> = []
    /// Folders whose Dock tile is out of date (only a rename still needs a manual update).
    @Published private(set) var stale: Set<UUID> = []
    @Published private(set) var busy = false
    @Published private(set) var refreshingIcon: Set<UUID> = []

    private let dockQueue = DispatchQueue(label: "dockfolders.dock", qos: .userInitiated)
    private var pendingRefresh: [UUID: DispatchWorkItem] = [:]

    // MARK: Hover

    @Published var hoverEnabled = UserDefaults.standard.bool(forKey: Hover.enabledKey) {
        didSet {
            guard hoverEnabled != oldValue else { return }
            UserDefaults.standard.set(hoverEnabled, forKey: Hover.enabledKey)
            if hoverEnabled {
                runDockWork { try Hover.install() }
            } else {
                runDockWork { Hover.uninstall() }
            }
        }
    }
    @Published var hoverDelay: Double = {
        let value = UserDefaults.standard.double(forKey: Hover.delayKey)
        return value > 0 ? value : Hover.defaultDelay
    }() {
        didSet { UserDefaults.standard.set(hoverDelay, forKey: Hover.delayKey) }
    }
    /// Nil until the helper has reported whether it has Accessibility permission.
    @Published private(set) var hoverTrusted: Bool?
    @Published private(set) var hoverRunning = false
    private var hoverStatusTimer: Timer?

    init() {
        folders = Self.loadHealed()
        selection = folders.first?.id
        refreshDockState()
        updateOutdatedLaunchers()
        startHover()
    }

    /// Keeps the hover helper installed, current and running while hover is on.
    private func startHover() {
        guard hoverEnabled else { return }
        if Hover.isOutdated || !Hover.isInstalled || !Hover.isRunning {
            dockQueue.async {
                do { try Hover.install() } catch {
                    DispatchQueue.main.async { self.errorMessage = "Couldn't start hover: \(error.localizedDescription)" }
                }
            }
        }
        refreshHoverStatus()
        hoverStatusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshHoverStatus()
        }
    }

    func refreshHoverStatus() {
        hoverRunning = Hover.isRunning
        hoverTrusted = hoverEnabled ? Hover.isTrusted : nil
        if hoverEnabled && hoverStatusTimer == nil {
            hoverStatusTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.refreshHoverStatus()
            }
        }
    }

    /// In-memory folders for rendering screenshots; nothing is read from or saved to disk.
    init(demo: [DockFolder], selection: UUID?) {
        hoverEnabled = false
        folders = demo
        self.selection = selection
        inDock = Set(demo.map(\.id))
    }

    /// Loads folders and updates the paths of apps that were renamed or moved.
    private static func loadHealed() -> [DockFolder] {
        var folders = FolderStore.load()
        var changed = false
        for index in folders.indices where folders[index].heal() { changed = true }
        if changed { FolderStore.save(folders) }
        return folders
    }

    func folder(_ id: UUID) -> DockFolder? {
        folders.first { $0.id == id }
    }

    /// Picks up apps that were dropped onto a folder's Dock tile while this window was in the background.
    func reloadFromDisk() {
        let onDisk = Self.loadHealed()
        if onDisk != folders { folders = onDisk }
        if let selection, folder(selection) == nil { self.selection = folders.first?.id }
        refreshDockState()
    }

    func refreshDockState() {
        let snapshot = folders
        dockQueue.async {
            let inDock = Set(snapshot.filter(Installer.isInDock).map(\.id))
            let stale = Set(snapshot.filter(Installer.needsUpdate).map(\.id))
            DispatchQueue.main.async {
                self.inDock = inDock
                self.stale = stale
                // Icon changes that don't need a rename are applied automatically.
                for folder in snapshot where stale.contains(folder.id) && !Installer.needsRename(folder) {
                    self.scheduleIconRefresh(folder.id)
                }
            }
        }
    }

    /// After an app update, launchers built by the old version are rebuilt in place.
    private func updateOutdatedLaunchers() {
        let snapshot = folders
        dockQueue.async {
            var failures: [String] = []
            for folder in Installer.outdated(snapshot) {
                do { try Installer.install(folder) } catch { failures.append("\(folder.name): \(error.localizedDescription)") }
            }
            DispatchQueue.main.async {
                if !failures.isEmpty { self.errorMessage = "Couldn't update some folders:\n" + failures.joined(separator: "\n") }
                self.refreshDockState()
            }
        }
    }

    func addFolder() {
        var name = "New Folder"
        var counter = 2
        while folders.contains(where: { $0.name == name }) {
            name = "New Folder \(counter)"
            counter += 1
        }
        let folder = DockFolder(name: name)
        folders.append(folder)
        selection = folder.id
    }

    func update(_ folder: DockFolder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }), folders[index] != folder else { return }
        folders[index] = folder
        guard inDock.contains(folder.id) else { return }
        if Installer.needsUpdate(folder) { stale.insert(folder.id) } else { stale.remove(folder.id) }
        // Colour and app changes refresh the Dock icon by themselves; a rename waits for the button,
        // because it moves the launcher and restarts the Dock.
        if !Installer.needsRename(folder) { scheduleIconRefresh(folder.id) }
    }

    /// Refreshes a folder's Dock icon shortly after the last change (no Dock restart).
    private func scheduleIconRefresh(_ id: UUID) {
        pendingRefresh[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let folder = self.folder(id), self.inDock.contains(id),
                  Installer.needsUpdate(folder), !Installer.needsRename(folder) else { return }
            self.refreshingIcon.insert(id)
            self.dockQueue.async {
                let result = Result { try Installer.install(folder) }
                DispatchQueue.main.async {
                    self.refreshingIcon.remove(id)
                    if case .failure(let error) = result { self.errorMessage = error.localizedDescription }
                    if let latest = self.folder(id), !Installer.needsUpdate(latest) { self.stale.remove(id) }
                }
            }
        }
        pendingRefresh[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    func addApps(_ urls: [URL], to id: UUID) {
        guard var folder = folder(id) else { return }
        for url in urls where url.pathExtension == "app" && !folder.contains(path: url.path) {
            folder.apps.append(AppRef(path: url.path))
        }
        update(folder)
    }

    func delete(_ id: UUID) {
        guard let folder = folder(id) else { return }
        folders.removeAll { $0.id == id }
        selection = folders.first?.id
        runDockWork { try Installer.uninstall(folder) }
    }

    func putInDock(_ id: UUID) {
        guard let folder = folder(id) else { return }
        runDockWork { try Installer.install(folder) }
    }

    func rebuildAll() {
        let snapshot = folders
        runDockWork { try Installer.rebuildAll(snapshot) }
    }

    func restartDock() {
        runDockWork { Dock.restart() }
    }

    func removeFromDock(_ id: UUID) {
        guard let folder = folder(id) else { return }
        runDockWork { try Installer.uninstall(folder) }
    }

    /// Dock changes can restart the Dock and wait for it, so they never run on the main thread.
    private func runDockWork(_ work: @escaping () throws -> Void) {
        busy = true
        dockQueue.async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                self.busy = false
                if case .failure(let error) = result { self.errorMessage = error.localizedDescription }
                self.refreshDockState()
                self.refreshHoverStatus()
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: ManagerModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.folders) { folder in
                    HStack(spacing: 10) {
                        Image(nsImage: FolderIcon.image(apps: folder.paths, tint: folder.tint, size: 64))
                            .resizable()
                            .frame(width: 30, height: 30)
                        Text(folder.name)
                            .lineLimit(1)
                        Spacer()
                        if model.inDock.contains(folder.id) {
                            Image(systemName: "dock.rectangle")
                                .foregroundStyle(.secondary)
                                .help("In the Dock")
                        }
                    }
                    .tag(folder.id)
                }
                .onMove { model.folders.move(fromOffsets: $0, toOffset: $1) }
            }
            .safeAreaInset(edge: .bottom) {
                if model.hoverEnabled && model.hoverTrusted == false {
                    HoverPermissionBanner()
                        .padding(10)
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
            .toolbar {
                ToolbarItem {
                    Button(action: model.addFolder) {
                        Label("New Folder", systemImage: "folder.badge.plus")
                    }
                }
            }
        } detail: {
            if let id = model.selection, model.folder(id) != nil {
                FolderDetail(id: id)
                    .id(id)
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "square.grid.3x3.square")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Group apps into folders that live in your Dock.")
                        .foregroundStyle(.secondary)
                    Button("New Folder", action: model.addFolder)
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reloadFromDisk()
        }
    }
}

struct FolderDetail: View {
    @EnvironmentObject private var model: ManagerModel
    let id: UUID
    @State private var dropTargeted = false

    private var folder: Binding<DockFolder> {
        Binding(
            get: { model.folder(id) ?? DockFolder(name: "") },
            set: { model.update($0) }
        )
    }

    var body: some View {
        let current = folder.wrappedValue
        let inDock = model.inDock.contains(id)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 22) {
                Image(nsImage: FolderIcon.image(apps: current.paths, tint: current.tint, size: 256))
                    .resizable()
                    .frame(width: 116, height: 116)

                VStack(alignment: .leading, spacing: 12) {
                    TextField("Folder name", text: folder.name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 24, weight: .semibold))

                    HStack(spacing: 9) {
                        ForEach(FolderTint.allCases) { tint in
                            Circle()
                                .fill(LinearGradient(colors: [Color(nsColor: tint.colors.top), Color(nsColor: tint.colors.bottom)],
                                                     startPoint: .top, endPoint: .bottom))
                                .frame(width: 18, height: 18)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.primary.opacity(current.tint == tint ? 0.8 : 0), lineWidth: 2)
                                        .padding(-4)
                                )
                                .contentShape(Circle())
                                .onTapGesture { folder.wrappedValue.tint = tint }
                                .help(tint.rawValue.capitalized)
                        }
                    }

                    HStack(spacing: 10) {
                        if inDock {
                            if model.stale.contains(id) && Installer.needsRename(current) {
                                Button("Update Dock") { model.putInDock(id) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.busy)
                            }
                            Button("Remove from Dock") { model.removeFromDock(id) }
                                .disabled(model.busy)
                        } else {
                            Button("Add to Dock") { model.putInDock(id) }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.busy)
                        }
                        if model.busy || model.refreshingIcon.contains(id) {
                            ProgressView().controlSize(.small)
                            Text(model.busy ? "Updating the Dock…" : "Updating icon…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(inDock
                         ? (model.stale.contains(id) && Installer.needsRename(current)
                            ? "Renamed. Click Update Dock to rename it in the Dock (the Dock restarts briefly)."
                            : "In the Dock. Changes to apps and colour update the Dock icon automatically.")
                         : "Adds a folder tile to the right of your Dock apps (the Dock restarts briefly).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(24)

            Divider()

            HStack {
                Text(current.apps.count == 1 ? "1 app" : "\(current.apps.count) apps")
                    .font(.headline)
                Text("· drag to reorder, first 9 appear on the icon")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    pickApps()
                } label: {
                    Label("Add Apps…", systemImage: "plus")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)

            if current.apps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.app")
                        .font(.system(size: 40, weight: .light))
                    Text("Drop apps here from Finder or the Dock")
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(current.apps, id: \.self) { ref in
                        AppRow(ref: ref) {
                            folder.wrappedValue.apps.removeAll { $0 == ref }
                        }
                    }
                    .onMove { folder.wrappedValue.apps.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { folder.wrappedValue.apps.remove(atOffsets: $0) }
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .opacity(dropTargeted ? 1 : 0)
                .padding(4)
        )
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { model.addApps([url], to: id) }
                }
            }
            return true
        }
        .toolbar {
            ToolbarItem {
                Button(role: .destructive) {
                    model.delete(id)
                } label: {
                    Label("Delete Folder", systemImage: "trash")
                }
                .help("Delete this folder and remove it from the Dock")
            }
        }
    }

    private func pickApps() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        if panel.runModal() == .OK {
            model.addApps(panel.urls, to: id)
        }
    }
}

private struct AppRow: View {
    let ref: AppRef
    let onRemove: () -> Void

    var body: some View {
        let resolved = ref.resolvedPath
        let path = resolved ?? ref.path
        HStack(spacing: 10) {
            Image(nsImage: AppInfo.icon(for: path))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(AppInfo.name(for: path))
                Text(resolved != nil ? path : "Missing: \(path)")
                    .font(.caption)
                    .foregroundStyle(resolved != nil ? Color.secondary : Color.red)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(action: onRemove) {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove from folder")
        }
        .padding(.vertical, 2)
    }
}

/// Explains how to give the hover helper Accessibility permission.
private struct HoverPermissionBanner: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Hover needs permission", systemImage: "hand.raised")
                .font(.callout.weight(.semibold))
            Text("Turn on “Dock Folders Hover” under Accessibility. If it's already on, switch it off and on again.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Accessibility Settings") { Hover.openAccessibilitySettings() }
                .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.15)))
    }
}

/// Dock Folders → Settings… (⌘,)
struct HoverSettings: View {
    @EnvironmentObject private var model: ManagerModel

    var body: some View {
        Form {
            Section {
                Toggle("Open folders when the mouse rests on them in the Dock", isOn: $model.hoverEnabled)
                    .disabled(model.busy)
                LabeledContent("Delay") {
                    HStack {
                        Slider(value: $model.hoverDelay, in: 0.1...1.0, step: 0.05)
                            .frame(width: 180)
                        Text(String(format: "%.2f s", model.hoverDelay))
                            .monospacedDigit()
                            .frame(width: 50, alignment: .trailing)
                    }
                }
                .disabled(!model.hoverEnabled)
            } footer: {
                Text("A folder opened by hovering doesn't take focus from the app you're in. Click into it to type to filter. Clicking the Dock icon works as before.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if model.hoverEnabled {
                Section("Status") {
                    LabeledContent("Hover helper", value: model.busy ? "Starting…" : (model.hoverRunning ? "Running" : "Not running"))
                    LabeledContent("Accessibility permission") {
                        switch model.hoverTrusted {
                        case true?: Label("Granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case false?: Label("Needed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        case nil: Text("Checking…").foregroundStyle(.secondary)
                        }
                    }
                    if model.hoverTrusted == false {
                        Text("Turn on “Dock Folders Hover” in System Settings → Privacy & Security → Accessibility. Because Dock Folders is signed locally, macOS forgets this when the hover helper is updated (not on every update): then switch it off and on again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Open Accessibility Settings") { Hover.openAccessibilitySettings() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { model.refreshHoverStatus() }
    }
}
