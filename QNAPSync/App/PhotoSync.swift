import Foundation
import Photos
import UniformTypeIdentifiers

struct PhotoSync: Sendable {
    let workspace: Workspace
    let dav: WebDAV
    let settings: Settings

    private struct Catalog {
        var entries: [RelativePath: RemoteEntry]
        var markers: [String: RemoteEntry]
        var manifests: [String: CachedPhotoManifest]
        var occupied: Set<String> = []
        var owners: [String: Set<String>] = [:]
        var thumbnails: Set<RelativePath> = []
        var thumbnailDirectoryExists = false
        var canWriteThumbnails = true
    }

    enum Import {
        case albumArchive(PhotoManifest)
        case loose(RemoteEntry)
    }

    func run(journal: inout Journal, progress: @Sendable (Int, Int) async -> Void) async throws -> Int {
        guard PhotoLibrary.authorized else { throw SyncIssue.photoAccess }
        try recoverImports(journal: &journal)
        let base = try RelativePath(["Photos"])
        let metadata = try base.adding(PhotoLayout.metadataFolder)
        let thumbnailDirectory = try metadata.adding(PhotoLayout.thumbnailFolder)
        var catalog = try await loadCatalog(base: base, metadata: metadata, cached: journal.photoManifests ?? [:])
        if settings.direction.uploads {
            do {
                catalog.thumbnails = Set(try await dav.children(thumbnailDirectory).filter { !$0.collection }.map(\.path))
                catalog.thumbnailDirectoryExists = true
            } catch SyncIssue.http(404) {
                // The first uploaded thumbnail will create the directory.
            } catch {
                try Task.checkCancellation()
                catalog.canWriteThumbnails = false
            }
        }
        journal.photoManifests = catalog.manifests
        try workspace.save(journal)

        let local = settings.direction.uploads ? PhotoLibrary.list() : []
        let albums = settings.direction.uploads ? PhotoLibrary.albumTitlesByAsset() : [:]
        let limited = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
        let albumDirectories = try resolveDirectories(for: albums.values.reduce(into: Set<String>()) { $0.formUnion($1) },
                                                      in: base, catalog: catalog)
        let imported = Set(journal.photos.values.compactMap { receipt -> String? in
            if receipt.storageID.hasPrefix("loose:") ||
               (catalog.manifests[receipt.storageID] != nil && Fingerprint.string(receipt.localIdentifier) != receipt.storageID) {
                return receipt.localIdentifier
            }
            return nil
        })

        var errors: Error?
        var changes = 0
        for (offset, identifier) in local.enumerated() {
            try Task.checkCancellation()
            if !imported.contains(identifier), let asset = PhotoLibrary.asset(identifier) {
                do {
                    let id = Fingerprint.string(identifier)
                    let titles = albums[identifier] ?? []
                    var directories = try PhotoLayout.directories(for: titles, in: base)
                    directories = Set(directories.map { albumDirectories[PhotoLayout.pathKey($0)] ?? $0 })
                    if limited, titles.isEmpty, let existing = catalog.manifests[id] {
                        // Limited Photos access can omit album membership.
                        directories = Set(existing.manifest.copies.map(\.directory))
                    }
                    if try await publish(asset, id: id, directories: directories, metadata: metadata,
                                         catalog: &catalog, journal: &journal) { changes += 1 }
                    try await writeThumbnails(asset, id: id, directory: thumbnailDirectory, catalog: &catalog)
                } catch {
                    try Task.checkCancellation()
                    errors = errors ?? error
                }
            }
            await progress(offset + 1, local.count)
        }

        if settings.direction.downloads {
            let imports = pendingDownloads(in: catalog)
            let total = local.count + imports.count
            for (offset, entry) in imports.enumerated() {
                try Task.checkCancellation()
                if journal.photos[entry.id] == nil, journal.pendingImports?[entry.id] == nil {
                    do {
                        let beforeImport = journal
                        let identifier = try await restore(entry.source, entries: catalog.entries) { identifier in
                            var pending = beforeImport
                            var imports = pending.pendingImports ?? [:]
                            imports[entry.id] = identifier
                            pending.pendingImports = imports
                            try workspace.save(pending)
                        }
                        journal.photos[entry.id] = PhotoReceipt(localIdentifier: identifier, storageID: entry.id)
                        try workspace.save(journal)
                        changes += 1
                    } catch {
                        try Task.checkCancellation()
                        journal = try workspace.journal()
                        try recoverImports(journal: &journal)
                        errors = errors ?? error
                    }
                }
                await progress(local.count + offset + 1, total)
            }
        }
        if let errors { throw errors }
        return changes
    }

