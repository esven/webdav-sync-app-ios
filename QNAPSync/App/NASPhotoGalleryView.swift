import ImageIO
import QuickLook
import SwiftUI

@MainActor
struct NASPhotoGalleryView: View {
    private struct Configuration: Equatable {
        let account: Account?
        let wifiOnly: Bool
    }

    @ObservedObject var model: AppModel
    let connect: () -> Void

    @State private var gallery: NASPhotoGallery?
    @State private var album: RelativePath?
    @State private var listing: NASPhotoGallery.Listing?
    @State private var loading = false
    @State private var error: String?
    @State private var selected: NASPhoto?
    @State private var thumbnailRefresh = 0
    @State private var loadID = UUID()

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 8)]

    var body: some View {
        GeometryReader { viewport in
            photoScrollView(viewport: viewport.size)
        }
        .navigationTitle(album?.name ?? NSLocalizedString("tab.gallery", comment: ""))
        .toolbar {
            if album != nil {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { album = nil } label: { Label("folders.up", systemImage: "chevron.left") }
                }
            }
        }
        .task(id: Configuration(account: model.account, wifiOnly: model.settings.wifiOnly)) {
            selected = nil
            album = nil
            gallery = nil
            await reload()
        }
        .onChange(of: album) { _ in Task { await reload() } }
        .refreshable { await reload() }
        .sheet(item: $selected, onDismiss: { thumbnailRefresh += 1 }) { photo in
            if let gallery { NASOriginalView(photo: photo, gallery: gallery) }
        }
    }

    private func photoScrollView(viewport: CGSize) -> some View {
        ScrollView {
            if model.account == nil {
                VStack(spacing: 12) {
                    Label("gallery.disconnected", systemImage: "photo.on.rectangle")
                        .foregroundStyle(.secondary)
                    Button("action.connect", action: connect).buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity)
                .padding(32)
            } else if let gallery, let listing {
                VStack(alignment: .leading, spacing: 14) {
                    if !listing.albums.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(listing.albums, id: \.self) { folder in
                                Button {
                                    album = folder
                                } label: {
                                    HStack {
                                        Label(folder.name, systemImage: "folder")
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.footnote)
                                            .foregroundStyle(.secondary).accessibilityHidden(true)
                                    }
                                    .padding(.vertical, 9)
                                }
                                if folder != listing.albums.last { Divider() }
                            }
                        }
                    }
                    if listing.photos.isEmpty && listing.albums.isEmpty {
                        Text("gallery.empty").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24)
                    }
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(listing.photos) { photo in
                            Button { selected = photo } label: {
                                NASThumbnail(photo: photo, gallery: gallery, viewport: viewport, refresh: thumbnailRefresh)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(photo.name)
                        }
                    }
                }
                .padding(14)
            } else if let error {
                VStack(spacing: 12) {
                    Text(error).foregroundStyle(.secondary)
                    Button("folders.retry") { Task { await reload() } }
                }
                .frame(maxWidth: .infinity)
                .padding(24)
            } else if loading {
                ProgressView().frame(maxWidth: .infinity).padding(28)
            }
        }
        .coordinateSpace(name: ThumbnailVisibility.viewport)
    }

    private func reload() async {
        guard let account = model.account else {
            listing = nil
            error = nil
            return
        }
        let requested = album
        let wifiOnly = model.settings.wifiOnly
        let attempt = UUID()
        loadID = attempt
        loading = true
        listing = nil
        error = nil
        defer { if loadID == attempt { loading = false } }
        do {
            let client: NASPhotoGallery
            if let gallery {
                client = gallery
            } else {
                client = try await model.makePhotoGallery(account: account, wifiOnly: wifiOnly)
            }
            let result = try await client.listing(in: requested)
            try Task.checkCancellation()
            guard loadID == attempt, account == model.account, requested == album,
                  wifiOnly == model.settings.wifiOnly else { return }
            gallery = client
            listing = result
        } catch {
            guard !Task.isCancelled, loadID == attempt, account == model.account, requested == album,
                  wifiOnly == model.settings.wifiOnly
            else { return }
            self.error = AppModel.describe(error)
        }
    }
}

@MainActor
private struct NASThumbnail: View {
    private struct Request: Equatable {
        let visible: Bool
        let refresh: Int
    }

    let photo: NASPhoto
    let gallery: NASPhotoGallery
    let viewport: CGSize
    let refresh: Int
    @State private var image: UIImage?
    @State private var visible = false

    var body: some View {
        Rectangle()
            .fill(.quaternary)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { size in
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: size.size.width, height: size.size.height).clipped()
                    } else {
                        Image(systemName: photo.isVideo ? "video" : "photo")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if photo.isVideo {
                    Image(systemName: "play.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.65), in: Circle())
                        .padding(5)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .background {
                GeometryReader { cell in
                    let frame = cell.frame(in: .named(ThumbnailVisibility.viewport))
                    let intersection = frame.intersection(CGRect(origin: .zero, size: viewport))
                    Color.clear.preference(key: ThumbnailVisibility.self,
                                           value: intersection.width > 0 && intersection.height > 0)
                }
            }
            .onPreferenceChange(ThumbnailVisibility.self) { visible = $0 }
            .task(id: Request(visible: visible, refresh: refresh)) {
                guard visible, image == nil else { return }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 320
                ]
                guard let data = try? await gallery.thumbnail(for: photo), !Task.isCancelled,
                      let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { return }
                image = UIImage(cgImage: thumbnail)
            }
    }
}

private struct ThumbnailVisibility: PreferenceKey {
    static let viewport = "NASPhotoGalleryViewport"
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

@MainActor
private struct NASOriginalView: View {
    let photo: NASPhoto
    let gallery: NASPhotoGallery

    @Environment(\.dismiss) private var dismiss
    @State private var original: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let original {
                    OriginalPreview(url: original)
                } else if let error {
                    Text(error).foregroundStyle(.secondary).padding()
                } else {
                    ProgressView("gallery.loadingOriginal")
                }
            }
            .navigationTitle(photo.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
        .task {
            do {
                let local = try await gallery.open(photo)
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: local.deletingLastPathComponent())
                    return
                }
                original = local
                await gallery.cacheThumbnail(from: local, for: photo)
            } catch {
                if !Task.isCancelled { self.error = AppModel.describe(error) }
            }
        }
        .onDisappear {
            if let original { try? FileManager.default.removeItem(at: original.deletingLastPathComponent()) }
        }
    }
}

private struct OriginalPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL

        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
