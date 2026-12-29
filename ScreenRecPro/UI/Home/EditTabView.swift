import SwiftUI

/// Port of Android's EditTab: a two-column grid of editing tools.
struct EditTabView: View {
    @ObservedObject private var store = Store.shared
    @State private var purpose: MediaPickerPurpose?
    @State private var shareURLs: [URL] = []

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                tile("sparkles", L("edit_with_ai"), pro: true, highlight: true) {
                    AppAnalytics.uiTap(screen: "edit", target: "edit_ai")
                    gated(.aiEdit, .aiEdit)
                }
                tile("film", L("edit_video")) {
                    AppAnalytics.uiTap(screen: "edit", target: "edit_video")
                    purpose = .editVideo
                }
                tile("scissors", L("trim_video")) {
                    AppAnalytics.uiTap(screen: "edit", target: "trim")
                    purpose = .trim
                }
                tile("arrow.down.right.and.arrow.up.left", L("video_compress"), pro: true) {
                    AppAnalytics.uiTap(screen: "edit", target: "compress")
                    gated(.compress, .general)
                }
                tile("square.stack.3d.up", L("merge_video")) {
                    AppAnalytics.uiTap(screen: "edit", target: "merge")
                    purpose = .merge
                }
                tile("captions.bubble", L("auto_captions"), pro: true) {
                    AppAnalytics.uiTap(screen: "edit", target: "captions")
                    gated(.captions, .aiEdit)
                }
                tile("photo", L("edit_photo")) {
                    AppAnalytics.uiTap(screen: "edit", target: "edit_photo")
                    purpose = .editPhoto
                }
                tile("photo.stack", L("video_to_gif"), pro: true) {
                    AppAnalytics.uiTap(screen: "edit", target: "gif")
                    gated(.gif, .general)
                }
                tile("arrow.up.arrow.down.circle", L("file_transfer")) {
                    AppAnalytics.uiTap(screen: "edit", target: "file_transfer")
                    purpose = .fileTransfer
                }
                tile("square.grid.2x2", L("other_apps")) {
                    AppAnalytics.uiTap(screen: "edit", target: "other_apps")
                    AdsManager.shared.suppressAppOpenBriefly()
                    UIApplication.shared.open(AppConfig.developerAppsURL)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 110)
        }
        .sheet(item: $purpose) { p in
            MediaPickerSheet(purpose: p) { urls in
                // Route before clearing purpose so merge always sees the full URL list.
                let picked = urls
                let forPurpose = p
                route(picked, for: forPurpose)
                purpose = nil
            }
            .onAppear { AdsManager.shared.purgeOrphanedAdViews() }
            .analyticsScreen(AppAnalytics.Screen.mediaPicker, screenClass: "MediaPickerSheet",
                             feature: feature(for: p), entry: "home_card")
        }
        .sheet(isPresented: Binding(get: { !shareURLs.isEmpty }, set: { if !$0 { shareURLs = [] } })) {
            ShareSheet(items: shareURLs)
                .analyticsScreen(AppAnalytics.Screen.share, screenClass: "ShareSheet", entry: "sheet")
        }
    }

    private func gated(_ p: MediaPickerPurpose, _ reason: ProFeature) {
        if store.hasPro { purpose = p } else { Router.shared.showPaywall(reason, from: "gate_\(p.rawValue)") }
    }

    private func feature(for p: MediaPickerPurpose) -> String {
        switch p {
        case .editVideo: return AppAnalytics.Feature.videoEditor
        case .aiEdit: return AppAnalytics.Feature.aiEdit
        case .captions: return AppAnalytics.Feature.captions
        case .merge: return AppAnalytics.Feature.merge
        case .trim: return AppAnalytics.Feature.trim
        case .compress: return AppAnalytics.Feature.compress
        case .gif: return AppAnalytics.Feature.gif
        case .editPhoto, .brushPhoto: return AppAnalytics.Feature.photoEditor
        case .fileTransfer: return AppAnalytics.Feature.fileTransfer
        case .facecam: return AppAnalytics.Feature.facecam
        case .importScreenshots: return AppAnalytics.Feature.screenshot
        }
    }

    private func route(_ urls: [URL], for p: MediaPickerPurpose) {
        guard let first = urls.first else { return }
        let r = Router.shared
        switch p {
        case .editVideo: r.open(.studio(urls: [first], mode: .edit))
        case .aiEdit: r.open(.studio(urls: [first], mode: .ai))
        case .captions: r.open(.studio(urls: [first], mode: .captions))
        case .merge:
            let clips = urls.filter { MediaLibrary.kindOf($0) != nil }
            if clips.count < 2 {
                RecordingController.shared.notice = L("merge_need_two")
            } else {
                r.open(.studio(urls: clips, mode: .merge))
            }
        case .trim: r.open(.trim(urls: [first], mode: .trim))
        case .compress: r.open(.trim(urls: urls, mode: .compress))
        case .gif: r.open(.trim(urls: [first], mode: .gif))
        case .editPhoto: r.open(.photoEditor(first, startWithBrush: false))
        case .brushPhoto: r.open(.brush)
        case .fileTransfer:
            AppAnalytics.featureStart(AppAnalytics.Feature.fileTransfer)
            AppAnalytics.featureStep(AppAnalytics.Feature.fileTransfer, step: 1, name: "files_selected")
            AppAnalytics.featureStep(AppAnalytics.Feature.fileTransfer, step: 2, name: "processing_started")
            AppAnalytics.featureComplete(AppAnalytics.Feature.fileTransfer, status: "success",
                                         outputAction: "shared_external", dataTypes: "mixed", itemCount: urls.count)
            onMain(after: 0.45) {
                AdsManager.shared.showFeatureOpenInterstitial(placement: "open_file_transfer") {
                    shareURLs = urls
                }
            }
        case .facecam: r.open(.facecam(first))
        case .importScreenshots: break
        }
    }

    private func tile(_ icon: String, _ title: String, pro: Bool = false, highlight: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button { SoundFx.tick(); action() } label: {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: icon)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(highlight ? .white : Brand.primary)
                        .frame(width: 46, height: 46)
                        .background(highlight ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Brand.primary.opacity(0.1)),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Spacer()
                    if pro && !store.hasPro { ProBadge() }
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Brand.text)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .topLeading)
            }
            .padding(14)
            .card()
        }
    }
}
