import Foundation
import Network
import SwiftUI
import UIKit

/// Central breadcrumb tracker for GA4 (`screen_view`, `screen_exit`,
/// `previous_screen`, `previous_action`). One instance, thread-safe, so the
/// ad SDK callbacks and the broadcast-extension drain can read it too.
///
/// Screens form a stack: a full-screen editor on top of the home tab, a sheet
/// on top of the editor. Leaving the top screen logs its `screen_exit` and a
/// fresh `screen_view` (entry_method = back_button) for the one underneath,
/// so GA4 sees the same sequence Android produces with activities/fragments.
final class ScreenTracker: @unchecked Sendable {
    static let shared = ScreenTracker()

    struct Entry {
        let name: String
        let screenClass: String
        let feature: String
        var enteredAt: Date
    }

    private let lock = NSLock()
    private var stack: [Entry] = []
    private var _previousScreen = "none"
    private var _lastAction = "none"
    private var _previousAction = "none"
    private var activeFeature: String?
    private var inBackground = false
    private var observers: [NSObjectProtocol] = []

    private init() {}

    private static let rootScreens: Set<String> = [
        AppAnalytics.Screen.splash,
        AppAnalytics.Screen.homeVideo,
        AppAnalytics.Screen.homePhoto,
        AppAnalytics.Screen.homeEdit,
        AppAnalytics.Screen.settings
    ]

    // MARK: - Lifecycle

    func activate() {
        lock.lock()
        let already = !observers.isEmpty
        lock.unlock()
        guard !already else { return }
        let nc = NotificationCenter.default
        let bg = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appMinimized()
        }
        let fg = nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.appResumed()
        }
        lock.lock()
        observers = [bg, fg]
        lock.unlock()
        NetworkStatus.start()
    }

    // MARK: - Read

    var currentScreen: String {
        lock.lock(); defer { lock.unlock() }
        return stack.last?.name ?? "none"
    }

    var currentFeature: String {
        lock.lock(); defer { lock.unlock() }
        if let f = activeFeature { return f }
        return stack.last?.feature ?? AppAnalytics.Feature.navigation
    }

    var previousScreen: String {
        lock.lock(); defer { lock.unlock() }
        if stack.count >= 2 { return stack[stack.count - 2].name }
        return _previousScreen
    }

    var lastAction: String {
        lock.lock(); defer { lock.unlock() }
        return _lastAction
    }

    var previousAction: String {
        lock.lock(); defer { lock.unlock() }
        return _previousAction
    }

    // MARK: - Write

    /// Logs `screen_view` and pushes the screen.
    func enter(_ name: String, screenClass: String, feature: String, entryMethod: String) {
        var replaced: (Entry, Int, String)?
        lock.lock()
        // SwiftUI can deliver onAppear twice for the same visible screen.
        if stack.last?.name == name {
            lock.unlock()
            return
        }
        // Root swaps (splash → onboarding / home, tab → tab) can deliver the
        // next onAppear before the previous onDisappear.
        if let top = stack.last, top.name != name,
           entryMethod == "cold_launch" || top.name == AppAnalytics.Screen.splash
            || (Self.rootScreens.contains(top.name) && Self.rootScreens.contains(name)) {
            let spent = Int(Date().timeIntervalSince(top.enteredAt))
            replaced = (top, spent, _lastAction)
            stack.removeLast()
            _previousScreen = top.name
        }
        if let i = stack.firstIndex(where: { $0.name == name }) { stack.remove(at: i) }
        let prev = stack.last?.name ?? _previousScreen
        stack.append(Entry(name: name, screenClass: screenClass, feature: feature, enteredAt: Date()))
        _previousAction = _lastAction
        _lastAction = "none"
        lock.unlock()
        if let (top, spent, action) = replaced {
            AppAnalytics.screenExit(name: top.name, exitType: "auto", timeSpentSec: spent, lastAction: action)
        }
        AppAnalytics.screenView(name: name, screenClass: screenClass, previousScreen: prev,
                                entryMethod: entryMethod, feature: feature)
    }

    /// Logs `screen_exit` and pops the screen. If it was the visible one, the
    /// screen underneath gets a `screen_view` with entry_method = back_button.
    func exit(_ name: String, exitType: String = "back_pressed") {
        lock.lock()
        guard let i = stack.firstIndex(where: { $0.name == name }) else { lock.unlock(); return }
        let e = stack.remove(at: i)
        let wasTop = i == stack.count
        _previousScreen = e.name
        let spent = Int(Date().timeIntervalSince(e.enteredAt))
        let action = _lastAction
        var revealed: Entry?
        if wasTop, !inBackground, var top = stack.last {
            top.enteredAt = Date()
            stack[stack.count - 1] = top
            revealed = top
        }
        lock.unlock()
        AppAnalytics.screenExit(name: e.name, exitType: exitType, timeSpentSec: spent, lastAction: action)
        if let r = revealed {
            AppAnalytics.screenView(name: r.name, screenClass: r.screenClass, previousScreen: e.name,
                                    entryMethod: "back_button", feature: r.feature)
        }
    }

    /// Every `select_content` goes through here (breadcrumb for app_error).
    func recordAction(_ id: String) {
        lock.lock()
        if id != _lastAction { _previousAction = _lastAction }
        _lastAction = id
        lock.unlock()
    }

    /// A tool funnel is running: ads / errors fired meanwhile carry its feature.
    func featureStarted(_ feature: String) {
        lock.lock(); activeFeature = feature; lock.unlock()
    }

    func featureFinished(_ feature: String) {
        lock.lock()
        if activeFeature == feature { activeFeature = nil }
        lock.unlock()
    }

    /// `exit_type = task_abandoned` when the visible tool screen is left while
    /// its funnel never reached `feature_complete`.
    func exitTypeForLeaving(_ feature: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return activeFeature == feature ? "task_abandoned" : "back_pressed"
    }

    // MARK: - Background / foreground

    private func appMinimized() {
        lock.lock()
        guard !inBackground, let top = stack.last else { lock.unlock(); return }
        inBackground = true
        let spent = Int(Date().timeIntervalSince(top.enteredAt))
        let action = _lastAction
        lock.unlock()
        AppAnalytics.screenExit(name: top.name, exitType: "app_minimized", timeSpentSec: spent, lastAction: action)
        AppAnalytics.markSessionActive()
    }

    private func appResumed() {
        lock.lock()
        guard inBackground else { lock.unlock(); return }
        inBackground = false
        guard var top = stack.last else { lock.unlock(); return }
        top.enteredAt = Date()
        stack[stack.count - 1] = top
        lock.unlock()
        // Same session if the app was only briefly away; new session after 30 min idle.
        AppAnalytics.resumeOrStartSession()
        AppAnalytics.screenView(name: top.name, screenClass: top.screenClass, previousScreen: top.name,
                                entryMethod: "app_resume", feature: top.feature)
    }
}

