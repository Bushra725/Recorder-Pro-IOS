import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// What a pick is for. Decides which media types and whether multi-select.
enum MediaPickerPurpose: String, Identifiable {
    case editVideo, aiEdit, trim, compress, merge, captions, editPhoto, gif, fileTransfer
    case brushPhoto, facecam, importScreenshots

    var id: String { rawValue }
    var videos: Bool { ![.editPhoto, .brushPhoto, .importScreenshots].contains(self) }
    var photos: Bool { [.editPhoto, .brushPhoto, .importScreenshots, .merge, .fileTransfer].contains(self) }
    var multi: Bool { [.compress, .merge, .fileTransfer, .importScreenshots].contains(self) }
    /// Screenshots come from Photos; there is nothing in the library to pick yet.
    var photosOnly: Bool { self == .importScreenshots }

    var hintKey: String? {
        switch self {
        case .compress: return "compress_pick_hint"
        case .merge: return "merge_need_two"
        default: return nil
        }
    }
}

/// Android opens the system picker for every Edit-tab tool. On iOS the user
/// can pick from this app's own recordings or from Photos.
struct MediaPickerSheet: View {
    let purpose: MediaPickerPurpose
    let onPicked: ([URL]) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = MediaLibrary.shared
    @State private var selected: [URL] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var loading = false

