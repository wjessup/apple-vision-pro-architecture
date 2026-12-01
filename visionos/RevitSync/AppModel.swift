import Foundation
import Observation

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case failed(String)
}

/// Where a model load is, shown in the window and on the tools panel.
struct LoadProgress: Equatable {
    let level: String
    /// The level's current stage, e.g. "tracing floor plan".
    var step: String
    /// 1-based, among the levels this load reads.
    let index: Int
    let count: Int
    /// File bytes of the levels read before this one, and of all the levels this load reads.
    let bytesBefore: Int64
    let bytesTotal: Int64
    let levelStartedAt: Date

    /// 0...1 by file size, since one big level can take most of the time.
    var fraction: Double {
        bytesTotal > 0 ? Double(bytesBefore) / Double(bytesTotal) : Double(index - 1) / Double(max(count, 1))
    }
}

enum SyncPhase: Equatable {
    case idle
    case loading(LoadProgress)
}

enum DownloadState: Equatable {
    case downloading(revision: Int, received: Int64, total: Int64)
    case failed(String)
}

struct ProjectRow: Identifiable {
    let id: String
    let name: String
    let revision: Int
    let savedRevision: Int?
    let download: DownloadState?

    /// 0...1 while downloading.
    var downloadFraction: Double? {
        guard case .downloading(_, let received, let total) = download else { return nil }
        return total > 0 ? min(1, Double(received) / Double(total)) : 0
    }

    var subtitle: String {
        let saved = savedRevision.map { "Revision \($0) on this device" }
        switch download {
        case .downloading(let revision, let received, let total):
            let percent = Int((downloadFraction ?? 0) * 100)
            let progress = "\(percent)% · \(Self.megabytes(received)) of \(Self.megabytes(total))"
            return saved.map { "\($0) · downloading \(revision): \(progress)" } ?? "Downloading \(progress)"
        case .failed(let message):
            return [saved, "Download failed: \(message)"].compactMap { $0 }.joined(separator: " · ")
        case nil:
            guard let savedRevision else { return "Revision \(revision) · not downloaded" }
            return savedRevision == revision
                ? "Revision \(savedRevision) · on this device"
                : "Revision \(savedRevision) on this device · \(revision) on server"
        }
    }

    static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_048_576).rounded())) MB"
    }
}

extension InterruptedStep {
    var message: String {
        let free = freeMemory.map { " · \(ProjectRow.megabytes(Int64($0))) free" } ?? ""
        let why = cause.map { " Last record: \($0)" }
            ?? (underDebugger == true
                ? " No crash or freeze was recorded. It was running from Xcode, which stops a crashing app in Xcode (it looks frozen) before it can log anything: the reason is in Xcode's debug console."
                : " No crash or freeze was recorded, so it was ended from outside: stopped from Xcode, force quit, or closed by visionOS, usually for using too much memory.")
        return "Revit Sync closed unexpectedly while \(step) (\(projectName))\(free).\(why)"
    }
}

@MainActor
@Observable
final class AppModel {
    static let immersiveSpaceID = "model"
    static let mainWindowID = "main"

    var serverURLString: String = UserDefaults.standard.string(forKey: "serverURL") ?? "" {
        didSet { UserDefaults.standard.set(serverURLString, forKey: "serverURL") }
    }
    var discovered: [DiscoveredServer] = []
    var connection: ConnectionState = .disconnected
    var projects: [ProjectSummary] = []
    /// The open project: the one loaded into the scene.
    var selectedProjectID: String? = UserDefaults.standard.string(forKey: "selectedProject") {
        didSet { UserDefaults.standard.set(selectedProjectID, forKey: "selectedProject") }
    }
    var library: [String: Manifest] = ModelLibrary.manifests()
    var downloads: [String: DownloadState] = [:]
    var manifest: Manifest?
    var loadedRevision: Int?
    var pendingRevision: Int?
    var autoReload = true
    var phase: SyncPhase = .idle
    var lastError: String?
    /// What the previous session was doing when it ended unexpectedly; cleared by Dismiss or by opening that project.
    var lastProblem: InterruptedStep?
    var diagnosticsStatus: String?
    private var loadOptions: [String: LoadOptions] = [:]
    var immersiveOpen = false {
        didSet { sharing.immersiveOpen = immersiveOpen }
    }
    var locked = UserDefaults.standard.bool(forKey: "lockPosition") {
        didSet {
            UserDefaults.standard.set(locked, forKey: "lockPosition")
            scene.setLocked(locked)
        }
    }
    var showScanMesh = false {
        didSet { scene.scanMesh.isVisible = showScanMesh }
    }
    var showAnchors = UserDefaults.standard.bool(forKey: "showAnchors") {
        didSet {
            UserDefaults.standard.set(showAnchors, forKey: "showAnchors")
            scene.anchorMarkers.isEnabled = showAnchors
        }
    }
    var placementMode = PlacementMode(rawValue: UserDefaults.standard.string(forKey: "placementMode") ?? "") ?? .basic {
        didSet {
            UserDefaults.standard.set(placementMode.rawValue, forKey: "placementMode")
            scene.setMode(placementMode)
        }
    }

