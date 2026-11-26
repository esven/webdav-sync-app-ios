import SwiftUI
import UIKit

@main
@MainActor
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        BackgroundSync.register()
        NotificationCenter.default.addObserver(self, selector: #selector(restoreWindowIfNeeded(_:)),
                                               name: UIScene.willConnectNotification, object: nil)
        return true
    }

    @objc private func restoreWindowIfNeeded(_ notification: Notification) {
        // A restored session can still use the previous SwiftUI scene configuration.
        guard let scene = notification.object as? UIWindowScene, scene.session.role == .windowApplication,
              !(scene.delegate is AppSceneDelegate) else { return }
        let delegate = AppSceneDelegate()
        scene.delegate = delegate
        delegate.attachWindow(to: scene)
    }
}

@MainActor
final class AppSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let model = AppModel.shared

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        attachWindow(to: windowScene)
    }

    func attachWindow(to windowScene: UIWindowScene) {
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UIHostingController(rootView: RootView(model: model))
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        model.setSceneActive(true)
        Task { await model.reload() }
    }

    func sceneWillResignActive(_ scene: UIScene) {
        model.setSceneActive(false)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        BackgroundSync.ensureScheduled()
    }
}

private enum Page: Hashable {
    case home, files, conflicts, settings
}

@MainActor
private struct RootView: View {
    @ObservedObject var model: AppModel
    @State private var page = Page.home
    @State private var showLogin = false
    @State private var reviewConflict: FileConflict?
    @State private var reviewed: [RelativePath: Pair] = [:]
    @State private var reviewNext = false

