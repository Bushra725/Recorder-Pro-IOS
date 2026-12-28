import ActivityKit
import AVFoundation
import ReplayKit
import SwiftUI
import UIKit

/// App-side half of recording. Port of Android's RecorderState + the parts of
/// RecorderService / ProjectionRequestActivity that live in the UI process.
///
/// Starting a capture = write the settings to the App Group, then open the
/// system broadcast sheet with our extension pre-selected. Pause / resume /
/// stop / screenshot are Darwin notifications to the extension.
@MainActor
final class RecordingController: ObservableObject {
    static let shared = RecordingController()

    @Published private(set) var status: LiveStatus = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published var notice: String?
    /// True for one frame while the in-app screenshot is taken (overlays hide themselves).
    @Published private(set) var capturingScreen = false
    /// Debug: stage marker of a previous capture that never finished (alert on Home).
    @Published var lastExtensionDeathStage: String?

    private let events = DarwinObserver()
    private var ticker: Timer?
    private var picker: RPSystemBroadcastPickerView?
    private var startToken = 0

    private init() {
        events.observe(.started) { [weak self] in self?.onStarted() }
        events.observe(.stateChanged) { [weak self] in self?.sync() }
        events.observe(.finished) { [weak self] in self?.onFinished() }
        events.observe(.screenshotSaved) { [weak self] in
            self?.pendingRequestID = 0
            self?.discardPicker()
            PostProcessor.shared.collect()
        }
    }

    var isBusy: Bool { status != .idle }

    // MARK: - Start

    /// Opens the system broadcast sheet. `limitSeconds` > 0 is a timed
    /// recording; `region` (normalised) crops the result afterwards.
    func start(limitSeconds: Int = 0, region: CGRect? = nil, source: String = "home") {
        AppAnalytics.recordRequested(source: source, captureMode: "broadcast")
        Prefs.shared.publishCaptureSettings(limitSeconds: limitSeconds, region: region)
        AdsManager.shared.suppressAppOpenBriefly(60)
        if RPScreenRecorder.shared().isRecording {
            // A previous session is still marked live. Starting another one is
            // exactly what ReplayKit rejects as an invalid broadcast session.
            sync()
            if status != .idle { return }
            resetAbandonedCapture()
        }
        releaseHostAudio()
        AppGroup.writeDiagnostics("requested")
        deathChecked = false
        startToken &+= 1
        let token = startToken
        // Give the parked audio session a beat to settle before ReplayKit
        // starts the broadcast; opening the sheet in the same turn as
        // setActive(false) still races the session teardown on some devices.
        onMain(after: 0.2) { [weak self] in
            guard let self, self.startToken == token, self.status == .idle else { return }
            self.presentBroadcastPicker()
            self.armPickerTimeout()
        }
    }

