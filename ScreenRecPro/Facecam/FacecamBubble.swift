import AVFoundation
import SwiftUI
import UIKit

/// Mini facecam bubble (reference-app style): a live camera preview that floats
/// over the app, draggable, resizable (pinch, or the corner handle), with a
/// flip-camera button and a close button. Because it is on screen, a screen
/// recording made while staying in the app captures it.
struct FacecamBubble: View {
    let onClose: () -> Void

    @StateObject private var camera = FacecamCamera()
    @State private var center: CGPoint = .zero
    @State private var dragStart: CGPoint?
    @State private var diameter: CGFloat = 150
    @State private var pinchStart: CGFloat?
    @State private var placed = false
    @State private var denied = false
    @State private var round = true

    private let minSize: CGFloat = 96
    private let maxSize: CGFloat = 320

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if denied {
                    deniedCard
                        .position(x: geo.size.width / 2, y: geo.size.height * 0.4)
                } else {
                    bubble(in: geo.size)
                        .position(center)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear {
                if !placed {
                    center = CGPoint(x: geo.size.width - diameter / 2 - 16, y: geo.size.height * 0.38)
                    placed = true
                }
            }
        }
        .ignoresSafeArea()
        .task { await startCamera() }
        .onDisappear { camera.stopSession() }
        .analyticsScreen(AppAnalytics.Screen.facecamBubble, screenClass: "FacecamBubble",
                         feature: AppAnalytics.Feature.facecam, entry: "home_card")
    }

    // MARK: - Bubble

    private func bubble(in size: CGSize) -> some View {
        ZStack(alignment: .bottom) {
            Group {
                if camera.ready {
                    CameraPreview(session: camera.session, mirrored: camera.isFront)
                } else {
                    ZStack {
                        Color.black
                        ProgressView().tint(.white)
                    }
                }
            }
            .frame(width: diameter, height: diameter)
            .clipShape(RoundedRectangle(cornerRadius: round ? diameter / 2 : 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: round ? diameter / 2 : 22, style: .continuous)
                    .stroke(Color.white, lineWidth: 3)
            )
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)

            // Controls under the preview.
            HStack(spacing: 10) {
                control("arrow.triangle.2.circlepath.camera") {
                    AppAnalytics.tap("btn_switch_camera", feature: AppAnalytics.Feature.facecam)
                    camera.switchCamera()
                }
                control(round ? "rectangle" : "circle") {
                    AppAnalytics.toggle("toggle_facecam_shape", on: !round)
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { round.toggle() }
                }
                control("arrow.up.left.and.arrow.down.right") {
                    AppAnalytics.tap("btn_facecam_resize", feature: AppAnalytics.Feature.facecam)
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        diameter = diameter >= maxSize - 1 ? minSize : min(maxSize, diameter + 60)
                        clampCenter(in: size)
                    }
                }
                control("xmark", tint: Brand.record) {
                    AppAnalytics.tap("btn_close", feature: AppAnalytics.Feature.facecam)
                    camera.stopSession()
                    onClose()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.55), in: Capsule())
            .offset(y: 24)
        }
        .frame(width: diameter, height: diameter)
        .gesture(dragGesture(in: size))
        .simultaneousGesture(pinchGesture(in: size))
        .onTapGesture(count: 2) {
            AppAnalytics.tap("btn_switch_camera", feature: AppAnalytics.Feature.facecam, value: "double_tap")
            camera.switchCamera()
        }
    }

    private func control(_ system: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: { SoundFx.tick(); action() }) {
            Image(systemName: system)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.plain)
    }

    private var deniedCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "video.slash").font(.title).foregroundStyle(Brand.record)
            Text(L("ios_camera_denied")).font(.subheadline).multilineTextAlignment(.center)
            HStack {
                Button(L("open_settings")) {
                    AppAnalytics.permission(type: "camera", status: "settings_redirect",
                                            feature: AppAnalytics.Feature.facecam, trigger: "rationale_popup",
                                            popup: "settings_redirect_popup")
                    AdsManager.shared.suppressAppOpenBriefly()
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                Button(L("cancel")) { onClose() }.buttonStyle(.bordered)
            }
        }
        .padding(20)
        .frame(maxWidth: 300)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
    }

    // MARK: - Camera

    private func startCamera() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            AppAnalytics.permission(type: "camera", status: "prompt_shown",
                                    feature: AppAnalytics.Feature.facecam, trigger: "feature_click")
        }
        let ok = await camera.startPreview()
        if !ok { denied = true }
    }

    // MARK: - Gestures

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { g in
                if dragStart == nil { dragStart = center }
                guard let start = dragStart else { return }
                center = CGPoint(x: start.x + g.translation.width, y: start.y + g.translation.height)
            }
            .onEnded { _ in
                dragStart = nil
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { clampCenter(in: size) }
            }
    }

    private func pinchGesture(in size: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                if pinchStart == nil { pinchStart = diameter }
                guard let base = pinchStart else { return }
                diameter = min(maxSize, max(minSize, base * scale))
            }
            .onEnded { _ in
                pinchStart = nil
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { clampCenter(in: size) }
            }
    }

    private func clampCenter(in size: CGSize) {
        let half = diameter / 2
        center = CGPoint(x: min(max(center.x, half + 8), size.width - half - 8),
                         y: min(max(center.y, half + 70), size.height - half - 110))
    }
}
