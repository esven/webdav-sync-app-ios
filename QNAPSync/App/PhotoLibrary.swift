import Foundation
import Photos
import UIKit

extension PhotoArchive {
    func validate() throws {
        guard version == 1, !resources.isEmpty, resources.count <= 8,
              PHAssetCreationRequest.supportsAssetResourceTypes(resources.map { NSNumber(value: $0.type) })
        else { throw SyncIssue.invalidPhoto }
        for resource in resources {
            _ = try RelativePath([resource.name])
            guard let type = PHAssetResourceType(rawValue: resource.type), Self.originalTypes.contains(type),
                  resource.sha256.count == 64,
                  resource.sha256.allSatisfy({ "0123456789abcdef".contains($0) }) else { throw SyncIssue.invalidPhoto }
        }
    }

    static let originalTypes: Set<PHAssetResourceType> = [.photo, .video, .pairedVideo, .alternatePhoto, .audio]
}

enum PhotoLibrary {
    static var authorized: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    static func list() -> [String] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        let result = PHAsset.fetchAssets(with: options)
        return (0..<result.count).map { result.object(at: $0).localIdentifier }
    }

    static func albumTitlesByAsset() -> [String: Set<String>] {
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        var titlesByAsset: [String: Set<String>] = [:]
        for index in 0..<albums.count {
            let album = albums.object(at: index)
            guard let title = album.localizedTitle else { continue }
            let members = PHAsset.fetchAssets(in: album, options: nil)
            for member in 0..<members.count {
                titlesByAsset[members.object(at: member).localIdentifier, default: []].insert(title)
            }
        }
        return titlesByAsset
    }

    static func asset(_ identifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }

    // Re-fetch at deletion time so a recently favorited item stays on the device.
    static func eligible(_ asset: PHAsset, olderThan cutoff: Date) -> Bool {
        guard !asset.isFavorite, let created = asset.creationDate, created < cutoff,
              asset.canPerform(.delete) else { return false }
        return PHAssetResource.assetResources(for: asset).allSatisfy { PhotoArchive.originalTypes.contains($0.type) }
    }

    static func thumbnail(_ asset: PHAsset) -> Data? {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.version = .original
        let result = LockedValue<Data?>(nil)
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 320, height: 320),
                                              contentMode: .aspectFill, options: options) { image, _ in
            result.set(image?.jpegData(compressionQuality: 0.72))
        }
        return result.get()
    }

    static func export(_ resource: PHAssetResource, to url: URL, networkAllowed: Bool) async throws {
        let exporter = try ResourceExport(url: url)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = networkAllowed
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                exporter.start(continuation)
                let manager = PHAssetResourceManager.default()
                let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                    exporter.append(data)
                }, completionHandler: { error in
                    exporter.finish(error)
                })
                exporter.attach(id)
            }
        }, onCancel: {
            exporter.cancel()
        })
        try Task.checkCancellation()
    }

    static func restore(_ archive: PhotoArchive, from sources: [URL],
                        record: @escaping @Sendable (String) throws -> Void) async throws -> String {
        let result = LockedValue<Result<String, Error>>(.failure(SyncIssue.invalidPhoto))
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = archive.creationDate
            for (resource, source) in zip(archive.resources, sources) {
                guard let type = PHAssetResourceType(rawValue: resource.type) else { continue }
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = resource.name
                request.addResource(with: type, fileURL: source, options: options)
            }
            if let identifier = request.placeholderForCreatedAsset?.localIdentifier {
                result.set(Result {
                    try record(identifier)
                    return identifier
                })
            }
        }
        return try result.get().get()
    }

    static func remove(_ candidates: Set<PhotoDeletionCandidate>, olderThan cutoff: Date) async throws -> Int {
        guard !candidates.isEmpty else { return 0 }
        let removed = LockedValue(0)
        try await PHPhotoLibrary.shared().performChanges {
            let assets = candidates.compactMap { candidate -> PHAsset? in
                guard let asset = asset(candidate.identifier), eligible(asset, olderThan: cutoff),
                      asset.modificationDate == candidate.modificationDate else { return nil }
                return asset
            }
            if !assets.isEmpty { PHAssetChangeRequest.deleteAssets(assets as NSArray) }
            removed.set(assets.count)
        }
        return removed.get()
    }
}

struct PhotoDeletionCandidate: Hashable, Sendable {
    let identifier: String
    let modificationDate: Date?
}

private final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func set(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ResourceExport: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var continuation: CheckedContinuation<Void, Error>?
    private var request: PHAssetResourceDataRequestID?
    private var result: Result<Void, Error>?
    private var cancelled = false

    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw SyncIssue.storage }
        handle = try FileHandle(forWritingTo: url)
    }

    func start(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func attach(_ id: PHAssetResourceDataRequestID) {
        lock.lock()
        request = id
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { PHAssetResourceManager.default().cancelDataRequest(id) }
    }

    func append(_ data: Data) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        do {
            try handle.write(contentsOf: data)
            lock.unlock()
        } catch {
            lock.unlock()
            complete(error, stopRequest: true)
        }
    }

    func finish(_ error: Error?) { complete(error, stopRequest: false) }
    func cancel() { complete(CancellationError(), stopRequest: true) }

    private func complete(_ error: Error?, stopRequest: Bool) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        var failure = error
        do { try handle.close() } catch { if failure == nil { failure = error } }
        let result = failure.map { Result<Void, Error>.failure($0) } ?? .success(())
        self.result = result
        cancelled = stopRequest
        let continuation = self.continuation
        self.continuation = nil
        let request = self.request
        lock.unlock()

        if stopRequest, let request { PHAssetResourceManager.default().cancelDataRequest(request) }
        continuation?.resume(with: result)
    }
}