    var followMe = UserDefaults.standard.object(forKey: "followMe") as? Bool ?? true {
        didSet { UserDefaults.standard.set(followMe, forKey: "followMe") }
    }

    let scene: SceneController
    let sharing: SiteSharing

    private var client: SyncClient?
    private var eventTask: Task<Void, Never>?
    private var inFlightSync: Task<Void, Never>?
    private var downloadTasks: [String: (id: UUID, revision: Int, task: Task<Manifest, Error>)] = [:]
    private var downloadQueue: Task<Void, Never>?
    private var downloadQueueAgain = false
    private let browser = ServerBrowser()

    init() {
        let problem = Diagnostics.start(appVersion: ContentView.appVersion)
        Diagnostics.collectSystemReports()
        let scene = SceneController(legacyProject: UserDefaults.standard.string(forKey: "selectedProject"))
        self.scene = scene
        sharing = SiteSharing(scene: scene)
        lastProblem = problem
        scene.setMode(placementMode)
        // didSet does not run for the saved values.
        scene.setLocked(locked)
        scene.anchorMarkers.isEnabled = showAnchors
        // A project whose load the last session died in is not reopened, so a crash can't repeat at every launch.
        if let id = selectedProjectID, library[id] != nil, lastProblem?.project != id {
            Diagnostics.log("Reopening \(library[id]?.name ?? id) from last session")
            activateScene(project: id)
        } else {
            selectedProjectID = nil
            UserDefaults.standard.removeObject(forKey: "selectedProject")
        }
        // Started here rather than from the window, which "Bring window here" closes and reopens.
        startDiscovery()
        Task { await sync() }
        Task {
            if !serverURLString.isEmpty { await connect() }
        }
    }

