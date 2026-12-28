import FirebaseCore
import FirebaseCrashlytics
import SwiftUI
import UIKit

/// Turns on Analytics DebugView before `FirebaseApp.configure()`.
/// Scheme arguments only apply when Xcode launches the app; Debug builds also
/// persist the flags so a home-screen launch still shows up in the console.
enum FirebaseDebugView {
    static func prepare() {
        let defaults = UserDefaults.standard
        #if DEBUG
        if !CommandLine.arguments.contains("-FIRDebugEnabled") {
            CommandLine.arguments.append("-FIRDebugEnabled")
        }
        if !CommandLine.arguments.contains("-FIRAnalyticsDebugEnabled") {
            CommandLine.arguments.append("-FIRAnalyticsDebugEnabled")
        }
        defaults.set(true, forKey: "/google/firebase/debug_mode")
        defaults.set(true, forKey: "/google/measurement/debug_mode")
        defaults.synchronize()
        writeMeasurementDebugFlag(true)
        #else
        defaults.removeObject(forKey: "/google/firebase/debug_mode")
        defaults.removeObject(forKey: "/google/measurement/debug_mode")
        defaults.synchronize()
        writeMeasurementDebugFlag(false)
        #endif
    }

    /// GoogleAppMeasurement stores its own copy of the debug bit.
    private static func writeMeasurementDebugFlag(_ enabled: Bool) {
        guard let cls = NSClassFromString("APMUserDefaults") else { return }
        let shared = (cls as AnyObject).perform(NSSelectorFromString("sharedUserDefaults"))?
            .takeUnretainedValue() as? UserDefaults
        shared?.set(enabled, forKey: "/google/measurement/debug_mode")
        shared?.synchronize()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Firebase first (Crashlytics, Analytics, Remote Config, Messaging, In-App Messaging).
        FirebaseDebugView.prepare()
        #if DEBUG
        // Leftover EXT1/EXT2 bisect modes skip heartbeat and in-app Stop, so a
        // capture can end without ever being collected into the gallery.
        AppGroup.defaults.set(0, forKey: SharedKeys.extensionDebugMode)
        #endif
        FirebaseApp.configure()
        Crashlytics.crashlytics().setCrashlyticsCollectionEnabled(true)
        Crashlytics.crashlytics().setCustomValue(AppConfig.version, forKey: "app_version_build")
        AppAnalytics.start()
        #if DEBUG
        AppAnalytics.log("debug_view_ready", ["source": "app_launch"])
        print("[Firebase] DebugView enabled — open Firebase Console › Analytics › DebugView")
        #endif
        RemoteConfigManager.shared.start()
        AdjustTracker.start()
        PushManager.shared.configure(application: application)

        MediaLibrary.purgeTrash()
        Store.shared.start()

        // Launched from a push tap while the app was not running.
        if let push = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
            let link = (push["deep_link"] as? String) ?? (push["link"] as? String)
            Task { @MainActor in PushManager.handleDeepLink(link) }
        }
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushManager.shared.didRegister(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushManager.shared.didFailToRegister(error: error)
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // Silent / data-only pushes (e.g. "refresh remote config").
        PushManager.shared.handleRemoteNotification(userInfo)
        Task { @MainActor in RemoteConfigManager.shared.refreshIfStale() }
        completionHandler(.newData)
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        // Portrait, like every Android activity in the original.
        .portrait
    }
}

@main
struct ScreenRecProApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        // Persist DebugView flags before any Firebase SDK reads UserDefaults.
        FirebaseDebugView.prepare()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Splash → onboarding (first run) → home. Owns theme, language and the
/// foreground hooks (sync with the extension, collect new files, app-open ad).
struct RootView: View {
    enum Stage { case splash, onboarding, main }

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var localizer = Localizer.shared
    @StateObject private var prefs = Prefs.shared
    @State private var stage: Stage = .splash
    @State private var wentToBackground = false