    func clean(journal: Journal, progress: @Sendable (Int, Int) async -> Void) async throws -> Int {
        guard PhotoLibrary.authorized else { throw SyncIssue.photoAccess }
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -settings.oldPhotoDays, to: .now)
        else { throw SyncIssue.invalidPhoto }
        let base = try RelativePath(["Photos"])
        let metadata = try base.adding(PhotoLayout.metadataFolder)
        let candidates = journal.photos.values.filter { receipt in
            !receipt.storageID.hasPrefix("loose:") &&
                PhotoLibrary.asset(receipt.localIdentifier).map { PhotoLibrary.eligible($0, olderThan: cutoff) } == true
        }
        var verified = Set<PhotoDeletionCandidate>()
        guard !candidates.isEmpty else { return 0 }
        let markers: [String: RemoteEntry]
        do { markers = PhotoLayout.manifestEntries(try await dav.children(metadata)) }
        catch SyncIssue.http(404) { return 0 }
        for (offset, receipt) in candidates.enumerated() {
            try Task.checkCancellation()
            if let asset = PhotoLibrary.asset(receipt.localIdentifier),
               let marker = markers[receipt.storageID] {
                let manifest = try await readManifest(marker, base: base)
                if manifest.ready {
                    let original = try await export(asset)
                    defer { removeTemporary(original.files) }
                    let lhs = original.archive.resources.map { "\($0.type):\($0.sha256)" }.sorted()
                    let rhs = manifest.archive.resources.map { "\($0.type):\($0.sha256)" }.sorted()
                    if lhs == rhs, try await hasVerifiedCopy(manifest) {
                        verified.insert(.init(identifier: receipt.localIdentifier, modificationDate: asset.modificationDate))
                    }
                }
            }
            await progress(offset + 1, candidates.count)
        }
        try Task.checkCancellation()
        return try await PhotoLibrary.remove(verified, olderThan: cutoff)
    }

    private func loadCatalog(base: RelativePath, metadata: RelativePath,
                             cached: [String: CachedPhotoManifest]) async throws -> Catalog {
        var catalog = Catalog(entries: [:], markers: [:], manifests: [:])
        let children: [RemoteEntry]
        do { children = try await dav.children(base) }
        catch SyncIssue.http(404) { return catalog }
        for entry in children where !entry.path.name.hasPrefix(".") {
            catalog.entries[entry.path] = entry
            if entry.collection {
                for child in try await dav.children(entry.path) where !child.path.name.hasPrefix(".") {
                    catalog.entries[child.path] = child
                }
            }
        }
        let markers: [RemoteEntry]
        do { markers = try await dav.children(metadata) }
        catch SyncIssue.http(404) { markers = [] }
        for (id, entry) in PhotoLayout.manifestEntries(markers) {
            if let tag = entry.strongTag, let known = cached[id], known.etag == tag {
                catalog.manifests[id] = known
            } else {
                let manifest = try await readManifest(entry, base: base)
                catalog.manifests[id] = CachedPhotoManifest(etag: entry.strongTag, manifest: manifest)
            }
            catalog.markers[id] = entry
        }
        catalog.occupied = Set(catalog.entries.keys.map(PhotoLayout.pathKey))
        for (id, record) in catalog.manifests {
            for key in record.manifest.allPaths.map(PhotoLayout.pathKey) {
                catalog.occupied.insert(key)
                catalog.owners[key, default: []].insert(id)
            }
        }
        return catalog
    }

    private func resolveDirectories(for titles: Set<String>, in base: RelativePath,
                                    catalog: Catalog) throws -> [String: RelativePath] {
        guard !titles.isEmpty else { return [:] }
        let dirs = try PhotoLayout.directories(for: titles, in: base).sorted()
        var used = Set(dirs.map(PhotoLayout.pathKey))
        let existing = catalog.entries.values.filter { $0.path.components.count == base.components.count + 1 }
        var result: [String: RelativePath] = [:]
        for directory in dirs {
            let key = PhotoLayout.pathKey(directory)
            if let match = existing.filter({ PhotoLayout.pathKey($0.path) == key }).min(by: { $0.path < $1.path }) {
                if match.collection {
                    result[key] = match.path
                } else {
                    var suffix = 0
                    while true {
                        suffix += 1
                        let label = suffix == 1 ? " (Album)" : " (Album \(suffix))"
                        let alternative = try base.adding(directory.name + label)
                        let alternativeKey = PhotoLayout.pathKey(alternative)
                        guard !used.contains(alternativeKey) else { continue }
                        if let item = existing.filter({ PhotoLayout.pathKey($0.path) == alternativeKey })
                            .min(by: { $0.path < $1.path }) {
                            guard item.collection else { continue }
                            result[key] = item.path
                        } else {
                            result[key] = alternative
                        }
                        used.insert(alternativeKey)
                        break
                    }
                }
            } else {
                result[key] = directory
            }
        }
        return result
    }

    private func pendingDownloads(in catalog: Catalog) -> [(id: String, source: Import)] {
        let knownPaths = Set(catalog.manifests.values.flatMap { $0.manifest.allPaths }.map(PhotoLayout.pathKey))
        let archived: [(id: String, source: Import)] = catalog.manifests.keys.sorted().compactMap { id in
            guard let manifest = catalog.manifests[id]?.manifest, manifest.ready else { return nil }
            return (id, .albumArchive(manifest))
        }
        let loose: [(id: String, source: Import)] = catalog.entries.values.sorted { $0.path < $1.path }.compactMap { entry in
            guard !entry.collection, !knownPaths.contains(PhotoLayout.pathKey(entry.path)),
                  Self.mediaType(entry.path.name) != nil else { return nil }
            return ("loose:" + Fingerprint.string(entry.path.display), .loose(entry))
        }
        return archived + loose
    }

    private func publish(_ asset: PHAsset, id: String, directories: Set<RelativePath>, metadata: RelativePath,
                         catalog: inout Catalog, journal: inout Journal) async throws -> Bool {
        let previous = catalog.manifests[id]?.manifest
        let alreadyPublished = previous.map {
            $0.ready && Set($0.copies.map(\.directory)) == directories &&
                $0.copies.flatMap(\.files).allSatisfy { catalog.entries[$0]?.collection == false }
        } ?? false
        let marker = try metadata.adding("\(id).json")
        if !alreadyPublished {
            let original = try await export(asset)
            defer { removeTemporary(original.files) }
            if let previous, previous.archive.resources != original.archive.resources { throw SyncIssue.remoteChanged }
            let foreignPaths = Set((previous?.allPaths ?? []).map(PhotoLayout.pathKey).filter {
                catalog.owners[$0]?.contains(where: { $0 != id }) == true
            })
            var manifest = try PhotoLayout.plan(archive: original.archive, previous: previous,
                                               directories: directories, occupied: &catalog.occupied,
                                               identifier: id, foreignPaths: foreignPaths)
            if previous != manifest {
                try await saveManifest(manifest, id: id, marker: marker, catalog: &catalog, journal: &journal)
            }

            for copy in manifest.copies {
                if catalog.entries[copy.directory]?.collection != true {
                    try await dav.ensureDirectory(copy.directory)
                    catalog.entries[copy.directory] = RemoteEntry(path: copy.directory, collection: true, etag: nil)
                }
                for (index, path) in copy.files.enumerated() {
                    try Task.checkCancellation()
                    if let entry = catalog.entries[path] {
                        guard !entry.collection, try await verify(entry, expected: manifest.archive.resources[index].sha256)
                        else { throw SyncIssue.remoteChanged }
                    } else {
                        let tag = try await dav.upload(original.files[index], to: path, replacing: nil)
                        catalog.entries[path] = RemoteEntry(path: path, collection: false, etag: tag)
                    }
                }
            }
            manifest.ready = true
            try await saveManifest(manifest, id: id, marker: marker, catalog: &catalog, journal: &journal)
        }

        if journal.photos[id]?.localIdentifier != asset.localIdentifier {
            journal.photos[id] = PhotoReceipt(localIdentifier: asset.localIdentifier, storageID: id)
            try workspace.save(journal)
        }
        if var manifest = catalog.manifests[id]?.manifest, !manifest.obsolete.isEmpty {
            guard try await hasVerifiedCopy(manifest) else { throw SyncIssue.remoteChanged }
            try await retireObsolete(manifest, owner: id, catalog: &catalog)
            manifest.obsolete = []
            try await saveManifest(manifest, id: id, marker: marker, catalog: &catalog, journal: &journal)
        }
        return !alreadyPublished
    }

    private func saveManifest(_ manifest: PhotoManifest, id: String, marker: RelativePath,
                              catalog: inout Catalog, journal: inout Journal) async throws {
        let base = try RelativePath(["Photos"])
        try manifest.validate(in: base)
        let metadata = try RelativePath(Array(marker.components.dropLast()))
        if catalog.markers.isEmpty { try await dav.ensureDirectory(metadata) }
        let source = workspace.temporary()
        defer { removeTemporary([source]) }
        let encoded = try JSONEncoder().encode(manifest)
        guard encoded.count <= 256 * 1024 else { throw SyncIssue.invalidPhoto }
        try encoded.write(to: source)
        var previous = catalog.markers[id]
        var destination = previous?.path ?? marker
        if let existing = previous, existing.path == marker, existing.strongTag == nil,
           manifest.ready, var draft = catalog.manifests[id]?.manifest, !draft.ready {
            draft.ready = true
            if draft == manifest {
                // Publish a new marker when this server cannot safely replace the draft.
                destination = try PhotoLayout.completedMarker(in: metadata, id: id)
                previous = nil
            }
        }
        let writeTag = try await dav.upload(source, to: destination, replacing: previous)
        guard let entry = try await dav.stat(destination), !entry.collection else { throw SyncIssue.remoteChanged }
        if entry.strongTag == nil || entry.strongTag != writeTag {
            let document = try await readManifest(entry, base: base)
            guard document == manifest else { throw SyncIssue.remoteChanged }
        }
        for key in (catalog.manifests[id]?.manifest.allPaths ?? []).map(PhotoLayout.pathKey) {
            catalog.owners[key]?.remove(id)
        }
        for key in manifest.allPaths.map(PhotoLayout.pathKey) {
            catalog.owners[key, default: []].insert(id)
        }
        catalog.markers[id] = entry
        catalog.manifests[id] = CachedPhotoManifest(etag: entry.strongTag, manifest: manifest)
        journal.photoManifests = catalog.manifests
        try workspace.save(journal)
    }

    private func retireObsolete(_ manifest: PhotoManifest, owner: String, catalog: inout Catalog) async throws {
        for copy in manifest.obsolete {
            for (index, path) in copy.files.enumerated() {
                try Task.checkCancellation()
                guard catalog.owners[PhotoLayout.pathKey(path)] == [owner] else { continue }
                if let entry = catalog.entries[path], !entry.collection, entry.strongTag != nil,
                   try await verify(entry, expected: manifest.archive.resources[index].sha256) {
                    try await dav.remove(entry)
                    catalog.entries[path] = nil
                }
            }
        }
    }

    private func writeThumbnails(_ asset: PHAsset, id: String, directory: RelativePath,
                                 catalog: inout Catalog) async throws {
        guard catalog.canWriteThumbnails, let manifest = catalog.manifests[id]?.manifest, manifest.ready else { return }
        let missing = try manifest.copies.flatMap(\.files).compactMap { path -> RelativePath? in
            guard let entry = catalog.entries[path], let photo = NASPhoto(entry) else { return nil }
            let target = try photo.thumbnailPath(in: directory)
            return catalog.thumbnails.contains(target) ? nil : target
        }
        guard !missing.isEmpty, let jpeg = PhotoLibrary.thumbnail(asset) else { return }

        let file = workspace.temporary()
        defer { removeTemporary([file]) }
        do {
            if !catalog.thumbnailDirectoryExists {
                try await dav.ensureDirectory(directory)
                catalog.thumbnailDirectoryExists = true
            }
            try jpeg.write(to: file)
            for target in missing {
                do {
                    _ = try await dav.upload(file, to: target, replacing: nil)
                } catch SyncIssue.remoteChanged {
                    // Another client already provided the preview.
                }
                catalog.thumbnails.insert(target)
            }
        } catch {
            try Task.checkCancellation()
            catalog.canWriteThumbnails = false
        }
    }

    private func export(_ asset: PHAsset) async throws -> (archive: PhotoArchive, files: [URL]) {
        let resources = PHAssetResource.assetResources(for: asset)
            .filter { PhotoArchive.originalTypes.contains($0.type) }
            .sorted {
                ($0.type.rawValue, $0.originalFilename) < ($1.type.rawValue, $1.originalFilename)
            }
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
            try archive.validate()
            return (archive, files)
        } catch {
            removeTemporary(files)
            throw error
        }
    }

    private func restore(_ source: Import, entries: [RelativePath: RemoteEntry],
                         record: @escaping @Sendable (String) throws -> Void) async throws -> String {
        var sources: [URL] = []
        defer { removeTemporary(sources.map { $0.deletingLastPathComponent() }) }
        let archive: PhotoArchive
        switch source {
        case .albumArchive(let manifest):
            archive = manifest.archive
            guard let copy = manifest.copies.first(where: { $0.files.allSatisfy { entries[$0]?.collection == false } })
            else { throw SyncIssue.invalidPhoto }
            for (index, path) in copy.files.enumerated() {
                guard let entry = entries[path] else { throw SyncIssue.invalidPhoto }
                let resource = archive.resources[index]
                let source = try makeRestoreURL(named: resource.name)
                sources.append(source)
                guard try await dav.download(entry, into: source) == resource.sha256 else {
                    throw SyncIssue.remoteChanged
                }
            }
        case .loose(let entry):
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

    private func readManifest(_ entry: RemoteEntry, base: RelativePath) async throws -> PhotoManifest {
        let temporary = workspace.temporary()
        defer { removeTemporary([temporary]) }
        _ = try await dav.download(entry, into: temporary)
        let values = try temporary.resourceValues(forKeys: [.fileSizeKey])
        guard let bytes = values.fileSize, bytes <= 256 * 1024 else { throw SyncIssue.invalidPhoto }
        let manifest = try JSONDecoder().decode(PhotoManifest.self, from: Data(contentsOf: temporary))
        try manifest.archive.validate()
        try manifest.validate(in: base)
        return manifest
    }

    private func hasVerifiedCopy(_ manifest: PhotoManifest) async throws -> Bool {
        for copy in manifest.copies {
            var matches = true
            for (index, path) in copy.files.enumerated() {
                guard let entry = try await dav.stat(path), !entry.collection,
                      try await verify(entry, expected: manifest.archive.resources[index].sha256) else {
                    matches = false
                    break
                }
            }
            if matches { return true }
        }
        return false
    }

    private func verify(_ entry: RemoteEntry, expected: String) async throws -> Bool {
        let temporary = workspace.temporary()
        defer { removeTemporary([temporary]) }
        return try await dav.download(entry, into: temporary) == expected
    }

    private func removeTemporary(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private static func mediaType(_ name: String) -> PHAssetResourceType? {
        let ext = (name as NSString).pathExtension
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .image) { return .photo }
        if type.conforms(to: .movie) { return .video }
        return nil
    }
}