    var projectRows: [ProjectRow] {
        var rows: [String: ProjectRow] = library.mapValues {
            ProjectRow(id: $0.project, name: $0.name, revision: $0.revision, savedRevision: $0.revision, download: downloads[$0.project])
        }
        if connection == .connected {
            for project in projects {
                rows[project.id] = ProjectRow(id: project.id, name: project.name, revision: project.revision,
                                              savedRevision: library[project.id]?.revision, download: downloads[project.id])
            }
        }
        return rows.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func options(for project: String) -> LoadOptions {
        loadOptions[project] ?? LoadOptions.load(project: project)
    }

    func setOptions(_ options: LoadOptions, for project: String) {
        loadOptions[project] = options
        options.save(project: project)
    }

    /// The open project's options were changed since it was loaded; they apply on Reopen.
    func needsReopen(_ project: String) -> Bool {
        project == selectedProjectID && scene.options != options(for: project)
    }

    private func startDiscovery() {
        browser.start { [weak self] servers in
            self?.discovered = servers
        }
    }

    func connect(to url: URL? = nil) async {
        if let url { serverURLString = url.absoluteString }
        guard let base = URL(string: serverURLString.trimmingCharacters(in: .whitespaces)), base.host != nil else {
            connection = .failed("Enter the server address, e.g. http://192.168.1.20:8787")
            return
        }
        eventTask?.cancel()
        connection = .connecting
        lastError = nil
        Diagnostics.log("Connecting to \(base.absoluteString)")
        let client = SyncClient(baseURL: base)
        self.client = client
        do {
            projects = try await client.projects()
            connection = .connected
            Diagnostics.log("Connected; \(projects.count) projects on the server")
        } catch {
            connection = .failed(error.localizedDescription)
            Diagnostics.log("Connect failed: \(error.localizedDescription)")
            return
        }
        eventTask = Task { await listen(client) }
        downloadAll()
        Task { await uploadDiagnostics() }
    }

    /// Opens a project with its current load options. Opening the open project again only syncs it,
    /// unless its options changed (Reopen), which reloads it from the files on the device.
    func select(projectID: String) async {
        let options = options(for: projectID)
        if lastProblem?.project == projectID { lastProblem = nil }
        guard projectID != selectedProjectID || options != scene.options else {
            await sync()
            return
        }
        await inFlightSync?.value
        Diagnostics.log("Opening \(projectRows.first { $0.id == projectID }?.name ?? projectID): find corners \(options.findCorners), tap shapes at load \(options.prepareTapShapes)")
        selectedProjectID = projectID
        activateScene(project: projectID)
        manifest = nil
        loadedRevision = nil
        pendingRevision = nil
        lastError = nil
        await sync()
    }

    private func activateScene(project: String) {
        let options = options(for: project)
        scene.activate(project: project, options: options)
        if !scene.lockedCorners.isEmpty {
            placementMode = .corners
        } else if placementMode == .corners, !options.findCorners {
            placementMode = .basic
        }
    }

    func sync() async {
        await inFlightSync?.value
        guard let selectedProjectID else { return }
        let task = Task {
            defer { phase = .idle }
            do {
                if loadedRevision == nil, let saved = library[selectedProjectID] {
                    try await apply(saved)
                }
                if connection == .connected, projects.contains(where: { $0.id == selectedProjectID }) {
                    let latest = try await ensureDownloaded(selectedProjectID)
                    if latest.revision != loadedRevision { try await apply(latest) }
                }
            } catch is CancellationError {
            } catch {
                lastError = error.localizedDescription
                Diagnostics.log("Sync failed: \(error.localizedDescription)")
            }
        }
        inFlightSync = task
        await task.value
        if inFlightSync == task { inFlightSync = nil }
    }

    func loadPending() async {
        pendingRevision = nil
        await sync()
    }

    func dismissProblem() {
        lastProblem = nil
    }

    // MARK: Downloads

    /// Downloads every server project the device doesn't have at the server's revision, one at a
    /// time, the open project first. Failures show on their row and are retried on the next call.
    private func downloadAll() {
        guard downloadQueue == nil else {
            downloadQueueAgain = true
            return
        }
        downloadQueue = Task {
            repeat {
                downloadQueueAgain = false
                let order = projects.sorted { ($0.id == selectedProjectID ? 0 : 1) < ($1.id == selectedProjectID ? 0 : 1) }
                for project in order where connection == .connected && (library[project.id]?.revision ?? 0) < project.revision {
                    _ = try? await ensureDownloaded(project.id)
                }
            } while downloadQueueAgain
            downloadQueue = nil
        }
    }

    func retryDownload(_ project: String) {
        downloads[project] = nil
        downloadAll()
    }

    /// The server's latest manifest for the project, with every file on the device. Callers for the
    /// same revision share one download; a newer revision cancels the older one.
    func ensureDownloaded(_ project: String) async throws -> Manifest {
        guard let client, connection == .connected else { throw SyncError(message: "Not connected to the server.") }
        let manifest = try await client.manifest(project: project)
        if let saved = library[project], saved.revision == manifest.revision { return saved }
        if let running = downloadTasks[project] {
            if running.revision == manifest.revision { return try await running.task.value }
            running.task.cancel()
        }
        let id = UUID()
        let task = Task { try await download(manifest, client: client) }
        downloadTasks[project] = (id, manifest.revision, task)
        defer { if downloadTasks[project]?.id == id { downloadTasks[project] = nil } }
        return try await task.value
    }

    private func download(_ manifest: Manifest, client: SyncClient) async throws -> Manifest {
        let project = manifest.project
        let missing = manifest.partitions.filter {
            !FileManager.default.fileExists(atPath: ModelLibrary.assetURL(project: project, partition: $0).path)
        }
        let total = Int64(manifest.partitions.reduce(0) { $0 + $1.bytes })
        var done = total - Int64(missing.reduce(0) { $0 + $1.bytes })
        downloads[project] = .downloading(revision: manifest.revision, received: done, total: total)
        Diagnostics.log("Downloading \(manifest.name) revision \(manifest.revision): \(missing.count) of \(manifest.partitions.count) files, \(ProjectRow.megabytes(total - done))")
        do {
            for partition in missing {
                try Task.checkCancellation()
                let base = done
                try await client.download(
                    project: project, partition: partition,
                    to: ModelLibrary.assetURL(project: project, partition: partition)
                ) { [weak self] received in
                    Task { @MainActor in
                        guard let self, case .downloading(manifest.revision, _, _) = self.downloads[project] else { return }
                        self.downloads[project] = .downloading(revision: manifest.revision, received: base + received, total: total)
                    }
                }
                done += Int64(partition.bytes)
                downloads[project] = .downloading(revision: manifest.revision, received: done, total: total)
            }
            try ModelLibrary.save(manifest)
            library[project] = manifest
            downloads[project] = nil
            if let index = projects.firstIndex(where: { $0.id == project }), projects[index].revision < manifest.revision {
                projects[index] = ProjectSummary(id: project, name: manifest.name, revision: manifest.revision, updatedAt: projects[index].updatedAt)
            }
            Diagnostics.log("Downloaded \(manifest.name) revision \(manifest.revision)")
            return manifest
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                Diagnostics.log("Download of \(manifest.name) revision \(manifest.revision) replaced by a newer one")
                throw CancellationError()
            }
            downloads[project] = .failed(error.localizedDescription)
            Diagnostics.log("Download of \(manifest.name) failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: Server events

    private func listen(_ client: SyncClient) async {
        do {
            for try await event in client.events() {
                switch event {
                case .hello:
                    await refreshProjects(client)
                    if selectedProjectID != nil { await updated(revision: nil) }
                case .sceneUpdated(let project, let revision, _, _):
                    Diagnostics.log("Server has revision \(revision) of \(project)")
                    await refreshProjects(client)
                    if project == selectedProjectID { await updated(revision: revision) }
                case .unknown:
                    continue
                }
            }
        } catch {
            if !Task.isCancelled {
                connection = .failed("Lost connection: \(error.localizedDescription)")
                Diagnostics.log("Lost connection: \(error.localizedDescription)")
            }
        }
    }

    private func refreshProjects(_ client: SyncClient) async {
        if let list = try? await client.projects() { projects = list }
        downloadAll()
    }

    private func updated(revision: Int?) async {
        if autoReload {
            await sync()
            return
        }
        // Offered only once its files are on the device.
        guard let id = selectedProjectID, let latest = try? await ensureDownloaded(id),
              latest.revision != loadedRevision else { return }
        pendingRevision = latest.revision
    }

    // MARK: Loading

    private func apply(_ manifest: Manifest) async throws {
        let before = scene.loadedPartitions
        let after = Set(manifest.partitions.map(\.id))
        for id in before.keys where !after.contains(id) {
            scene.remove(partitionID: id)
        }
        Diagnostics.log("Loading \(manifest.name) revision \(manifest.revision)")
        let changed = manifest.partitions.filter { before[$0.id] != $0.sha256 }
        let bytesTotal = changed.reduce(Int64(0)) { $0 + Int64($1.bytes) }
        var bytesBefore: Int64 = 0
        for (offset, partition) in changed.enumerated() {
            defer { bytesBefore += Int64(partition.bytes) }
            let file = ModelLibrary.assetURL(project: manifest.project, partition: partition)
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw SyncError(message: "Connect to the server to download \(partition.name).")
            }
            // A rough allowance: the file, its decoded meshes and the floor-plan/tap-shape work on them.
            if let free = Diagnostics.freeMemory {
                let needed = UInt64(partition.bytes) * 3 + 200 * 1_048_576
                if free < needed {
                    Diagnostics.log("Not loading \(partition.name): \(partition.bytes) bytes, \(free) bytes free, \(needed) wanted")
                    throw SyncError(message: "Not enough free memory to load \(partition.name) (file \(ProjectRow.megabytes(Int64(partition.bytes))), \(ProjectRow.megabytes(Int64(free))) free). Try turning off the loading options or exporting a smaller view.")
                }
            }
            Diagnostics.log("\(partition.name): \(ProjectRow.megabytes(Int64(partition.bytes))) .\(file.pathExtension) file")
            defer { Diagnostics.end() }
            var progress = LoadProgress(level: partition.name, step: "", index: offset + 1, count: changed.count,
                                        bytesBefore: bytesBefore, bytesTotal: bytesTotal, levelStartedAt: Date())
            try await scene.replace(partitionID: partition.id, name: partition.name, sha256: partition.sha256, fileURL: file) { step in
                progress.step = step
                phase = .loading(progress)
                Diagnostics.begin("loading \(partition.name): \(step)", project: manifest.project, projectName: manifest.name)
            }
        }
        phase = .idle
        self.manifest = manifest
        loadedRevision = manifest.revision
        pendingRevision = nil
        Diagnostics.log("Loaded \(manifest.name) revision \(manifest.revision)")
    }

    // MARK: Diagnostics

    /// Sends the logs and crash reports the server doesn't have yet.
    func uploadDiagnostics() async {
        guard let client, connection == .connected else {
            diagnosticsStatus = "Connect to a server to send logs."
            return
        }
        var sent = 0
        for file in Diagnostics.unsentFiles() {
            guard let data = try? Data(contentsOf: file) else { continue }
            do {
                try await client.uploadDiagnostic(device: sharing.name, filename: file.lastPathComponent, data: data)
                Diagnostics.markSent(file)
                sent += 1
            } catch {
                diagnosticsStatus = "Couldn't send \(file.lastPathComponent): \(error.localizedDescription)"
                Diagnostics.log(diagnosticsStatus!)
                return
            }
        }
        diagnosticsStatus = "Sent \(sent) file\(sent == 1 ? "" : "s") to the server's diagnostics folder."
    }
}
