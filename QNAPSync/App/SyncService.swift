import Foundation
import Network
import Security

enum Credentials {
    static func save(_ password: String, account: Account) throws {
        let entry = query(account)
        let data = Data(password.utf8)
        let status = SecItemUpdate(entry as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var newEntry = entry
            newEntry[kSecValueData] = data
            newEntry[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(newEntry as CFDictionary, nil) == errSecSuccess else {
                throw SyncIssue.unavailableCredentials
            }
        } else if status != errSecSuccess {
            throw SyncIssue.unavailableCredentials
        }
    }

    static func password(for account: Account) throws -> String {
        var request = query(account)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw SyncIssue.unavailableCredentials
        }
        return password
    }

    static func remove(_ account: Account) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SyncIssue.unavailableCredentials }
    }

    private static func query(_ account: Account) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrAccount: account.id,
         kSecAttrService: "NAS Sync WebDAV"]
    }
}

enum NetworkPolicy {
    private enum Connection: Sendable { case wifi, other, offline }

    static func check(wifiOnly: Bool) async throws {
        let monitor = NWPathMonitor()
        let paths = AsyncStream<Connection>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            monitor.pathUpdateHandler = { path in
                if path.status != .satisfied { continuation.yield(.offline) }
                else if path.usesInterfaceType(.wifi) { continuation.yield(.wifi) }
                else { continuation.yield(.other) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "NAS Sync network policy"))
        defer { monitor.cancel() }
        let route = await withTaskGroup(of: Connection?.self) { group in
            group.addTask {
                var iterator = paths.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        switch route {
        case .wifi: break
        case .other where !wifiOnly: break
        case .other: throw SyncIssue.notWiFi
        default: throw SyncIssue.offline
        }
    }
}

struct SyncProgress: Sendable {
    enum Stage: Sendable { case files, photos, cleanup }
    let stage: Stage
    let done: Int
    let total: Int
}

struct SyncReport: Sendable {
    var files = 0
    var photos = 0
}

struct DeviceFile: Identifiable, Sendable {
    let name: String
    let url: URL
    var id: URL { url }
}

actor SyncService {
    private let documents: URL
    private let support: URL
    private var running = false

    init() {
        let manager = FileManager.default
        documents = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    func connect(_ browser: WebDAVFolderBrowser, at path: RelativePath) async throws -> Account {
        let account = try await browser.select(path)
        _ = try workspace(account)
        try Credentials.save(browser.password, account: account)
        return account
    }

    func run(account: Account, settings: Settings,
             progress: @escaping @Sendable (SyncProgress) async -> Void) async throws -> SyncReport {
        guard !running else { throw SyncIssue.alreadyRunning }
        running = true
        defer { running = false }

        try await NetworkPolicy.check(wifiOnly: settings.wifiOnly)
        let dav = try client(account, settings: settings)
        defer { dav.close() }
        let workspace = try workspace(account)
        try workspace.resetStaging()
        var journal = try workspace.journal()
        var report = SyncReport()
        var fileError: Error?

        await progress(.init(stage: .files, done: 0, total: 0))
        do {
            report.files = try await FileSync(workspace: workspace, dav: dav, settings: settings).run(journal: &journal) {
                await progress(.init(stage: .files, done: $0, total: $1))
            }
        } catch {
            try Task.checkCancellation()
            fileError = error
        }
        if settings.photos {
            await progress(.init(stage: .photos, done: 0, total: 0))
            report.photos = try await PhotoSync(workspace: workspace, dav: dav, settings: settings).run(journal: &journal) {
                await progress(.init(stage: .photos, done: $0, total: $1))
            }
        }
        if let fileError { throw fileError }
        return report
    }

    func clean(account: Account, settings: Settings,
               progress: @escaping @Sendable (SyncProgress) async -> Void) async throws -> Int {
        guard !running else { throw SyncIssue.alreadyRunning }
        running = true
        defer { running = false }

        try await NetworkPolicy.check(wifiOnly: settings.wifiOnly)
        let dav = try client(account, settings: settings)
        defer { dav.close() }
        let workspace = try workspace(account)
        try workspace.resetStaging()
        let journal = try workspace.journal()
        await progress(.init(stage: .cleanup, done: 0, total: 0))
        return try await PhotoSync(workspace: workspace, dav: dav, settings: settings).clean(journal: journal) {
            await progress(.init(stage: .cleanup, done: $0, total: $1))
        }
    }

    func conflicts(_ account: Account) throws -> [FileConflict] {
        try workspace(account).journal().conflicts.values.sorted { $0.path < $1.path }
    }

    func choose(_ choice: Resolution, for conflict: FileConflict, account: Account) throws {
        guard !running else { throw SyncIssue.alreadyRunning }
        let workspace = try workspace(account)
        var journal = try workspace.journal()
        guard var current = journal.conflicts[conflict.path], current.observed == conflict.observed else {
            throw SyncIssue.remoteChanged
        }
        current.choice = choice
        journal.conflicts[conflict.path] = current
        try workspace.save(journal)
    }

    func files(_ account: Account) throws -> [DeviceFile] {
        let root = try workspace(account).files
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)
        var files: [DeviceFile] = []
        while let item = items?.nextObject() as? URL {
            let metadata = try item.resourceValues(forKeys: Set(keys))
            if metadata.isSymbolicLink == true { items?.skipDescendants() }
            if metadata.isRegularFile == true, metadata.isSymbolicLink == false {
                let relative = item.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                files.append(.init(name: relative, url: item))
            }
        }
        return files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func importFiles(_ urls: [URL], account: Account) throws {
        guard !running else { throw SyncIssue.alreadyRunning }
        let workspace = try workspace(account)
        for source in urls {
            let canAccess = source.startAccessingSecurityScopedResource()
            defer { if canAccess { source.stopAccessingSecurityScopedResource() } }
            let path = try RelativePath(["Files", source.lastPathComponent])
            let temporary = workspace.temporary()
            defer { try? FileManager.default.removeItem(at: temporary) }
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?
            var copyError: Error?
            coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
                do {
                    let values = try readable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink == false else { throw SyncIssue.invalidPath }
                    try FileManager.default.copyItem(at: readable, to: temporary)
                } catch { copyError = error }
            }
            if let error = coordinationError { throw error }
            if let error = copyError { throw error }
            try workspace.install(temporary, at: path, expected: nil)
        }
    }

    private func workspace(_ account: Account) throws -> Workspace {
        try Workspace(documents: documents, support: support, account: account)
    }

    func photoGallery(account: Account, wifiOnly: Bool) throws -> NASPhotoGallery {
        let password = try Credentials.password(for: account)
        let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let cache = root.appendingPathComponent("NASPhotoThumbnails", isDirectory: true)
            .appendingPathComponent(account.id, isDirectory: true)
        return try NASPhotoGallery(dav: WebDAV(account: account, password: password, wifiOnly: wifiOnly),
                                   wifiOnly: wifiOnly, cache: cache)
    }

    private func client(_ account: Account, settings: Settings) throws -> WebDAV {
        let password = try Credentials.password(for: account)
        return WebDAV(account: account, password: password, wifiOnly: settings.wifiOnly)
    }
}
