import Foundation

protocol FileServer: Sendable {
    func tree(_ path: RelativePath) async throws -> [RelativePath: RemoteEntry]
    func stat(_ path: RelativePath, collection: Bool) async throws -> RemoteEntry?
    func ensureDirectory(_ path: RelativePath) async throws
    func download(_ entry: RemoteEntry, into destination: URL) async throws -> String
    func upload(_ source: URL, to path: RelativePath, replacing existing: RemoteEntry?) async throws -> String?
    func remove(_ entry: RemoteEntry) async throws
}

extension WebDAV: FileServer {}

struct FileSync: Sendable {
    let workspace: Workspace
    let dav: any FileServer
    let settings: Settings

    func run(journal: inout Journal, progress: @Sendable (Int, Int) async -> Void) async throws -> Int {
        let base = try RelativePath(["Files"])
        let local = try workspace.inventory()
        let remote = try await dav.tree(base).filter { path, _ in
            !path.components.contains(where: { $0.hasPrefix(".") })
        }
        try Workspace.validateAliases(Array(local.keys) + Array(remote.keys))
        let paths = Set(local.keys).union(remote.keys).union(journal.files.keys).union(journal.conflicts.keys).sorted()
        var changes = 0
        var firstError: Error?
        var preparedFolders = Set<RelativePath>()
        for (offset, path) in paths.enumerated() {
            try Task.checkCancellation()
            do {
                changes += try await reconcile(path, device: local[path], entry: remote[path],
                                               journal: &journal, preparedFolders: &preparedFolders)
            } catch {
                try Task.checkCancellation()
                firstError = firstError ?? error
            }
            await progress(offset + 1, paths.count)
        }
        try workspace.save(journal)
        if let firstError { throw firstError }
        return changes
    }

    private func reconcile(_ path: RelativePath, device: String?, entry: RemoteEntry?,
                           journal: inout Journal, preparedFolders: inout Set<RelativePath>) async throws -> Int {
        let last = journal.files[path]
        let oldConflict = journal.conflicts[path]
        if last == nil && oldConflict == nil,
           (device == nil && !settings.direction.downloads) || (entry == nil && !settings.direction.uploads) {
            return 0
        }
        let nas: String?
        var incoming: URL?
        defer { if let incoming { try? FileManager.default.removeItem(at: incoming) } }
        var incomingHash: String?

        // With no reliable ETag, use the downloaded bytes to detect remote changes.
        if let entry, entry.strongTag == nil {
            let temporary = workspace.temporary()
            incoming = temporary
            let hash = try await dav.download(entry, into: temporary)
            incomingHash = hash
            nas = "sha256:" + hash
        } else {
            nas = entry?.strongTag
        }
        let pair = Pair(device: device, nas: nas)
        let storedChoice = journal.conflicts[path].flatMap { $0.observed == pair ? $0.choice : nil }
        var action = SyncPlanner.action(current: pair, previous: last, direction: settings.direction,
                                       resolution: .ask, propagateDeletions: settings.propagateFileDeletions)
        var resolveExplicitly = false
        var matches = false
        if action == .conflict, let entry, let device {
            if incoming == nil {
                let temporary = workspace.temporary()
                incoming = temporary
                incomingHash = try await dav.download(entry, into: temporary)
            }
            matches = incomingHash == device
            if matches { action = .unchanged }
        }
        if action == .conflict {
            let choice = storedChoice ?? settings.resolution
            if choice != .ask {
                resolveExplicitly = true
                action = SyncPlanner.action(current: pair, previous: last, direction: settings.direction,
                                            resolution: choice,
                                            propagateDeletions: settings.propagateFileDeletions)
            }
        }

        var changes = 0
        switch action {
        case .conflict:
            journal.conflicts[path] = FileConflict(path: path, observed: pair, choice: nil)
        case .upload:
            guard let device else { throw SyncIssue.localChanged }
            let source = try workspace.snapshot(path, expected: device)
            defer { try? FileManager.default.removeItem(at: source) }
            let parent = try RelativePath(Array(path.components.dropLast()))
            if !preparedFolders.contains(parent) {
                try await dav.ensureDirectory(parent)
                preparedFolders.insert(parent)
            }
            let writeTag = try await dav.upload(source, to: path, replacing: entry)
            guard let newEntry = try await dav.stat(path, collection: false), !newEntry.collection else { throw SyncIssue.remoteChanged }
            if writeTag == nil || writeTag != newEntry.strongTag || writeTag == entry?.strongTag {
                let verification = workspace.temporary()
                defer { try? FileManager.default.removeItem(at: verification) }
                guard try await dav.download(newEntry, into: verification) == device else { throw SyncIssue.remoteChanged }
            }
            journal.files[path] = Pair(device: device, nas: newEntry.strongTag ?? "sha256:" + device)
            changes += 1
        case .download:
            guard let entry else { throw SyncIssue.remoteChanged }
            if incoming == nil {
                let temporary = workspace.temporary()
                incoming = temporary
                incomingHash = try await dav.download(entry, into: temporary)
            }
            guard let incoming, let incomingHash else { throw SyncIssue.storage }
            try Task.checkCancellation()
            try workspace.install(incoming, at: path, expected: device)
            journal.files[path] = Pair(device: incomingHash, nas: nas)
            changes += 1
        case .removeDevice:
            guard try await dav.stat(path, collection: false) == nil else { throw SyncIssue.remoteChanged }
            try Task.checkCancellation()
            try workspace.remove(path, expected: device)
            journal.files[path] = nil
            changes += 1
        case .removeNAS:
            guard let entry, try workspace.fingerprint(path) == nil else { throw SyncIssue.localChanged }
            try await dav.remove(entry)
            journal.files[path] = nil
            changes += 1
        case .unchanged:
            if device == nil && nas == nil { journal.files[path] = nil }
            else if matches || resolveExplicitly { journal.files[path] = pair }
        }
        if action != .conflict { journal.conflicts[path] = nil }
        if journal.files[path] != last || oldConflict != journal.conflicts[path] {
            try workspace.save(journal)
        }
        return changes
    }
}
