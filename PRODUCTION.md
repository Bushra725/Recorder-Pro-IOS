# Production readiness — ScreenRec Pro iOS

## Integration audit (updated 2026-12-14)

| Integration | Status | Notes |
|---|---|---|
| Firebase Core | Ready | `FirebaseApp.configure()` in `AppDelegate`; `GoogleService-Info.plist` for project `yourmob-screen-recorder-ios`, bundle `com.ol.mob.screen.recorder.app` |
| Crashlytics | Ready | SDK linked, collection enabled, dSYM upload run script present; debug Settings row to test a crash |
| Analytics (GA4) | Ready | Sheet taxonomy — see **GA4 events** below. `FirebaseAutomaticScreenReportingEnabled = NO` (screen_view is logged manually with the sheet's parameters). Debug builds enable Analytics DebugView before `FirebaseApp.configure()` (`-FIRDebugEnabled`, `-FIRAnalyticsDebugEnabled`, persisted `/google/firebase/debug_mode` + `/google/measurement/debug_mode`). Home shows a **DV** chip; tap it, then open Firebase Console › Analytics › DebugView |
| Remote Config | Ready | `RemoteConfigManager` — every ad knob (cool-down, caps, per-format kill switches) is read from RC; real-time update listener; defaults match shipped behaviour |
| Cloud Messaging (push) | Ready | `PushManager` — APNs registration, FCM token, topics `all_users` / `ios_users`, foreground banners, tap → deep link. **Upload your APNs key in Firebase Console › Project settings › Cloud Messaging** |
| In-App Messaging | Ready | `FirebaseInAppMessaging` linked, display delegate logs impressions/clicks to GA4 |
| Adjust MMP | Ready | Same tokens as Android (`c33a9frama68` + events). Add an **iOS platform** under that Adjust app (or replace the token) |
| Google Mobile Ads | Ready | **Pinned to exactly 13.13.0** (SPM `exactVersion`) |
| UMP consent + ATT | Ready | UMP → ATT → SDK start; retried on every foreground until done; **Privacy options** row in Settings when UMP requires it |
| AdMob app ID | Ready | `ca-app-pub-9297250663056879~9981107737` in `Info.plist` + `AdConfig` |
| AdMob unit IDs | Ready | Live iOS units in `#else` of `AdConfig`; Debug always uses Google sample units |
| Support e-mail | Ready | `hello@theoccess.com` (`AppConfig.supportEmail`, unchanged) |
| App Store numeric ID | **Missing** | Set `AppConfig.appStoreID` once App Store Connect creates the app record |

## Remote Config keys (create in Firebase Console › Remote Config)

All keys are read by `RemoteConfigManager`; defaults below ship in the app.

| Key | Type | Default | Used by |
|---|---|---|---|
| `ads_enabled` | Boolean | `true` | Global kill switch — every format. When `false`, the SDK does not start and `custom_ads` is not logged |
| `app_open_enabled` | Boolean | `true` | App-open ad |
| `banner_enabled` | Boolean | `true` | Home + editor banners |
| `native_enabled` | Boolean | `true` | Settings native card |
| `interstitial_enabled` | Boolean | `true` | Return interstitials |
| `rewarded_enabled` | Boolean | `true` | Rewarded video (paywall) |
| `rewarded_interstitial_enabled` | Boolean | `true` | Rewarded interstitial fallback |
| `interstitial_exit_interval` | Number | `2` | Interstitial on every N-th feature exit |
| `interstitial_cooldown_seconds` | Number | `30` | **Cool-down timer** between interstitials |
| `interstitial_max_per_session` | Number | `0` | Per-session cap (0 = unlimited) |
| `interstitial_first_show_delay_seconds` | Number | `0` | No interstitial before N s after launch |
| `app_open_cooldown_seconds` | Number | `8` | Minimum gap between any two full-screen ads |
| `app_open_max_age_hours` | Number | `4` | Discard app-open ads older than this |
| `app_open_show_on_launch` | Boolean | `true` | App-open on cold start (resume always allowed) |
| `ad_retry_base_seconds` | Number | `5` | Load-retry back-off base (5, 10, 20 … s) |
| `ad_retry_max_seconds` | Number | `300` | Load-retry back-off cap |
| `banner_refresh_seconds` | Number | `0` | Reserved (0 = AdMob console refresh setting) |
| `reward_ads_needed` | Number | `3` | Rewarded videos per unlock |
| `reward_unlock_hours` | Number | `24` | Hours of PRO per unlock |
| `min_app_version` | String | `1.0.0` | Force-update floor |
| `paywall_soft_prompt` | Boolean | `true` | Reserved |
| `push_prompt_delay_seconds` | Number | `20` | Delay before the notification permission prompt on home |

### Google Mobile Ads
- SPM: `https://github.com/googleads/swift-package-manager-google-mobile-ads.git` — **exact 13.13.0**
- UMP: `https://github.com/googleads/swift-package-manager-google-user-messaging-platform.git` ≥ 3.0
- In Xcode: File → Packages → Resolve Package Versions after pull

### Ads policy / invalid-traffic hygiene (as implemented)
- No ad request before UMP consent + ATT; SDK starts once, retried on foreground if interrupted.
- Full-screen ads only from a user action (feature exit, paywall button) or app resume; never while recording.
- Failed loads retry with exponential back-off from RC (never tight loops) — banner, native, interstitial, rewarded, app-open.
- Debug builds use Google test units; release uses the live IDs above.
- Native card shows the "Ad" badge, AdChoices is rendered by the SDK; CTA tap handled by the SDK.

## Push notifications — console steps
1. Apple Developer: enable **Push Notifications** capability for `com.ol.mob.screen.recorder.app` (entitlement `aps-environment` is in `ScreenRecPro.entitlements`; Xcode switches it to `production` on App Store export).
2. Firebase Console › Project settings › Cloud Messaging › **APNs Authentication Key** — upload your `.p8` key (Key ID + Team ID).
3. Test: Firebase Console › Messaging › New campaign → target topic `ios_users`.
4. Deep links in the payload: custom data `deep_link = screenrecpro://paywall | record | edit | settings`.
5. In-App Messaging campaigns trigger on GA4 events (e.g. `feature_complete`, `screen_view`); action URLs use the same `screenrecpro://` scheme.

## GA4 / Firebase Analytics

Implementation: `ScreenRecPro/Analytics/AppAnalytics.swift` (events), `ScreenTracker.swift` (screen stack + breadcrumbs), wired across onboarding, home, recording, media, every editor, ads, paywall and settings.

### Events (product analytics sheet)

| Event | Parameters | Fired |
|---|---|---|
| `screen_view` | screen_name, screen_class, previous_screen, entry_method, feature_category | every main screen and sub-screen / sheet on appear (and on return from a covering screen with `entry_method = back_button`, on app resume with `app_resume`) |
| `screen_exit` | screen_name, exit_type (`back_pressed`, `app_minimized`, `task_abandoned`, `auto`), time_spent_sec, last_action | on disappear / background |
| `select_content` | content_type (button, bottom_tab, toggle, chip, card, menu_item, tool, push_notification, in_app_message), item_id, screen_name, feature_category, selection_value | every UI interaction |
| `feature_start` | feature_category, source_screen | opening a tool (Router) / starting a recording / screenshot |
| `feature_step_progress` | feature_category, step_number, step_name (+ capture settings on `recording_started`) | file_selected → processing_started / record_requested → broadcast_picker_shown → recording_started |
| `feature_complete` | feature_category, status, duration_sec, error_reason, data_size_mb, output_action, data_types, item_count | export saved / recording saved / cancelled / failed |
| `custom_ads` | placement, ad_status, ad_format, screen_name, feature_category, ad_network, error_code (+ ad_unit, elapsed_ms) | requested, loaded, load_failed, shown, impression, not_ready, show_failed, clicked, dismissed, reward_earned, skipped_* — suppressed entirely while Remote Config `ads_enabled` is false |
| `permission_event` | permission_type, permission_status, screen_name, feature_category, trigger_source, request_attempt, popup_type | ATT, UMP consent, microphone, camera, photos (storage_media), notifications |
| `tutorial_begin` | onboarding_type | after splash `screen_view` + `screen_exit`, before the first onboarding `screen_view` |
| `onboarding_step` | step_number, step_name, user_action, time_spent_sec | once per visible panel. First panel: `tutorial_begin` → `screen_view(onboarding_screen_1)` → `onboarding_step` → `permission_event` → `screen_exit`. Later panels use the matching `onboarding_screen_N` name |
| `tutorial_complete` | completion_type, total_time_sec | finish or skip |
| `view_promotion` | promotion_name, creative_slot | paywall opened |
| `begin_checkout` | item_id, value, currency (+ items) | Subscribe tapped |
| `purchase` | transaction_id, item_id, value, currency (+ items) | verified StoreKit transaction |
| `subscription_event` | sub_status (trial_started, checkout_cancelled, payment_failed, pending, restored, expired, auto_renew_off), plan_id, offer_type, screen_name, billing_error_code | billing lifecycle + rewarded unlock |
| `app_error` | error_category, error_code, error_message, screen_name, feature_category, trigger_action, previous_screen, previous_action, network_status, is_fatal | recording / export / storage / billing / ads / push errors (breadcrumbs from `ScreenTracker`) |

User properties: `subscription_tier` (free, trial_active, pro_monthly, pro_yearly, pro_lifetime), `is_paying_user` (true/false) — set after every billing sync, trial start, expiry and restore.

`feature_category` values: `screen_recording`, `screenshot`, `video_editor`, `ai_edit`, `auto_captions`, `video_merge`, `video_trim`, `video_compress`, `video_to_gif`, `photo_editor`, `brush`, `facecam`, `file_transfer`, `subscription`, `ads`, `general_navigation`.

### GA4 Admin › Custom definitions
Metrics: `time_spent_sec`, `duration_sec`, `data_size_mb`, `item_count`, `step_number`, `total_time_sec`, `request_attempt`, `elapsed_ms`, `resolution`, `fps`

Dimensions: `screen_name`, `previous_screen`, `entry_method`, `feature_category`, `exit_type`, `last_action`, `content_type`, `item_id`, `selection_value`, `source_screen`, `step_name`, `status`, `error_reason`, `output_action`, `data_types`, `placement`, `ad_status`, `ad_format`, `ad_network`, `error_code`, `ad_unit`, `permission_type`, `permission_status`, `trigger_source`, `popup_type`, `onboarding_type`, `user_action`, `completion_type`, `sub_status`, `plan_id`, `offer_type`, `billing_error_code`, `error_category`, `error_message`, `trigger_action`, `previous_action`, `network_status`, `is_fatal`

## Before Archive / App Store submit

1. Paste Apple ID into `AppConfig.appStoreID`.
2. Confirm Adjust dashboard has the iOS app / platform for token `c33a9frama68` (or update `AdjustConfigTokens.appToken`).
3. In Firebase Console for `yourmob-screen-recorder-ios`: enable Crashlytics, Analytics, Remote Config (publish the keys above), Cloud Messaging (APNs key), In-App Messaging.
4. App Store Connect: create IAP products with the IDs in `ProductID`.
5. AdMob: link the iOS app to its App Store listing; publish GDPR + US-states messages (UMP); refresh `SKAdNetworkItems` from Google if needed.
6. Xcode: Signing & Capabilities → add **Push Notifications** and **Background Modes › Remote notifications** (already in Info.plist / entitlements; the capability must also be on the App ID).
7. Archive a **Release** build on a Mac with Xcode 16+ (this zip was not compiled on Windows).
8. Upload dSYMs (Crashlytics run script does this when archiving with network).

## Open in Xcode

Open `ScreenRecPro.xcodeproj`. First resolve packages (Firebase incl. Messaging + InAppMessaging, Google Mobile Ads 13.13.0, UMP, Adjust). Sign all three targets with your Team.

## Changelog — 2026-12-23

**Broadcast start failure ("Attempted to start an invalid broadcast session")**
- `RecordingController.presentBroadcastPicker` now creates a **fresh `RPSystemBroadcastPickerView` for every request** and triggers its button **once** (`.touchUpInside`). The previous code re-used one picker across sessions and fired `.touchUpInside` + `.allTouchEvents` (two session starts) — ReplayKit then fails the next session with that message. The picker is removed on started / finished / screenshot-saved.
- The extension keeps `NSMicrophoneUsageDescription` (needed when the sheet's Microphone toggle is on).
- The one-frame screenshot capture ends with iOS's standard "has stopped due to: …" dialog — that is iOS, not an error; the message now starts with "✓ Screenshot saved".

**New in-app overlays (Home)**
- `UI/Overlays/FloatingBall.swift` — draggable ball (Record/Stop, Screenshot, Brush, Facecam); drag to the bottom-centre drop zone to hide; position remembered (`Prefs.floatingBall*`). Toggle: tools row › Floating ball.
- `Brush/BrushOverlay.swift` — Brush now draws **over the app's own screens** with the floating 2×5 toolbar pill (pen, marker, rect, oval, arrow · fill, screenshot, colour/size, eraser, undo/long-press clear) and ✕ to finish. The toolbar screenshot saves the screen + drawing to the gallery. (`BrushCanvasView` stays for "draw on a photo".)
- `Facecam/FacecamBubble.swift` — Facecam tool asks for camera permission and shows a mini live-camera bubble: drag, pinch or tap-to-resize, flip camera (button or double-tap), round/square, close. On-screen, so it is captured by an in-app screen recording. The reaction recorder (`FacecamRecorderView`) is still available from Edit › Facecam.
- `Engagement/ReviewPromptView.swift` — "Enjoying ScreenRec Pro?" panel shown once after the first recording is saved: **Good** → App Store rating prompt (`SKStoreReviewController`), **Not really** → feedback e-mail.

**Ads**
- UMP: if consent info cannot be fetched twice in a row (offline / no message published in AdMob), the SDK now starts anyway (ATT still runs) instead of leaving the app with no ads; UMP is retried on the next foreground.
- Cold-start app-open: when the ad is not ready at launch (consent/ATT still running), it is shown as soon as it loads, within a 25 s launch window and only on an untouched Home.
- `tools/gen_xcodeproj.py` now pins Google Mobile Ads to exactly 13.13.0 (so regenerating the project keeps the pin).

### 2026-12-23 (later) — broadcast start, instant screenshot
- **Host audio session** is parked before the system sheet opens (`RecordingController.releaseHostAudio`): `.ambient`, inactive, UI-sound engine stopped. A `.playAndRecord` session left behind by the facecam recorder, or the sound engine activating the session the moment the broadcast begins, makes ReplayKit fail with *"Attempted to start an invalid broadcast session"*. The facecam recorder now restores `.ambient` when it closes; no UI sounds play while a capture is live.
- Extension start-up trimmed to the essentials; shake detection and the memory-pressure source start 1.5 s later. A **stage marker** (`ext_stage`: requested → started → observers → announced → writer_setup → writer_ok → frames → finished) is kept in the App Group; if a previous capture never reached `finished`, the app logs `app_error EXT_DIED_AT_<stage>` (and shows it as a toast in Debug builds). A writer that fails to initialise now ends the broadcast with a clear message instead of a silent empty recording.
- **Screenshot button (idle)** is now an instant capture of the app's own screen (window snapshot, flash + shutter, saved to the gallery, result dialog) — the reference app's behaviour. No system sheet. While a recording is running, the extension still grabs the frame so other apps are captured.
- If the error persists after this build: **delete the app from the device, restart the device, install again.** iOS keeps a stale copy of the broadcast extension after reinstalls; a cached old extension produces exactly this message.

### In-App Messaging — how to test (it is working code; FIAM's fetch rules hide new campaigns)
1. Tap **FID** (debug chip) → the Firebase Installation ID is on the clipboard.
2. Firebase Console → Engage → In-App Messaging → your campaign → **Test on device** → paste the FID. Test devices fetch campaigns on every app launch; normal devices fetch at most once per 24 h.
3. Kill and relaunch the app (FIAM fetches on foreground). For an "on app open" trigger the message shows after launch; for an Analytics-event trigger perform the action (e.g. `feature_complete`); for a custom trigger named **`iam_test`** just tap the **IAM** chip.
4. The debug chips are Debug-only. Release devices receive campaigns on the normal daily schedule.

### 2026-12-23 (evening)
- **Interstitial cool-down** is the only cadence now: `interstitial_exit_interval` default 1, `interstitial_cooldown_seconds` counted from the moment the previous interstitial was **dismissed**; a leave during the cool-down is simply free (nothing "owed"). The old 8 s global gap between full-screen ads is gone — `app_open_cooldown_seconds` applies to app-open ads only. All timers come from Remote Config (`app_open_launch_window_seconds` added for the deferred launch ad).
- Screenshot (idle) shows a "📸 Screenshot captured" toast immediately, then the Edit / Not now dialog.
- Debug chips: **CD** (live countdown, tap = reset), **EXT n** (broadcast bisect: 0 full · 1 writer only · 2 no writer), **FID** (alert with the full Installation ID + Copy; also copied automatically), **FCM**. IAM / PUSH chips removed. When a previous capture died, Home shows a "Broadcast extension diagnostics" alert with the last stage reached — send that stage name.

### 2026-12-23 (night) — broadcast start + export crash
- Host audio is parked **synchronously** and the picker opens 0.2 s later, on-screen, so ReplayKit is not racing an active `.playback` / sound-engine session. A leftover live session is reset instead of starting a second broadcast. The broadcast target now links AVFoundation / Core Media / Core Image / Core Motion as well as ReplayKit.
- Failed starts clear App Group live state and discard the hidden picker so the next Record tap is a new session.
- Export (edit, merge, trim, compress) no longer crashes on a double-resumed compress continuation, NaN progress, invalid frame rate / render size, or a passthrough `.mov` → `.mp4` mismatch. Failed exports show the error toast instead of aborting the app.

### 2026-12-24 — writer_setup crash
- The broadcast extension was dying inside `AVAssetWriter` setup (`ext_stage` stayed `writer_setup`), which ReplayKit reports as *"Attempted to start an invalid broadcast session"*. Writer creation now uses a writable App Group inbox, even encoder dimensions, a valid first timestamp, H.264 fallbacks, scaled odd-size frames, and an Objective-C exception catcher so a rejected encoder ends the broadcast instead of aborting the process. Failed teardowns no longer call `markAsFinished` on inputs that never received samples. If setup still fails, the Debug diagnostics alert includes the writer error.
- A rejected encoder now starts from minimal H.264 settings (`codec` + even width/height) instead of treating `canApply` as fatal. The ReplayKit stop dialog includes the real writer error, and Home keeps the `writer_failed` diagnostics alert instead of clearing it as a finished capture.
- Writer setup is no longer wrapped in the outer exception catcher, which ran before any later stage was stored. The extension now writes `writer_enter` immediately, uses the sample format-description size, and stamps build `20261224d` into the Home diagnostics alert.
- The pixel-buffer adaptor is created **before** `startWriting()`. Creating it afterwards raised `Cannot create a new pixel buffer adaptor with an asset writer input that has already started writing`, which aborted recording. Home diagnostics now stamp build `20261224e`.

### 2026-12-28 — recordings sometimes ended without saving
- A capture could reach `ext_stage` `frames` and then die before `finished`, so nothing landed in the library or Photos. Audio inputs that never received a sample could stall `finishWriting`; leftover Debug **EXT1** skipped heartbeat and in-app Stop; the first writer attempt wrote a non-fragmented movie, so a killed extension left an unreadable file that post-process then deleted. Audio inputs are primed with a silent frame, every input is marked finished, movies are fragmented when Auto Repair is on, leftover inbox files are collected on Home appear, and a failed export no longer deletes a playable capture. Home diagnostics stamp build `20261228a`.

### 2026-12-29 — ads not serving: diagnostics + fixes
- **ADS** debug chip → alert with every gate (build/test-vs-live units, SDK ready, PRO, UMP status, ATT, every RC flag with its raw console value + source, cool-down, ad pool) and the last 25 ad events with error codes; the report is copied to the clipboard.
- Remote Config: a parameter created in the console with an **empty** value no longer switches a format off — the in-app default applies.
- `use_test_ads` (RC, default false): a **Release** build requests Google's sample units while it is true — to prove the pipeline when live units return `no_fill`. Turn it off before shipping.
- Banner: the request is issued the moment the view enters a window (`didMoveToWindow`) plus a 1.5 s safety retry — `updateUIView` alone was not guaranteed to run after the view was attached.
- Reading the ADS report: `err=gad_1` = invalid request (unit id does not match the format, or app id/bundle mismatch in AdMob); `err=no_fill` = AdMob has no inventory for that unit yet (new units / app not yet verified — test with `use_test_ads`); `skipped_disabled` = RC flag off; `pro: true` = the user has PRO (rewarded unlock lasts 24 h and hides banner/native/interstitial).
