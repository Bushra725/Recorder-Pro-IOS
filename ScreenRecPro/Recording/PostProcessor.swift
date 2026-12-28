import AVFoundation
import UIKit

/// Port of Android's PostProcessService + the result handling in RecorderState.
///
/// The extension drops raw captures into the App Group inbox. When the app is
/// running (or comes back to the foreground) this moves them into the library,
/// burning in the watermark / applying the region crop / mixing app + mic audio
/// on the way, updates streaks and achievements, and raises the result popup.
@MainActor
final class PostProcessor: ObservableObject {
    static let shared = PostProcessor()

    /// The newest finished recording, for the "Edit this video?" popup.
    @Published var lastVideo: URL?
    /// The newest screenshot, for the "Screenshot saved" popup.
    @Published var lastScreenshot: URL?
    @Published private(set) var working = false
    @Published var workingMessage: String?

    private var running = false
    private var pending = false

    /// True while finished captures are waiting in the App Group inbox.
    nonisolated static var hasPendingCaptures: Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: AppGroup.inbox.path)) ?? []
        return files.contains { $0.hasSuffix(".mov") || $0.hasSuffix(".mp4") }
    }

    func collect() {
        if running {
            pending = true
            return
        }
        running = true
        Task {
            repeat {
                pending = false
                await collectScreenshots()
                await collectRecordings()
            } while pending
            running = false
        }
    }

    private func collectScreenshots() async {
        let files = (try? FileManager.default.contentsOfDirectory(at: AppGroup.screenshotInbox,
                                                                   includingPropertiesForKeys: nil)) ?? []
        var newest: URL?
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where file.pathExtension.lowercased() == "png" {
            guard let data = try? Data(contentsOf: file) else { continue }
            if let saved = await MediaLibrary.shared.addImageData(data, ext: "png", prefix: "Screenshot") {
                newest = saved
                AppAnalytics.screenshotSaved(sizeKb: AppAnalytics.fileSizeKb(saved))
            }
            try? FileManager.default.removeItem(at: file)
        }
        if let newest {
            if !Prefs.shared.hideToasts { RecordingController.shared.notice = L("ios_screenshot_captured_toast") }
            lastScreenshot = newest
        }
    }

    private func collectRecordings() async {
        // Never touch a file the extension may still be writing or finishing.
        let stage = AppGroup.defaults.string(forKey: SharedKeys.extensionStage) ?? ""
        if LiveClock.status != .idle && (LiveClock.isExtensionAlive || stage == "finishing") { return }

        let files = (try? FileManager.default.contentsOfDirectory(at: AppGroup.inbox,
                                                                   includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        let videos = files.filter { ["mov", "mp4"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !videos.isEmpty else { return }

        working = true
        workingMessage = Prefs.shared.watermark ? L("watermark_working_body") : L("please_wait")
        defer { working = false; workingMessage = nil }

        var newest: URL?
        var retrySoon = false
        for raw in videos {
            let sidecarURL = raw.appendingPathExtension("json")
            let sidecar = (try? Data(contentsOf: sidecarURL)).flatMap { try? JSONDecoder().decode(CaptureSidecar.self, from: $0) }
            let values = try? raw.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let age = Date().timeIntervalSince(values?.contentModificationDate ?? .distantPast)
            // The writer may still be flushing the last fragment.
            if sidecar?.finishedCleanly != true && age < 3 {
                retrySoon = true
                continue
            }
            if sidecar == nil && !Prefs.shared.autoRepair {
                cleanup(raw, sidecarURL)
                continue
            }
            if let region = sidecar?.region, !region.isEmpty { workingMessage = L("cropping_region") }
            let watermark = Prefs.shared.watermark ? Prefs.shared.watermarkLabel : nil
            do {
                let finished = try await Exporter.finishCapture(raw, sidecar: sidecar, watermark: watermark)
                if let saved = await MediaLibrary.shared.addVideo(from: finished, move: true) {
                    newest = saved
                    let ms = sidecar?.durationMs ?? VideoMeta.read(saved).durationMs
                    AppAnalytics.recordStopped(
                        durationMs: ms,
                        sizeKb: AppAnalytics.fileSizeKb(saved)
                    )
                    Engagement.shared.onRecordingFinished(durationMs: ms)
                    cleanup(raw, sidecarURL)
                } else {
                    AppAnalytics.mediaSaveFailed(mediaType: "video", reason: "library_add_failed")
                }
            } catch {
                // Keep a playable capture even if crop / watermark export fails.
                let meta = VideoMeta.read(raw)
                if meta.durationMs > 300, let saved = await MediaLibrary.shared.addVideo(from: raw, move: true) {
                    newest = saved
                    try? FileManager.default.removeItem(at: sidecarURL)
                    AppAnalytics.recordStopped(durationMs: meta.durationMs, sizeKb: AppAnalytics.fileSizeKb(saved))
                    Engagement.shared.onRecordingFinished(durationMs: meta.durationMs)
                } else {
                    AppAnalytics.recordFailed(reason: "postprocess_failed")
                    if (values?.fileSize ?? 0) < 8_192 {
                        cleanup(raw, sidecarURL)
                    }
                    // Unreadable leftovers stay in the inbox for the next retry.
                }
            }
        }
        if retrySoon {
            onMain(after: 3) { PostProcessor.shared.collect() }
        }

        if let newest {
            if Prefs.shared.hideResultPopup {
                if !Prefs.shared.hideToasts { RecordingController.shared.notice = L("toast_saved") }
            } else {
                lastVideo = newest
            }
        }
    }

    private func cleanup(_ raw: URL, _ sidecar: URL) {
        try? FileManager.default.removeItem(at: raw)
        try? FileManager.default.removeItem(at: sidecar)
    }
}
