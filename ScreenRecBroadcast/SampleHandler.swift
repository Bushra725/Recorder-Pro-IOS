import ReplayKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreMotion
import UIKit
import VideoToolbox

/// Broadcast Upload Extension: the part of the app that actually records the
/// whole screen, including other apps. iOS starts it from the system broadcast
/// sheet (our Record button opens that sheet) or from Control Center.
///
/// Mirrors Android's RecorderService + ScreenEncoder + AudioEngine:
///   * resolution / fps / bitrate / encoder from Settings
///   * audio source: mute, mic, internal (app audio), or both
///   * pause / resume, stop, screenshot — driven by the Live Activity buttons
///   * timed recording (auto-stop), shake to stop
///   * "auto repair": fragmented .mov so a killed extension still leaves a playable file
///
/// Runs with a 50 MB memory ceiling, so nothing here buffers frames.
@objc(SampleHandler)
final class SampleHandler: RPBroadcastSampleHandler {

    // MARK: settings snapshot (read once at start)
    private var targetShortEdge = 720
    private var fps = 30
    private var bitrate = 8_000_000
    private var audioSource = "MUTE"
    private var lockPortrait = false
    private var advancedEncoder = false
    private var autoRepair = true
    private var limitSeconds = 0
    private var region = ""
    private var skipUntil = Date.distantPast

    // MARK: writer state — only touched on `queue`
    private let queue = DispatchQueue(label: "screenrec.broadcast.writer")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var appAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var outputURL: URL?
    private var outputWidth = 0
    private var outputHeight = 0
    private var scaledBuffer: CVPixelBuffer?
    private var pixelTransfer: VTPixelTransferSession?
    private var sessionStart: CMTime?
    private var appendedAppAudio = false
    private var appendedMicAudio = false
    private var writerFailed = false
    private var lastVideoPTS: CMTime = .invalid
    private var lastAppendedVideoPTS: CMTime = .invalid
    private var pauseOffset: CMTime = .zero
    private var paused = false
    private var resumePending = false
    private var finalized = false
    private var screenshotRequested = false
    /// Started from the app's Screenshot button: grab one frame, save it, exit.
    private var screenshotOnly = false
    private var screenshotDone = false      // writer queue only
    /// See SharedKeys.extensionDebugMode (0 full · 1 writer only · 2 no writer).
    private var debugMode = 0
    /// Shown in the Home diagnostics alert so a stale extension is obvious.
    private let extensionBuild = "20261228a"
    private var orientationVotes: [Int: Int] = [:]

