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

    private let events = DarwinObserver()
    private var ticker: Timer?
    private var picker: RPSystemBroadcastPickerView?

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
        presentBroadcastPicker()
        armPickerTimeout()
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
        let p = RPSystemBroadcastPickerView(frame: CGRect(x: -100, y: -100, width: 44, height: 44))
        p.preferredExtension = AppConfig.broadcastExtensionID
        // The mic switch lives on the system sheet; the user's audio choice decides
        // whether the extension keeps those samples.
        p.showsMicrophoneButton = true
        p.alpha = 0.011
        window.addSubview(p)
        picker = p
        // The picker exposes no API to open itself; tapping its button once is the
        // documented-by-practice way, used by every iOS screen recorder.
        if let button = p.subviews.compactMap({ $0 as? UIButton }).first {
            button.sendActions(for: .touchUpInside)
        } else {
            AppAnalytics.recordFailed(reason: "picker_button_missing")
        }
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

    /// Screenshot while nothing is recording: same capture permission as a
    /// recording (iOS broadcast sheet), then the extension grabs one frame and stops.
    func screenshotCapture(source: String = "home") {
        guard !isBusy else { screenshot(source: source); return }
        AppAnalytics.screenshotTaken(source: source)
        AppAnalytics.featureStep(AppAnalytics.Feature.screenshot, step: 2, name: "broadcast_picker_shown")
        Prefs.shared.publishCaptureSettings(limitSeconds: 0, region: nil, screenshotOnly: true)
        AdsManager.shared.suppressAppOpenBriefly(60)
        notice = L("ios_screenshot_switch_hint")
        presentBroadcastPicker()
        armPickerTimeout(screenshot: true)
    }

    // MARK: - State

    /// Reconcile with the extension. Called on launch, on foreground and on pings.
    func sync() {
        var s = LiveClock.status
        if s != .idle && !LiveClock.isExtensionAlive {
            // Heartbeat stopped: the extension was killed. Whatever it wrote
            // is picked up by the post-processor (auto repair).
            s = .idle
            AppGroup.defaults.set(LiveStatus.idle.rawValue, forKey: SharedKeys.liveStatus)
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
        SoundFx.recordStart()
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
