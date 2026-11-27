import Foundation
import QuickLookThumbnailing
import UIKit

actor NASPhotoGallery {
    struct Listing: Sendable {
        let albums: [RelativePath]
        let photos: [NASPhoto]
    }

    private let dav: WebDAV
    private let wifiOnly: Bool
    private let cache: URL
    private let base: RelativePath
    private let thumbnailDirectory: RelativePath

    init(dav: WebDAV, wifiOnly: Bool, cache: URL) throws {
        self.dav = dav
        self.wifiOnly = wifiOnly
        self.cache = cache
        base = try RelativePath(["Photos"])
        thumbnailDirectory = try base.adding(PhotoLayout.metadataFolder).adding(PhotoLayout.thumbnailFolder)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    }

    deinit { dav.close() }

    func listing(in album: RelativePath?) async throws -> Listing {
        try await NetworkPolicy.check(wifiOnly: wifiOnly)
        let directory = album ?? base
        let items: [RemoteEntry]
        do {
            items = try await dav.children(directory)
        } catch SyncIssue.http(404) where album == nil {
            return Listing(albums: [], photos: [])
        }
        let albums = album == nil ? items.filter { $0.collection && !$0.path.name.hasPrefix(".") }
            .map(\.path).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } : []
        let photos = items.compactMap(NASPhoto.init)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Listing(albums: albums, photos: photos)
    }

    func thumbnail(for photo: NASPhoto) async throws -> Data? {
        let cached = cacheURL(for: photo)
        if let data = try? Self.readThumbnail(cached) { return data }

        let path = try photo.thumbnailPath(in: thumbnailDirectory)
        let staging = cache.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try await dav.downloadFile(RemoteEntry(path: path, collection: false, etag: nil), into: staging)
            let data = try Self.readThumbnail(staging)
            try? data.write(to: cached, options: .atomic)
            return data
        } catch SyncIssue.http(404) {
            return nil
        }
    }

    func open(_ photo: NASPhoto) async throws -> URL {
        try await NetworkPolicy.check(wifiOnly: wifiOnly)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let local = directory.appendingPathComponent(photo.name)
        do {
            try await dav.downloadFile(photo.entry, into: local)
            try Task.checkCancellation()
            return local
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func cacheThumbnail(from original: URL, for photo: NASPhoto) async {
        let cached = cacheURL(for: photo)
        guard !FileManager.default.fileExists(atPath: cached.path) else { return }
        let request = QLThumbnailGenerator.Request(fileAt: original, size: CGSize(width: 320, height: 320),
                                                   scale: 1, representationTypes: .thumbnail)
        let data: Data? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { result, _ in
                continuation.resume(returning: result?.uiImage.jpegData(compressionQuality: 0.72))
            }
        }
        if let data, !Task.isCancelled { try? data.write(to: cached, options: .atomic) }
    }

    private func cacheURL(for photo: NASPhoto) -> URL {
        cache.appendingPathComponent(photo.thumbnailKey + ".jpg")
    }

    private static func readThumbnail(_ url: URL) throws -> Data {
        let maximum = 384 * 1024
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let count = values.fileSize, count > 0, count <= maximum else { throw SyncIssue.invalidPhoto }
        return try Data(contentsOf: url)
    }
}
