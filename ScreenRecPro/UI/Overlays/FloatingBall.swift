import SwiftUI

/// In-app floating ball (iOS stand-in for Android's overlay ball).
///
/// * Drag anywhere; on release it snaps to the nearest screen edge and the
///   position is remembered.
/// * Tap to expand a menu: Record / Stop, Screenshot, Brush, Facecam.
/// * While dragging, a "drop here to hide" zone appears at the bottom centre;
///   dropping the ball on it turns the floating ball off.
struct FloatingBall: View {
    let onRecord: () -> Void
    let onScreenshot: () -> Void
    let onBrush: () -> Void
    let onFacecam: () -> Void
    let onDiscard: () -> Void

    @ObservedObject private var rec = RecordingController.shared
    @ObservedObject private var prefs = Prefs.shared

    @State private var position: CGPoint = .zero      // centre, in points
    @State private var dragStart: CGPoint?
    @State private var dragging = false
    @State private var overDiscard = false
    @State private var expanded = false
    @State private var sized = false

    private let ballSize: CGFloat = 56
    private let discardSize: CGFloat = 72
    private let edgeInset: CGFloat = 10

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if expanded {
                    // Tap anywhere else to collapse the menu.
                    Color.black.opacity(0.001)
                        .onTapGesture { withAnimation { expanded = false } }
                }
                if dragging { discardZone(in: geo.size) }
                if expanded { menu(in: geo.size) }
                ball
                    .position(position)
                    .gesture(dragGesture(in: geo.size))
                    .onTapGesture {
                        SoundFx.tick()
                        AppAnalytics.tap("btn_floating_ball", value: expanded ? "collapse" : "expand")
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { expanded.toggle() }
                    }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { place(in: geo.size) }
            .onChange(of: geo.size) { place(in: $0) }
        }
        .ignoresSafeArea(edges: .bottom)
        .accessibilityLabel(L("ios_tool_floating_ball"))
    }

    // MARK: - Pieces

    private var ball: some View {
        ZStack {
            Circle()
                .fill(Brand.gradient)
                .frame(width: ballSize, height: ballSize)
                .shadow(color: Brand.primary.opacity(0.45), radius: 10, y: 4)
            if rec.isBusy {
                Text(Format.duration(Int64(rec.elapsed * 1000)))
                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
            } else {
                Image(systemName: expanded ? "xmark" : "record.circle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .scaleEffect(overDiscard ? 0.75 : dragging ? 1.08 : 1)
        .opacity(overDiscard ? 0.6 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: overDiscard)
    }

    private func discardZone(in size: CGSize) -> some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(overDiscard ? Brand.record : Color.black.opacity(0.55))
                    .frame(width: discardSize, height: discardSize)
                Image(systemName: "xmark")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
            }
            .scaleEffect(overDiscard ? 1.15 : 1)
            Text(L("ios_floating_ball_drop_to_hide"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color.black.opacity(0.55), in: Capsule())
        }
        .position(discardCenter(in: size).applying(.init(translationX: 0, y: 18)))
        .transition(.opacity.combined(with: .scale))
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: overDiscard)
    }

    private func menu(in size: CGSize) -> some View {
        let onLeft = position.x < size.width / 2
        let items: [(String, String, String, () -> Void)] = [
            (rec.isBusy ? "stop.fill" : "record.circle.fill",
             rec.isBusy ? L("stop_recording") : L("action_record"), "fb_record", onRecord),
            ("camera.viewfinder", L("action_screenshot"), "fb_screenshot", onScreenshot),
            ("scribble.variable", L("tool_brush"), "fb_brush", onBrush),
            ("person.crop.rectangle", L("tool_facecam"), "fb_facecam", onFacecam)
        ]
        return HStack(spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Button {
                    SoundFx.tick()
                    AppAnalytics.tap("btn_\(item.2)", feature: AppAnalytics.Feature.navigation)
                    withAnimation { expanded = false }
                    item.3()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.0)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(item.2 == "fb_record" && rec.isBusy ? Brand.record : Brand.primary)
                            .frame(width: 44, height: 40)
                        Text(item.1)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(Brand.text)
                            .lineLimit(1)
                    }
                    .frame(width: 58)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Brand.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .position(x: menuX(onLeft: onLeft, in: size), y: position.y)
        .transition(.scale(scale: 0.6, anchor: onLeft ? .leading : .trailing).combined(with: .opacity))
    }

    private func menuX(onLeft: Bool, in size: CGSize) -> CGFloat {
        let menuWidth: CGFloat = 4 * 58 + 3 * 6 + 16
        let gap: CGFloat = 8
        if onLeft {
            return min(size.width - menuWidth / 2 - 8, position.x + ballSize / 2 + gap + menuWidth / 2)
        }
        return max(menuWidth / 2 + 8, position.x - ballSize / 2 - gap - menuWidth / 2)
    }

    // MARK: - Layout

    private func discardCenter(in size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2, y: size.height - 120)
    }

    private func place(in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let n = prefs.floatingBallPosition
        position = clamp(CGPoint(x: n.x * size.width, y: n.y * size.height), in: size)
        sized = true
    }

    private func clamp(_ p: CGPoint, in size: CGSize) -> CGPoint {
        let half = ballSize / 2
        return CGPoint(x: min(max(p.x, half + edgeInset), size.width - half - edgeInset),
                       y: min(max(p.y, half + 60), size.height - half - 90))
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { g in
                if dragStart == nil {
                    dragStart = position
                    withAnimation(.easeOut(duration: 0.15)) { dragging = true; expanded = false }
                }
                guard let start = dragStart else { return }
                position = CGPoint(x: start.x + g.translation.width, y: start.y + g.translation.height)
                let d = discardCenter(in: size)
                overDiscard = hypot(position.x - d.x, position.y - d.y) < discardSize
            }
            .onEnded { _ in
                dragStart = nil
                if overDiscard {
                    SoundFx.dismiss()
                    AppAnalytics.toggle("toggle_floating_ball", on: false)
                    withAnimation(.easeIn(duration: 0.15)) { dragging = false; overDiscard = false }
                    onDiscard()
                    return
                }
                // Snap to the nearest horizontal edge.
                let snapX: CGFloat = position.x < size.width / 2 ? ballSize / 2 + edgeInset
                    : size.width - ballSize / 2 - edgeInset
                let target = clamp(CGPoint(x: snapX, y: position.y), in: size)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                    position = target
                    dragging = false
                }
                prefs.floatingBallPosition = CGPoint(x: target.x / size.width, y: target.y / size.height)
            }
    }
}
