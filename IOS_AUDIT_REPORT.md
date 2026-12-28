# ScreenRec Pro — iOS release audit & fixes

Date: 2026-12-14 · Scope: iOS project only (`ScreenRecPro.xcodeproj`), Android untouched.
Sheet used for analytics: `1ys5SUpL3WiIpUxGLCIAnMeiyIOssic2I2M7yHRqFgvk` (Sheet1).

## 1. Checklist result

| # | Requirement | Before | After (this zip) |
|---|---|---|---|
| 1 | Google Mobile Ads SDK **13.13.0** | SPM "13.13.0 up to next major" (not pinned, no `Package.resolved`) | **Pinned `exactVersion = 13.13.0`** |
| 1 | No invalid traffic / "no ads loading" | No fake clicks, Debug uses test units ✔ — but **no retry after a failed load**: a slow first request left the banner / interstitial empty for the whole session | Exponential back-off retry for banner, native, interstitial, rewarded, rewarded-interstitial, app-open (`ad_retry_base_seconds` × 2ⁿ, capped by `ad_retry_max_seconds`); consent/ATT flow retried on every foreground |
| 2 | ATT + UMP consent form | Implemented (UMP → ATT → SDK) ✔ — but no **Privacy options** entry point (required by UMP/GDPR) and a failed consent request was never retried | "Privacy options" row in Settings when `privacyOptionsRequirementStatus == .required`; UMP/ATT errors logged as `app_error`; SDK starts in parallel when consent was already gathered |
| 3 | Firebase Crashlytics | Linked, collection on, dSYM run-script ✔ | unchanged (+ `app_version_build` custom key) |
| 4 | FCM push / In-App Messaging | **Not integrated** (no FirebaseMessaging, no `aps-environment`, no notification permission) | `FirebaseMessaging` + `FirebaseInAppMessaging` linked; `PushManager` (APNs → FCM token, topics `all_users`/`ios_users`, foreground banners, tap → deep link, IAM display delegate); push entitlement, `remote-notification` background mode, `screenrecpro://` URL scheme; permission asked once on Home after a RC-configurable delay |
| 5 | Interstitial cool-down not hard-coded | **Hard-coded 8 s** (`AdsManager.cooldown`) | `interstitial_cooldown_seconds` from Remote Config (default 30 s) + `interstitial_first_show_delay_seconds`, `interstitial_max_per_session` |
| 6 | Remote Config for **all** ads | Only `ads_enabled`, `app_open_enabled`, `interstitial_exit_interval`; no live updates | 22 keys (per-format kill switches, cadence, caps, retry, app-open age/cooldown, reward unlock) — see `PRODUCTION.md`; real-time config-update listener; fetch on every foreground |
| 7 | Adjust tokens | App token `c33a9frama68`, events `hort3l` (impression), `hlmv45` (ad revenue), `nair7v` (start trial) ✔ — all wired (impression, paid event → `trackAdRevenue`, trial) | unchanged. ⚠️ Same app token as Android — confirm the Adjust app has an **iOS platform** or paste a dedicated iOS token in `AdjustConfigTokens.appToken` |
| 8–9 | AdMob IDs | All 9 IDs match your list in Release (`AdConfig`, `Info.plist`) ✔; Debug uses Google sample units | unchanged |
| 10 | Support e-mail | `hello@theoccess.com` ✔ | unchanged (confirmed correct) |
| 11–12 | Firebase Analytics per sheet | Old custom scheme (`record_started`, `ad_shown`, `paywall_shown`…). **No** `screen_view`/`screen_exit`, `select_content`, `feature_*`, `custom_ads`, `permission_event`, `tutorial_*`, `view_promotion`/`begin_checkout`/`purchase`, `subscription_event`, `app_error`, user properties | Full rewrite to the sheet taxonomy (details in §3) |

## 2. What changed (files)

New
- `ScreenRecPro/Analytics/ScreenTracker.swift` — screen stack + breadcrumbs (`screen_view`, `screen_exit`, `previous_screen`, `previous_action`), SwiftUI `.analyticsScreen()` / `.analyticsToolScreen()` modifiers, network-status monitor.
- `ScreenRecPro/Analytics/PushManager.swift` — FCM + In-App Messaging + notification permission + deep links.

Rewritten
- `Analytics/AppAnalytics.swift` — sheet events; old call-site helpers kept as thin wrappers that emit sheet events.
- `Analytics/RemoteConfigManager.swift` — all ad knobs, real-time updates.
- `Monetization/AdsManager.swift` — RC-driven cadence/cool-down/caps, retry back-off, privacy options, `custom_ads` logging.
- `Monetization/AdViews.swift` — banner/native kill switches, retry back-off, impression/click logging.

Edited
- `App/ScreenRecProApp.swift` (AppDelegate push hooks, foreground RC refresh + consent retry, push prompt), `App/Router.swift` (`feature_start` per tool, `showPaywall(from:)`), `Monetization/Store.swift` (`begin_checkout`/`purchase`/`subscription_event`, user properties), `Monetization/PaywallView.swift` (`view_promotion`, RC reward count), `UI/Home/HomeView.swift`, `EditTabView.swift`, `GalleryViews.swift`, `RecordDialogs.swift`, `UI/Viewer/Viewers.swift`, `UI/Settings/SettingsView.swift`, `UI/Onboarding/OnboardingView.swift`, `Editor/Views/StudioView.swift`, `StudioViewModel.swift`, `Editor/Tools/TrimToolView.swift`, `PhotoEditor/PhotoEditorView.swift`, `Facecam/FacecamRecorderView.swift`, `Brush/BrushCanvasView.swift`, `Recording/RecordingController.swift`, `Recording/PostProcessor.swift`, `Core/AppConfig.swift`.
- `Info.plist` (`FirebaseAutomaticScreenReportingEnabled = NO`, `UIBackgroundModes`, URL scheme), `ScreenRecPro.entitlements` (`aps-environment`), `project.pbxproj` (GMA pinned, 2 new Firebase products, 2 new sources), 8 × `Localizable.strings` (privacy-options / notifications strings), `PRODUCTION.md`.

