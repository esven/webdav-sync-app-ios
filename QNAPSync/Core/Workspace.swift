import Foundation

struct PhotoReceipt: Codable, Sendable {
    let localIdentifier: String
    let storageID: String
}

struct Journal: Codable, Sendable {
    var files: [RelativePath: Pair] = [:]
    var conflicts: [RelativePath: FileConflict] = [:]
    var photos: [String: PhotoReceipt] = [:]
    var pendingImports: [String: String]?
    var photoManifests: [String: CachedPhotoManifest]?
}

struct Workspace: Sendable {
    let files: URL
    let state: URL
    let staging: URL

    init(documents: URL, support: URL, account: Account) throws {
        files = documents.appendingPathComponent(account.folderName, isDirectory: true)
        let privateFolder = support.appendingPathComponent("QNAPSync", isDirectory: true)
            .appendingPathComponent(account.id, isDirectory: true)
        state = privateFolder.appendingPathComponent("sync-state.json")
        staging = privateFolder.appendingPathComponent("Transfers", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var excludedFolder = staging
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excludedFolder.setResourceValues(values)
    }

    func journal() throws -> Journal {
        do {
            return try JSONDecoder().decode(Journal.self, from: Data(contentsOf: state))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Journal()
        }
    }

    func save(_ journal: Journal) throws {
        try JSONEncoder().encode(journal).write(to: state, options: .atomic)
    }

    func resetStaging() throws {
        for file in try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func temporary() -> URL { staging.appendingPathComponent(UUID().uuidString) }

    func inventory() throws -> [RelativePath: String] {
        var files: [RelativePath: String] = [:]
        try scan(directory: self.files, path: RelativePath(["Files"]), files: &files)
        try Self.validateAliases(files.keys)
        return files
    }

    static func validateAliases(_ paths: some Sequence<RelativePath>) throws {
        var aliases: [String: RelativePath] = [:]
        for path in paths {
            guard !path.components.isEmpty else { throw SyncIssue.invalidPath }
            for length in 1...path.components.count {
                let prefix = try RelativePath(Array(path.components.prefix(length)))
                let key = prefix.display.precomposedStringWithCanonicalMapping
                    .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                if let existing = aliases[key], existing != prefix { throw SyncIssue.invalidPath }
                aliases[key] = prefix
            }
        }
    }

    func fingerprint(_ path: RelativePath) throws -> String? {
        let location = try fileURL(path, createParents: false)
        guard let values = try metadata(location) else { return nil }
        guard values.isRegularFile == true, values.isSymbolicLink == false else { throw SyncIssue.localChanged }
        return try Fingerprint.file(location)
    }

    func snapshot(_ path: RelativePath, expected: String) throws -> URL {
        let source = try fileURL(path, createParents: false)
        let copy = temporary()
        do {
            guard let metadata = try metadata(source), metadata.isRegularFile == true, metadata.isSymbolicLink == false
            else { throw SyncIssue.localChanged }
            try FileManager.default.copyItem(at: source, to: copy)
            guard try Fingerprint.file(copy) == expected else { throw SyncIssue.localChanged }
            return copy
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }

    func install(_ source: URL, at path: RelativePath, expected: String?) throws {
        let destination = try fileURL(path, createParents: true)
        guard try fingerprint(path) == expected else { throw SyncIssue.localChanged }
        if expected == nil {
            try FileManager.default.moveItem(at: source, to: destination)
        } else {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: source, options: .usingNewMetadataOnly)
        }
    }

    func remove(_ path: RelativePath, expected: String?) throws {
        guard let expected, try fingerprint(path) == expected else { throw SyncIssue.localChanged }
        try FileManager.default.removeItem(at: fileURL(path, createParents: false))
    }

    private func scan(directory: URL, path: RelativePath, files: inout [RelativePath: String]) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let entries = try FileManager.default.contentsOfDirectory(at: directory,
                                                                   includingPropertiesForKeys: Array(keys))
        for entry in entries where !entry.lastPathComponent.hasPrefix(".") {
            try Task.checkCancellation()
            let values = try entry.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false else { throw SyncIssue.invalidPath }
            let child = try path.adding(entry.lastPathComponent)
            if values.isDirectory == true {
                try scan(directory: entry, path: child, files: &files)
            } else if values.isRegularFile == true {
                files[child] = try Fingerprint.file(entry)
            }
        }
    }

    private func metadata(_ url: URL) throws -> URLResourceValues? {
        do {
            return try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private func fileURL(_ path: RelativePath, createParents: Bool) throws -> URL {
        guard path.components.first == "Files", path.components.count > 1 else { throw SyncIssue.invalidPath }
        var folder = files
        if let root = try metadata(folder), root.isDirectory != true || root.isSymbolicLink != false {
            throw SyncIssue.invalidPath
        }
        for component in path.components.dropFirst().dropLast() {
            folder.appendPathComponent(component, isDirectory: true)
            if let values = try metadata(folder) {
                guard values.isDirectory == true, values.isSymbolicLink == false else { throw SyncIssue.invalidPath }
            } else if createParents {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
        }
        return folder.appendingPathComponent(path.name, isDirectory: false)
    }
}
