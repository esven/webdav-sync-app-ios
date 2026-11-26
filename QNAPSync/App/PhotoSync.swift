import Foundation
import Photos
import UniformTypeIdentifiers

struct PhotoSync: Sendable {
    let workspace: Workspace
    let dav: WebDAV
    let settings: Settings

    func run(journal: inout Journal, progress: @Sendable (Int, Int) async -> Void) async throws -> Int {
        guard PhotoLibrary.authorized else { throw SyncIssue.photoAccess }
        try recoverImports(journal: &journal)
        let base = try RelativePath(["Photos"])
        let remote: [RemoteEntry]
        do { remote = try await dav.children(base) }
        catch SyncIssue.http(404) { remote = [] }
        let existingFolders = Set(remote.filter(\.collection).map(\.path))
        var completed = 0
        var changes = 0
        var firstError: Error?
        let local = settings.direction.uploads ? PhotoLibrary.list() : []
        let archives = settings.direction.downloads ? remote.filter(Self.importable).sorted(by: { $0.path < $1.path }) : []
        let total = local.count + archives.count
        let knownLocals = Set(journal.photos.values.map(\.localIdentifier))
        for identifier in local {
            try Task.checkCancellation()
            let folder = try base.adding(Fingerprint.string(identifier))
            let folderExists = existingFolders.contains(folder)
            if (!knownLocals.contains(identifier) || (journal.photos[folder.name] != nil && !folderExists)),
               let asset = PhotoLibrary.asset(identifier) {
                do {
                    if try await upload(asset, to: folder, folderExists: folderExists) { changes += 1 }
                    journal.photos[folder.name] = PhotoReceipt(localIdentifier: identifier, storageID: folder.name)
                    try workspace.save(journal)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    firstError = firstError ?? error
                }
            }
            completed += 1
            await progress(completed, total)
        }
        for entry in archives {
            try Task.checkCancellation()
            let id = entry.collection ? entry.path.name : "loose:" + Fingerprint.string(entry.path.display)
            if journal.photos[id] == nil, journal.pendingImports?[id] == nil {
                do {
                    let beforeImport = journal
                    let identifier = try await restore(entry) { identifier in
                        var pending = beforeImport
                        var imports = pending.pendingImports ?? [:]
                        imports[id] = identifier
                        pending.pendingImports = imports
                        try workspace.save(pending)
                    }
                    if let identifier {
                        journal.photos[id] = PhotoReceipt(localIdentifier: identifier, storageID: id)
                        try workspace.save(journal)
                        changes += 1
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A failed or interrupted PhotoKit change may have left an import intent.
                    journal = try workspace.journal()
                    try recoverImports(journal: &journal)
                    firstError = firstError ?? error
                }
            }
            completed += 1
            await progress(completed, total)
        }
        if let firstError { throw firstError }
        return changes
    }

    func clean(journal: Journal, progress: @Sendable (Int, Int) async -> Void) async throws -> Int {
        guard PhotoLibrary.authorized else { throw SyncIssue.photoAccess }
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -settings.oldPhotoDays, to: .now)
        else { throw SyncIssue.invalidPhoto }
        let base = try RelativePath(["Photos"])
        let candidates = journal.photos.values.filter { receipt in
            PhotoLibrary.asset(receipt.localIdentifier).map { PhotoLibrary.eligible($0, olderThan: cutoff) } == true
        }
        var verified = Set<PhotoDeletionCandidate>()
        for (offset, receipt) in candidates.enumerated() {
            try Task.checkCancellation()
            if !receipt.storageID.hasPrefix("loose:"), let asset = PhotoLibrary.asset(receipt.localIdentifier) {
                let folder = try base.adding(receipt.storageID)
                if let marker = try await dav.stat(folder.adding("asset.json")) {
                    let archive = try await readArchive(marker, folder: folder)
                    let original = try await export(asset)
                    defer { removeTemporary(original.files) }
                    // PhotoKit may change resource ordering or creation metadata on import.
                    let lhs = original.archive.resources.map { "\($0.type):\($0.sha256)" }.sorted()
                    let rhs = archive.resources.map { "\($0.type):\($0.sha256)" }.sorted()
                    if lhs == rhs, try await verifyArchive(archive, folder: folder) {
                        verified.insert(.init(identifier: receipt.localIdentifier, modificationDate: asset.modificationDate))
                    }
                }
            }
            await progress(offset + 1, candidates.count)
        }
        try Task.checkCancellation()
        return try await PhotoLibrary.remove(verified, olderThan: cutoff)
    }

    private func upload(_ asset: PHAsset, to folder: RelativePath, folderExists: Bool) async throws -> Bool {
        let original = try await export(asset)
        defer { removeTemporary(original.files) }
        let marker = try folder.adding("asset.json")
        if folderExists, let existing = try await dav.stat(marker) {
            let archived = try await readArchive(existing, folder: folder)
            guard archived.resources == original.archive.resources,
                  try await verifyArchive(archived, folder: folder) else { throw SyncIssue.remoteChanged }
            return false
        }
        for (index, resource) in original.archive.resources.enumerated() {
            try Task.checkCancellation()
            let path = try resource.path(in: folder, index: index)
            if folderExists, let existing = try await dav.stat(path) {
                guard try await verify(existing, expected: resource.sha256) else { throw SyncIssue.remoteChanged }
            } else {
                try await dav.ensureDirectory(RelativePath(Array(path.components.dropLast())))
                _ = try await dav.upload(original.files[index], to: path, replacing: nil)
            }
        }
        let source = workspace.temporary()
        defer { removeTemporary([source]) }
        try JSONEncoder().encode(original.archive).write(to: source)
        try Task.checkCancellation()
        _ = try await dav.upload(source, to: marker, replacing: nil)
        return true
    }

