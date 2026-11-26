import XCTest
@testable import SyncCore

final class FileSyncTests: XCTestCase {
    func testUploadDownloadAndConflictResolutionAcrossRuns() async throws {
        let (workspace, folder) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = MemoryDAV()
        let sync = FileSync(workspace: workspace, dav: server, settings: Settings())
        let nested = workspace.files.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("Grüße #1.txt")
        let path = try RelativePath(["Files", "Folder", "Grüße #1.txt"])
        try Data("initial".utf8).write(to: file)

        var journal = try workspace.journal()
        let uploaded = try await sync.run(journal: &journal) { _, _ in }
        XCTAssertEqual(uploaded, 1)
        let remoteInitial = await server.read(path)
        XCTAssertEqual(remoteInitial, "initial")

        await server.edit(path, text: "on NAS")
        journal = try workspace.journal()
        let downloaded = try await sync.run(journal: &journal) { _, _ in }
        XCTAssertEqual(downloaded, 1)
        XCTAssertEqual(try String(contentsOf: file), "on NAS")

        try Data("new device version".utf8).write(to: file)
        await server.edit(path, text: "new NAS version")
        let conflicted = try await sync.run(journal: &journal) { _, _ in }
        XCTAssertEqual(conflicted, 0)
        journal = try workspace.journal()
        var conflict = try XCTUnwrap(journal.conflicts[path])
        conflict.choice = .nas
        journal.conflicts[path] = conflict
        try workspace.save(journal)

        // A choice made for an older pair cannot authorize overwriting a newer edit.
        await server.edit(path, text: "latest NAS version")
        let staleChoice = try await sync.run(journal: &journal) { _, _ in }
        XCTAssertEqual(staleChoice, 0)
        XCTAssertNil(journal.conflicts[path]?.choice)
        XCTAssertEqual(try String(contentsOf: file), "new device version")

        journal.conflicts[path]?.choice = .nas
        let resolved = try await sync.run(journal: &journal) { _, _ in }
        XCTAssertEqual(resolved, 1)
        XCTAssertEqual(try String(contentsOf: file), "latest NAS version")
        XCTAssertTrue(try workspace.journal().conflicts.isEmpty)
    }

    func testDeletesOnlyWhenEnabled() async throws {
        let (workspace, folder) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = MemoryDAV()
        var settings = Settings()
        let initial = FileSync(workspace: workspace, dav: server, settings: settings)
        let path = try RelativePath(["Files", "log.txt"])
        let file = workspace.files.appendingPathComponent("log.txt")
        await server.edit(path, text: "on NAS")
        var journal = try workspace.journal()
        _ = try await initial.run(journal: &journal) { _, _ in }
        try FileManager.default.removeItem(at: file)
        _ = try await initial.run(journal: &journal) { _, _ in }
        XCTAssertEqual(try String(contentsOf: file), "on NAS")

        try FileManager.default.removeItem(at: file)
        settings.propagateFileDeletions = true
        let mirror = FileSync(workspace: workspace, dav: server, settings: settings)
        _ = try await mirror.run(journal: &journal) { _, _ in }
        let deleted = await server.read(path)
        XCTAssertNil(deleted)
        XCTAssertTrue(try workspace.journal().files.isEmpty)
    }

    func testFailedUploadLeavesOtherFilesReadyAndCanRetry() async throws {
        let (workspace, folder) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = MemoryDAV()
        let sync = FileSync(workspace: workspace, dav: server, settings: Settings())
        let a = try RelativePath(["Files", "a.txt"])
        let b = try RelativePath(["Files", "b.txt"])
        try Data("a".utf8).write(to: workspace.files.appendingPathComponent(a.name))
        try Data("b".utf8).write(to: workspace.files.appendingPathComponent(b.name))
        await server.rejectUpload(a)
        var journal = try workspace.journal()

        do {
            _ = try await sync.run(journal: &journal) { _, _ in }
            XCTFail("The failed transfer should be reported")
        } catch SyncIssue.http(500) {
            // The service preserved progress on the other path.
        }
        let remaining = await server.read(a)
        let completed = await server.read(b)
        XCTAssertNil(remaining)
        XCTAssertEqual(completed, "b")
        journal = try workspace.journal()
        XCTAssertNil(journal.files[a])
        XCTAssertEqual(journal.files[b]?.device, Fingerprint.string("b"))

        await server.rejectUpload(nil)
        let retried = try await sync.run(journal: &journal) { _, _ in }
        XCTAssertEqual(retried, 1)
        let restored = await server.read(a)
        XCTAssertEqual(restored, "a")
    }

    func testRejectsCaseAliasesInParentFolders() throws {
        let paths = try [RelativePath(["Files", "Foo", "a"]), RelativePath(["Files", "foo", "b"])]
        XCTAssertThrowsError(try Workspace.validateAliases(paths))
    }

    private func makeWorkspace() throws -> (Workspace, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = try Account(address: "https://nas.test/sync", username: "test")
        let workspace = try Workspace(documents: folder.appendingPathComponent("Documents"),
                                      support: folder.appendingPathComponent("Support"), account: account)
        return (workspace, folder)
    }
}

private actor MemoryDAV: FileServer {
    private var files: [RelativePath: (data: Data, tag: String)] = [:]
    private var version = 0
    private var rejectedPath: RelativePath?

    func rejectUpload(_ path: RelativePath?) { rejectedPath = path }

    func edit(_ path: RelativePath, text: String) {
        _ = write(path, data: Data(text.utf8))
    }

    func read(_ path: RelativePath) -> String? {
        files[path].map { String(decoding: $0.data, as: UTF8.self) }
    }

    func tree(_ path: RelativePath) -> [RelativePath: RemoteEntry] {
        Dictionary(uniqueKeysWithValues: files.keys.filter { $0.components.starts(with: path.components) }.compactMap {
            key in stat(key, collection: false).map { (key, $0) }
        })
    }

    func stat(_ path: RelativePath, collection: Bool) -> RemoteEntry? {
        files[path].map { RemoteEntry(path: path, collection: false, etag: $0.tag) }
    }

    func ensureDirectory(_ path: RelativePath) {}

    func download(_ entry: RemoteEntry, into destination: URL) throws -> String {
        guard let file = files[entry.path], file.tag == entry.etag else { throw SyncIssue.remoteChanged }
        try file.data.write(to: destination)
        return try Fingerprint.file(destination)
    }

    func upload(_ source: URL, to path: RelativePath, replacing existing: RemoteEntry?) throws -> String? {
        if rejectedPath == path { throw SyncIssue.http(500) }
        guard files[path]?.tag == existing?.etag else { throw SyncIssue.remoteChanged }
        return try write(path, data: Data(contentsOf: source))
    }

    func remove(_ entry: RemoteEntry) throws {
        guard files[entry.path]?.tag == entry.etag else { throw SyncIssue.remoteChanged }
        files[entry.path] = nil
    }

    private func write(_ path: RelativePath, data: Data) -> String {
        version += 1
        let tag = "\"\(version)\""
        files[path] = (data, tag)
        return tag
    }
}