// MARK: - SwiftUI

private struct AnalyticsScreenModifier: ViewModifier {
    let name: String
    let screenClass: String
    let feature: String
    let entryMethod: String
    let exitType: () -> String
    /// Runs right after `screen_view` so dependent events (tutorial_begin,
    /// view_promotion …) are always sequenced after the screen_view.
    let onEnter: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .onAppear {
                ScreenTracker.shared.enter(name, screenClass: screenClass, feature: feature, entryMethod: entryMethod)
                onEnter?()
            }
            .onDisappear {
                ScreenTracker.shared.exit(name, exitType: exitType())
            }
    }
}

extension View {
    /// Fires `screen_view` on appear and `screen_exit` on disappear.
    /// - entry: bottom_nav, home_card, back_button, deep_link, menu, sheet, auto
    func analyticsScreen(_ name: String, screenClass: String,
                         feature: String = AppAnalytics.Feature.navigation,
                         entry: String = "home_card",
                         exit: @escaping () -> String = { "back_pressed" },
                         onEnter: (() -> Void)? = nil) -> some View {
        modifier(AnalyticsScreenModifier(name: name, screenClass: screenClass, feature: feature,
                                         entryMethod: entry, exitType: exit, onEnter: onEnter))
    }

    /// Tool screens: exit_type becomes `task_abandoned` when the funnel did not finish.
    func analyticsToolScreen(_ name: String, screenClass: String, feature: String,
                             entry: String = "home_card") -> some View {
        analyticsScreen(name, screenClass: screenClass, feature: feature, entry: entry,
                        exit: { ScreenTracker.shared.exitTypeForLeaving(feature) })
    }

    /// Alerts / dialogs: log `screen_view` while presented and `screen_exit` on dismiss.
    func analyticsPresented(_ name: String, screenClass: String, isPresented: Bool,
                            feature: String = AppAnalytics.Feature.navigation,
                            entry: String = "auto") -> some View {
        background {
            if isPresented {
                Color.clear
                    .analyticsScreen(name, screenClass: screenClass, feature: feature, entry: entry, exit: { "auto" })
            }
        }
    }
}

// MARK: - Network status (app_error.network_status)

enum NetworkStatus {
    private static let monitor = NWPathMonitor()
    private static let lock = NSLock()
    private static var value = "unknown"
    private static var started = false

    static func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        monitor.pathUpdateHandler = { path in
            let v: String
            if path.status != .satisfied { v = "offline" }
            else if path.usesInterfaceType(.wifi) { v = "wifi" }
            else if path.usesInterfaceType(.cellular) { v = "mobile_data" }
            else if path.usesInterfaceType(.wiredEthernet) { v = "ethernet" }
            else { v = "other" }
            lock.lock(); value = v; lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "ga4.network.status"))
    }

    static func current() -> String {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