    var body: some View {
        TabView(selection: $page) {
            NavigationStack {
                Overview(model: model, connect: { showLogin = true }, review: { page = .conflicts })
            }
            .tabItem { Label("tab.overview", systemImage: "rectangle.grid.1x2") }
            .tag(Page.home)

            NavigationStack { DeviceFilesView(model: model) }
                .tabItem { Label("tab.files", systemImage: "folder") }
                .tag(Page.files)

            NavigationStack { ConflictsView(model: model) }
                .tabItem { Label("tab.conflicts", systemImage: "arrow.triangle.branch") }
                .badge(model.conflicts.count)
                .tag(Page.conflicts)

            NavigationStack { SettingsView(model: model, connect: { showLogin = true }) }
                .tabItem { Label("tab.settings", systemImage: "gearshape") }
                .tag(Page.settings)
        }
        .tint(Color(red: 0.04, green: 0.48, blue: 0.52))
        .sheet(isPresented: $showLogin, onDismiss: offerConflict) { LoginView(model: model) }
        .sheet(item: $reviewConflict, onDismiss: {
            if reviewNext { offerConflict() }
        }) { conflict in
            NavigationStack {
                Form {
                    Section {
                        Text(conflict.path.components.dropFirst().joined(separator: "/"))
                            .font(.headline)
                        if conflict.observed.device == nil {
                            Text("conflict.missingDevice").foregroundStyle(.secondary)
                        }
                        if conflict.observed.nas == nil {
                            Text("conflict.missingNAS").foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        conflictChoice(.device, for: conflict)
                        conflictChoice(.nas, for: conflict)
                    } footer: {
                        Text("conflict.help")
                    }
                }
                .navigationTitle("conflict.choose")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("conflict.later") { reviewConflict = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("status.message", isPresented: Binding(get: { model.message != nil }, set: {
            if !$0 { model.message = nil }
        })) {
            Button("action.ok", role: .cancel) { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
        .onChange(of: model.isSceneActive) { _ in offerConflict() }
        .onChange(of: model.conflicts) { _ in offerConflict() }
        .onChange(of: model.working) { _ in offerConflict() }
        .onChange(of: model.message) { _ in offerConflict() }
        .onChange(of: model.account) { _ in reviewed = [:] }
    }

    private func offerConflict() {
        guard model.isSceneActive, !showLogin, reviewConflict == nil, !model.working,
              model.message == nil, model.settings.resolution == .ask,
              let next = model.conflicts.first(where: { $0.choice == nil && reviewed[$0.path] != $0.observed })
        else { return }
        reviewed[next.path] = next.observed
        reviewNext = false
        reviewConflict = next
    }

    private func conflictChoice(_ choice: Resolution, for conflict: FileConflict) -> some View {
        Button(LocalizedStringKey(choice.key)) {
            Task {
                await model.choose(choice, for: conflict)
                reviewNext = true
                reviewConflict = nil
            }
        }
    }
}

@MainActor
private struct Overview: View {
    @ObservedObject var model: AppModel
    let connect: () -> Void
    let review: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                statusCard
                if let account = model.account {
                    GroupBox {
                        VStack(spacing: 14) {
                            summary("overview.connection", value: account.endpoint.host ?? account.endpoint.absoluteString,
                                    icon: "externaldrive.connected.to.line.below")
                            Divider()
                            summary("settings.direction", value: NSLocalizedString(model.settings.direction.key, comment: ""),
                                    icon: "arrow.left.arrow.right")
                            Divider()
                            summary("settings.connection", value: NSLocalizedString(
                                model.settings.wifiOnly ? "network.wifi" : "network.wifiCellular", comment: ""),
                                icon: model.settings.wifiOnly ? "wifi" : "antenna.radiowaves.left.and.right")
                        }
                        .padding(.vertical, 5)
                    }
                    if !model.conflicts.isEmpty {
                        Button(action: review) {
                            Label(AppModel.format("conflict.count", model.conflicts.count),
                                  systemImage: "exclamationmark.bubble")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                    if let report = model.report {
                        Text(AppModel.format("overview.result", report.files, report.photos))
                            .foregroundStyle(.secondary)
                    }
                    Text("overview.background")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 680)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("NAS Sync")
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: model.account == nil ? "externaldrive" : "externaldrive.badge.checkmark")
                .font(.system(size: 25, weight: .medium))
                .foregroundStyle(Color(red: 0.57, green: 0.94, blue: 0.91))
                .frame(width: 52, height: 52)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 15))
                .accessibilityHidden(true)
            Text(model.account == nil ? "overview.connect" : (model.working ? "overview.working" : "overview.ready"))
                .font(.title.bold())
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            if model.account == nil {
                Text("overview.intro").foregroundStyle(.white.opacity(0.85))
                cardButton("action.connect", icon: "link", action: connect)
            } else {
                if let progress = model.progress {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(progress.stage.key)
                            .foregroundStyle(.white.opacity(0.9))
                        if progress.total > 0 {
                            ProgressView(value: Double(progress.done), total: Double(progress.total))
                                .accessibilityValue("\(progress.done) / \(progress.total)")
                        } else {
                            ProgressView()
                        }
                    }
                    .tint(.white)
                    if model.canCancel {
                        cardButton("action.cancel", icon: "stop.circle") { model.cancel() }
                    }
                } else {
                    if let date = model.lastSync {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("overview.lastSync")
                            Text(date, format: .dateTime.day().month().year().hour().minute())
                        }
                        .foregroundStyle(.white.opacity(0.85))
                    } else {
                        Text("overview.firstSync").foregroundStyle(.white.opacity(0.85))
                    }
                    cardButton("action.sync", icon: "arrow.triangle.2.circlepath") { model.sync() }
                        .disabled(model.working)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 25)
                .fill(LinearGradient(colors: [Color(red: 0.05, green: 0.14, blue: 0.23),
                                              Color(red: 0.07, green: 0.30, blue: 0.32)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    private func cardButton(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon) }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.71, green: 0.96, blue: 0.91))
            .foregroundStyle(Color(red: 0.04, green: 0.20, blue: 0.22))
    }

    private func summary(_ title: LocalizedStringKey, value: String, icon: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
                .frame(width: 25)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.footnote).foregroundStyle(.secondary)
                Text(value).font(.body.weight(.medium))
            }
            Spacer(minLength: 0)
        }
    }
}

