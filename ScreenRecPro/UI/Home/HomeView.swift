import AVFoundation
import SwiftUI

/// Port of Android's HomeScreen: top bar with overflow menu, engagement strip,
/// the quick-tools row, four tabs with a centre "+" capture button, banner ad,
/// and every dialog that hangs off the record flow.
struct HomeView: View {
    enum Tab { case video, photo, edit, settings }

    @StateObject private var router = Router.shared
    @ObservedObject private var rec = RecordingController.shared
    @ObservedObject private var post = PostProcessor.shared
    @ObservedObject private var store = Store.shared
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var library = MediaLibrary.shared

    @State private var tab: Tab = .video
    @State private var showRecordSheet = false
    @State private var showTimed = false
    @State private var showAudio = false
    @State private var showRegion = false
    @State private var showAchievements = false
    @State private var showLanguages = false
    @State private var showTutorial = false
    @State private var showFirstPrompt = false
    @State private var showScreenshotHint = false
    @State private var showLiveInfo = false
    @State private var pendingLimit = 0
    @State private var pendingRegion: CGRect?
    @State private var pickerPurpose: MediaPickerPurpose?
    @State private var shareItems: [URL] = []
    // In-app overlays (iOS stand-ins for Android's floating services).
    @State private var brushActive = false
    @State private var facecamActive = false
    @State private var showReviewPrompt = false
    @State private var reviewPending = false

    var body: some View {
        withAlerts(withSheets(layout))
    }

