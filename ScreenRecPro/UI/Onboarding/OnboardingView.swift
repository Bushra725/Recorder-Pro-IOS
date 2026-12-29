import SwiftUI

/// Port of Android's OnboardingScreen: a four-page carousel with the language
/// picker on page one. Android asks for the notification permission on the last
/// page (its control bar is a notification); iOS's equivalent — Live Activity
/// controls — needs no permission, so the last page explains them instead.
///
/// One panel is on screen at a time. TabView's page style instantiates every
/// child at once, which fired every `onboarding_step` together and skipped the
/// per-page `screen_view` / `screen_exit` pair.
struct OnboardingView: View {
    let onDone: () -> Void

    @State private var page = 0
    @State private var showLanguages = false
    @State private var pageEnteredAt = Date()
    @State private var startedAt = Date()
    @State private var visibleStep = 0
    @State private var leaveAction = "next_clicked"
    @ObservedObject private var localizer = Localizer.shared

    /// `onboarding_step.step_name` per panel (sheet vocabulary).
    private let stepNames = ["language_select", "feature_intro_1", "feature_intro_2", "feature_intro_3"]

    private struct Page {
        let icon: String
        let titleKey: String
        let bodyKey: String
    }

    private let pages = [
        Page(icon: "record.circle", titleKey: "ob1_title", bodyKey: "ob1_body"),
        Page(icon: "waveform", titleKey: "ob2_title", bodyKey: "ios_ob2_body"),
        Page(icon: "dot.radiowaves.left.and.right", titleKey: "ob3_title", bodyKey: "ios_ob3_body"),
        Page(icon: "wand.and.stars", titleKey: "ob4_title", bodyKey: "ob4_body")
    ]