    private var items: [MediaItem] {
        var list: [MediaItem] = []
        if purpose.videos { list += library.videos }
        if purpose.photos { list += library.photos.filter { $0.kind == .photo } }
        return list.sorted { $0.createdAt > $1.createdAt }
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Library first for video tools (Facecam / merge) so it does not feel like a Photos dump.
                    if !purpose.photosOnly && !items.isEmpty {
                        Text(L("app_name")).font(.headline)
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(items) { item in cell(item) }
                        }
                    }
                    PhotosPicker(selection: $photoItems,
                                 maxSelectionCount: purpose.multi ? 20 : 1,
                                 matching: filter) {
                        Label(photosPickerLabel, systemImage: purpose.videos && !purpose.photos
                              ? "film" : "photo.on.rectangle.angled")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Brand.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                    }
                    if let hint = purpose.hintKey {
                        Text(L(hint)).font(.footnote).foregroundStyle(Brand.textMuted)
                    }
                    if purpose.multi && !selected.isEmpty {
                        Text(purpose == .merge
                              ? L("merge_selected_count", selected.count)
                              : "\(selected.count)")
                            .font(.headline.monospacedDigit()).padding(.top, 4)
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(selected, id: \.path) { url in
                                selectedCell(url)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(Brand.background.ignoresSafeArea())
            .overlay { if loading { WorkingOverlay(message: L("please_wait")) } }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("cancel")) { dismiss() } }
                if purpose.multi {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("done")) { finish(selected) }
                            .disabled(purpose == .merge ? selected.count < 2 : selected.isEmpty)
                    }
                }
            }
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                Task { await importFromPhotos(items) }
            }
        }
        .background(Brand.background.ignoresSafeArea())
        .modifier(OpaqueSheetBackground())
        .onAppear {
            AdsManager.shared.suppressAppOpenBriefly(120)
            // Tear down any Settings native MediaView that escaped onto the window
            // (BMI / Test mode / OPEN overlay over this picker).
            AdsManager.shared.purgeOrphanedAdViews()
        }
    }

    private var title: String {
        switch purpose {
        case .editVideo: return L("edit_video")
        case .aiEdit: return L("edit_with_ai")
        case .trim: return L("trim_video")
        case .compress: return L("video_compress")
        case .merge: return L("merge_video")
        case .captions: return L("auto_captions")
        case .editPhoto: return L("edit_photo")
        case .brushPhoto: return L("tool_brush")
        case .gif: return L("video_to_gif")
        case .fileTransfer: return L("file_transfer")
        case .facecam: return L("tool_facecam")
        case .importScreenshots: return L("ios_import_screenshots")
        }
    }

    private var photosPickerLabel: String {
        switch purpose {
        case .facecam, .editVideo, .aiEdit, .trim, .captions, .gif:
            return L("ios_choose_video")
        case .merge:
            return L("ios_choose_videos_photos")
        default:
            return L("ios_choose_from_photos")
        }
    }

    private var filter: PHPickerFilter {
        switch (purpose.videos, purpose.photos) {
        case (true, true): return .any(of: [.videos, .images])
        case (true, false): return .videos
        default: return purpose == .importScreenshots ? .any(of: [.screenshots, .images]) : .images
        }
    }

    private func cell(_ item: MediaItem) -> some View {
        let index = selected.firstIndex(of: item.url)
        return thumb(url: item.url, durationMs: item.isVideo ? item.durationMs : nil, index: index)
            .onTapGesture {
                SoundFx.tick()
                if purpose.multi {
                    if let index {
                        selected.remove(at: index)
                    } else {
                        selected.append(item.url)
                        // Merge: leave as soon as two clips are picked (same as Done).
                        if purpose == .merge, selected.count >= 2 { finish(selected) }
                    }
                } else {
                    finish([item.url])
                }
            }
    }

    private func selectedCell(_ url: URL) -> some View {
        let index = selected.firstIndex(of: url)
        return thumb(url: url, durationMs: nil, index: index)
            .onTapGesture {
                SoundFx.tick()
                if let index { selected.remove(at: index) }
            }
    }

    /// Square grid tile. `.fit` (not `.fill`) on the container keeps portrait
    /// frames from collapsing into a thin floating strip.
    private func thumb(url: URL, durationMs: Int64?, index: Int?) -> some View {
        ThumbnailView(url: url, maxSide: 300)
            .frame(minWidth: 0, maxWidth: .infinity)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                if purpose.multi {
                    ZStack {
                        Circle().fill(index != nil ? Brand.primary : Color.black.opacity(0.35)).frame(width: 24, height: 24)
                        if let index { Text("\(index + 1)").font(.caption.bold()).foregroundStyle(.white) }
                    }
                    .overlay(Circle().stroke(.white, lineWidth: 1.5))
                    .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let durationMs {
                    Text(Format.duration(durationMs)).font(.caption2.bold()).foregroundStyle(.white)
                        .padding(3).background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 4)).padding(4)
                }
            }
    }

    private func importFromPhotos(_ items: [PhotosPickerItem]) async {
        loading = true
        // Import in parallel — sequential movie copies were keeping Merge on this screen for seconds.
        let urls: [URL] = await withTaskGroup(of: URL?.self, returning: [URL].self) { group in
            for item in items {
                group.addTask {
                    if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }),
                       let movie = try? await item.loadTransferable(type: PickedMovie.self) {
                        return movie.url
                    }
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        let isPNG = item.supportedContentTypes.contains { $0.conforms(to: .png) }
                        let url = MediaLibrary.tempURL(ext: isPNG ? "png" : "jpg")
                        if isPNG {
                            try? data.write(to: url)
                        } else if let img = UIImage(data: data),
                                  let jpg = img.jpegData(compressionQuality: 0.92) {
                            try? jpg.write(to: url)
                        }
                        if FileManager.default.fileExists(atPath: url.path) { return url }
                    }
                    return nil
                }
            }
            var out: [URL] = []
            for await url in group { if let url { out.append(url) } }
            return out
        }
        loading = false
        photoItems = []
        let imported = Self.dedupe(urls)
        if purpose.multi && !purpose.photosOnly {
            selected = Self.dedupe(selected + imported)
            // Merge: leave only when we truly have ≥2 playable clips.
            if purpose == .merge, selected.count >= 2 {
                finish(selected)
            } else if purpose == .compress, !selected.isEmpty {
                // stay until Done — multiple clips are intentional
            } else if !imported.isEmpty && purpose != .merge && purpose != .compress {
                finish(selected)
            }
        } else if !imported.isEmpty {
            finish(imported)
        }
    }

    private func finish(_ urls: [URL]) {
        let unique = Self.dedupe(urls)
        guard !unique.isEmpty else { return }
        // Merge needs ≥2 clips; keep the sheet open and show the hint instead of failing outside.
        if purpose == .merge, unique.count < 2 {
            return
        }
        // Hand off first so the parent can present the next screen while this sheet dismisses.
        onPicked(unique)
        dismiss()
    }

    private static func dedupe(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

/// Opaque sheet chrome so a leftover GADMediaView cannot show through.
private struct OpaqueSheetBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(Brand.background)
        } else {
            content
        }
    }
}

/// A video file copied out of Photos into the work folder.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dst = MediaLibrary.tempURL(ext: ext)
            try FileManager.default.copyItem(at: received.file, to: dst)
            return PickedMovie(url: dst)
        }
    }
}