    /// Split into three chains so the type checker stays fast.
    private var layout: some View {
        VStack(spacing: 0) {
            topBar
            if tab == .video { EngagementStrip(onOpenAchievements: { showAchievements = true }) }
            if tab == .video || tab == .photo { toolsRow }
            if rec.isBusy { RecordingBanner() }

            Group {
                switch tab {
                case .video:
                    VideoTabView(onRecord: { startRecording() })
                        .analyticsScreen(AppAnalytics.Screen.homeVideo, screenClass: "HomeView.VideoTab", entry: tabEntry)
                case .photo:
                    PhotoTabView(onImport: {
                        AppAnalytics.tap("btn_import_screenshots")
                        pickerPurpose = .importScreenshots
                    })
                    .analyticsScreen(AppAnalytics.Screen.homePhoto, screenClass: "HomeView.PhotoTab", entry: tabEntry)
                case .edit:
                    EditTabView()
                        .analyticsScreen(AppAnalytics.Screen.homeEdit, screenClass: "HomeView.EditTab", entry: tabEntry)
                case .settings:
                    SettingsView(
                        onOpenLanguages: { showLanguages = true },
                        onOpenAchievements: { showAchievements = true },
                        nativeAdsActive: true
                    )
                    .analyticsScreen(AppAnalytics.Screen.settings, screenClass: "SettingsView", entry: tabEntry)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            AdBanner(slot: .home)
            bottomBar
        }
        .background(Brand.background.ignoresSafeArea())
        .overlay(alignment: .bottomTrailing) { fab }
        .overlay(alignment: .top) { EngagementEventHost() }
        .toast($rec.notice)
        .overlay { if post.working { WorkingOverlay(message: post.workingMessage ?? L("please_wait")) } }
        .analyticsPresented(AppAnalytics.Screen.resultPreview, screenClass: "ResultPreviewAlert",
                            isPresented: post.lastVideo != nil && router.route == nil,
                            feature: AppAnalytics.Feature.recording)
        .analyticsPresented(AppAnalytics.Screen.screenshotResult, screenClass: "ScreenshotResultAlert",
                            isPresented: post.lastScreenshot != nil && post.lastVideo == nil && router.route == nil,
                            feature: AppAnalytics.Feature.screenshot)
        .overlay { if facecamActive { FacecamBubble(onClose: { facecamActive = false }) } }
        .overlay {
            if prefs.floatingBall, !rec.capturingScreen {
                FloatingBall(
                    onRecord: {
                        AppAnalytics.tap(rec.isBusy ? "btn_stop_recording" : "btn_record_fab", feature: AppAnalytics.Feature.recording)
                        if rec.isBusy { rec.stop() } else { startRecording() }
                    },
                    onScreenshot: {
                        if rec.isBusy { rec.screenshot(source: "floating_ball") } else { rec.screenshotCapture(source: "floating_ball") }
                    },
                    onBrush: { enableBrush() },
                    onFacecam: { facecamActive.toggle() },
                    onDiscard: {
                        prefs.floatingBall = false
                        rec.notice = L("ios_floating_ball_off")
                    }
                )
            }
        }
        .overlay { if brushActive { BrushOverlay(onClose: { brushActive = false }) } }
        .onAppear {
            library.reload()
            rec.sync()
            PostProcessor.shared.collect()
            // Returning users skip onboarding: start consent after home screen_view.
            AdsManager.shared.markLaunchScreensReady()
            PushManager.shared.applicationDidBecomeActive()
            PushManager.shared.requestAuthorizationIfNeeded(after: RemoteConfigManager.shared.pushPromptDelaySeconds)
            if !prefs.firstRecordPromptShown && prefs.totalRecordings == 0 { showFirstPrompt = true }
        }
        .onChange(of: post.lastVideo == nil) { dismissed in
            // First recording saved and its result dialog closed → review panel.
            if dismissed, prefs.totalRecordings >= 1, !prefs.reviewPanelShown { reviewPending = true }
            maybeShowReviewPanel()
        }
        .onChange(of: prefs.totalRecordings) { n in
            // Result pop-up disabled in Settings: trigger straight from the counter.
            if n >= 1, prefs.hideResultPopup, !prefs.reviewPanelShown { reviewPending = true; maybeShowReviewPanel() }
        }
        .onChange(of: tab) { newTab in
            // Leaving Settings can leave a GADMediaView floating on the window
            // (shows as BMI / Test mode / OPEN over Compress & Merge pickers).
            if newTab != .settings {
                AdsManager.shared.purgeOrphanedAdViews()
            }
        }
        .onChange(of: router.route == nil) { closed in
            if closed { AdsManager.shared.maybeShowOwedInterstitial(); maybeShowReviewPanel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .srpOpenTab)) { note in
            // Push / In-App Messaging deep links.
            tabEntry = "deep_link"
            switch note.object as? String {
            case "settings": tab = .settings
            case "edit": tab = .edit
            case "record": tab = .video; if !rec.isBusy { showRecordSheet = true }
            default: break
            }
        }
    }

    /// `screen_view.entry_method` for the next tab change.
    @State private var tabEntry = "cold_launch"
    #if DEBUG
    @State private var debugAdsReport: String?
    @State private var debugFID: String?
    @State private var extDebugMode = AppGroup.defaults.integer(forKey: SharedKeys.extensionDebugMode)
    #endif

    private func withSheets<V: View>(_ content: V) -> some View {
        content
        .sheet(isPresented: $showRecordSheet) {
            // Chained presentations wait for the sheet to finish dismissing.
            RecordSheet(onRecord: { AppAnalytics.tap("btn_mode_full_screen", feature: AppAnalytics.Feature.recording)
                                    showRecordSheet = false; onMain(after: 0.5) { startRecording() } },
                        onRegion: { AppAnalytics.tap("btn_mode_region", feature: AppAnalytics.Feature.recording)
                                    showRecordSheet = false; onMain(after: 0.5) { showRegion = true } },
                        onTimed: { AppAnalytics.tap("btn_mode_timed", feature: AppAnalytics.Feature.recording)
                                   showRecordSheet = false; onMain(after: 0.5) { showTimed = true } },
                        onLive: { AppAnalytics.tap("btn_mode_live", feature: AppAnalytics.Feature.recording)
                                  showRecordSheet = false; onMain(after: 0.5) { showLiveInfo = true } })
                .presentationDetents([.medium])
                .analyticsScreen(AppAnalytics.Screen.recordSheet, screenClass: "RecordSheet",
                                 feature: AppAnalytics.Feature.recording, entry: "home_card")
        }
        .sheet(isPresented: $showTimed) {
            TimedRecordingSheet { seconds in
                AppAnalytics.selectContent(type: "chip", itemId: "chip_timed_limit",
                                           feature: AppAnalytics.Feature.recording, value: "\(seconds)s")
                showTimed = false
                onMain(after: 0.5) { startRecording(limit: seconds) }
            }
            .presentationDetents([.medium])
            .analyticsScreen(AppAnalytics.Screen.timedSheet, screenClass: "TimedRecordingSheet",
                             feature: AppAnalytics.Feature.recording, entry: "sheet")
        }
        .sheet(isPresented: $showAudio) {
            AudioChoiceSheet {
                AppAnalytics.tap("btn_start_recording", feature: AppAnalytics.Feature.recording,
                                 value: prefs.audioSource.lowercased())
                showAudio = false
                let limit = pendingLimit, region = pendingRegion
                pendingLimit = 0
                pendingRegion = nil
                // The system broadcast sheet cannot present while ours is dismissing.
                onMain(after: 0.6) { rec.start(limitSeconds: limit, region: region, source: "home") }
            }
            .presentationDetents([.large])
            .analyticsScreen(AppAnalytics.Screen.audioSheet, screenClass: "AudioChoiceSheet",
                             feature: AppAnalytics.Feature.recording, entry: "sheet")
        }
        .fullScreenCover(isPresented: $showRegion) {
            RegionPickerView { region in
                AppAnalytics.tap(region == nil ? "btn_cancel" : "btn_start_recording",
                                 feature: AppAnalytics.Feature.recording, value: region == nil ? "none" : "region")
                showRegion = false
                if let region { onMain(after: 0.6) { startRecording(region: region) } }
            }
            .analyticsScreen(AppAnalytics.Screen.regionPicker, screenClass: "RegionPickerView",
                             feature: AppAnalytics.Feature.recording, entry: "sheet")
        }
        .sheet(isPresented: $showAchievements) {
            AchievementsSheet()
                .analyticsScreen(AppAnalytics.Screen.achievements, screenClass: "AchievementsSheet", entry: "menu")
        }
        .sheet(isPresented: $showLanguages) {
            LanguagePicker()
                .analyticsScreen(AppAnalytics.Screen.language, screenClass: "LanguagePicker", entry: "menu")
        }
        .sheet(item: $pickerPurpose) { purpose in
            MediaPickerSheet(purpose: purpose) { urls in
                pickerPurpose = nil
                handlePicked(urls, purpose: purpose)
            }
            .analyticsScreen(AppAnalytics.Screen.mediaPicker, screenClass: "MediaPickerSheet",
                             feature: purpose == .facecam ? AppAnalytics.Feature.facecam : AppAnalytics.Feature.navigation,
                             entry: "home_card")
        }
        .sheet(item: $router.paywall) { reason in PaywallView(reason: reason) }
        .sheet(isPresented: $showReviewPrompt) { ReviewPromptView() }
        .sheet(isPresented: Binding(get: { !shareItems.isEmpty }, set: { if !$0 { shareItems = [] } })) {
            ShareSheet(items: shareItems)
                .analyticsScreen(AppAnalytics.Screen.share, screenClass: "ShareSheet", entry: "sheet")
        }
        .fullScreenCover(item: $router.route) { route in destination(route) }
    }

    private func withAlerts<V: View>(_ content: V) -> some View {
        content
        .alert("Broadcast extension diagnostics", isPresented: Binding(
            get: { rec.lastExtensionDeathStage != nil }, set: { if !$0 { rec.lastExtensionDeathStage = nil } })) {
            Button("Copy") { UIPasteboard.general.string = rec.lastExtensionDeathStage ?? ""; rec.lastExtensionDeathStage = nil }
            Button("OK", role: .cancel) { rec.lastExtensionDeathStage = nil }
        } message: {
            Text("The previous capture ended without finishing. Last stage reached: \(rec.lastExtensionDeathStage ?? "?"). Please send this stage name.")
        }
        .alert("Ads diagnostics (copied)", isPresented: Binding(get: { debugAdsShown }, set: { if !$0 { debugAdsClear() } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(debugAdsValue ?? "") }
        .alert("Firebase Installation ID", isPresented: Binding(get: { debugFIDShown }, set: { if !$0 { debugFIDClear() } })) {
            Button("Copy") { if let id = debugFIDValue { UIPasteboard.general.string = id; rec.notice = "FID copied" } }
            Button("OK", role: .cancel) {}
        } message: { Text(debugFIDValue ?? "") }
        .alert(L("how_to_record"), isPresented: $showTutorial) {
            Button(L("got_it"), role: .cancel) {}
        } message: {
            Text(["ios_tut_1", "ios_tut_2", "ios_tut_3", "ios_tut_4", "ios_tut_5", "ios_tut_6"].map { L($0) }.joined(separator: "\n\n"))
        }
        .analyticsPresented(AppAnalytics.Screen.howToRecord, screenClass: "HowToRecordAlert", isPresented: showTutorial)
        .alert(L("first_video_title"), isPresented: $showFirstPrompt) {
            Button(L("start_recording")) { AppAnalytics.tap("btn_first_prompt_record", feature: AppAnalytics.Feature.recording)
                                          prefs.firstRecordPromptShown = true; onMain(after: 0.4) { startRecording() } }
            Button(L("maybe_later"), role: .cancel) { AppAnalytics.tap("btn_first_prompt_later"); prefs.firstRecordPromptShown = true }
        } message: { Text(L("ios_first_video_body")) }
        .analyticsPresented(AppAnalytics.Screen.firstRecordPrompt, screenClass: "FirstRecordPrompt",
                            isPresented: showFirstPrompt, feature: AppAnalytics.Feature.recording)
        .alert(L("action_screenshot"), isPresented: $showScreenshotHint) {
            Button(L("start_recording")) { onMain(after: 0.4) { startRecording() } }
            Button(L("cancel"), role: .cancel) {}
        } message: { Text(L("ios_screenshot_hint_record")) }
        .analyticsPresented(AppAnalytics.Screen.screenshotHint, screenClass: "ScreenshotHintAlert",
                            isPresented: showScreenshotHint, feature: AppAnalytics.Feature.screenshot)
        .alert(L("live_rtmp_title"), isPresented: $showLiveInfo) {
            Button(L("live_youtube_sub")) {
                UIApplication.shared.open(URL(string: "https://studio.youtube.com")!)
            }
            Button(L("start_recording")) { onMain(after: 0.4) { startRecording() } }
            Button(L("cancel"), role: .cancel) {}
        } message: { Text(L("live_rtmp_body")) }
        .analyticsPresented(AppAnalytics.Screen.liveInfo, screenClass: "LiveInfoAlert",
                            isPresented: showLiveInfo, feature: AppAnalytics.Feature.recording)
        .alert(L("toast_recording_stopped"), isPresented: Binding(
            get: { post.lastVideo != nil && router.route == nil },
            set: { if !$0 { post.lastVideo = nil } })) {
            Button(L("edit_video")) {
                AppAnalytics.tap("btn_result_edit_video", feature: AppAnalytics.Feature.recording)
                if let url = post.lastVideo { router.open(.studio(urls: [url], mode: .edit)) }
                post.lastVideo = nil
            }
            Button(L("share")) {
                AppAnalytics.tap("btn_result_share", feature: AppAnalytics.Feature.recording)
                if let url = post.lastVideo { shareItems = [url] }
                post.lastVideo = nil
            }
            Button(L("save"), role: .cancel) {
                AppAnalytics.tap("btn_result_save", feature: AppAnalytics.Feature.recording)
                post.lastVideo = nil
                if prefs.reviewPanelShown { Engagement.shared.maybeRequestReview() }
            }
        } message: { Text(L("ios_saved_to_library")) }
        .alert(L("screenshot_saved_title"), isPresented: Binding(
            get: { post.lastScreenshot != nil && post.lastVideo == nil && router.route == nil },
            set: { if !$0 { post.lastScreenshot = nil } })) {
            Button(L("edit_photo")) {
                AppAnalytics.tap("btn_result_edit_photo", feature: AppAnalytics.Feature.screenshot)
                if let url = post.lastScreenshot { router.open(.photoEditor(url, startWithBrush: false)) }
                post.lastScreenshot = nil
            }
            Button(L("not_now"), role: .cancel) { AppAnalytics.tap("btn_result_not_now"); post.lastScreenshot = nil }
        } message: { Text(L("ios_screenshot_saved_body")) }
    }

    // MARK: - Pieces

    private var topBar: some View {
        HStack(spacing: 6) {
            Text(L("app_name"))
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .foregroundStyle(Brand.primary)
            // Temporary tiny chips — cool-down timer, FCM token, FID (debug builds only).
            #if DEBUG
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                // Live countdown of the Remote-Config interstitial cool-down; tap = reset.
                debugChip(
                    title: AdsManager.shared.debugInterstitialCooldownRemaining > 0
                        ? "CD \(AdsManager.shared.debugInterstitialCooldownRemaining)s"
                        : "CD✓"
                ) {
                    AdsManager.shared.debugResetInterstitialCooldown()
                    rec.notice = "Interstitial cool-down reset (RC: \(Int(RemoteConfigManager.shared.interstitialCooldownSeconds))s)"
                }
            }
            debugChip(title: "ADS") {
                // Every ad gate + the last 25 ad events; also copied to the clipboard.
                let report = AdDiagnostics.report()
                UIPasteboard.general.string = report
                debugAdsReport = report
                AdsManager.shared.preload()
            }
            debugChip(title: "EXT\(extDebugMode)") {
                // Bisect the broadcast failure: 0 full · 1 writer only · 2 no writer.
                extDebugMode = (extDebugMode + 1) % 3
                AppGroup.defaults.set(extDebugMode, forKey: SharedKeys.extensionDebugMode)
                rec.notice = ["EXT 0: full extension", "EXT 1: writer only (no observers/heartbeat/extras) — stop from the red status bar",
                              "EXT 2: everything except the video writer"][extDebugMode]
            }
            debugChip(title: "FID") {
                // Firebase Installation ID: copied to the clipboard and shown in full.
                PushManager.shared.fetchInstallationID { id in
                    guard let id, !id.isEmpty else { rec.notice = "FID not ready yet — try again in a moment"; return }
                    UIPasteboard.general.string = id
                    debugFID = id
                }
            }
            debugChip(title: "FCM") {
                PushManager.shared.debugReport { rec.notice = $0 }
            }
            debugChip(title: "DV") {
                AppAnalytics.log("debug_view_ping", ["source": "home_chip"])
                rec.notice = "DebugView on — Firebase Console › Analytics › DebugView. Kill and reopen once if the device is missing."
            }
            #endif
            Spacer()
            Button { SoundFx.tick(); AppAnalytics.tap("btn_settings"); tabEntry = "top_bar"; tab = .settings } label: {
                Image(systemName: "gearshape").font(.title3)
            }
            .padding(.trailing, 6)
            Menu {
                Button(L("how_to_record")) { AppAnalytics.selectContent(type: "menu_item", itemId: "menu_how_to_record"); showTutorial = true }
                Button(L("achievements")) { AppAnalytics.selectContent(type: "menu_item", itemId: "menu_achievements"); showAchievements = true }
                Button(L("language")) { AppAnalytics.selectContent(type: "menu_item", itemId: "menu_language"); showLanguages = true }
                Button(L("setting_trash")) { router.open(.trash) }
                Button(L("send_feedback")) { AppAnalytics.selectContent(type: "menu_item", itemId: "menu_send_feedback"); Feedback.email() }
                Button(L("share_app")) {
                    AppAnalytics.appShared(source: "home")
                    shareItems = [AppConfig.appStoreURL]
                }
                if !store.isPurchased {
                    Button(L("upgrade_to_pro")) { router.showPaywall(.general, from: "menu_upgrade_to_pro") }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
        }
        .foregroundStyle(Brand.text)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    #if DEBUG
    private var debugFIDShown: Bool { debugFID != nil }
    private var debugFIDValue: String? { debugFID }
    private func debugFIDClear() { debugFID = nil }
    private var debugAdsShown: Bool { debugAdsReport != nil }
    private var debugAdsValue: String? { debugAdsReport }
    private func debugAdsClear() { debugAdsReport = nil }
    #else
    private var debugFIDShown: Bool { false }
    private var debugFIDValue: String? { nil }
    private func debugFIDClear() {}
    private var debugAdsShown: Bool { false }
    private var debugAdsValue: String? { nil }
    private func debugAdsClear() {}
    #endif

    #if DEBUG
    /// Compact chip next to the title — temporary QA only.
    private func debugChip(title: String, action: @escaping () -> Void) -> some View {
        Button {
            SoundFx.tick()
            action()
        } label: {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Brand.primary.opacity(0.75), in: Capsule())
        }
        .buttonStyle(.plain)
    }
    #endif

    private var toolsRow: some View {
        HStack(spacing: 0) {
            ToolCircle(icon: "scribble.variable", label: L("tool_brush"), selected: brushActive) {
                AppAnalytics.tap("btn_tool_brush", value: brushActive ? "off" : "on")
                if brushActive { brushActive = false } else { enableBrush() }
            }
            ToolCircle(icon: "person.crop.rectangle", label: L("tool_facecam"), selected: facecamActive) {
                AppAnalytics.tap("btn_tool_facecam", value: facecamActive ? "off" : "on")
                if !facecamActive { AppAnalytics.featureStart(AppAnalytics.Feature.facecam) }
                facecamActive.toggle()
            }
            ToolCircle(icon: "camera.viewfinder", label: L("action_screenshot"), selected: false) {
                AppAnalytics.tap("btn_tool_screenshot", value: rec.isBusy ? "recording" : "idle")
                if rec.isBusy {
                    rec.screenshot(source: "home")
                } else {
                    rec.screenshotCapture(source: "home")
                }
            }
            ToolCircle(icon: "circle.circle", label: L("ios_tool_floating_ball"), selected: prefs.floatingBall) {
                prefs.floatingBall.toggle()
                AppAnalytics.toggle("toggle_floating_ball", on: prefs.floatingBall)
                rec.notice = prefs.floatingBall ? L("ios_floating_ball_on") : L("ios_floating_ball_off")
            }
            ToolCircle(icon: "platter.2.filled.iphone",
                       label: L("ios_tool_live_controls"), selected: prefs.liveControls) {
                prefs.liveControls.toggle()
                AppAnalytics.toggle("toggle_live_controls", on: prefs.liveControls)
                rec.notice = prefs.liveControls ? L("ios_live_controls_on") : L("ios_live_controls_off")
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
    }

    /// Brush overlay: draw over the app's screens with the floating toolbar.
    private func enableBrush() {
        guard !brushActive else { return }
        AppAnalytics.featureStart(AppAnalytics.Feature.brush)
        AppAnalytics.featureStep(AppAnalytics.Feature.brush, step: 1, name: "file_selected")
        rec.notice = L("ios_brush_overlay_on")
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { brushActive = true }
    }

    /// Shows the one-time review panel once nothing else is on screen.
    private func maybeShowReviewPanel() {
        guard reviewPending, !prefs.reviewPanelShown, router.route == nil, router.paywall == nil,
              post.lastVideo == nil, !rec.isBusy, !showReviewPrompt else { return }
        reviewPending = false
        onMain(after: 0.7) {
            guard !prefs.reviewPanelShown else { return }
            AppAnalytics.viewPromotion(name: "review_prompt", slot: "first_recording_saved")
            showReviewPrompt = true
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            tabButton(.video, icon: "video", selectedIcon: "video.fill", label: L("tab_video"))
            tabButton(.photo, icon: "photo", selectedIcon: "photo.fill", label: L("tab_photo"))
            Button {
                SoundFx.tapHaptic()
                AppAnalytics.tap(rec.isBusy ? "btn_stop_recording" : "btn_new_capture", feature: AppAnalytics.Feature.recording)
                if rec.isBusy { rec.stop() } else { showRecordSheet = true }
            } label: {
                ZStack {
                    Circle().fill(Brand.gradient).frame(width: 48, height: 48)
                    Image(systemName: rec.isBusy ? "stop.fill" : "plus")
                        .font(.title2.weight(.bold)).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity)
            }
            .accessibilityLabel(L("new_capture"))
            tabButton(.edit, icon: "scissors", selectedIcon: "scissors", label: L("tab_edit"))
            tabButton(.settings, icon: "gearshape", selectedIcon: "gearshape.fill", label: L("tab_settings"))
        }
        .padding(.top, 6)
        .padding(.bottom, 2)
        .background(Brand.surface.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider() }
    }

    private func tabButton(_ t: Tab, icon: String, selectedIcon: String, label: String) -> some View {
        Button {
            SoundFx.tick()
            if tab == .settings && t != .settings {
                AdsManager.shared.purgeOrphanedAdViews()
            }
            if tab != t {
                AppAnalytics.tab(t == .video ? "tab_video" : t == .photo ? "tab_photo" : t == .edit ? "tab_edit" : "tab_settings")
                tabEntry = "bottom_nav"
            }
            tab = t
        } label: {
            VStack(spacing: 3) {
                Image(systemName: tab == t ? selectedIcon : icon).font(.system(size: 20))
                Text(label).font(.caption2.weight(.medium))
            }
            .foregroundStyle(tab == t ? Brand.primary : Brand.textMuted)
            .frame(maxWidth: .infinity)
        }
    }

    /// Present on every tab except Video, which has the wide record button.
    @ViewBuilder private var fab: some View {
        if tab != .video {
            Button {
                SoundFx.tapHaptic()
                AppAnalytics.tap(rec.isBusy ? "btn_stop_recording" : "btn_record_fab", feature: AppAnalytics.Feature.recording)
                if rec.isBusy { rec.stop() } else { startRecording() }
            } label: {
                Image(systemName: rec.isBusy ? "stop.fill" : "record.circle.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 58, height: 58)
                    .background(Brand.primary, in: Circle())
                    .shadow(color: Brand.primary.opacity(0.4), radius: 10, y: 5)
            }
            .padding(.trailing, 20)
            .padding(.bottom, 130)
            .accessibilityLabel(L("action_record"))
        }
    }

    // MARK: - Flow

    /// Every path to a capture goes through the audio chooser first.
    private func startRecording(limit: Int = 0, region: CGRect? = nil) {
        guard !rec.isBusy else { return }
        pendingLimit = limit
        pendingRegion = region
        showAudio = true
    }

    private func handlePicked(_ urls: [URL], purpose: MediaPickerPurpose) {
        guard let first = urls.first else { return }
        switch purpose {
        case .brushPhoto: router.open(.brush)
        case .facecam: router.open(.facecam(first))
        case .importScreenshots:
            Task {
                for url in urls {
                    if let data = try? Data(contentsOf: url) {
                        await MediaLibrary.shared.addImageData(data, ext: url.pathExtension.isEmpty ? "png" : url.pathExtension,
                                                               prefix: "Screenshot")
                    }
                }
            }
        default: break
        }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .studio(let urls, let mode): StudioView(urls: urls, mode: mode)
        case .trim(let urls, let mode): TrimToolView(urls: urls, mode: mode)
        case .player(let url): PlayerView(url: url)
        case .photoViewer(let url): PhotoViewerView(url: url)
        case .photoEditor(let url, let brush): PhotoEditorView(url: url, startWithBrush: brush)
        case .brush: BrushCanvasView()
        case .facecam(let url): FacecamRecorderView(videoURL: url)
        case .trash: TrashView()
        }
    }
}

/// Small persistent strip while a broadcast runs: timer + pause/stop/screenshot.
struct RecordingBanner: View {
    @ObservedObject private var rec = RecordingController.shared

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(rec.status == .paused ? Color.orange : Brand.record).frame(width: 10, height: 10)
            Text(Format.duration(Int64(rec.elapsed * 1000)))
                .font(.system(.headline, design: .rounded).monospacedDigit())
            Spacer()
            Button { rec.status == .paused ? rec.resume() : rec.pause() } label: {
                Image(systemName: rec.status == .paused ? "play.fill" : "pause.fill")
            }
            Button { rec.screenshot(source: "recording_banner") } label: { Image(systemName: "camera.fill") }
            Button { AppAnalytics.tap("btn_stop_recording", feature: AppAnalytics.Feature.recording); rec.stop() } label: {
                Image(systemName: "stop.fill").foregroundStyle(Brand.record)
            }
        }
        .font(.title3)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .card()
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}

struct ToolCircle: View {
    let icon: String
    let label: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(selected ? .white : Brand.primary)
                    .frame(width: 52, height: 52)
                    .background(selected ? AnyShapeStyle(Brand.gradient) : AnyShapeStyle(Brand.primary.opacity(0.1)),
                                in: Circle())
                Text(label)
                    .font(.caption)
                    .foregroundStyle(Brand.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

struct WorkingOverlay: View {
    let message: String
    var progress: Double? = nil

    var body: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                if let progress {
                    ProgressView(value: progress.isFinite ? min(1, max(0, progress)) : 0).frame(width: 180)
                    Text("\(Int(((progress.isFinite ? min(1, max(0, progress)) : 0) * 100).rounded()))%")
                        .font(.headline.monospacedDigit())
                } else {
                    ProgressView().scaleEffect(1.3)
                }
                Text(message).font(.subheadline).multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: 280)
            .background(Brand.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .analyticsScreen(AppAnalytics.Screen.processing, screenClass: "WorkingOverlay", entry: "auto", exit: { "auto" })
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        AdsManager.shared.suppressAppOpenBriefly()
        return UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

enum Feedback {
    @MainActor
    static func email() {
        let subject = L("feedback_subject").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let body = "\n\n—\n\(L("app_name")) \(AppConfig.version), iOS \(UIDevice.current.systemVersion), \(UIDevice.current.model)"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "mailto:\(AppConfig.supportEmail)?subject=\(subject)&body=\(body)") {
            AdsManager.shared.suppressAppOpenBriefly()
            AppAnalytics.tap("btn_send_feedback", value: "mail")
            UIApplication.shared.open(url)
        }
    }
}