    // MARK: misc
    private let events = DarwinObserver()
    private var heartbeat: DispatchSourceTimer?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var exitRequested = false   // main thread only
    private var limitHit = false        // writer queue only
    private let motion = CMMotionManager()
    private var lastShakeAt: Date?
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])

    override init() {
        super.init()
        queue.setSpecific(key: queueKey, value: 1)
    }

    /// Elapsed ms from App Group clocks (avoid importing ActivityKit LiveClock here).
    private func elapsedMs() -> Int {
        let d = AppGroup.defaults
        let started = d.double(forKey: SharedKeys.liveStartedAt)
        guard started > 0 else { return 0 }
        let pausedTotal = d.double(forKey: SharedKeys.livePausedTotal)
        let pausedAt = d.double(forKey: SharedKeys.livePausedAt)
        let end = pausedAt > 0 ? pausedAt : Date().timeIntervalSince1970
        return Int(max(0, end - started - pausedTotal) * 1000)
    }

    // MARK: - Lifecycle

    /// Progress marker the app reads back if this process dies (see
    /// `RecordingController.reportPreviousExtensionDeath`).
    private func stage(_ name: String) {
        AppGroup.writeDiagnostics(name)
    }

    private func persistWriterError(_ message: String) {
        let d = AppGroup.defaults
        d.set(message, forKey: SharedKeys.extensionWriterError)
        d.synchronize()
    }

    /// Runs `body` and returns an NSException reason instead of letting the
    /// broadcast process abort.
    private func catchingWriterException(_ body: @escaping () -> Void) -> String? {
        ScreenRecCatchException(body)?.reason
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let d = AppGroup.defaults
        d.set(extensionBuild, forKey: SharedKeys.extensionBuild)
        d.synchronize()
        _ = writableCaptureDirectory()
        stage("started")
        targetShortEdge = d.object(forKey: SharedKeys.resolution) == nil ? 720 : d.integer(forKey: SharedKeys.resolution)
        fps = min(60, max(15, d.object(forKey: SharedKeys.fps) == nil ? 30 : d.integer(forKey: SharedKeys.fps)))
        bitrate = min(20_000_000, max(1_000_000, d.object(forKey: SharedKeys.bitrate) == nil ? 8_000_000 : d.integer(forKey: SharedKeys.bitrate)))
        audioSource = d.string(forKey: SharedKeys.audioSource) ?? "MUTE"
        lockPortrait = d.string(forKey: SharedKeys.orientation) == "PORTRAIT"
        advancedEncoder = d.string(forKey: SharedKeys.recordingMode) == "ADVANCED"
        autoRepair = d.object(forKey: SharedKeys.autoRepair) as? Bool ?? true
        #if DEBUG
        debugMode = d.integer(forKey: SharedKeys.extensionDebugMode)
        #endif

        // A pending request (timer, region) only applies if the app wrote it
        // moments ago. Starting from Control Center gives a plain recording.
        let requestedAt = d.double(forKey: SharedKeys.pendingRequestedAt)
        if requestedAt > 0, Date().timeIntervalSince1970 - requestedAt < 180 {
            limitSeconds = d.integer(forKey: SharedKeys.pendingLimitSeconds)
            region = d.string(forKey: SharedKeys.pendingRegion) ?? ""
            screenshotOnly = d.bool(forKey: SharedKeys.pendingScreenshotOnly)
        }
        d.removeObject(forKey: SharedKeys.pendingRequestedAt)
        d.removeObject(forKey: SharedKeys.pendingLimitSeconds)
        d.removeObject(forKey: SharedKeys.pendingRegion)
        d.removeObject(forKey: SharedKeys.pendingScreenshotOnly)
        d.removeObject(forKey: SharedKeys.extensionWriterError)

        // The system sheet already counts down 3 s. A longer countdown setting
        // (5 s, 10 s) drops the extra seconds here.
        let countdown = d.object(forKey: SharedKeys.countdown) == nil ? 3 : d.integer(forKey: SharedKeys.countdown)
        skipUntil = Date().addingTimeInterval(TimeInterval(max(0, countdown - 3)))

        if screenshotOnly {
            // One frame, then exit. Give the system sheet time to disappear and the
            // user a moment to switch to the screen they want (countdown setting).
            skipUntil = Date().addingTimeInterval(TimeInterval(max(2, countdown - 1)))
            events.observe(.stop) { [weak self] in
                self?.finishAndExit(message: NSLocalizedString("ios_broadcast_screenshot_saved", comment: ""))
            }
            return
        }

        let now = Date().timeIntervalSince1970
        d.set(LiveStatus.recording.rawValue, forKey: SharedKeys.liveStatus)
        d.set(now + max(0, skipUntil.timeIntervalSince1970 - now), forKey: SharedKeys.liveStartedAt)
        d.set(0.0, forKey: SharedKeys.livePausedTotal)
        d.set(0.0, forKey: SharedKeys.livePausedAt)
        d.set(now, forKey: SharedKeys.liveHeartbeat)

        events.observe(.pause) { [weak self] in self?.setPaused(true) }
        events.observe(.resume) { [weak self] in self?.setPaused(false) }
        events.observe(.stop) { [weak self] in
            self?.finishAndExit(message: NSLocalizedString("ios_broadcast_saved", comment: ""))
        }
        events.observe(.screenshot) { [weak self] in
            self?.queue.async { self?.screenshotRequested = true }
        }
        stage("observers")

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler {
            AppGroup.defaults.set(Date().timeIntervalSince1970, forKey: SharedKeys.liveHeartbeat)
        }
        timer.resume()
        heartbeat = timer
        DarwinEvent.started.post()
        stage(debugMode == 1 ? "announced_minimal" : "announced")

        // Non-critical extras come up after the session is established, off
        // the start-up path ReplayKit is watching.
        let shake = d.bool(forKey: SharedKeys.shakeToStop)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.exitRequested else { return }
            if shake, self.debugMode != 1 { self.startShakeDetection() }
            let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            pressure.setEventHandler { [weak self] in
                guard let self else { return }
                self.ciContext.clearCaches()
                self.queue.async { self.scaledBuffer = nil }
                self.queueExtensionAnalytics(
                    name: "extension_memory_warning",
                    ["elapsed_ms": self.elapsedMs()]
                )
            }
            pressure.resume()
            self.memoryPressure = pressure
        }
    }

    override func broadcastPaused() { setPaused(true) }
    override func broadcastResumed() { setPaused(false) }

    /// Queue a GA4 event for the host app (extensions cannot talk to Firebase Analytics).
    private func queueExtensionAnalytics(name: String, _ params: [String: Any] = [:]) {
        let d = AppGroup.defaults
        var list = (try? JSONSerialization.jsonObject(
            with: (d.string(forKey: SharedKeys.pendingAnalytics) ?? "[]").data(using: .utf8) ?? Data()
        ) as? [[String: Any]]) ?? []
        var event = params
        event["name"] = name
        list.append(event)
        if let data = try? JSONSerialization.data(withJSONObject: list),
           let raw = String(data: data, encoding: .utf8) {
            d.set(raw, forKey: SharedKeys.pendingAnalytics)
        }
    }

    override func broadcastFinished() {
        // Stopped from the red status pill or Control Center. The process may be
        // torn down as soon as this returns, so wait for the file to close.
        let done = DispatchSemaphore(value: 0)
        queue.async { self.finalize { done.signal() } }
        _ = done.wait(timeout: .now() + 20)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        // ReplayKit requires the sample to be handled before this callback
        // returns, so the writer queue stays synchronous. If we are already on
        // that queue, a nested sync would deadlock and ReplayKit would abort
        // with "Attempted to start an invalid broadcast session".
        let work = {
            guard !self.finalized, Date() >= self.skipUntil else { return }
            switch sampleBufferType {
            case .video: self.handleVideo(sampleBuffer)
            case .audioApp:
                if self.audioSource == "INTERNAL" || self.audioSource == "MIC_AND_INTERNAL" {
                    self.handleAudio(sampleBuffer, input: self.appAudioInput)
                }
            case .audioMic:
                if self.audioSource == "MIC" || self.audioSource == "MIC_AND_INTERNAL" {
                    self.handleAudio(sampleBuffer, input: self.micAudioInput)
                }
            @unknown default: break
            }
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
        } else {
            queue.sync(execute: work)
        }
    }

    // MARK: - Video

    private func handleVideo(_ sample: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let orientation = Self.orientation(of: sample)
        let frameSize = Self.frameSize(of: sample, pixelBuffer: pixelBuffer)

        if screenshotOnly {
            // No writer at all: save this frame and end the broadcast.
            guard !screenshotDone else { return }
            screenshotDone = true
            saveScreenshot(pixelBuffer, orientation: orientation)
            DispatchQueue.main.async {
                self.finishAndExit(message: NSLocalizedString("ios_broadcast_screenshot_saved", comment: ""))
            }
            return
        }

        if debugMode == 2 {
            // Bisect: no encoder at all — frames are dropped on purpose.
            if !screenshotDone { screenshotDone = true; stage("frames_no_writer") }
            return
        }
        if writer == nil {
            guard pts.isValid, pts.isNumeric else { return }
            stage("writer_setup")
            stage("writer_enter")
            // Call setup directly. The previous outer catcher ran before any
            // later stage was written, so a fault there still looked like writer_setup.
            setUpWriter(width: frameSize.0, height: frameSize.1, firstPTS: pts)
            stage(writer == nil ? "writer_failed" : "writer_ok")
            if writer == nil {
                // Nothing will be saved: say so instead of silently dropping frames.
                writerFailed = true
                queueExtensionAnalytics(name: "record_failed", ["reason": "writer_setup_failed", "error_code": "ERR_WRITER"])
                let detail = AppGroup.defaults.string(forKey: SharedKeys.extensionWriterError) ?? ""
                let base = NSLocalizedString("ios_broadcast_writer_failed", comment: "")
                let message = detail.isEmpty ? base : "\(base) (\(detail))"
                DispatchQueue.main.async {
                    self.finishAndExit(message: message)
                }
                return
            }
        }
        guard let writer, writer.status == .writing,
              let videoInput, let adaptor, let start = sessionStart else { return }
        guard let frame = preparedFrame(pixelBuffer) else { return }

        if paused { return }
        if resumePending {
            // Close the gap left by the pause: everything after this point
            // moves back by (gap - one frame) so playback is seamless.
            if lastVideoPTS.isValid {
                let frame = CMTime(value: 1, timescale: CMTimeScale(fps))
                let gap = CMTimeSubtract(CMTimeSubtract(pts, lastVideoPTS), frame)
                if gap > .zero { pauseOffset = CMTimeAdd(pauseOffset, gap) }
            }
            resumePending = false
        }
        lastVideoPTS = pts
        let outPTS = CMTimeSubtract(pts, pauseOffset)

        if screenshotRequested {
            screenshotRequested = false
            saveScreenshot(pixelBuffer, orientation: orientation)
        }

        // Frame-rate cap: ReplayKit delivers up to 60 fps (only when something changes).
        if lastAppendedVideoPTS.isValid {
            let minGap = 0.9 / Double(fps)
            if CMTimeGetSeconds(CMTimeSubtract(outPTS, lastAppendedVideoPTS)) < minGap { return }
        }
        guard videoInput.isReadyForMoreMediaData else { return }
        var appended = false
        if let reason = catchingWriterException({
            appended = adaptor.append(frame, withPresentationTime: outPTS)
        }) {
            persistWriterError(reason)
            return
        }
        if appended {
            if !lastAppendedVideoPTS.isValid { stage("frames") }
            lastAppendedVideoPTS = outPTS
            if !lockPortrait { orientationVotes[orientation, default: 0] += 1 }
        }

        if limitSeconds > 0, !limitHit {
            let elapsed = CMTimeGetSeconds(CMTimeSubtract(outPTS, start))
            if elapsed >= Double(limitSeconds) {
                limitHit = true
                DispatchQueue.main.async {
                    self.finishAndExit(message: NSLocalizedString("ios_broadcast_timer_done", comment: ""))
                }
            }
        }
    }

    private func setUpWriter(width: Int, height: Int, firstPTS: CMTime) {
        stage("writer_enter")
        guard width >= 2, height >= 2, firstPTS.isValid, firstPTS.isNumeric else {
            persistWriterError("invalid first frame \(width)x\(height)")
            return
        }
        let shortEdge = min(width, height)
        let scale = targetShortEdge <= 0 ? 1.0 : min(1.0, Double(targetShortEdge) / Double(shortEdge))
        let outW = Self.even(Double(width) * scale)
        let outH = Self.even(Double(height) * scale)
        guard outW >= 2, outH >= 2 else {
            persistWriterError("invalid output size \(outW)x\(outH)")
            return
        }

        stage("writer_inbox")
        guard let inbox = writableCaptureDirectory() else {
            persistWriterError(AppGroup.defaults.string(forKey: SharedKeys.extensionWriterError)
                               ?? "no writable capture folder")
            return
        }

        // Minimal H.264 first: extra compression keys are a common reason
        // AVAssetWriter rejects an otherwise valid broadcast size.
        var attempts: [(hevc: Bool, fragments: Bool, minimal: Bool)] = [
            (false, autoRepair, true),
            (false, autoRepair, false)
        ]
        if autoRepair { attempts.append((false, false, true)) }
        if advancedEncoder { attempts.insert((true, autoRepair, true), at: 0) }
        var lastError = "writer setup failed"
        for attempt in attempts {
            resetWriter()
            var started = false
            if let reason = catchingWriterException({
                started = self.tryStartWriter(width: outW, height: outH, firstPTS: firstPTS,
                                              hevc: attempt.hevc, fragments: attempt.fragments,
                                              minimal: attempt.minimal, inbox: inbox)
            }) {
                persistWriterError(reason)
                started = false
            }
            if started { return }
            lastError = AppGroup.defaults.string(forKey: SharedKeys.extensionWriterError) ?? lastError
        }
        persistWriterError(lastError)
        resetWriter()
    }

    /// The host app can only collect files from the App Group container.
    private func writableCaptureDirectory() -> URL? {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppGroup.id) else {
            persistWriterError("App Group container is missing")
            return nil
        }
        let inbox = group.appendingPathComponent("Inbox", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let probe = inbox.appendingPathComponent(".write_probe")
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try FileManager.default.removeItem(at: probe)
            return inbox
        } catch {
            persistWriterError("Inbox not writable: \(error.localizedDescription)")
            return nil
        }
    }

    private func tryStartWriter(width outW: Int, height outH: Int, firstPTS: CMTime,
                                hevc: Bool, fragments: Bool, minimal: Bool, inbox: URL) -> Bool {
        let stamp = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        // DateFormatter is not safe on the writer queue and has aborted extensions.
        let url = inbox.appendingPathComponent("rec_\(stamp).mov")
        try? FileManager.default.removeItem(at: url)

        stage("writer_create")
        let w: AVAssetWriter
        do {
            w = try AVAssetWriter(outputURL: url, fileType: .mov)
        } catch {
            persistWriterError(error.localizedDescription)
            return false
        }
        if fragments {
            // Fragmented movie: if the extension is killed (memory, crash) the
            // file written so far is still playable — Android's "Auto Repair".
            w.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        }

        let codec: AVVideoCodecType = hevc ? .hevc : .h264
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: NSNumber(value: outW),
            AVVideoHeightKey: NSNumber(value: outH)
        ]
        if !minimal {
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: NSNumber(value: bitrate),
                AVVideoExpectedSourceFrameRateKey: NSNumber(value: fps),
                AVVideoMaxKeyFrameIntervalKey: NSNumber(value: max(1, fps * 2)),
                AVVideoAllowFrameReorderingKey: NSNumber(value: false)
            ]
            if !hevc {
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
            videoSettings[AVVideoScalingModeKey] = AVVideoScalingModeResizeAspect
        }
        stage("writer_inputs")
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true
        guard w.canAdd(vIn) else {
            persistWriterError("cannot add video input \(outW)x\(outH) \(codec.rawValue)")
            try? FileManager.default.removeItem(at: url)
            return false
        }
        w.add(vIn)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: NSNumber(value: 44_100),
            AVNumberOfChannelsKey: NSNumber(value: 2),
            AVEncoderBitRateKey: NSNumber(value: 128_000)
        ]
        if audioSource == "INTERNAL" || audioSource == "MIC_AND_INTERNAL" {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            a.expectsMediaDataInRealTime = true
            if w.canAdd(a) { w.add(a); appAudioInput = a }
        }
        if audioSource == "MIC" || audioSource == "MIC_AND_INTERNAL" {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            a.expectsMediaDataInRealTime = true
            if w.canAdd(a) { w.add(a); micAudioInput = a }
        }

        // The adaptor must exist before startWriting. Creating it afterwards
        // raises: "Cannot create a new pixel buffer adaptor with an asset
        // writer input that has already started writing".
        stage("writer_adaptor")
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vIn,
            sourcePixelBufferAttributes: nil
        )

        stage("writer_start")
        guard w.startWriting(), w.status == .writing else {
            let err = w.error as NSError?
            let detail = err.map { "\($0.localizedDescription) (\($0.domain) \($0.code))" }
                ?? "startWriting failed status=\(w.status.rawValue)"
            persistWriterError(detail)
            if w.status == .writing { w.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            return false
        }
        stage("writer_session")
        w.startSession(atSourceTime: firstPTS)
        writer = w
        videoInput = vIn
        adaptor = pixelAdaptor
        outputURL = url
        outputWidth = outW
        outputHeight = outH
        sessionStart = firstPTS
        // Prime each audio input with a silent frame. An input that never
        // received samples cannot always be marked finished, and finishWriting
        // then waits forever — ReplayKit kills the extension at stage "frames".
        if let appAudioInput { appendSilentAudio(to: appAudioInput, at: firstPTS, app: true) }
        if let micAudioInput { appendSilentAudio(to: micAudioInput, at: firstPTS, app: false) }
        return true
    }

    private func resetWriter() {
        _ = catchingWriterException {
            if let writer = self.writer, writer.status == .writing {
                writer.cancelWriting()
            }
        }
        writer = nil
        videoInput = nil
        adaptor = nil
        appAudioInput = nil
        micAudioInput = nil
        if let pixelTransfer {
            VTPixelTransferSessionInvalidate(pixelTransfer)
        }
        pixelTransfer = nil
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
        outputURL = nil
        outputWidth = 0
        outputHeight = 0
        scaledBuffer = nil
        sessionStart = nil
        appendedAppAudio = false
        appendedMicAudio = false
    }

    /// ReplayKit frames are often an odd width (1179, 1284, …). H.264 needs even
    /// edges, and the adaptor rejects a buffer whose size does not match.
    /// VideoToolbox scales in hardware and stays inside the 50 MB extension cap;
    /// Core Image is only the fallback.
    private func preparedFrame(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let sw = CVPixelBufferGetWidth(src)
        let sh = CVPixelBufferGetHeight(src)
        if sw == outputWidth && sh == outputHeight { return src }
        guard outputWidth >= 2, outputHeight >= 2 else { return nil }
        if scaledBuffer == nil
            || CVPixelBufferGetWidth(scaledBuffer!) != outputWidth
            || CVPixelBufferGetHeight(scaledBuffer!) != outputHeight {
            var dst: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outputWidth,
                kCVPixelBufferHeightKey as String: outputHeight,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            CVPixelBufferCreate(kCFAllocatorDefault, outputWidth, outputHeight,
                                kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dst)
            scaledBuffer = dst
            if pixelTransfer == nil {
                var session: VTPixelTransferSession?
                if VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault,
                                                pixelTransferSessionOut: &session) == noErr {
                    pixelTransfer = session
                }
            }
        }
        guard let dst = scaledBuffer else { return nil }
        if let pixelTransfer,
           VTPixelTransferSessionTransferImage(pixelTransfer, from: src, to: dst) == noErr {
            return dst
        }
        let image = CIImage(cvPixelBuffer: src)
        let sx = CGFloat(outputWidth) / CGFloat(max(1, sw))
        let sy = CGFloat(outputHeight) / CGFloat(max(1, sh))
        ciContext.render(image.transformed(by: CGAffineTransform(scaleX: sx, y: sy)), to: dst)
        return dst
    }

    // MARK: - Audio

    private func handleAudio(_ sample: CMSampleBuffer, input: AVAssetWriterInput?) {
        guard let input, let writer, writer.status == .writing,
              let start = sessionStart, !paused, !resumePending else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts >= start, input.isReadyForMoreMediaData else { return }
        var appended = false
        if let reason = catchingWriterException({
            if self.pauseOffset == .zero {
                appended = input.append(sample)
            } else if let shifted = Self.retimed(sample, by: self.pauseOffset) {
                appended = input.append(shifted)
            }
        }) {
            persistWriterError(reason)
            return
        }
        if appended {
            if input === appAudioInput { appendedAppAudio = true }
            if input === micAudioInput { appendedMicAudio = true }
        }
    }

    // MARK: - Pause / stop

    private func setPaused(_ value: Bool) {
        queue.async {
            guard !self.finalized, self.paused != value else { return }
            self.paused = value
            let d = AppGroup.defaults
            let now = Date().timeIntervalSince1970
            if value {
                d.set(now, forKey: SharedKeys.livePausedAt)
                d.set(LiveStatus.paused.rawValue, forKey: SharedKeys.liveStatus)
            } else {
                self.resumePending = true
                let pausedAt = d.double(forKey: SharedKeys.livePausedAt)
                if pausedAt > 0 {
                    d.set(d.double(forKey: SharedKeys.livePausedTotal) + (now - pausedAt),
                          forKey: SharedKeys.livePausedTotal)
                }
                d.set(0.0, forKey: SharedKeys.livePausedAt)
                d.set(LiveStatus.recording.rawValue, forKey: SharedKeys.liveStatus)
            }
            DarwinEvent.stateChanged.post()
        }
    }

    /// Stops the broadcast from inside the extension (Live Activity Stop button,
    /// timer reached, shake). The file is closed first; then the system is told
    /// to end the broadcast and shows `message` to the user.
    private func finishAndExit(message: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.finishAndExit(message: message) }
            return
        }
        guard !exitRequested else { return }
        exitRequested = true
        queueExtensionAnalytics(
            name: "extension_terminated",
            [
                "reason": screenshotOnly ? "screenshot_only" : limitHit ? "timer" : "user_stop",
                "elapsed_ms": elapsedMs()
            ]
        )
        queue.async {
            self.finalize {
                DispatchQueue.main.async {
                    let error = NSError(domain: "ScreenRecPro", code: 0,
                                        userInfo: [NSLocalizedDescriptionKey: message])
                    self.finishBroadcastWithError(error)
                }
            }
        }
    }

    /// Must be called on `queue`.
    private func finalize(_ completion: @escaping () -> Void) {
        guard !finalized else { completion(); return }
        finalized = true
        stage("finishing")
        DispatchQueue.main.async {
            self.memoryPressure?.cancel()
            self.memoryPressure = nil
            self.motion.stopAccelerometerUpdates()
        }

        let d = AppGroup.defaults
        let durationMs: Int64
        if let start = sessionStart, lastAppendedVideoPTS.isValid {
            durationMs = Int64(CMTimeGetSeconds(CMTimeSubtract(lastAppendedVideoPTS, start)) * 1000)
        } else {
            durationMs = 0
        }

        let writeSidecar: (Bool) -> Void = { clean in
            guard let url = self.outputURL else { return }
            let rotation = self.lockPortrait ? 0 : self.dominantRotation()
            let tracks = (self.appAudioInput != nil ? 1 : 0) + (self.micAudioInput != nil ? 1 : 0)
            let sidecar = CaptureSidecar(
                fileName: url.lastPathComponent,
                durationMs: durationMs,
                region: self.region,
                rotationDeg: rotation,
                audioTracks: tracks,
                finishedCleanly: clean,
                createdAt: Date()
            )
            if let data = try? JSONEncoder().encode(sidecar) {
                try? data.write(to: url.appendingPathExtension("json"))
            }
        }

        let wrapUp: (Bool) -> Void = { clean in
            writeSidecar(clean)
            d.set(LiveStatus.idle.rawValue, forKey: SharedKeys.liveStatus)
            d.set(0.0, forKey: SharedKeys.liveStartedAt)
            d.set(0.0, forKey: SharedKeys.livePausedAt)
            d.set(0.0, forKey: SharedKeys.liveHeartbeat)
            AppGroup.writeDiagnostics(self.writerFailed ? "writer_failed" : "finished")
            DispatchQueue.main.async { self.heartbeat?.cancel() }
            DarwinEvent.finished.post()
            completion()
        }

        guard let writer, writer.status == .writing else {
            // Nothing (or nothing valid) was written.
            if let url = outputURL, writer?.status != .writing {
                // Keep a fragmented partial file for auto repair; drop anything else.
                if !autoRepair { try? FileManager.default.removeItem(at: url); outputURL = nil }
            }
            wrapUp(false)
            return
        }
        // markAsFinished / endSession on a writer that never received samples
        // raises an NSException. ReplayKit calls broadcastFinished after a crash,
        // so an unguarded teardown here turns one failure into "invalid session".
        guard lastAppendedVideoPTS.isValid else {
            _ = catchingWriterException { writer.cancelWriting() }
            if let url = outputURL {
                try? FileManager.default.removeItem(at: url)
                outputURL = nil
            }
            wrapUp(false)
            return
        }
        // Sidecar first: if ReplayKit tears the process down during finishWriting,
        // the app can still collect a fragmented movie.
        writeSidecar(false)
        if let reason = catchingWriterException({
            writer.endSession(atSourceTime: self.lastAppendedVideoPTS)
            self.videoInput?.markAsFinished()
            self.appAudioInput?.markAsFinished()
            self.micAudioInput?.markAsFinished()
        }) {
            persistWriterError(reason)
        }
        if writer.status == .writing {
            writer.finishWriting {
                wrapUp(writer.status == .completed)
            }
        } else {
            wrapUp(writer.status == .completed)
        }
    }

    /// One silent AAC-bound PCM frame so every added audio input has samples.
    private func appendSilentAudio(to input: AVAssetWriterInput, at pts: CMTime, app: Bool) {
        guard input.isReadyForMoreMediaData, let sample = Self.silentAudioSample(at: pts) else { return }
        var appended = false
        _ = catchingWriterException {
            appended = input.append(sample)
        }
        if appended {
            if app { appendedAppAudio = true } else { appendedMicAudio = true }
        }
    }

    // MARK: - Screenshot

    private func saveScreenshot(_ pixelBuffer: CVPixelBuffer, orientation: Int) {
        let oriented = CIImage(cvPixelBuffer: pixelBuffer)
            .oriented(CGImagePropertyOrientation(rawValue: UInt32(orientation)) ?? .up)
        guard let cg = ciContext.createCGImage(oriented, from: oriented.extent),
              let data = UIImage(cgImage: cg).pngData() else { return }
        let url = AppGroup.screenshotInbox.appendingPathComponent("shot_\(SharedFormat.stamp()).png")
        try? data.write(to: url)
        DarwinEvent.screenshotSaved.post()
    }

    // MARK: - Shake to stop

    private func startShakeDetection() {
        guard motion.isAccelerometerAvailable else { return }
        motion.accelerometerUpdateInterval = 1.0 / 30.0
        motion.startAccelerometerUpdates(to: OperationQueue()) { [weak self] data, _ in
            guard let self, let a = data?.acceleration else { return }
            let g = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
            guard g > 2.7 else { return }
            let now = Date()
            // Two distinct shakes within 1.5 s, like Android's ShakeDetector.
            if let last = self.lastShakeAt, now.timeIntervalSince(last) > 0.25,
               now.timeIntervalSince(last) < 1.5 {
                self.lastShakeAt = nil
                DispatchQueue.main.async {
                    self.finishAndExit(message: NSLocalizedString("ios_broadcast_saved", comment: ""))
                }
            } else if self.lastShakeAt == nil || now.timeIntervalSince(self.lastShakeAt!) >= 1.5 {
                self.lastShakeAt = now
            }
        }
    }

    // MARK: - Helpers

    private static func orientation(of sample: CMSampleBuffer) -> Int {
        guard let value = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString,
                                          attachmentModeOut: nil) as? NSNumber else {
            return Int(CGImagePropertyOrientation.up.rawValue)
        }
        return value.intValue
    }

    /// Clockwise degrees that turn the stored frames upright, chosen by which
    /// orientation the recording spent the most frames in.
    private func dominantRotation() -> Int {
        guard let top = orientationVotes.max(by: { $0.value < $1.value })?.key,
              let o = CGImagePropertyOrientation(rawValue: UInt32(top)) else { return 0 }
        switch o {
        case .right, .rightMirrored: return 90
        case .down, .downMirrored: return 180
        case .left, .leftMirrored: return 270
        default: return 0
        }
    }

    private static func even(_ v: Double) -> Int {
        max(2, Int((v / 2).rounded()) * 2)
    }

    /// Prefer the format description: ReplayKit pixel buffers can be padded.
    private static func frameSize(of sample: CMSampleBuffer, pixelBuffer: CVPixelBuffer) -> (Int, Int) {
        if let format = CMSampleBufferGetFormatDescription(sample) {
            let size = CMVideoFormatDescriptionGetDimensions(format)
            if size.width >= 2, size.height >= 2 {
                return (Int(size.width), Int(size.height))
            }
        }
        return (CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer))
    }

    private static func silentAudioSample(at pts: CMTime) -> CMSampleBuffer? {
        let sampleRate = 44_100.0
        let channels: UInt32 = 2
        let frames = 1_024
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: channels * 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: channels * 2,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                             layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        let dataSize = frames * Int(channels) * 2
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: dataSize, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0,
                                                 dataLength: dataSize, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr,
              let block else { return nil }
        _ = CMBlockBufferFillDataBytes(with: Int8(0), blockBuffer: block, offsetIntoDestination: 0, dataLength: dataSize)
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 44_100),
                                        presentationTimeStamp: pts,
                                        decodeTimeStamp: .invalid)
        var sampleSize = Int(channels * 2)
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                   sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
                                   sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    private static func retimed(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return nil }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in 0..<timing.count {
            timing[i].presentationTimeStamp = CMTimeSubtract(timing[i].presentationTimeStamp, offset)
            if timing[i].decodeTimeStamp.isValid {
                timing[i].decodeTimeStamp = CMTimeSubtract(timing[i].decodeTimeStamp, offset)
            }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                              sampleTimingEntryCount: count, sampleTimingArray: &timing,
                                              sampleBufferOut: &out)
        return out
    }
}
