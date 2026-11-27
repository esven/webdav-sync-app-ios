import Foundation
import UniformTypeIdentifiers

struct NASPhoto: Identifiable, Sendable {
    let entry: RemoteEntry
    let isVideo: Bool

    var id: RelativePath { entry.path }
    var name: String { id.name }

    init?(_ entry: RemoteEntry) {
        let ext = (entry.path.name as NSString).pathExtension
        guard !entry.collection, !entry.path.name.hasPrefix("."),
              let type = UTType(filenameExtension: ext) else { return nil }
        isVideo = type.conforms(to: .movie)
        guard isVideo || type.conforms(to: .image) else { return nil }
        self.entry = entry
    }

    var thumbnailKey: String { Fingerprint.string(id.display + "\n" + (entry.etag ?? "")) }

    func thumbnailPath(in directory: RelativePath) throws -> RelativePath {
        try directory.adding(thumbnailKey + ".jpg")
    }
}

struct ArchivedResource: Codable, Equatable, Sendable {
    let name: String
    let type: Int
    let sha256: String
}

struct PhotoArchive: Codable, Equatable, Sendable {
    let version: Int
    let creationDate: Date?
    let resources: [ArchivedResource]
}

struct PhotoCopy: Codable, Equatable, Sendable {
    let directory: RelativePath
    let files: [RelativePath]
}

struct PhotoManifest: Codable, Equatable, Sendable {
    let archive: PhotoArchive
    var ready: Bool
    var copies: [PhotoCopy]
    var obsolete: [PhotoCopy]

    var allPaths: [RelativePath] { (copies + obsolete).flatMap(\.files) }

    func validate(in base: RelativePath) throws {
        guard !copies.isEmpty, Set(copies.map(\.directory)).count == copies.count else {
            throw SyncIssue.invalidPhoto
        }
        for copy in copies + obsolete {
            guard copy.directory.components.starts(with: base.components),
                  copy.directory.components.count <= base.components.count + 1,
                  !copy.directory.name.hasPrefix("."),
                  copy.files.count == archive.resources.count,
                  Set(copy.files).count == copy.files.count,
                  copy.files.allSatisfy({
                      $0.components.dropLast().elementsEqual(copy.directory.components) && !$0.name.hasPrefix(".")
                  }) else { throw SyncIssue.invalidPhoto }
        }
        guard Set(allPaths.map(PhotoLayout.pathKey)).count == allPaths.count else { throw SyncIssue.invalidPhoto }
    }
}

struct CachedPhotoManifest: Codable, Sendable {
    let etag: String?
    let manifest: PhotoManifest
}

enum PhotoLayout {
    static let metadataFolder = ".nas-sync"
    static let thumbnailFolder = "thumbnails"
    private static let completedSuffix = ".ready.json"

    static func manifestEntries(_ entries: [RemoteEntry]) -> [String: RemoteEntry] {
        var result: [String: RemoteEntry] = [:]
        for entry in entries where !entry.collection {
            let name = entry.path.name
            let completed = name.hasSuffix(completedSuffix)
            guard completed || name.hasSuffix(".json") else { continue }
            let id = String(name.dropLast(completed ? completedSuffix.count : 5))
            guard id.count == 64, id.allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
            if completed || result[id] == nil { result[id] = entry }
        }
        return result
    }

    static func completedMarker(in metadata: RelativePath, id: String) throws -> RelativePath {
        try metadata.adding(id + completedSuffix)
    }

    static func directories(for titles: Set<String>, in base: RelativePath) throws -> Set<RelativePath> {
        var folders: [String: RelativePath] = [:]
        for title in titles.sorted() {
            let name = safeName(title, fallback: "Album")
            let key = nameKey(name)
            if folders[key] == nil { folders[key] = try base.adding(name) }
        }
        return titles.isEmpty ? [base] : Set(folders.values)
    }

    static func plan(archive: PhotoArchive, previous: PhotoManifest?, directories: Set<RelativePath>,
                     occupied: inout Set<String>, identifier: String,
                     foreignPaths: Set<String> = []) throws -> PhotoManifest {
        var copies: [PhotoCopy] = []
        let previousCopies = (previous?.copies ?? []) + (previous?.obsolete ?? [])
        for directory in directories.sorted() {
            let retained = previousCopies.first(where: { $0.directory == directory })
            var files: [RelativePath] = []
            for (index, resource) in archive.resources.enumerated() {
                if let file = retained?.files[index], !foreignPaths.contains(pathKey(file)) {
                    files.append(file)
                    continue
                }
                let name = safeName(resource.name, fallback: "Photo")
                let url = URL(fileURLWithPath: name)
                let stem = url.deletingPathExtension().lastPathComponent
                let fileExtension = url.pathExtension
                var path = try directory.adding(name)
                var number = 0
                while !occupied.insert(pathKey(path)).inserted {
                    number += 1
                    let suffix = "-\(identifier.prefix(8))-\(index + 1)-\(number)"
                    let candidate = stem + suffix + (fileExtension.isEmpty ? "" : "." + fileExtension)
                    path = try directory.adding(candidate)
                }
                files.append(path)
            }
            copies.append(PhotoCopy(directory: directory, files: files))
        }

        let obsolete = previousCopies.filter { !directories.contains($0.directory) }
        return PhotoManifest(archive: archive, ready: false, copies: copies, obsolete: obsolete)
    }

    static func pathKey(_ path: RelativePath) -> String {
        path.components.map(nameKey).joined(separator: "/")
    }

    private static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func safeName(_ value: String, fallback: String) -> String {
        let reserved = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = value.precomposedStringWithCanonicalMapping
            .components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return fallback }
        let visible = cleaned.hasPrefix(".") ? "_" + cleaned : cleaned
        guard visible.utf8.count > 220 else { return visible }
        let url = URL(fileURLWithPath: visible)
        let stem = url.deletingPathExtension().lastPathComponent
        let stemPrefix = String(String.UnicodeScalarView(stem.unicodeScalars.prefix(42)))
        let suffix = "-" + Fingerprint.string(visible).prefix(8)
        let ext = url.pathExtension
        return stemPrefix + suffix + (ext.utf8.count <= 12 && !ext.isEmpty ? "." + ext : "")
    }
}
