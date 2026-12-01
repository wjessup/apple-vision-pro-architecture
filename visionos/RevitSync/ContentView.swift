import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [String] = []

    var body: some View {
        TabView {
            NavigationStack(path: $path) {
                Form {
                    if let problem = model.lastProblem {
                        Section {
                            ProblemNotice(problem: problem) {
                                path.append(problem.project)
                                Task { await open(problem.project) }
                            }
                        }
                    }
                    projectSection
                    otherHeadsetsSection
                }
                .navigationTitle("Projects")
                .navigationDestination(for: String.self) { id in
                    ProjectPage(projectID: id)
                }
            }
            .tabItem { Label("Projects", systemImage: "building.2") }

            NavigationStack {
                Form {
                    serverSection
                    DiagnosticsSection()
                    Section("About") {
                        LabeledContent("Version", value: Self.appVersion)
                    }
                }
                .navigationTitle("Connection")
            }
            .tabItem { Label("Connection", systemImage: connectionIcon) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.scene.scanMesh.saveLive() }
            guard phase == .active, case .failed = model.connection else { return }
            Task { await model.connect() }
        }
    }

    static let appVersion: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }()

    private func open(_ project: String) async {
        let selecting = Task { await model.select(projectID: project) }
        if !model.immersiveOpen {
            await openImmersiveSpace(id: AppModel.immersiveSpaceID)
        }
        await selecting.value
    }

    private var connectionIcon: String {
        switch model.connection {
        case .connected: "wifi"
        case .connecting: "wifi.exclamationmark"
        case .disconnected, .failed: "wifi.slash"
        }
    }

    private var serverSection: some View {
        @Bindable var model = model
        return Section("Server") {
            ForEach(model.discovered) { server in
                Button {
                    Task { await model.connect(to: server.url) }
                } label: {
                    Label {
                        VStack(alignment: .leading) {
                            Text(server.name)
                            Text(server.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "desktopcomputer")
                    }
                }
            }
            HStack {
                TextField("http://192.168.1.20:8787", text: $model.serverURLString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onSubmit { Task { await model.connect() } }
                Button("Connect") { Task { await model.connect() } }
                    .disabled(model.connection == .connecting)
            }
            connectionRow
        }
    }

    @ViewBuilder
    private var connectionRow: some View {
        switch model.connection {
        case .disconnected:
            Label("Not connected", systemImage: "circle")
        case .connecting:
            Label("Connecting…", systemImage: "circle.dotted")
        case .connected:
            Label("Connected, listening for updates", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var projectSection: some View {
        Section {
            if model.projectRows.isEmpty {
                Text(model.connection == .connected
                     ? "No projects yet. Press “View in Apple Vision Pro” in Revit, or run tools/push_model.py."
                     : "No models on this device yet. Connect to a server in the Connection tab.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.projectRows) { project in
                HStack {
                    Button {
                        path.append(project.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(project.name)
                                Text(project.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(project.download.isFailure ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                                if project.id == model.selectedProjectID {
                                    Text(roomStatus)
                                        .font(.caption)
                                        .foregroundStyle(model.immersiveOpen ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
                                }
                            }
                            Spacer()
                            if let fraction = project.downloadFraction {
                                DownloadRing(fraction: fraction)
                            }
                            if project.id == model.selectedProjectID {
                                Image(systemName: model.immersiveOpen ? "eye" : "eye.slash")
                                    .foregroundStyle(model.immersiveOpen ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if project.download.isFailure {
                        Button("Retry") { model.retryDownload(project.id) }
                            .buttonStyle(.borderless)
                            .disabled(model.connection != .connected)
                    }
                }
            }
        } header: {
            Text("Project")
        } footer: {
            if model.connection == .connected {
                Text("Every project on the server downloads to this headset automatically. Tap one to choose how it loads, then open it.")
            } else {
                Text("Showing models saved on this device. Open the Connection tab to download new projects or updates.")
            }
        }
    }

    /// Whether the open project is loaded and whether the room view is showing it.
    private var roomStatus: String {
        let load = if case .loading = model.phase { "Loading" } else if model.loadedRevision != nil { "Loaded" } else { "Not loaded" }
        return model.immersiveOpen ? "\(load) · showing in the room" : "\(load) · hidden"
    }

    private var otherHeadsetsSection: some View {
        @Bindable var sharing = model.sharing
        let line = sharing.alignmentLine
        return Section("Other headsets") {
            Toggle("Share with nearby headsets", isOn: $sharing.enabled)
            TextField("Headset name", text: $sharing.name)
                .autocorrectionDisabled()
            Label(line.text, systemImage: line.precise ? "checkmark.circle.fill" : "scope")
                .foregroundStyle(line.precise ? AnyShapeStyle(.green) : line.attention ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
            if let problem = sharing.linkProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            ForEach(sharing.peerRows) { row in
                Label {
                    VStack(alignment: .leading) {
                        Text(row.name)
                        Text(row.status)
                            .font(.caption)
                            .foregroundStyle(row.attention ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                } icon: {
                    Image(systemName: row.connected ? "visionpro.fill" : "visionpro")
                        .foregroundStyle(row.connected ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                }
            }
            Button("Line up exactly with SharePlay", systemImage: "shareplay") { sharing.lineUp.start() }
            if let state = sharing.lineUp.state.label {
                Text(state)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("Headsets running Revit Sync nearby find each other over Wi-Fi, with no network or computer needed. They share what they've scanned and agree where the house stands; the last person to place the house at real size moves it for everyone.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private extension Optional where Wrapped == DownloadState {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct DownloadRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 3)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.2), value: fraction)
        }
        .frame(width: 22, height: 22)
        .accessibilityLabel("Downloading \(Int(fraction * 100)) percent")
    }
}

struct ProblemNotice: View {
    @Environment(AppModel.self) private var model
    let problem: InterruptedStep
    let tryAgain: () -> Void

    var body: some View {
        Label(problem.message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
        Text("It wasn't reopened this time. Turning off the loading options on its page usually lets a large model open. Logs are in the Connection tab.")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            Button("Try again", action: tryAgain)
                .buttonStyle(.bordered)
            Button("Dismiss") { model.dismissProblem() }
                .buttonStyle(.bordered)
        }
    }
}

/// One project: choose how it loads, open it, then its revision, placement and scan settings.
struct ProjectPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var confirmClearScan = false
    let projectID: String

    private var row: ProjectRow? { model.projectRows.first { $0.id == projectID } }
    private var isOpen: Bool { model.selectedProjectID == projectID }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row?.name ?? projectID).font(.title3)
                    if let row {
                        Text(row.subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let fraction = row?.downloadFraction {
                    ProgressView(value: fraction)
                }
                if row?.download.isFailure == true {
                    Button("Retry download") { model.retryDownload(projectID) }
                        .disabled(model.connection != .connected)
                }
            }
            if let problem = model.lastProblem, problem.project == projectID {
                Section {
                    ProblemNotice(problem: problem) { Task { await open() } }
                }
            }
            loadingSection
            if isOpen {
                revisionSection
                placementSection
                realWorldSection
            }
        }
        .navigationTitle(row?.name ?? "Project")
    }

    private func open() async {
        let selecting = Task { await model.select(projectID: projectID) }
        if !model.immersiveOpen {
            await openImmersiveSpace(id: AppModel.immersiveSpaceID)
        }
        await selecting.value
    }

    private func option(_ keyPath: WritableKeyPath<LoadOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { model.options(for: projectID)[keyPath: keyPath] },
            set: { value in
                var options = model.options(for: projectID)
                options[keyPath: keyPath] = value
                model.setOptions(options, for: projectID)
            })
    }

    private var loadingSection: some View {
        Section {
            Toggle("Find house corners", isOn: option(\.findCorners))
            Text("Traces each level's floor plan to find the house's four corners, for Corners placement and the check that a model matches the placed house. Slow on big models.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Prepare tap shapes at load", isOn: option(\.prepareTapShapes))
            Text("Builds a tap shape for every part of the model while it loads, so Measure and void picking start instantly. Off: they're built when you first turn on one of those tools, and the model moves only by its blue handle.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !isOpen {
                let downloaded = model.library[projectID] != nil && row?.downloadFraction == nil
                Button {
                    Task { await open() }
                } label: {
                    Label("Open", systemImage: "cube")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!downloaded || model.phase != .idle)
                if !downloaded {
                    Text(row?.download == nil ? "Connect to the server to download this project." : "Opens once the download finishes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if model.needsReopen(projectID) {
                HStack {
                    Label("Changes apply when you reopen", systemImage: "arrow.clockwise")
                    Spacer()
                    Button("Reopen") { Task { await open() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.phase != .idle)
                }
            } else if !model.immersiveOpen {
                // The launch reopen loads the last model without opening the room view.
                Button {
                    Task { await open() }
                } label: {
                    Label("Show in room", systemImage: "eye")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Text("This project is open but hidden: the room view is closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Loading")
        }
    }

    private var revisionSection: some View {
        @Bindable var model = model
        return Section("Revision") {
            if case .loading(let progress) = model.phase {
                LoadingStatus(progress: progress)
            } else if let revision = model.loadedRevision {
                Label("Showing revision \(revision) · \(model.scene.partitionCount) parts", systemImage: "cube")
            }
            if model.scene.buildingTapShapes > 0 {
                HStack {
                    ProgressView()
                    Text("Building tap shapes…")
                }
            }
            if let pending = model.pendingRevision {
                HStack {
                    Label("Revision \(pending) is ready", systemImage: "arrow.down.circle")
                    Spacer()
                    Button("Load now") { Task { await model.loadPending() } }
                }
            }
            Toggle("Reload automatically", isOn: $model.autoReload)
            Button("Sync now") { Task { await model.sync() } }
                .disabled(model.phase != .idle || model.connection != .connected)
            if let error = model.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private var placementSection: some View {
        @Bindable var model = model
        return Section("Placement") {
            if model.scene.footprintMismatch {
                Label("This model's ground-floor corners are more than a foot from the house you placed. It is shown at the same spot anyway; check that its Revit file uses the same project base point.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            PlacementControls()
            Toggle("Tools panel follows me", isOn: $model.followMe)
            if model.immersiveOpen {
                Button("Hide model", systemImage: "eye.slash") {
                    Task { await dismissImmersiveSpace() }
                }
            } else {
                Button("Show model", systemImage: "eye") {
                    Task { await openImmersiveSpace(id: AppModel.immersiveSpaceID) }
                }
            }
        }
    }

    private var realWorldSection: some View {
        @Bindable var model = model
        let scan = model.scene.scanMesh
        return Section("Real world") {
            Toggle("Show scan mesh", isOn: $model.showScanMesh)
            Label(scanStatus, systemImage: "square.grid.3x3")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Show anchors", isOn: $model.showAnchors)
            Text("Posts mark where the headset has pinned the house (tall, with an arrow pointing to Revit north) and the room scan (short). Green: the headset recognises that spot now. Grey: not recognised yet, so its position is estimated. A number on a post is how far drift correction has moved it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Clear scan", role: .destructive) { confirmClearScan = true }
                .disabled(scan.patchCount == 0)
                .confirmationDialog("Clear the scan of the property?", isPresented: $confirmClearScan, titleVisibility: .visible) {
                    Button("Clear scan", role: .destructive) { model.scene.clearScan() }
                } message: {
                    Text("Every piece kept is deleted from the headset, for every model. Scanning starts again from where you are.")
                }
            Text("Trees, people and other real things the headset has scanned hide the parts of the model behind them. Pieces you walk away from are kept and saved on the headset, so the scan grows to cover the whole property and comes back next time, wherever you start. Every model shares this scan and the same placement on the property. Turn this on to see the scan as a cyan wireframe; remembered pieces are dimmer, and other headsets' scans show as a purple wireframe.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var scanStatus: String {
        let scan = model.scene.scanMesh
        let count = "\(scan.patchCount) piece\(scan.patchCount == 1 ? "" : "s") kept"
        return scan.isAligned || scan.rememberedCount == 0 ? count : "\(count) · aligning to previous scan…"
    }
}

struct DiagnosticsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if let problem = model.lastProblem {
                Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            ForEach(Diagnostics.files().prefix(20), id: \.self) { file in
                NavigationLink(file.lastPathComponent) {
                    LogView(file: file)
                }
            }
            Button("Send to server now") { Task { await model.uploadDiagnostics() } }
                .disabled(model.connection != .connected)
            if let status = model.diagnosticsStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Each session's steps (with free memory) and any crash reports from visionOS are kept here and sent to the server's data/_diagnostics folder whenever the headset connects.")
        }
    }
}

struct LogView: View {
    let file: URL
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(file.lastPathComponent)
        .toolbar { ShareLink(item: file) }
        .task { text = (try? String(contentsOf: file, encoding: .utf8)) ?? "Couldn't read this file." }
    }
}