@MainActor
private struct LoginView: View {
    private struct CertificateApproval {
        let address: String
        let username: String
        let fingerprint: String
    }

    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var error: String?
    @State private var allowsCertificateApproval = false
    @State private var showCertificateApproval = false
    @State private var certificateToApprove: CertificateApproval?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("login.address", text: $address, prompt: Text("https://nas.example.net/Sync"))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("login.user", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("login.password", text: $password)
                        .textContentType(.password)
                        .onSubmit { connect() }
                } header: {
                    Text("login.webdav")
                } footer: {
                    Text("login.help")
                }
                .disabled(model.working)
                Section {
                    Toggle("tls.allow", isOn: $allowsCertificateApproval)
                } footer: {
                    Text("tls.help")
                }
                .disabled(model.working)
                if let error { Text(error).foregroundStyle(.red) }
                Button(action: { connect() }) {
                    if model.working { ProgressView().frame(maxWidth: .infinity) }
                    else { Text("action.connect").fontWeight(.semibold) }
                }
                .disabled(address.isEmpty || username.isEmpty || password.isEmpty || model.working)
            }
            .interactiveDismissDisabled(model.working)
            .navigationTitle("overview.connect")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel", action: { dismiss() }).disabled(model.working)
                }
            }
            .alert("tls.approval.title", isPresented: $showCertificateApproval, presenting: certificateToApprove) { approval in
                Button("tls.approval.trust") { connect(approval: approval) }
                Button("action.cancel", role: .cancel) {}
            } message: { approval in
                Text(AppModel.format("tls.approval.message", approval.address, approval.fingerprint.uppercased()))
            }
        }
    }

    private func connect(approval: CertificateApproval? = nil) {
        let address = approval?.address ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = approval?.username ?? username
        let password = password
        let allowsCertificateApproval = allowsCertificateApproval
        guard !address.isEmpty, !username.isEmpty, !password.isEmpty, !model.working else { return }
        error = nil
        Task {
            let result = await model.connect(address: address, username: username, password: password,
                                             allowsCertificateApproval: allowsCertificateApproval,
                                             certificateFingerprint: approval?.fingerprint)
            switch result {
            case .connected:
                self.password = ""
                dismiss()
            case .certificateApproval(let fingerprint):
                certificateToApprove = CertificateApproval(address: address, username: username, fingerprint: fingerprint)
                showCertificateApproval = true
            case .failed(let message):
                error = message
            }
        }
    }
}

@MainActor
private struct DeviceFilesView: View {
    @ObservedObject var model: AppModel
    @State private var importer = false

    var body: some View {
        List {
            if let account = model.account {
                Section {
                    if model.files.isEmpty {
                        Label("files.empty", systemImage: "folder")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.files) { file in
                        ShareLink(item: file.url) {
                            Label(file.name, systemImage: "doc")
                        }
                    }
                } footer: {
                    Text(AppModel.format("files.location", account.folderName))
                }
            } else {
                Text("files.disconnected").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("tab.files")
        .refreshable { await model.reload() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { importer = true } label: { Label("files.add", systemImage: "plus") }
                    .disabled(model.account == nil || model.working)
            }
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await model.importFiles(urls) }
            case .failure(let error): model.message = AppModel.describe(error)
            }
        }
    }
}

