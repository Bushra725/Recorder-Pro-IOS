import AVFoundation
import UIKit

/// Export helpers: the full studio render, plain trims, and post-capture finishing.
enum Exporter {
    enum Failure: LocalizedError {
        case failed(String?)
        var errorDescription: String? { L("export_failed") }
    }

    /// Renders a studio project to an .mp4 in the work folder.
    static func export(_ state: StudioState, shortEdge: CGFloat, watermarkLabel: String?,
                       progress: @escaping (Double) -> Void) async throws -> URL {
        let project = try await ProjectBuilder.build(state, maxShortEdge: shortEdge, includeOverlays: true,
                                                     watermarkLabel: watermarkLabel)
        let out = MediaLibrary.tempURL(ext: "mp4")
        try await run(asset: project.composition, videoComposition: project.videoComposition,
                      audioMix: project.audioMix, preset: AVAssetExportPresetHighestQuality,
                      to: out, timeRange: nil, progress: progress)
        return out
    }

    /// Lossless cut (no re-encode) when possible.
    static func trim(_ url: URL, startMs: Int64, endMs: Int64,
                     progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let ext = url.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
        let out = MediaLibrary.tempURL(ext: ext)
        let range = CMTimeRange(start: CMTime(value: startMs, timescale: 1000),
                                end: CMTime(value: endMs, timescale: 1000))
        do {
            try await run(asset: asset, videoComposition: nil, audioMix: nil,
                          preset: AVAssetExportPresetPassthrough, to: out, timeRange: range, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: out)
            let fallback = MediaLibrary.tempURL(ext: "mp4")
            try await run(asset: asset, videoComposition: nil, audioMix: nil,
                          preset: AVAssetExportPresetHighestQuality, to: fallback, timeRange: range, progress: progress)
            return fallback
        }
        return out
    }

    static func run(asset: AVAsset, videoComposition: AVVideoComposition?, audioMix: AVAudioMix?,
                    preset: String, to out: URL, timeRange: CMTimeRange?,
                    progress: @escaping (Double) -> Void) async throws {
        let compatible = AVAssetExportSession.exportPresets(compatibleWith: asset)
        let chosen = compatible.contains(preset) ? preset
            : (compatible.contains(AVAssetExportPresetHighestQuality) ? AVAssetExportPresetHighestQuality : preset)
        guard let session = AVAssetExportSession(asset: asset, presetName: chosen) else {
            throw Failure.failed("session")
        }
        try? FileManager.default.removeItem(at: out)
        session.outputURL = out
        let preferred: AVFileType = out.pathExtension.lowercased() == "mov" ? .mov : .mp4
        if session.supportedFileTypes.contains(preferred) {
            session.outputFileType = preferred
        } else if let first = session.supportedFileTypes.first {
            session.outputFileType = first
        } else {
            throw Failure.failed("filetype")
        }
        session.shouldOptimizeForNetworkUse = chosen != AVAssetExportPresetPassthrough
        if let videoComposition {
            let size = videoComposition.renderSize
            guard size.width >= 16, size.height >= 16,
                  size.width.isFinite, size.height.isFinite else {
                throw Failure.failed("render_size")
            }
            session.videoComposition = videoComposition
        }
        session.audioMix = audioMix
        session.audioTimePitchAlgorithm = .spectral
        if let timeRange { session.timeRange = timeRange }

        let box = ExportSessionBox(session)
        let poll = Task {
            while !Task.isCancelled {
                let value = Double(box.session.progress)
                progress(value.isFinite ? min(1, max(0, value)) : 0)
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            box.session.exportAsynchronously {
                cont.resume()
            }
        }
        poll.cancel()
        progress(1)
        guard box.session.status == .completed else {
            throw Failure.failed(box.session.error?.localizedDescription)
        }
    }

    /// Finishing pass for a raw capture from the broadcast extension:
    /// rotation, region crop, watermark, and mixing app + mic audio into one track.
    /// Falls back to a straight remux when none of that is needed.
    static func finishCapture(_ url: URL, sidecar: CaptureSidecar?, watermark: String?) async throws -> URL {
        let region = sidecar.flatMap { SharedFormat.region(from: $0.region) }
        let rotation = sidecar?.rotationDeg ?? 0
        let audioTracks = sidecar?.audioTracks ?? 1
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw Failure.failed("empty")
        }
        let seconds = duration.seconds
        if !(seconds.isFinite && seconds > 0.3) {
            // Fragmented / interrupted captures can have a missing duration.
            // Keep the movie instead of treating it as empty.
            let ext = url.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
            let out = MediaLibrary.tempURL(ext: ext)
            try FileManager.default.copyItem(at: url, to: out)
            return out
        }

        let needsRender = region != nil || rotation != 0 || watermark != nil
        if !needsRender && audioTracks <= 1 {
            let ext = url.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
            let out = MediaLibrary.tempURL(ext: ext)
            do {
                try await run(asset: asset, videoComposition: nil, audioMix: nil,
                              preset: AVAssetExportPresetPassthrough, to: out, timeRange: nil, progress: { _ in })
                return out
            } catch {
                try? FileManager.default.removeItem(at: out)
                let remux = MediaLibrary.tempURL(ext: "mp4")
                try await run(asset: asset, videoComposition: nil, audioMix: nil,
                              preset: AVAssetExportPresetHighestQuality, to: remux, timeRange: nil, progress: { _ in })
                return remux
            }
        }
        if !needsRender {
            // Two audio tracks (app + mic): an export session mixes them into one.
            let out = MediaLibrary.tempURL(ext: "mp4")
            let composition = AVMutableComposition()
            let range = CMTimeRange(start: .zero, duration: duration)
            if let v = try await asset.loadTracks(withMediaType: .video).first,
               let cv = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try cv.insertTimeRange(range, of: v, at: .zero)
                cv.preferredTransform = try await v.load(.preferredTransform)
            }
            for a in try await asset.loadTracks(withMediaType: .audio) {
                if let ca = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    try ca.insertTimeRange(range, of: a, at: .zero)
                }
            }
            try await run(asset: composition, videoComposition: nil, audioMix: nil,
                          preset: AVAssetExportPresetHighestQuality, to: out, timeRange: nil, progress: { _ in })
            return out
        }

        var state = StudioState.single(url: url, durationMs: Int64(duration.seconds * 1000))
        state.regionCrop = region
        state.rotationDeg = rotation
        let size = await ProjectBuilder.uprightSize(url) ?? CGSize(width: 720, height: 1280)
        // Keep the capture's own resolution.
        let short = min(size.width, size.height)
        let project = try await ProjectBuilder.build(state, maxShortEdge: short, includeOverlays: true,
                                                     watermarkLabel: watermark)
        // Mix every audio track of the capture, not just the first.
        let extraAudio = try await asset.loadTracks(withMediaType: .audio).dropFirst()
        for a in extraAudio {
            if let ca = project.composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try? ca.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: a, at: .zero)
            }
        }
        let out = MediaLibrary.tempURL(ext: "mp4")
        try await run(asset: project.composition, videoComposition: project.videoComposition, audioMix: nil,
                      preset: AVAssetExportPresetHighestQuality, to: out, timeRange: nil, progress: { _ in })
        return out
    }
}

/// Keeps the export session alive for the completion-handler callback.
private final class ExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}
