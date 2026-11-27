import Foundation
import Security

struct RemoteEntry: Sendable {
    let path: RelativePath
    let collection: Bool
    let etag: String?

    var strongTag: String? {
        guard let etag, etag.count >= 2, etag.first == "\"", etag.last == "\"" else { return nil }
        return etag
    }
}

private final class DAVDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let account: Account
    let password: String
    let allowsCertificateApproval: Bool
    private let lock = NSLock()
    private var certificateIssue: SyncIssue?

    init(account: Account, password: String, allowsCertificateApproval: Bool) {
        self.account = account
        self.password = password
        self.allowsCertificateApproval = allowsCertificateApproval
    }

    var trustIssue: SyncIssue? {
        lock.lock()
        defer { lock.unlock() }
        return certificateIssue
    }

    private func record(_ issue: SyncIssue) {
        lock.lock()
        defer { lock.unlock() }
        certificateIssue = issue
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              account.matchesHTTPS(space), let trust = space.serverTrust,
              account.certificateFingerprint != nil || allowsCertificateApproval else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if account.certificateFingerprint == nil, SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard challenge.previousFailureCount == 0,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let fingerprint = Fingerprint.data(SecCertificateCopyData(leaf) as Data)
        if let approved = account.certificateFingerprint {
            if approved == fingerprint {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            record(.certificateChanged)
        } else {
            record(.certificateApprovalRequired(fingerprint))
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(space.authenticationMethod)
        else { completionHandler(.performDefaultHandling, nil); return }
        guard challenge.previousFailureCount == 0, account.matchesHTTPS(space) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(user: account.username, password: password, persistence: .none))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct WebDAV: Sendable {
    private let account: Account
    private let authorization: String
    private let session: URLSession
    private let delegate: DAVDelegate

    init(account: Account, password: String, wifiOnly: Bool, allowsCertificateApproval: Bool = false) {
        self.account = account
        authorization = "Basic " + Data("\(account.username):\(password)".utf8).base64EncodedString()
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = !wifiOnly
        config.allowsExpensiveNetworkAccess = !wifiOnly
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        delegate = DAVDelegate(account: account, password: password, allowsCertificateApproval: allowsCertificateApproval)
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    func close() { session.invalidateAndCancel() }

    private func perform<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            try Task.checkCancellation()
            throw delegate.trustIssue ?? error
        }
    }

    func stat(_ path: RelativePath, collection: Bool = false) async throws -> RemoteEntry? {
        do {
            let entries = try await properties(path, depth: "0", collection: collection)
            guard entries.count == 1, let entry = entries.first, entry.path == path else {
                throw SyncIssue.invalidDAV
            }
            return entry
        } catch SyncIssue.http(404) {
            return nil
        }
    }

    func tree(_ base: RelativePath) async throws -> [RelativePath: RemoteEntry] {
        guard let root = try await stat(base, collection: true) else { return [:] }
        guard root.collection else { throw SyncIssue.invalidDAV }
        var files: [RelativePath: RemoteEntry] = [:]
        var stack = [base]
        while let directory = stack.popLast() {
            let entries = try await children(directory)
            for listEntry in entries {
                if listEntry.collection { stack.append(listEntry.path) }
                else { files[listEntry.path] = listEntry }
            }
            try Task.checkCancellation()
        }
        return files
    }

    func children(_ directory: RelativePath) async throws -> [RemoteEntry] {
        let entries = try await properties(directory, depth: "1", collection: true)
        guard entries.contains(where: { $0.path == directory && $0.collection }) else {
            throw SyncIssue.invalidDAV
        }
        return entries.filter { $0.path != directory }
    }

    func ensureDirectory(_ path: RelativePath) async throws {
        var directory = try RelativePath()
        for component in path.components {
            try Task.checkCancellation()
            directory = try directory.adding(component)
            if let existing = try await stat(directory, collection: true) {
                guard existing.collection else { throw SyncIssue.invalidPath }
                continue
            }
            do {
                try await createDirectory(directory)
            } catch SyncIssue.folderExists {
                guard try await stat(directory, collection: true)?.collection == true else {
                    throw SyncIssue.invalidPath
                }
            }
        }
    }

    func createDirectory(_ path: RelativePath) async throws {
        let (_, response) = try await perform { try await session.data(for: request("MKCOL", path, collection: true)) }
        do {
            try validate(response, expected: [201])
        } catch SyncIssue.http(405) {
            throw SyncIssue.folderExists
        }
    }

    func download(_ entry: RemoteEntry, into destination: URL) async throws -> String {
        try await downloadFile(entry, into: destination)
        return try Fingerprint.file(destination)
    }

    func downloadFile(_ entry: RemoteEntry, into destination: URL) async throws {
        var request = request("GET", entry.path)
        request.setValue(entry.strongTag, forHTTPHeaderField: "If-Match")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporary, response) = try await perform { try await session.download(for: request) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try validate(response, expected: [200])
        if let expected = entry.strongTag, let tag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
           expected != tag { throw SyncIssue.remoteChanged }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    func upload(_ source: URL, to path: RelativePath, replacing existing: RemoteEntry?) async throws -> String? {
        var request = request("PUT", path)
        try condition(&request, existing)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await perform { try await session.upload(for: request, fromFile: source) }
        try validate(response, expected: [200, 201, 204])
        return (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
    }

    func remove(_ entry: RemoteEntry) async throws {
        var request = request("DELETE", entry.path)
        try condition(&request, entry)
        let (_, response) = try await perform { try await session.data(for: request) }
        try validate(response, expected: [200, 204])
    }

    private func condition(_ request: inout URLRequest, _ existing: RemoteEntry?) throws {
        if let existing {
            guard let tag = existing.strongTag else { throw SyncIssue.needsValidator }
            request.setValue(tag, forHTTPHeaderField: "If-Match")
        } else {
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
    }

    private func request(_ method: String, _ path: RelativePath, collection: Bool = false) -> URLRequest {
        let url = account.url(for: path, collection: collection)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private func validate(_ response: URLResponse, expected: Set<Int>) throws {
        guard let http = response as? HTTPURLResponse else { throw SyncIssue.invalidDAV }
        if http.statusCode == 412 { throw SyncIssue.remoteChanged }
        if (300..<400).contains(http.statusCode) { throw SyncIssue.insecureRedirect }
        guard expected.contains(http.statusCode) else { throw SyncIssue.http(http.statusCode) }
    }

    private func properties(_ path: RelativePath, depth: String, collection: Bool) async throws -> [RemoteEntry] {
        var request = request("PROPFIND", path, collection: collection)
        request.setValue(depth, forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getetag/></D:prop></D:propfind>
            """.utf8)
        let (data, response) = try await perform { try await session.data(for: request) }
        try validate(response, expected: [207])
        guard let url = request.url else { throw SyncIssue.invalidDAV }
        return try DAVListing.parse(data, requestURL: url, collection: path, depth: depth)
    }
}

final class DAVListing: NSObject, XMLParserDelegate {
    private struct Properties {
        var status: Int?
        var collection: Bool?
        var tag: String?
    }

    private struct Reply {
        var href: String?
        var status: Int?
        var properties: [Properties] = []
    }

    private var replies: [Reply] = []
    private var reply: Reply?
    private var properties: Properties?
    private var elements: [String] = []
    private var value = ""
    private var validRoot = false

    static func parse(_ data: Data, requestURL: URL, collection: RelativePath, depth: String) throws -> [RemoteEntry] {
        let delegate = DAVListing()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), delegate.validRoot, let base = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)
        else { throw SyncIssue.invalidDAV }

        let parent = try decodedComponents(base)
        var seen = Set<RelativePath>()
        return try delegate.replies.map { reply in
            if let status = reply.status, !(200..<300).contains(status) { throw SyncIssue.http(status) }
            guard let href = reply.href, !href.isEmpty,
                  let url = URL(string: href, relativeTo: requestURL)?.absoluteURL,
                  let target = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  target.scheme == base.scheme, target.host?.lowercased() == base.host?.lowercased(),
                  (target.port ?? 443) == (base.port ?? 443), target.user == nil, target.password == nil,
                  target.query == nil, target.fragment == nil else { throw SyncIssue.invalidDAV }
            let parts = try decodedComponents(target)
            guard parts.starts(with: parent), parts.count <= parent.count + (depth == "1" ? 1 : 0) else {
                throw SyncIssue.invalidDAV
            }
            let path = try RelativePath(collection.components + parts.dropFirst(parent.count))
            let valid = reply.properties.filter { $0.status.map { (200..<300).contains($0) } == true }
            guard let collection = valid.compactMap({ $0.collection }).first, seen.insert(path).inserted else {
                throw SyncIssue.invalidDAV
            }
            return RemoteEntry(path: path, collection: collection, etag: valid.compactMap { $0.tag }.first)
        }
    }

    private static func decodedComponents(_ url: URLComponents) throws -> [String] {
        try RelativePath(url.percentEncodedPath.split(separator: "/").map {
            guard let decoded = $0.removingPercentEncoding else { throw SyncIssue.invalidPath }
            return decoded
        }).components
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let name = namespaceURI == "DAV:" ? elementName : ""
        elements.append(name)
        value = ""
        switch elements {
        case ["multistatus"]: validRoot = true
        case ["multistatus", "response"]: reply = Reply()
        case ["multistatus", "response", "propstat"]: properties = Properties()
        case ["multistatus", "response", "propstat", "prop", "resourcetype"]: properties?.collection = false
        case ["multistatus", "response", "propstat", "prop", "resourcetype", "collection"]:
            properties?.collection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elements {
        case ["multistatus", "response", "href"]: reply?.href = text
        case ["multistatus", "response", "status"]: reply?.status = statusCode(text)
        case ["multistatus", "response", "propstat", "status"]: properties?.status = statusCode(text)
        case ["multistatus", "response", "propstat", "prop", "getetag"]: properties?.tag = text
        case ["multistatus", "response", "propstat"]:
            if let properties { reply?.properties.append(properties) }
            properties = nil
        case ["multistatus", "response"]:
            if let reply { replies.append(reply) }
            reply = nil
        default: break
        }
        elements.removeLast()
        value = ""
    }

    private func statusCode(_ value: String) -> Int? { value.split(separator: " ").dropFirst().first.flatMap { Int($0) } }
}


final class WebDAVFolderBrowser: Sendable {
    private let account: Account
    let password: String
    private let dav: WebDAV

    init(account: Account, password: String, allowsCertificateApproval: Bool) throws {
        guard !password.isEmpty else { throw SyncIssue.invalidAccount }
        self.account = account
        self.password = password
        dav = WebDAV(account: account, password: password, wifiOnly: false,
                     allowsCertificateApproval: allowsCertificateApproval)
    }

    deinit { dav.close() }

    func displayPath(_ path: RelativePath) -> String { account.url(for: path).path }

    func folders(in path: RelativePath) async throws -> [RelativePath] {
        try await dav.children(path).filter(\.collection).map(\.path)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func select(_ path: RelativePath) async throws -> Account {
        guard try await dav.stat(path, collection: true)?.collection == true else {
            throw SyncIssue.folderNotFound
        }
        return try account.selecting(path)
    }

    func create(_ name: String, inside parent: RelativePath) async throws -> RelativePath {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let path = try? parent.adding(name) else { throw SyncIssue.invalidFolderName }
        try await dav.createDirectory(path)
        return path
    }
}
