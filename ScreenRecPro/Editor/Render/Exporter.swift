import AVFoundation
import CoreImage
import CoreVideo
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
        if watermark != nil, region == nil {
            // Fast path: overlay the pill on each decoded frame.
            // The studio compositor re-encodes every frame and is what made
            // watermarking crawl and crash, especially on Auto-orientation captures.
            do {
                return try await WatermarkBurner.burn(url, label: watermark!, rotationDeg: rotation)
            } catch {
                // Fall through to the studio compositor if the fast path fails.
            }
        }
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

/// Burns the watermark pill onto a capture without the studio compositor.
/// Reader → Core Image overlay → hardware H.264, one frame at a time.
private enum WatermarkBurner {
    private static let context = CIContext(options: [
        .workingColorSpace: NSNull(),
        .cacheIntermediates: false
    ])

    static func burn(_ url: URL, label: String, rotationDeg: Int) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw Exporter.Failure.failed("no video")
        }
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0 else {
            throw Exporter.Failure.failed("duration")
        }
        let natural = try await vTrack.load(.naturalSize)
        let transform = try await vTrack.load(.preferredTransform)
        let timeRange = try await vTrack.load(.timeRange)
        let rawFps = (try? await vTrack.load(.nominalFrameRate)) ?? 30
        let fps = rawFps.isFinite && rawFps > 0 ? rawFps : 30
        let srcRate = (try? await vTrack.load(.estimatedDataRate)) ?? 0
        let upright = CGRect(origin: .zero, size: natural).applying(transform).size
        var content = CGSize(width: abs(upright.width), height: abs(upright.height))
        let turn = ((rotationDeg % 360) + 360) % 360
        if turn == 90 || turn == 270 {
            content = CGSize(width: content.height, height: content.width)
        }
        let outSize = CGSize(width: even(content.width), height: even(content.height))
        guard outSize.width >= 16, outSize.height >= 16 else {
            throw Exporter.Failure.failed("size")
        }

        let cg = await MainActor.run {
            TextRenderer.watermark(label, frameHeight: outSize.height).cgImage
        }
        guard let cg else { throw Exporter.Failure.failed("watermark") }
        let pill = CIImage(cgImage: cg)
        let margin = min(outSize.width, outSize.height) * 0.035
        let placed = pill.transformed(by: CGAffineTransform(
            translationX: outSize.width - pill.extent.width - margin,
            y: margin
        ))

        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        guard reader.canAdd(vOut) else { throw Exporter.Failure.failed("reader") }
        reader.add(vOut)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        var aOut: AVAssetReaderOutput?
        if !audioTracks.isEmpty {
            let o = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM
            ])
            if reader.canAdd(o) { reader.add(o); aOut = o }
        }

        let out = MediaLibrary.tempURL(ext: "mp4")
        try? FileManager.default.removeItem(at: out)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let bitrate = max(2_000_000, Int(srcRate > 0 ? srcRate : 6_000_000))
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(outSize.width),
            AVVideoHeightKey: Int(outSize.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ])
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw Exporter.Failure.failed("writer") }
        writer.add(vIn)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(outSize.width),
            kCVPixelBufferHeightKey as String: Int(outSize.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])

        var aIn: AVAssetWriterInput?
        if aOut != nil {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            a.expectsMediaDataInRealTime = false
            if writer.canAdd(a) { writer.add(a); aIn = a }
        }

        guard reader.startReading(), writer.startWriting() else {
            throw Exporter.Failure.failed("start")
        }
        // Captures keep ReplayKit's original PTS, which is almost never zero.
        let sessionStart = timeRange.start.isNumeric ? timeRange.start : .zero
        writer.startSession(atSourceTime: sessionStart)

        let bounds = CGRect(origin: .zero, size: outSize)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await pumpVideo(output: vOut, input: vIn, adaptor: adaptor, writer: writer,
                                        overlay: placed, bounds: bounds, transform: transform,
                                        rotationDeg: turn, outSize: outSize, sessionStart: sessionStart)
                }
                if let aOut, let aIn {
                    group.addTask { await pumpAudio(output: aOut, input: aIn, sessionStart: sessionStart) }
                }
                try await group.waitForAll()
            }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: out)
            throw error
        }

        if reader.status == .failed {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: out)
            throw Exporter.Failure.failed(reader.error?.localizedDescription)
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: out)
            throw Exporter.Failure.failed(writer.error?.localizedDescription)
        }
        return out
    }

    private static func even(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded() * 2) }

    private static func uprightFrame(_ src: CVPixelBuffer, transform: CGAffineTransform,
                                     rotationDeg: Int, outSize: CGSize) -> CIImage {
        var img = FramePipeline.upright(CIImage(cvPixelBuffer: src), transform: transform)
        switch rotationDeg {
        case 90: img = FramePipeline.normalized(img.oriented(.right))
        case 180: img = FramePipeline.normalized(img.oriented(.down))
        case 270: img = FramePipeline.normalized(img.oriented(.left))
        default: img = FramePipeline.normalized(img)
        }
        let e = img.extent
        if abs(e.width - outSize.width) > 1 || abs(e.height - outSize.height) > 1 {
            let sx = outSize.width / max(1, e.width)
            let sy = outSize.height / max(1, e.height)
            img = FramePipeline.normalized(img.transformed(by: CGAffineTransform(scaleX: sx, y: sy)))
        }
        return img
    }

    private static func makeBuffer(pool: CVPixelBufferPool?, size: CGSize) -> CVPixelBuffer? {
        var dst: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst)
        }
        if dst == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height),
                                kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dst)
        }
        return dst
    }

    private static func pumpVideo(output: AVAssetReaderTrackOutput,
                                  input: AVAssetWriterInput,
                                  adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                  writer: AVAssetWriter,
                                  overlay: CIImage,
                                  bounds: CGRect,
                                  transform: CGAffineTransform,
                                  rotationDeg: Int,
                                  outSize: CGSize,
                                  sessionStart: CMTime) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "watermark.video")
            let gate = BurnGate()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    if gate.isDone { return }
                    var stop = false
                    var failure: Error?
                    autoreleasepool {
                        guard let sample = output.copyNextSampleBuffer() else {
                            stop = true
                            return
                        }
                        guard let src = CMSampleBufferGetImageBuffer(sample) else { return }
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        if pts.isNumeric, CMTimeCompare(pts, sessionStart) < 0 { return }
                        guard let dst = makeBuffer(pool: adaptor.pixelBufferPool, size: outSize) else {
                            failure = Exporter.Failure.failed("buffer")
                            stop = true
                            return
                        }
                        let frame = uprightFrame(src, transform: transform, rotationDeg: rotationDeg, outSize: outSize)
                        let composed = overlay.composited(over: frame).cropped(to: bounds)
                        context.render(composed, to: dst, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
                        if !adaptor.append(dst, withPresentationTime: pts) {
                            failure = Exporter.Failure.failed(writer.error?.localizedDescription)
                            stop = true
                        }
                    }
                    if stop {
                        input.markAsFinished()
                        if let failure { gate.fail(cont, failure) }
                        else { gate.resume(cont) }
                        return
                    }
                }
            }
        }
    }

    private static func pumpAudio(output: AVAssetReaderOutput, input: AVAssetWriterInput,
                                  sessionStart: CMTime) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "watermark.audio")
            let gate = BurnGate()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    if gate.isDone { return }
                    if let sample = output.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        if pts.isNumeric, CMTimeCompare(pts, sessionStart) < 0 { continue }
                        if !input.append(sample) {
                            input.markAsFinished()
                            gate.resume(cont)
                            return
                        }
                    } else {
                        input.markAsFinished()
                        gate.resume(cont)
                        return
                    }
                }
            }
        }
    }
}

private final class BurnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return done
    }
    func resume(_ cont: CheckedContinuation<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        cont.resume()
    }
    func resume(_ cont: CheckedContinuation<Void, Error>) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        cont.resume()
    }
    func fail(_ cont: CheckedContinuation<Void, Error>, _ error: Error) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        cont.resume(throwing: error)
    }
}
