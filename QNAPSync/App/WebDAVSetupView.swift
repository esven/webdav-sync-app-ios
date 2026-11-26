import SwiftUI

@MainActor
struct LoginView: View {
    private struct CertificateApproval {
        let address: String
        let username: String
        let fingerprint: String
    }

    private struct VerifiedLocation {
        let browser: WebDAVFolderBrowser
        let root: RelativePath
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
    @State private var opening = false
    @State private var verifiedLocation: VerifiedLocation?
    @State private var showFolders = false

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
                        .onSubmit { openFolders() }
                } header: {
                    Text("login.webdav")
                } footer: {
                    Text("login.help")
                }
                .disabled(opening)
                Section {
                    Toggle("tls.allow", isOn: $allowsCertificateApproval)
                } footer: {
                    Text("tls.help")
                }
                .disabled(opening)
                if let error { Text(error).foregroundStyle(.red) }
                Button { openFolders() } label: {
                    if opening { ProgressView().frame(maxWidth: .infinity) }
                    else { Label("folders.browse", systemImage: "folder").fontWeight(.semibold) }
                }
                .disabled(address.isEmpty || username.isEmpty || password.isEmpty || opening)
            }
            .navigationTitle("overview.connect")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") { dismiss() }.disabled(opening)
                }
            }
            .navigationDestination(isPresented: $showFolders) {
                if let verifiedLocation {
                    RemoteFolderPicker(model: model, browser: verifiedLocation.browser, path: verifiedLocation.root) {
                        password = ""
                        dismiss()
                    }
                }
            }
            .onChange(of: showFolders) { if !$0 { verifiedLocation = nil } }
            .alert("tls.approval.title", isPresented: $showCertificateApproval, presenting: certificateToApprove) { approval in
                Button("tls.approval.trust") { openFolders(approval: approval) }
                Button("action.cancel", role: .cancel) {}
            } message: { approval in
                Text(AppModel.format("tls.approval.message", approval.address, approval.fingerprint.uppercased()))
            }
        }
        .interactiveDismissDisabled(opening || showFolders)
    }

    private func openFolders(approval: CertificateApproval? = nil) {
        let address = approval?.address ?? address.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = approval?.username ?? username
        let password = password
        let allowsCertificateApproval = allowsCertificateApproval
        guard !address.isEmpty, !username.isEmpty, !password.isEmpty, !opening else { return }
        error = nil
        opening = true
        Task {
            defer { opening = false }
            do {
                let account = try Account(address: address, username: username, certificateFingerprint: approval?.fingerprint)
                let browser = try WebDAVFolderBrowser(account: account, password: password,
                                                       allowsCertificateApproval: allowsCertificateApproval)
                let root = try RelativePath()
                _ = try await browser.select(root)
                verifiedLocation = VerifiedLocation(browser: browser, root: root)
                showFolders = true
            } catch SyncIssue.certificateApprovalRequired(let fingerprint) {
                certificateToApprove = CertificateApproval(address: address, username: username, fingerprint: fingerprint)
                showCertificateApproval = true
            } catch let failure {
                error = AppModel.describe(failure)
            }
        }
    }
}

@MainActor
private struct RemoteFolderPicker: View {
    private enum Listing {
        case loading
        case ready([RelativePath])
        case failed(String)
    }

    @ObservedObject var model: AppModel
    let browser: WebDAVFolderBrowser
    @State var path: RelativePath
    let onFinish: () -> Void

    @State private var listing = Listing.loading
    @State private var operationError: String?
    @State private var working = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""

    var body: some View {
        List {
            Section {
                Text(browser.displayPath(path))
                Button {
                    saveDestination()
                } label: {
                    Label("folders.use", systemImage: "checkmark.circle")
                        .fontWeight(.semibold)
                }
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: {
                    Label("folders.create", systemImage: "folder.badge.plus")
                }
            } header: {
                Text("folders.current")
            }

            if working { ProgressView() }
            if let operationError { Text(operationError).foregroundStyle(.red) }

            Section {
                if !path.components.isEmpty, let parent = try? RelativePath(Array(path.components.dropLast())) {
                    Button {
                        navigate(to: parent)
                    } label: {
                        Label("folders.up", systemImage: "arrow.up")
                    }
                }
                switch listing {
                case .loading:
                    ProgressView()
                case .failed(let error):
                    Text(error).foregroundStyle(.secondary)
                    Button("folders.retry") { Task { await loadFolders() } }
                case .ready(let folders):
                    if folders.isEmpty { Text("folders.empty").foregroundStyle(.secondary) }
                    ForEach(folders, id: \.self) { folder in
                        Button {
                            navigate(to: folder)
                        } label: {
                            HStack {
                                Label(folder.name, systemImage: "folder")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            } header: {
                Text("folders.children")
            }
        }
        .navigationTitle("folders.title")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(working)
        .navigationBarBackButtonHidden(working)
        .task(id: path) { await loadFolders() }
        .alert("folders.create", isPresented: $showNewFolder) {
            TextField("folders.name", text: $newFolderName)
            Button("action.cancel", role: .cancel) {}
            Button("folders.create.confirm") { createFolder() }
        } message: {
            Text(AppModel.format("folders.create.message", browser.displayPath(path)))
        }
    }

    private func navigate(to destination: RelativePath) {
        operationError = nil
        listing = .loading
        path = destination
    }

    private func loadFolders() async {
        let requested = path
        listing = .loading
        do {
            let folders = try await browser.folders(in: requested)
            guard !Task.isCancelled, requested == path else { return }
            listing = .ready(folders)
        } catch {
            guard !Task.isCancelled, requested == path else { return }
            listing = .failed(AppModel.describe(error))
        }
    }

    private func saveDestination() {
        perform {
            try await model.connect(browser, at: path)
            onFinish()
        }
    }

    private func createFolder() {
        let name = newFolderName
        perform {
            let destination = try await browser.create(name, inside: path)
            navigate(to: destination)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        operationError = nil
        working = true
        Task {
            defer { working = false }
            do {
                try await operation()
            } catch {
                operationError = AppModel.describe(error)
            }
        }
    }
}
