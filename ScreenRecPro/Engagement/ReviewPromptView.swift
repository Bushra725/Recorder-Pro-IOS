import StoreKit
import SwiftUI

/// "Enjoying ScreenRec Pro?" panel shown once, right after the user's first
/// recording is saved (reference-app flow). "Good" routes to the App Store
/// rating prompt; "Not really" opens the feedback e-mail instead, so unhappy
/// users reach support rather than a 1-star review (guideline 5.6.1 friendly:
/// the system prompt is still the only place a rating is given).
struct ReviewPromptView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var prefs = Prefs.shared
    @State private var bounce = false

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(Brand.primary.opacity(0.12)).frame(width: 104, height: 104)
                Text("🤩")
                    .font(.system(size: 58))
                    .scaleEffect(bounce ? 1.08 : 0.94)
                    .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: bounce)
                Image(systemName: "star.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color(hex: 0xF6C445))
                    .offset(x: -46, y: -38)
                Image(systemName: "sparkle")
                    .font(.system(size: 14))
                    .foregroundStyle(Brand.primary)
                    .offset(x: 48, y: -30)
            }
            .padding(.top, 8)

            Text(L("review_title")).font(.title2.bold()).multilineTextAlignment(.center)
            Text(L("review_body", max(1, prefs.totalRecordings)))
                .font(.subheadline)
                .foregroundStyle(Brand.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            VStack(spacing: 10) {
                Button {
                    AppAnalytics.tap("btn_review_good", feature: AppAnalytics.Feature.navigation)
                    prefs.reviewPanelShown = true
                    dismiss()
                    // Let the sheet finish dismissing before the system prompt.
                    onMain(after: 0.55) { requestSystemReview() }
                } label: {
                    Text(L("review_good"))
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Brand.gradient, in: Capsule())
                        .foregroundStyle(.white)
                }
                Button {
                    AppAnalytics.tap("btn_review_not_really", feature: AppAnalytics.Feature.navigation)
                    prefs.reviewPanelShown = true
                    dismiss()
                    onMain(after: 0.55) { Feedback.email() }
                } label: {
                    Text(L("review_not_really"))
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Brand.surfaceHigh, in: Capsule())
                        .foregroundStyle(Brand.text)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .padding(.top, 16)
        .presentationDetents([.height(430)])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(false)
        .onAppear { bounce = true }
        .onDisappear { prefs.reviewPanelShown = true }
        .analyticsScreen("review_prompt_sheet", screenClass: "ReviewPromptView", entry: "auto")
    }

    private func requestSystemReview() {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else { return }
        prefs.reviewRequested = true
        AppAnalytics.ratePromptRequested()
        SKStoreReviewController.requestReview(in: scene)
    }
}
