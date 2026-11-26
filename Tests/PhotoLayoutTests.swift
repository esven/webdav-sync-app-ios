import XCTest
@testable import SyncCore

final class PhotoLayoutTests: XCTestCase {
    func testUnfiledAndMultiAlbumAssetsUseReadablePaths() throws {
        let base = try RelativePath(["Photos"])
        let unfiled = try PhotoLayout.directories(for: [], in: base)
        XCTAssertEqual(unfiled, [base])
        let albums = try PhotoLayout.directories(for: ["Urlaub 2026", "Familie"], in: base)
        XCTAssertEqual(Set(albums.map(\.display)), ["Photos/Urlaub 2026", "Photos/Familie"])

        var occupied = Set<String>()
        let archive = livePhoto()
        let plan = try PhotoLayout.plan(archive: archive, previous: nil, directories: albums,
                                       occupied: &occupied, identifier: "abc123")
        XCTAssertEqual(Set(plan.allPaths.map(\.display)), [
            "Photos/Urlaub 2026/IMG_0001.HEIC", "Photos/Urlaub 2026/IMG_0001.MOV",
            "Photos/Familie/IMG_0001.HEIC", "Photos/Familie/IMG_0001.MOV"
        ])
        XCTAssertFalse(plan.ready)
        try plan.validate(in: base)
    }

    func testCollidingNamesKeepExtensionAndPendingPathsSurviveRetry() throws {
        let base = try RelativePath(["Photos"])
        let album = try base.adding("Familie")
        var occupied: Set<String> = ["photos/familie/img_0001.heic"]
        let archive = livePhoto()
        let pending = try PhotoLayout.plan(archive: archive, previous: nil, directories: [album],
                                          occupied: &occupied, identifier: "abc123")
        XCTAssertEqual(pending.copies.first?.files.map(\.name), ["IMG_0001-abc123-1-1.HEIC", "IMG_0001.MOV"])
        let retry = try PhotoLayout.plan(archive: archive, previous: pending, directories: [album],
                                        occupied: &occupied, identifier: "abc123")
        XCTAssertEqual(retry, pending)
        let conflicted = try PhotoLayout.plan(archive: archive, previous: pending, directories: [album],
                                             occupied: &occupied, identifier: "abc123",
                                             foreignPaths: ["photos/familie/img_0001-abc123-1-1.heic"])
        XCTAssertEqual(conflicted.copies.first?.files.map(\.name), ["IMG_0001-abc123-1-2.HEIC", "IMG_0001.MOV"])
    }

    func testAlbumChangeTracksPreviousCopyAndRetainsSharedAlbum() throws {
        let base = try RelativePath(["Photos"])
        let family = try base.adding("Familie")
        let travel = try base.adding("Reisen")
        let renamed = try base.adding("Urlaub")
        let archive = livePhoto()
        var occupied = Set<String>()
        let initial = try PhotoLayout.plan(archive: archive, previous: nil, directories: [family, travel],
                                          occupied: &occupied, identifier: "abc123")
        let updated = try PhotoLayout.plan(archive: archive, previous: initial, directories: [family, renamed],
                                          occupied: &occupied, identifier: "abc123")
        XCTAssertEqual(updated.obsolete.map(\.directory), [travel])
        XCTAssertEqual(updated.copies.first, initial.copies.first)
        XCTAssertTrue(updated.copies.allSatisfy { $0.directory != travel })
        try updated.validate(in: base)
    }

    func testAlbumNamesStayVisibleAndManifestCannotEscapePhotos() throws {
        let base = try RelativePath(["Photos"])
        let dirs = try PhotoLayout.directories(for: ["A/B", ".nas-sync", "FAMILIE", "Familie"], in: base)
        XCTAssertEqual(Set(dirs.map(\.name)), ["A_B", "_.nas-sync", "FAMILIE"])
        let foreign = try RelativePath(["Files"])
        let invalid = PhotoManifest(archive: livePhoto(), ready: true,
                                    copies: [PhotoCopy(directory: foreign, files: [
                                        try foreign.adding("IMG_0001.HEIC"), try foreign.adding("IMG_0001.MOV")
                                    ])], obsolete: [])
        XCTAssertThrowsError(try invalid.validate(in: base))
    }

    private func livePhoto() -> PhotoArchive {
        .init(version: 1, creationDate: nil, resources: [
            .init(name: "IMG_0001.HEIC", type: 1, sha256: String(repeating: "a", count: 64)),
            .init(name: "IMG_0001.MOV", type: 9, sha256: String(repeating: "b", count: 64))
        ])
    }
}
