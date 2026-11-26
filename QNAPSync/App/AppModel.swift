import BackgroundTasks
import Foundation
import Photos
import SwiftUI

enum ConnectionResult {
    case connected
    case certificateApproval(String)
    case failed(String)
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var account: Account?
    @Published var settings: Settings {
        didSet { defaults.set(try? JSONEncoder().encode(settings), forKey: "settings") }
    }
    @Published private(set) var lastSync: Date?
    @Published private(set) var files: [DeviceFile] = []
    @Published private(set) var conflicts: [FileConflict] = []
    @Published private(set) var isSceneActive = false
    @Published private(set) var working = false
    @Published private(set) var canCancel = false
    @Published private(set) var progress: SyncProgress?
    @Published private(set) var report: SyncReport?
    @Published var message: String?

    private let service = SyncService()
    private let defaults = UserDefaults.standard
    private var foregroundTask: Task<Void, Never>?

    private init() {
        settings = Self.load(Settings.self, key: "settings") ?? Settings()
        account = Self.load(Account.self, key: "account")
        if let account { lastSync = defaults.object(forKey: "lastSync." + account.id) as? Date }
    }

    func setSceneActive(_ isActive: Bool) {
        isSceneActive = isActive
    }

    func connect(address: String, username: String, password: String, allowsCertificateApproval: Bool,
                 certificateFingerprint: String?) async -> ConnectionResult {
        guard !working else { return .failed(Self.describe(SyncIssue.alreadyRunning)) }
        working = true
        defer { working = false }
        do {
            let account = try Account(address: address, username: username, certificateFingerprint: certificateFingerprint)
            guard !password.isEmpty else { throw SyncIssue.invalidAccount }
            try await service.connect(account, password: password, allowsCertificateApproval: allowsCertificateApproval)
            self.account = account
            defaults.set(try JSONEncoder().encode(account), forKey: "account")
            lastSync = defaults.object(forKey: "lastSync." + account.id) as? Date
            await reload()
            BackgroundSync.schedule()
            return .connected
        } catch SyncIssue.certificateApprovalRequired(let fingerprint) {
            return .certificateApproval(fingerprint)
        } catch {
            return .failed(Self.describe(error))
        }
    }

    func removeCertificateException() {
        guard !working, let account, account.certificateFingerprint != nil else { return }
        do {
            let updated = try Account(address: account.endpoint.absoluteString, username: account.username)
            defaults.set(try JSONEncoder().encode(updated), forKey: "account")
            self.account = updated
        } catch {
            message = Self.describe(error)
        }
    }

    func disconnect() {
        guard !working, let account else { return }
        do {
            try Credentials.remove(account)
            defaults.removeObject(forKey: "account")
            self.account = nil
            lastSync = nil
            report = nil
            files = []
            conflicts = []
            BackgroundSync.cancel()
        } catch {
            message = Self.describe(error)
        }
    }

    func sync() {
        guard !working, foregroundTask == nil else { return }
        canCancel = true
        foregroundTask = Task {
            defer { foregroundTask = nil; canCancel = false }
            _ = await execute()
        }
    }

    func cancel() { foregroundTask?.cancel() }

    func execute() async -> Bool {
        guard !working, let account else { return false }
        working = true
        report = nil
        defer { working = false; progress = nil }
        do {
            report = try await service.run(account: account, settings: settings, progress: receiveProgress)
            lastSync = .now
            defaults.set(lastSync, forKey: "lastSync." + account.id)
            await reload()
            return true
        } catch {
            if !Task.isCancelled { message = Self.describe(error) }
            await reload()
            return false
        }
    }

    func setPhotos(_ enabled: Bool) async {
        if enabled && !PhotoLibrary.authorized {
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard status == .authorized || status == .limited else {
                message = Self.describe(SyncIssue.photoAccess)
                return
            }
        }
        settings.photos = enabled
    }

    func cleanup() {
        guard !working, foregroundTask == nil, let account else { return }
        canCancel = true
        foregroundTask = Task {
            working = true
            defer { working = false; progress = nil; foregroundTask = nil; canCancel = false }
            do {
                let count = try await service.clean(account: account, settings: settings, progress: receiveProgress)
                message = Self.format("cleanup.result", count)
            } catch {
                if !Task.isCancelled { message = Self.describe(error) }
            }
        }
    }

    func reload() async {
        guard let account else { return }
        do {
            let conflicts = try await service.conflicts(account)
            let files = try await service.files(account)
            guard self.account == account else { return }
            self.conflicts = conflicts
            self.files = files
        } catch {
            if self.account == account, message == nil { message = Self.describe(error) }
        }
    }

    func choose(_ choice: Resolution, for conflict: FileConflict) async {
        guard !working, let account else { return }
        do {
            try await service.choose(choice, for: conflict, account: account)
            await reload()
        } catch {
            message = Self.describe(error)
        }
    }

    func importFiles(_ urls: [URL]) async {
        guard !working, let account else { return }
        working = true
        defer { working = false }
        do {
            try await service.importFiles(urls, account: account)
        } catch {
            message = Self.describe(error)
        }
        await reload()
    }

    private var receiveProgress: @Sendable (SyncProgress) async -> Void {
        { [weak self] update in await self?.setProgress(update) }
    }

    private func setProgress(_ update: SyncProgress) { progress = update }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func format(_ key: String, _ values: CVarArg...) -> String {
        String(format: NSLocalizedString(key, comment: ""), locale: Locale.current, arguments: values)
    }

    static func describe(_ error: Error) -> String {
        let key: String
        switch error {
        case SyncIssue.invalidAccount: key = "error.account"
        case SyncIssue.unavailableCredentials: key = "error.credentials"
        case SyncIssue.invalidPath: key = "error.path"
        case SyncIssue.invalidDAV: key = "error.dav"
        case SyncIssue.insecureRedirect: key = "error.redirect"
        case SyncIssue.certificateChanged: key = "error.certificate.changed"
        case let urlError as URLError where [.serverCertificateHasBadDate, .serverCertificateUntrusted,
                                              .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid]
            .contains(urlError.code) ||
            (urlError.code == .secureConnectionFailed && urlError.userInfo[NSURLErrorFailingURLPeerTrustErrorKey] != nil):
            key = "error.certificate"
        case SyncIssue.http(401), SyncIssue.http(403): key = "error.access"
        case SyncIssue.http(let code): return format("error.http", code)
        case SyncIssue.remoteChanged, SyncIssue.localChanged: key = "error.changed"
        case SyncIssue.needsValidator: key = "error.etag"
        case SyncIssue.notWiFi: key = "error.wifi"
        case SyncIssue.offline: key = "error.offline"
        case SyncIssue.invalidPhoto: key = "error.photo"
        case SyncIssue.photoAccess: key = "error.photos.permission"
        case SyncIssue.alreadyRunning: key = "error.running"
        default: return error.localizedDescription
        }
        return NSLocalizedString(key, comment: "")
    }
}