## 3. Analytics — event flow (iOS, aligned to the sheet)

Cold launch (first run)
```
screen_view(splash_screen, previous=none, entry=cold_launch)
screen_exit(splash_screen, auto)
screen_view(onboarding_screen_1) · tutorial_begin(first_launch_intro)
onboarding_step(1, language_select, viewed)
permission_event(ad_consent, prompt_shown → granted/not_required, popup=consent_form)   ← UMP
permission_event(app_tracking, prompt_shown → granted/denied)                             ← ATT
screen_exit(onboarding_screen_1)
screen_view(onboarding_screen_2) → onboarding_step(2, …) → screen_exit(onboarding_screen_2)  … one panel at a time
tutorial_complete(completed_all_steps|skipped_early, total_time_sec)
screen_exit(onboarding_screen_n)
screen_view(home_dashboard, previous=onboarding_screen_n)
custom_ads(app_open, placement=app_launch, requested → loaded → shown → impression → dismissed)
permission_event(notifications, prompt_shown → granted/denied, trigger=auto_on_launch)
```

Recording funnel
```
select_content(button, btn_new_capture / btn_record_fab / btn_first_prompt_record)
screen_view(record_options_sheet) → select_content(btn_mode_full_screen|region|timed)
screen_view(audio_choice_sheet) → select_content(chip, chip_audio_source, value=mic|internal|…)
permission_event(microphone, prompt_shown → granted/denied/permanently_denied/settings_redirect)
feature_start(screen_recording, source_screen)
feature_step_progress(screen_recording, 1 record_requested → 2 broadcast_picker_shown → 3 recording_started{resolution,fps,audio_mode,orientation})
select_content(btn_pause_recording / btn_resume_recording / btn_stop_recording)
feature_complete(screen_recording, success, duration_sec, data_size_mb, saved_to_device, videos)   ← or failed + app_error(recording_error)
```

Tool funnel (every editor: video_editor, ai_edit, auto_captions, video_merge, video_trim, video_compress, video_to_gif, photo_editor, brush, facecam)
```
select_content(button, btn_<tool>) → [paywall gate: select_content(gate_*) → view_promotion] → screen_view(media_picker_sheet)
feature_start(<feature>) · feature_step_progress(1, file_selected)
screen_view(<tool>_screen) · select_content(tool, tool_<name>) …
select_content(btn_export) · feature_step_progress(2, processing_started)
feature_complete(success, duration_sec, data_size_mb, saved_to_device)   ← or cancelled (closed/discarded) or failed + app_error(export_error)
screen_exit(<tool>_screen, back_pressed | task_abandoned | app_minimized, time_spent_sec, last_action)
screen_view(home_dashboard, entry=back_button) · custom_ads(interstitial, placement=back_to_home, shown|not_ready|skipped_cooldown|skipped_disabled|skipped_session_cap)
```

Subscription
```
view_promotion(pro_paywall_v1, creative_slot=settings_banner|watermark_gate|ai_edit_gate|quality_gate)
screen_view(paywall_screen) · select_content(card, card_plan_pro_yearly…)
begin_checkout(item_id, value, currency) → purchase(transaction_id, …) | subscription_event(checkout_cancelled|payment_failed|pending, billing_error_code)
subscription_event(restored | expired | auto_renew_off | trial_started[rewarded_unlock])
user properties: subscription_tier, is_paying_user
```

Deviations / additions worth knowing
- `custom_ads` carries two extra params beyond the sheet: `ad_unit` (unit id) and `elapsed_ms` — useful for fill/latency debugging; drop them in `AppAnalytics.ad()` if you want a strict match.
- `feature_step_progress(recording_started)` carries `resolution`, `fps`, `audio_mode`, `orientation` as extra params (the sheet only lists 3 params; these replace the old `record_started` data).
- `plan_id` values are `pro_monthly`, `pro_yearly`, `pro_lifetime` (iOS has no weekly plan).
- Android source was not in the zip, so the sequence above follows the sheet's funnel; send the Android `AppAnalytics.kt` to align `item_id` / `step_name` strings 1:1.

## 4. Things you must do outside the code

1. **Firebase Console › Remote Config** — publish the keys in `PRODUCTION.md` (the app ships with the same defaults, so nothing changes until you publish).
2. **Firebase Console › Cloud Messaging** — upload the APNs `.p8` key; **Apple Developer** — enable Push Notifications on the App ID; in Xcode confirm the *Push Notifications* capability shows in Signing & Capabilities.
3. **GA4 Admin › Custom definitions** — register the dimensions/metrics listed in `PRODUCTION.md`, or the new params will not appear in reports.
4. **Adjust** — confirm an iOS platform exists for `c33a9frama68`.
5. **AdMob › Privacy & messaging** — publish GDPR (and US states) messages so the UMP form and the "Privacy options" row have something to show.
6. Open the project on a Mac (Xcode 16+), *File → Packages → Resolve Package Versions* (GMA 13.13.0, Firebase Messaging + InAppMessaging are new), build once. This zip was edited without a compiler; the Swift sources were syntax-checked but not compiled.
