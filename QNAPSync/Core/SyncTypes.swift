import CryptoKit
import Foundation

enum Direction: String, Codable, CaseIterable, Sendable {
    case upload, download, both

    var uploads: Bool { self != .download }
    var downloads: Bool { self != .upload }
}

enum Resolution: String, Codable, CaseIterable, Sendable {
    case ask, device, nas
}

struct Settings: Codable, Equatable, Sendable {
    var direction = Direction.both
    var resolution = Resolution.ask
    var wifiOnly = true
    var photos = false
    var oldPhotoDays = 90
    var propagateFileDeletions = false
}

struct Account: Codable, Equatable, Sendable {
    let endpoint: URL
    let username: String
    let certificateFingerprint: String?

    init(address: String, username: String, certificateFingerprint: String? = nil) throws {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: address),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !username.isEmpty, !username.contains(":") else { throw SyncIssue.invalidAccount }
        _ = try RelativePath(parts.percentEncodedPath.split(separator: "/").map {
            guard let name = $0.removingPercentEncoding else { throw SyncIssue.invalidAccount }
            return name
        })
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        parts.percentEncodedPath = "/" + parts.percentEncodedPath.split(separator: "/").joined(separator: "/")
        guard let endpoint = parts.url else { throw SyncIssue.invalidAccount }
        self.endpoint = endpoint
        self.username = username
        self.certificateFingerprint = certificateFingerprint
    }

    var id: String { Fingerprint.string(endpoint.absoluteString + "\n" + username) }
    var folderName: String { "NAS-" + id.prefix(12) }

    func url(for path: RelativePath, collection: Bool = false) -> URL {
        var url = endpoint
        for component in path.components { url.appendPathComponent(component, isDirectory: false) }
        if collection, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
           !parts.percentEncodedPath.hasSuffix("/") {
            parts.percentEncodedPath += "/"
            url = parts.url ?? url
        }
        return url
    }

    func selecting(_ path: RelativePath) throws -> Account {
        try Account(address: url(for: path).absoluteString, username: username,
                    certificateFingerprint: certificateFingerprint)
    }

    func matchesHTTPS(_ space: URLProtectionSpace) -> Bool {
        space.protocol == "https" && !space.isProxy() &&
            space.host.caseInsensitiveCompare(endpoint.host ?? "") == .orderedSame &&
            space.port == (endpoint.port ?? 443)
    }
}

enum SyncIssue: Error, Equatable, Sendable {
    case invalidAccount, unavailableCredentials, invalidPath, invalidDAV, insecureRedirect
    case http(Int), remoteChanged, localChanged, needsValidator, notWiFi, offline, storage
    case invalidPhoto, photoAccess, alreadyRunning
    case certificateApprovalRequired(String), certificateChanged
    case folderNotFound, invalidFolderName, folderExists
}

struct RelativePath: Hashable, Codable, Comparable, Sendable {
    let components: [String]

    init(_ components: [String] = []) throws {
        guard components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") &&
            !$0.contains("\\") && !$0.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
        }) else { throw SyncIssue.invalidPath }
        self.components = components
    }

    init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode([String].self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(components)
    }

    func adding(_ component: String) throws -> Self { try Self(components + [component]) }
    var name: String { components.last ?? "" }
    var display: String { components.joined(separator: "/") }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

enum Fingerprint {
    static func string(_ value: String) -> String {
        data(Data(value.utf8))
    }

    static func data(_ value: Data) -> String { hex(SHA256.hash(data: value)) }

    static func file(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            sha.update(data: data)
        }
        return hex(sha.finalize())
    }

    private static func hex(_ value: SHA256.Digest) -> String {
        value.map { String(format: "%02x", $0) }.joined()
    }
}

struct Pair: Codable, Equatable, Sendable {
    var device: String?
    var nas: String?
}

struct FileConflict: Codable, Equatable, Identifiable, Sendable {
    let path: RelativePath
    let observed: Pair
    var choice: Resolution?
    var id: RelativePath { path }
}

enum FileAction: Equatable, Sendable {
    case unchanged, upload, download, removeDevice, removeNAS, conflict
}

enum SyncPlanner {
    static func action(
        current: Pair, previous: Pair?, direction: Direction, resolution: Resolution,
        propagateDeletions: Bool, sameContents: Bool = false
    ) -> FileAction {
        if current.device == nil && current.nas == nil { return .unchanged }
        if sameContents || current == previous { return .unchanged }

        if current.device == nil && previous == nil {
            return direction.downloads ? .download : .unchanged
        }
        if current.nas == nil && previous == nil {
            return direction.uploads ? .upload : .unchanged
        }

        let deviceChanged = current.device != previous?.device
        let nasChanged = current.nas != previous?.nas
        if direction == .both && !propagateDeletions {
            if current.device == nil { return .download }
            if current.nas == nil { return .upload }
        }
        if deviceChanged && nasChanged {
            switch resolution {
            case .ask: return .conflict
            case .device:
                guard direction.uploads else { return .unchanged }
                return current.device != nil ? .upload : (propagateDeletions ? .removeNAS : .unchanged)
            case .nas:
                guard direction.downloads else { return .unchanged }
                return current.nas != nil ? .download : (propagateDeletions ? .removeDevice : .unchanged)
            }
        }

        if deviceChanged && direction.uploads {
            return current.device != nil ? .upload : (propagateDeletions ? .removeNAS : .unchanged)
        }
        if nasChanged && direction.downloads {
            return current.nas != nil ? .download : (propagateDeletions ? .removeDevice : .unchanged)
        }
        // A changed destination is a conflict in one-way mode too. Otherwise
        // checkpointing it would let the next source edit silently overwrite it.
        if direction == .upload && nasChanged && current.device != nil {
            if current.nas == nil && !propagateDeletions { return .upload }
            if resolution == .ask { return .conflict }
            return resolution == .device ? .upload : .unchanged
        }
        if direction == .download && deviceChanged && current.nas != nil {
            if current.device == nil && !propagateDeletions { return .download }
            if resolution == .ask { return .conflict }
            return resolution == .nas ? .download : .unchanged
        }
        return .unchanged
    }
}