    private func export(_ asset: PHAsset) async throws -> (archive: PhotoArchive, files: [URL]) {
        let resources = PHAssetResource.assetResources(for: asset)
            .filter { PhotoArchive.originalTypes.contains($0.type) }
        guard !resources.isEmpty else { throw SyncIssue.invalidPhoto }
        var files: [URL] = []
        var originals: [ArchivedResource] = []
        do {
            for resource in resources {
                try Task.checkCancellation()
                let name = resource.originalFilename
                _ = try RelativePath([name])
                let temporary = workspace.temporary()
                files.append(temporary)
                try await PhotoLibrary.export(resource, to: temporary, networkAllowed: !settings.wifiOnly)
                originals.append(.init(name: name, type: resource.type.rawValue, sha256: try Fingerprint.file(temporary)))
            }
            let archive = PhotoArchive(version: 1, creationDate: asset.creationDate, resources: originals)
            try archive.validate(in: RelativePath())
            return (archive, files)
        } catch {
            removeTemporary(files)
            throw error
        }
    }

    private func restore(_ entry: RemoteEntry,
                         record: @escaping @Sendable (String) throws -> Void) async throws -> String? {
        var sources: [URL] = []
        defer { removeTemporary(sources.map { $0.deletingLastPathComponent() }) }
        let archive: PhotoArchive
        if entry.collection {
            let folder = entry.path
            guard let marker = try await dav.stat(folder.adding("asset.json")) else { return nil }
            archive = try await readArchive(marker, folder: folder)
            for (index, resource) in archive.resources.enumerated() {
                let path = try resource.path(in: folder, index: index)
                guard let entry = try await dav.stat(path), !entry.collection else { throw SyncIssue.invalidPhoto }
                let source = try makeRestoreURL(named: resource.name)
                sources.append(source)
                guard try await dav.download(entry, into: source) == resource.sha256 else {
                    throw SyncIssue.remoteChanged
                }
            }
        } else {
            let source = try makeRestoreURL(named: entry.path.name)
            sources.append(source)
            let hash = try await dav.download(entry, into: source)
            guard let type = Self.mediaType(entry.path.name) else { throw SyncIssue.invalidPhoto }
            archive = .init(version: 1, creationDate: nil,
                            resources: [.init(name: entry.path.name, type: type.rawValue, sha256: hash)])
        }
        try Task.checkCancellation()
        return try await PhotoLibrary.restore(archive, from: sources, record: record)
    }

    private func recoverImports(journal: inout Journal) throws {
        guard var pending = journal.pendingImports, !pending.isEmpty else { return }
        let fullAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        for (storageID, identifier) in pending {
            if PhotoLibrary.asset(identifier) != nil {
                journal.photos[storageID] = PhotoReceipt(localIdentifier: identifier, storageID: storageID)
                pending[storageID] = nil
            } else if fullAccess {
                pending[storageID] = nil
            }
        }
        journal.pendingImports = pending
        try workspace.save(journal)
    }

    private func makeRestoreURL(named name: String) throws -> URL {
        let directory = workspace.temporary()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.appendingPathComponent(name)
    }

    private func readArchive(_ entry: RemoteEntry, folder: RelativePath) async throws -> PhotoArchive {
        let temporary = workspace.temporary()
        defer { removeTemporary([temporary]) }
        _ = try await dav.download(entry, into: temporary)
        let values = try temporary.resourceValues(forKeys: [.fileSizeKey])
        guard let bytes = values.fileSize, bytes <= 64 * 1024 else { throw SyncIssue.invalidPhoto }
        let archive = try JSONDecoder().decode(PhotoArchive.self, from: Data(contentsOf: temporary))
        try archive.validate(in: folder)
        return archive
    }

    private func verifyArchive(_ archive: PhotoArchive, folder: RelativePath) async throws -> Bool {
        for (index, resource) in archive.resources.enumerated() {
            let path = try resource.path(in: folder, index: index)
            guard let entry = try await dav.stat(path), !entry.collection,
                  try await verify(entry, expected: resource.sha256) else { return false }
        }
        return true
    }

    private func verify(_ entry: RemoteEntry, expected: String) async throws -> Bool {
        let temporary = workspace.temporary()
        defer { removeTemporary([temporary]) }
        return try await dav.download(entry, into: temporary) == expected
    }

    private func removeTemporary(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private static func importable(_ entry: RemoteEntry) -> Bool {
        let name = entry.path.name
        if entry.collection { return name.count == 64 && name.allSatisfy { "0123456789abcdef".contains($0) } }
        return !name.hasPrefix(".") && mediaType(name) != nil
    }

    private static func mediaType(_ name: String) -> PHAssetResourceType? {
        let ext = (name as NSString).pathExtension
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .image) { return .photo }
        if type.conforms(to: .movie) { return .video }
        return nil
    }
}