    var body: some View {
        ZStack {
            Brand.background.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    if page == 0 {
                        Button { AppAnalytics.tap("btn_onboarding_language"); showLanguages = true } label: {
                            Label(localizer.current.nativeName, systemImage: "globe")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    Spacer()
                    if page < pages.count - 1 {
                        Button(L("skip")) {
                            AppAnalytics.tap("btn_skip", value: "\(page + 1)")
                            finish(skipped: true, action: "skipped")
                        }
                            .foregroundStyle(Brand.textMuted)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .frame(height: 44)

                pageView(pages[page])
                    .id(page)
                    .transition(.asymmetric(insertion: .move(edge: .trailing),
                                            removal: .move(edge: .leading)))
                    .gesture(
                        DragGesture(minimumDistance: 40)
                            .onEnded { value in
                                if value.translation.width < -50, page < pages.count - 1 {
                                    go(to: page + 1, action: "swiped")
                                } else if value.translation.width > 50, page > 0 {
                                    go(to: page - 1, action: "swiped")
                                }
                            }
                    )

                HStack(spacing: 8) {
                    ForEach(pages.indices, id: \.self) { i in
                        Capsule()
                            .fill(i == page ? Brand.primary : Brand.outline)
                            .frame(width: i == page ? 22 : 8, height: 8)
                    }
                }
                .animation(.spring(), value: page)
                .padding(.bottom, 20)

                Button(page == pages.count - 1 ? L("get_started") : L("next")) {
                    SoundFx.tick()
                    if page < pages.count - 1 {
                        AppAnalytics.tap("btn_next", value: "\(page + 1)")
                        go(to: page + 1, action: "next_clicked")
                    } else {
                        AppAnalytics.tap("btn_get_started")
                        finish(skipped: false, action: "next_clicked")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .sheet(isPresented: $showLanguages) {
            LanguagePicker()
                .analyticsScreen(AppAnalytics.Screen.language, screenClass: "LanguagePicker", entry: "onboarding")
        }
        .onAppear {
            guard visibleStep == 0 else { return }
            startedAt = Date()
            showStep(0, entry: "cold_launch", beginsTutorial: true)
            // Window is on screen; allow any pending In-App Message to render.
            PushManager.shared.applicationDidBecomeActive()
        }
        .onDisappear {
            // finish() already closed the last panel; this only covers a
            // system teardown that skips Get Started / Skip.
            if visibleStep != 0 { leaveVisibleStep(action: "skipped") }
        }
    }

    private func pageView(_ p: Page) -> some View {
        VStack(spacing: 24) {
            Spacer()
            ZStack {
                Circle().fill(Brand.gradient).frame(width: 180, height: 180)
                    .shadow(color: Brand.primary.opacity(0.35), radius: 24, y: 12)
                Image(systemName: p.icon)
                    .font(.system(size: 76, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text(L(p.titleKey))
                .font(.title.bold())
                .multilineTextAlignment(.center)
                .foregroundStyle(Brand.text)
            Text(L(p.bodyKey))
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(Brand.textMuted)
                .padding(.horizontal, 28)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private func go(to newPage: Int, action: String) {
        guard newPage != page, pages.indices.contains(newPage) else { return }
        leaveAction = action
        withAnimation(.easeInOut) { page = newPage }
        showStep(newPage, entry: "auto", beginsTutorial: false)
    }

    /// First panel:
    /// tutorial_begin → onboarding_step(viewed) → screen_view → permissions
    /// Later panels:
    /// onboarding_step(leave) → screen_exit(previous) → onboarding_step(viewed) → screen_view
    /// Splash has already logged screen_view / screen_exit before this view appears.
    private func showStep(_ index: Int, entry: String, beginsTutorial: Bool) {
        let step = index + 1
        let screen = AppAnalytics.Screen.onboardingPage(step)
        if visibleStep != 0, visibleStep != step {
            let spent = Int(Date().timeIntervalSince(pageEnteredAt))
            AppAnalytics.onboardingStep(step: visibleStep, name: stepNames[visibleStep - 1],
                                        action: leaveAction, timeSpentSec: spent)
            ScreenTracker.shared.exit(AppAnalytics.Screen.onboardingPage(visibleStep), exitType: "auto")
        }
        visibleStep = step
        pageEnteredAt = Date()
        if beginsTutorial {
            AppAnalytics.tutorialBegin(type: "first_launch_intro", screen: screen)
        }
        AppAnalytics.onboardingStep(step: step, name: stepNames[index], action: "viewed", timeSpentSec: 0)
        ScreenTracker.shared.enter(screen,
                                   screenClass: "Onboarding.\(stepNames[index])",
                                   feature: AppAnalytics.Feature.navigation,
                                   entryMethod: entry)
        if beginsTutorial {
            // Consent / ATT after this panel's screen_view, so permission_event
            // carries screen_name = onboarding_screen_1.
            AdsManager.shared.markLaunchScreensReady()
        }
    }

    private func leaveVisibleStep(action: String) {
        guard visibleStep != 0 else { return }
        let spent = Int(Date().timeIntervalSince(pageEnteredAt))
        AppAnalytics.onboardingStep(step: visibleStep, name: stepNames[visibleStep - 1],
                                    action: action, timeSpentSec: spent)
        ScreenTracker.shared.exit(AppAnalytics.Screen.onboardingPage(visibleStep), exitType: "auto")
        visibleStep = 0
    }

    private func finish(skipped: Bool = false, action: String) {
        let lastScreen = visibleStep == 0 ? AppAnalytics.Screen.onboarding : AppAnalytics.Screen.onboardingPage(visibleStep)
        leaveVisibleStep(action: action)
        AppAnalytics.tutorialComplete(type: skipped ? "skipped_early" : "completed_all_steps",
                                      totalSec: Int(Date().timeIntervalSince(startedAt)),
                                      screen: lastScreen)
        Prefs.shared.onboardingDone = true
        onDone()
    }
}

/// Language list: system default + the eight shipped languages.
struct LanguagePicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var localizer = Localizer.shared

    var body: some View {
        NavigationStack {
            List {
                row(tag: Localizer.systemTag,
                    title: L("system_default"),
                    subtitle: L("language_following_device", deviceLanguageName))
                ForEach(Localizer.supported) { lang in
                    row(tag: lang.tag, title: lang.nativeName, subtitle: nil)
                }
            }
            .navigationTitle(L("language"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("close")) { dismiss() } }
            }
        }
    }

    private var deviceLanguageName: String {
        let preferred = Bundle.main.preferredLocalizations.first ?? "en"
        return Localizer.supported.first { $0.lproj == preferred }?.nativeName ?? "English"
    }

    private func row(tag: String, title: String, subtitle: String?) -> some View {
        Button {
            SoundFx.tick()
            localizer.set(tag)
            AppAnalytics.languageChanged(tag)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Brand.text)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(Brand.textMuted) }
                }
                Spacer()
                if localizer.tag == tag {
                    Image(systemName: "checkmark").foregroundStyle(Brand.primary)
                }
            }
        }
    }
}