    var body: some View {
        Group {
            switch stage {
            case .splash:
                SplashView { finishSplash() }
            case .onboarding:
                OnboardingView { enterMain(fromOnboarding: true) }
            case .main:
                HomeView()
            }
        }
        .id(localizer.tag)                         // instant language switch
        .environment(\.locale, localizer.locale)
        .environment(\.layoutDirection, localizer.layoutDirection)
        .preferredColorScheme(colorScheme)
        .tint(Brand.primary)
        .buttonStyle(HapticButtonStyle())   // light tap haptic on every button (Settings › Haptics)
        .onAppear { SoundFx.warmUpHaptics() }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                RecordingController.shared.sync()
                PostProcessor.shared.collect()
                MediaLibrary.shared.reload()
                RemoteConfigManager.shared.refreshIfStale()
                PushManager.shared.applicationDidBecomeActive()
                // Consent / ATT may have been interrupted (no network, app
                // backgrounded under the prompt): finish it on the next foreground.
                if stage != .splash { AdsManager.shared.start() }
                if wentToBackground, stage == .main {
                    AdsManager.shared.showAppOpenIfAvailable(placement: "app_resume")
                }
                wentToBackground = false
            case .background:
                wentToBackground = true
            default:
                break
            }
        }
    }

    private var colorScheme: ColorScheme? {
        switch prefs.theme {
        case Prefs.themeLight: return .light
        case Prefs.themeDark: return .dark
        default: return nil
        }
    }

    private func finishSplash() {
        // Splash is fully done before any other screen or permission prompt:
        // screen_view(splash_screen) → screen_exit(splash_screen).
        ScreenTracker.shared.exit(AppAnalytics.Screen.splash, exitType: "auto")
        if !prefs.onboardingDone {
            stage = .onboarding
        } else {
            enterMain(fromOnboarding: false)
        }
    }

    private func enterMain(fromOnboarding: Bool) {
        stage = .main
        if !fromOnboarding {
            // Returning user: wait until home has logged screen_view, then consent.
            onMain(after: 0.05) { AdsManager.shared.markLaunchScreensReady() }
        }
        // The splash already took ~1.4 s; show a ready app-open ad on top of home.
        onMain(after: fromOnboarding ? 0.8 : 1.2) {
            AdsManager.shared.showAppOpenIfAvailable(placement: "app_launch")
        }
        // Notification permission: once, after consent/ATT settled, never over another dialog.
        PushManager.shared.requestAuthorizationIfNeeded(after: RemoteConfigManager.shared.pushPromptDelaySeconds)
    }
}

/// Default button style for the whole app: identical look to `.automatic`,
/// plus the light tap haptic Android's buttons give. Buttons that set their
/// own style (bordered, plain, PrimaryButtonStyle …) are unaffected; menus,
/// alerts and toolbars render their items natively and are also unaffected.
struct HapticButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            SoundFx.tapHaptic()
            configuration.trigger()
        } label: {
            configuration.label
        }
        .buttonStyle(.automatic)
    }
}

/// Port of Android's SplashActivity: a record dot with two expanding rings and
/// the launch chime, while StoreKit and the ad SDK warm up.
struct SplashView: View {
    let onDone: () -> Void
    @State private var pulse = false
    @State private var appear = false

    var body: some View {
        ZStack {
            Brand.gradient.ignoresSafeArea()
            VStack(spacing: 22) {
                ZStack {
                    ForEach(0..<2) { i in
                        Circle()
                            .stroke(Color.white.opacity(0.7), lineWidth: 3)
                            .frame(width: 92, height: 92)
                            .scaleEffect(pulse ? 2.1 : 0.9)
                            .opacity(pulse ? 0 : 0.9)
                            .animation(.easeOut(duration: 1.1).delay(Double(i) * 0.3), value: pulse)
                    }
                    Circle().fill(Color.white).frame(width: 92, height: 92)
                    Circle().fill(Brand.record).frame(width: 40, height: 40)
                }
                .scaleEffect(appear ? 1 : 0.6)
                Text(L("app_name"))
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text(L("splash_tagline"))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .opacity(appear ? 1 : 0)
        }
        .analyticsScreen(AppAnalytics.Screen.splash, screenClass: "SplashView", entry: "cold_launch", exit: { "auto" })
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) { appear = true }
            pulse = true
            SoundFx.launch()
            onMain(after: 1.4) { onDone() }
        }
    }
}