    /// ReplayKit refuses to start a broadcast ("Attempted to start an invalid
    /// broadcast session") while the host app holds a record-capable or active
    /// audio session — e.g. `.playAndRecord` left behind by the facecam
    /// recorder, `.playback` from the editor, or the UI-sound engine.
    /// Park the app's audio before the system sheet opens, and keep it parked
    /// while the capture runs.
    private func releaseHostAudio() {
        SoundFx.suspendAudio()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Clears leftover App Group state from a capture that never started or
    /// that ReplayKit aborted, so the next Record tap is a clean session.
    private func resetAbandonedCapture() {
        discardPicker()
        pendingRequestID = 0
        let d = AppGroup.defaults
        d.set(LiveStatus.idle.rawValue, forKey: SharedKeys.liveStatus)
        d.set(0.0, forKey: SharedKeys.liveStartedAt)
        d.set(0.0, forKey: SharedKeys.livePausedAt)
        d.set(0.0, forKey: SharedKeys.liveHeartbeat)
        if d.string(forKey: SharedKeys.extensionStage) != "finished" {
            AppGroup.writeDiagnostics("finished")
        }
        status = .idle
        SoundFx.resumeAudio()
    }

    /// The extension leaves a stage marker in the App Group while it runs; if a
    /// previous run never reached `finished`, say where it died (GA4 app_error,
    /// toast in Debug builds) — the only way to see an extension crash in the field.
    private var deathChecked = false
    private func reportPreviousExtensionDeath() {
        guard !deathChecked, status == .idle else { return }
        deathChecked = true
        let d = AppGroup.defaults
        // "requested" = picker opened but never started (cancelled) — not a death.
        let stage = d.string(forKey: SharedKeys.extensionStage) ?? AppGroup.readDiagnosticsFile()
        if let stage,
           !stage.isEmpty, stage != "finished", stage != "requested" {
            let detail = d.string(forKey: SharedKeys.extensionWriterError) ?? ""
            let build = d.string(forKey: SharedKeys.extensionBuild) ?? "unknown-build"
            var reported = "\(stage) [\(build)]"
            if !detail.isEmpty { reported += " — \(detail)" }
            AppAnalytics.appError(category: "recording_error", code: "EXT_DIED_AT_\(stage.uppercased())",
                                  message: "broadcast extension ended at stage \(reported)",
                                  feature: AppAnalytics.Feature.recording, trigger: "auto_on_launch", isFatal: true)
            #if DEBUG
            lastExtensionDeathStage = reported
            #endif
            AppGroup.writeDiagnostics("finished")
            d.removeObject(forKey: SharedKeys.extensionWriterError)
        }
    }

    /// The system broadcast sheet gives no cancel callback. If no capture starts
    /// within 45 s the request is treated as cancelled (feature_complete).
    private var pendingRequestID = 0
    private var pendingIsScreenshot = false
    /// True between tapping Record / Screenshot and the capture actually starting.
    var captureRequestPending: Bool { pendingRequestID != 0 && status == .idle }
    private func armPickerTimeout(screenshot: Bool = false) {
        pendingRequestID &+= 1
        pendingIsScreenshot = screenshot
        let id = pendingRequestID
        onMain(after: 45) { [weak self] in
            guard let self, self.pendingRequestID == id, self.status == .idle, self.picker != nil else { return }
            self.pendingRequestID = 0
            self.discardPicker()
            self.resetAbandonedCapture()
            if !Prefs.shared.hideToasts { self.notice = L("toast_nothing_captured") }
            if self.pendingIsScreenshot {
                AppAnalytics.featureComplete(AppAnalytics.Feature.screenshot, status: "cancelled",
                                             errorReason: "broadcast_picker_dismissed")
            } else {
                AppAnalytics.recordCancelled(reason: "broadcast_picker_dismissed")
            }
        }
    }

    private func presentBroadcastPicker() {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else {
            AppAnalytics.recordFailed(reason: "no_window")
            return
        }
        AppAnalytics.broadcastPickerShown()
        // Always a fresh picker. Re-using one after a finished broadcast, or
        // triggering its button twice, makes ReplayKit fail the next session
        // with "Attempted to start an invalid broadcast session".
        discardPicker()
        // Keep the picker on-screen. An off-screen view can present the sheet
        // and still leave ReplayKit with a session it later rejects.
        let p = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        p.preferredExtension = AppConfig.broadcastExtensionID
        // The mic switch lives on the system sheet; the user's audio choice decides
        // whether the extension keeps those samples.
        p.showsMicrophoneButton = true
        p.alpha = 0.02
        window.addSubview(p)
        picker = p
        p.layoutIfNeeded()
        // The picker exposes no API to open itself; tapping its button once is the
        // documented-by-practice way, used by every iOS screen recorder.
        // The UIButton is often nested, and tapping before the view is in the
        // hierarchy makes ReplayKit reject the session.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.picker === p else { return }
            if let button = Self.broadcastButton(in: p) {
                button.sendActions(for: .touchUpInside)
            } else {
                AppAnalytics.recordFailed(reason: "picker_button_missing")
            }
        }
    }

    private static func broadcastButton(in view: UIView) -> UIButton? {
        if let button = view as? UIButton { return button }
        for child in view.subviews {
            if let button = broadcastButton(in: child) { return button }
        }
        return nil
    }

    /// Remove the hidden picker once a session started or ended — the next
    /// request creates a new one.
    private func discardPicker() {
        picker?.removeFromSuperview()
        picker = nil
    }

    // MARK: - Controls

    func pause() {
        AppAnalytics.recordPaused()
        DarwinEvent.pause.post()
        Task { await RecordingActivityUpdater.apply(paused: true) }
    }
    func resume() {
        AppAnalytics.recordResumed()
        DarwinEvent.resume.post()
        Task { await RecordingActivityUpdater.apply(paused: false) }
    }
    func stop() {
        // `record_stopped` is logged in PostProcessor with real duration + size.
        DarwinEvent.stop.post()
        SoundFx.recordStop()
        Task { await RecordingActivityUpdater.endAll() }
    }
    func screenshot(source: String = "live_controls") {
        AppAnalytics.screenshotTaken(source: source)
        DarwinEvent.screenshot.post()
        SoundFx.shutter()
    }

