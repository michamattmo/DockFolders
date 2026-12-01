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
            }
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
    /// Folders whose Dock tile shows an old name or icon.
    @Published private(set) var stale: Set<UUID> = []
    @Published private(set) var busy = false

    private let dockQueue = DispatchQueue(label: "dockfolders.dock", qos: .userInitiated)

    init() {
        folders = FolderStore.load()
        selection = folders.first?.id
        refreshDockState()
    }

    /// In-memory folders for rendering screenshots; nothing is read from or saved to disk.
    init(demo: [DockFolder], selection: UUID?) {
        folders = demo
        self.selection = selection
        inDock = Set(demo.map(\.id))
    }

    func folder(_ id: UUID) -> DockFolder? {
        folders.first { $0.id == id }
    }

    /// Picks up apps that were dropped onto a folder's Dock tile while this window was in the background.
    func reloadFromDisk() {
        let onDisk = FolderStore.load()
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
        // App order and membership show up live in the popup; only the icon and name need a Dock refresh.
        if inDock.contains(folder.id) {
            if Installer.needsUpdate(folder) { stale.insert(folder.id) } else { stale.remove(folder.id) }
        }
    }

    func addApps(_ urls: [URL], to id: UUID) {
        guard var folder = folder(id) else { return }
        for url in urls where url.pathExtension == "app" && !folder.apps.contains(url.path) {
            folder.apps.append(url.path)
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

    func removeFromDock(_ id: UUID) {
        guard let folder = folder(id) else { return }
        runDockWork { try Installer.uninstall(folder) }
    }

    /// Dock changes restart the Dock and wait for it, so they never run on the main thread.
    private func runDockWork(_ work: @escaping () throws -> Void) {
        busy = true
        dockQueue.async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                self.busy = false
                if case .failure(let error) = result { self.errorMessage = error.localizedDescription }
                self.refreshDockState()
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
                        Image(nsImage: FolderIcon.image(apps: folder.apps, tint: folder.tint, size: 64))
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
                Image(nsImage: FolderIcon.image(apps: current.apps, tint: current.tint, size: 256))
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
                            Button("Update Dock Icon") { model.putInDock(id) }
                                .buttonStyle(.borderedProminent)
                                .disabled(!model.stale.contains(id) || model.busy)
                            Button("Remove from Dock") { model.removeFromDock(id) }
                                .disabled(model.busy)
                        } else {
                            Button("Add to Dock") { model.putInDock(id) }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.busy)
                        }
                        if model.busy {
                            ProgressView().controlSize(.small)
                            Text("Updating the Dock…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(inDock
                         ? (model.stale.contains(id) ? "Name or icon changed — update to refresh the Dock (it restarts briefly)." : "In the Dock. App changes show up immediately.")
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
                    ForEach(current.apps, id: \.self) { path in
                        AppRow(path: path) {
                            folder.wrappedValue.apps.removeAll { $0 == path }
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
    let path: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: AppInfo.icon(for: path))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(AppInfo.name(for: path))
                Text(AppInfo.exists(path) ? path : "Missing: \(path)")
                    .font(.caption)
                    .foregroundStyle(AppInfo.exists(path) ? Color.secondary : Color.red)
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
