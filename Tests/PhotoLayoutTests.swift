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

    func testCompletedManifestWinsRegardlessOfListingOrder() throws {
        let metadata = try RelativePath(["Photos", ".nas-sync"])
        let id = String(repeating: "a", count: 64)
        let draft = RemoteEntry(path: try metadata.adding(id + ".json"), collection: false, etag: nil)
        let published = RemoteEntry(path: try PhotoLayout.completedMarker(in: metadata, id: id), collection: false, etag: nil)
        XCTAssertEqual(PhotoLayout.manifestEntries([published, draft])[id]?.path, published.path)
        XCTAssertEqual(PhotoLayout.manifestEntries([draft, published])[id]?.path, published.path)
    }

    func testGalleryUsesSeparateVersionedThumbnailPaths() throws {
        let image = try RelativePath(["Photos", "Urlaub", "IMG_1234.HEIC"])
        let thumbnails = try RelativePath(["Photos", ".nas-sync", "thumbnails"])
        let first = try XCTUnwrap(NASPhoto(RemoteEntry(path: image, collection: false, etag: "\"one\"")))
        let updated = try XCTUnwrap(NASPhoto(RemoteEntry(path: image, collection: false, etag: "\"two\"")))
        let preview = try first.thumbnailPath(in: thumbnails)
        XCTAssertFalse(first.isVideo)
        XCTAssertTrue(preview.components.starts(with: thumbnails.components))
        XCTAssertTrue(preview.name.hasSuffix(".jpg"))
        XCTAssertNotEqual(preview, image)
        XCTAssertNotEqual(preview, try updated.thumbnailPath(in: thumbnails))
        let movie = try RelativePath(["Photos", "Urlaub", "Clip.MOV"])
        XCTAssertEqual(NASPhoto(RemoteEntry(path: movie, collection: false, etag: nil))?.isVideo, true)
    }

    private func livePhoto() -> PhotoArchive {
        .init(version: 1, creationDate: nil, resources: [
            .init(name: "IMG_0001.HEIC", type: 1, sha256: String(repeating: "a", count: 64)),
            .init(name: "IMG_0001.MOV", type: 9, sha256: String(repeating: "b", count: 64))
        ])
    }
}