    /// Screenshot while nothing is recording: an instant capture of the app's
    /// screen (what the reference app does) — no system sheet. During a
    /// recording the broadcast extension grabs the frame instead, so other
    /// apps are captured too.
    func screenshotCapture(source: String = "home") {
        guard !isBusy else { screenshot(source: source); return }
        guard !capturingScreen,
              let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        AppAnalytics.screenshotTaken(source: source)
        capturingScreen = true          // floating ball / brush toolbar hide for this frame
        onMain(after: 0.06) { [weak self] in
            guard let self else { return }
            let bounds = window.bounds
            let format = UIGraphicsImageRendererFormat()
            format.scale = UIScreen.main.scale
            let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
                window.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }
            self.capturingScreen = false
            SoundFx.shutter()
            AppAnalytics.featureStep(AppAnalytics.Feature.screenshot, step: 2, name: "processing_started")
            Task {
                if let saved = await MediaLibrary.shared.addImage(image, prefix: "Screenshot") {
                    AppAnalytics.screenshotSaved(sizeKb: AppAnalytics.fileSizeKb(saved))
                    // Always a visible confirmation: toast right away, then the
                    // "Screenshot saved — Edit / Not now" dialog.
                    self.notice = L("ios_screenshot_captured_toast")
                    onMain(after: 0.4) { PostProcessor.shared.lastScreenshot = saved }
                } else {
                    self.notice = L("export_failed")
                    AppAnalytics.featureComplete(AppAnalytics.Feature.screenshot, status: "failed", errorReason: "library_add_failed")
                }
            }
        }
    }

    // MARK: - State

    /// Reconcile with the extension. Called on launch, on foreground and on pings.
    func sync() {
        defer { reportPreviousExtensionDeath() }
        var s = LiveClock.status
        if s != .idle && !LiveClock.isExtensionAlive {
            // Heartbeat stopped: the extension was killed. Whatever it wrote
            // is picked up by the post-processor (auto repair).
            s = .idle
            AppGroup.defaults.set(LiveStatus.idle.rawValue, forKey: SharedKeys.liveStatus)
        }
        if s == .idle, pendingRequestID != 0, picker != nil, !LiveClock.isExtensionAlive,
           AppGroup.defaults.string(forKey: SharedKeys.extensionStage) == "requested" {
            // Returned from the system sheet with no capture. Drop the hidden
            // picker so the next Record tap is a fresh ReplayKit session.
            discardPicker()
        }
        let was = status
        status = s
        elapsed = LiveClock.elapsed()
        drainExtensionAnalytics()
        if s == .idle {
            ticker?.invalidate(); ticker = nil
            Task { await RecordingActivityUpdater.endAll() }
            if was != .idle {
                if !LiveClock.isExtensionAlive {
                    AppAnalytics.extensionTerminated(
                        reason: "heartbeat_lost",
                        elapsedMs: Int64(elapsed * 1000)
                    )
                }
                PostProcessor.shared.collect()
            } else if PostProcessor.hasPendingCaptures {
                PostProcessor.shared.collect()
            }
        } else if ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.elapsed = LiveClock.elapsed() }
            }
        }
    }

    private func onStarted() {
        pendingRequestID = 0
        discardPicker()
        // Haptic only — no sound while the broadcast is live (it would be
        // recorded, and activating our audio session at start can invalidate it).
        SoundFx.confirmHaptic()
        sync()
        let p = Prefs.shared
        AppAnalytics.recordStarted(
            resolution: p.resolution,
            fps: p.fps,
            audioMode: p.audioSource,
            orientation: p.orientation
        )
        if !Prefs.shared.hideToasts { notice = L("toast_recording_started") }
        picker?.removeFromSuperview()
        picker = nil
        startLiveActivity()
    }

    /// Drain GA4 events queued by the broadcast extension via App Group.
    private func drainExtensionAnalytics() {
        let d = AppGroup.defaults
        guard let raw = d.string(forKey: SharedKeys.pendingAnalytics), !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        d.removeObject(forKey: SharedKeys.pendingAnalytics)
        for e in events {
            guard let name = e["name"] as? String else { continue }
            var params = e
            params.removeValue(forKey: "name")
            let elapsed = Int64((params["elapsed_ms"] as? Int) ?? 0)
            // Map extension-side events onto the sheet's taxonomy (app_error).
            switch name {
            case "extension_memory_warning":
                AppAnalytics.extensionMemoryWarning(elapsedMs: elapsed)
            case "extension_terminated":
                // Normal endings (Stop button, timer, one-frame screenshot) are not errors.
                let reason = (params["reason"] as? String) ?? "unknown"
                if !["user_stop", "timer", "screenshot_only"].contains(reason) {
                    AppAnalytics.extensionTerminated(reason: reason, elapsedMs: elapsed)
                }
            case "record_failed":
                AppAnalytics.recordFailed(reason: (params["reason"] as? String) ?? "unknown",
                                          errorCode: (params["error_code"] as? String) ?? "")
            default:
                AppAnalytics.log(name, params)
            }
        }
    }

    private func onFinished() {
        discardPicker()
        sync()
        PostProcessor.shared.collect()
        SoundFx.resumeAudio()
    }

    private func startLiveActivity() {
        guard #available(iOS 16.2, *),
              Prefs.shared.liveControls, !Prefs.shared.isAdvancedCapture,
              ActivityAuthorizationInfo().areActivitiesEnabled,
              Activity<RecordingActivityAttributes>.activities.isEmpty else { return }
        let elapsed = LiveClock.elapsed()
        let state = RecordingActivityAttributes.ContentState(
            effectiveStart: Date().addingTimeInterval(-elapsed),
            paused: false, pausedElapsed: 0,
            limitSeconds: AppGroup.defaults.integer(forKey: SharedKeys.pendingLimitSeconds))
        _ = try? Activity.request(attributes: RecordingActivityAttributes(appName: L("app_name")),
                                  content: ActivityContent(state: state, staleDate: nil),
                                  pushType: nil)
    }
}