@MainActor
private struct ConflictsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            if model.conflicts.isEmpty {
                Label("conflict.empty", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(model.conflicts) { conflict in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(conflict.path.components.dropFirst().joined(separator: "/")).font(.headline)
                            if conflict.observed.device == nil {
                                Text("conflict.missingDevice").font(.subheadline).foregroundStyle(.secondary)
                            }
                            if conflict.observed.nas == nil {
                                Text("conflict.missingNAS").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Menu {
                                choice(.device, conflict)
                                choice(.nas, conflict)
                            } label: {
                                Label(conflict.choice.map { LocalizedStringKey($0.key) } ?? "conflict.choose",
                                      systemImage: "slider.horizontal.3")
                            }
                            .disabled(model.working)
                        }
                        .padding(.vertical, 4)
                    }
                } footer: {
                    Text("conflict.help")
                }
            }
        }
        .navigationTitle("tab.conflicts")
        .toolbar {
            if !model.conflicts.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("action.sync") { model.sync() }.disabled(model.working)
                }
            }
        }
    }

    private func choice(_ resolution: Resolution, _ conflict: FileConflict) -> some View {
        Button(LocalizedStringKey(resolution.key)) {
            Task { await model.choose(resolution, for: conflict) }
        }
    }
}

@MainActor
private struct SettingsView: View {
    @ObservedObject var model: AppModel
    let connect: () -> Void
    @State private var confirmCleanup = false
    @State private var confirmDisconnect = false

    var body: some View {
        Form {
            Section("overview.connection") {
                if let account = model.account {
                    LabeledContent("login.user", value: account.username)
                    Text(account.endpoint.absoluteString).font(.footnote).foregroundStyle(.secondary)
                    if account.certificateFingerprint != nil {
                        Button("tls.remove", role: .destructive) { model.removeCertificateException() }
                            .disabled(model.working)
                    }
                    Button("action.disconnect", role: .destructive) { confirmDisconnect = true }
                        .disabled(model.working)
                } else {
                    Button("action.connect", action: connect)
                }
            }
            Section {
                Picker("settings.direction", selection: $model.settings.direction) {
                    ForEach(Direction.allCases, id: \.self) { value in Text(LocalizedStringKey(value.key)).tag(value) }
                }
                Picker("settings.conflicts", selection: $model.settings.resolution) {
                    ForEach(Resolution.allCases, id: \.self) { value in Text(LocalizedStringKey(value.key)).tag(value) }
                }
                Toggle("network.wifi", isOn: $model.settings.wifiOnly)
                Toggle("settings.deletions", isOn: $model.settings.propagateFileDeletions)
            } header: {
                Text("settings.sync")
            } footer: {
                Text("settings.fileHelp")
            }
            .disabled(model.working)

            Section {
                Toggle("settings.photos", isOn: Binding(get: { model.settings.photos }, set: { enabled in
                    Task { await model.setPhotos(enabled) }
                }))
                if model.settings.photos {
                    Stepper(value: $model.settings.oldPhotoDays, in: 30...720, step: 30) {
                        Text(AppModel.format("cleanup.olderThan", model.settings.oldPhotoDays))
                    }
                    Button("cleanup.action", role: .destructive) { confirmCleanup = true }
                        .disabled(model.account == nil)
                }
            } header: {
                Text("settings.photoSection")
            } footer: {
                Text(model.settings.wifiOnly ? "settings.photoWifiHelp" : "settings.photoHelp")
            }
            .disabled(model.working)
        }
        .navigationTitle("tab.settings")
        .confirmationDialog("cleanup.action", isPresented: $confirmCleanup, titleVisibility: .visible) {
            Button("cleanup.verify", role: .destructive) { model.cleanup() }
        } message: {
            Text("cleanup.confirm")
        }
        .confirmationDialog("action.disconnect", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("action.disconnect", role: .destructive) { model.disconnect() }
        } message: {
            Text("disconnect.confirm")
        }
    }
}

private extension Direction {
    var key: String { "direction." + rawValue }
}

private extension Resolution {
    var key: String { "resolution." + rawValue }
}

private extension SyncProgress.Stage {
    var key: LocalizedStringKey {
        switch self {
        case .files: return "progress.files"
        case .photos: return "progress.photos"
        case .cleanup: return "progress.cleanup"
        }
    }
}
