import PhotosUI
import SwiftUI
import UIKit

/// In-app Brush — the iOS stand-in for Android `BrushService`.
///
/// Android floats a 2×5 toolbar over other apps. iOS cannot, so this screen is
/// a full-screen draw canvas with the **same tool panel** (Pen → Arrow /
/// Fill → Undo), colour palette, and undo / clear behaviour.
struct BrushCanvasView: View {
    @StateObject private var model = BrushCanvasModel()
    @State private var panelVisible = true
    @State private var showPalette = false
    @State private var panelOffset = CGSize(width: 16, height: 120)
    @State private var panelDrag: CGSize = .zero
    @State private var notice: String?
    @State private var showSaved = false
    @State private var pickBackground = false
    @State private var photoItem: PhotosPickerItem?

    private let selectedOrange = Color(hex: 0xFF6A2B)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            canvas
            if panelVisible { floatingPanel }
            floatingBall
            topChrome
        }
        .statusBarHidden(true)
        .analyticsToolScreen(AppAnalytics.Screen.brush, screenClass: "BrushCanvasView", feature: AppAnalytics.Feature.brush)
        .toast($notice)
        .alert(L("trim_saved_title"), isPresented: $showSaved) {
            Button(L("done"), role: .cancel) { AppAnalytics.tap("btn_saved_done") }
        } message: { Text(L("ios_export_saved_body")) }
        .analyticsPresented(AppAnalytics.Screen.exportSaved, screenClass: "ExportSavedAlert",
                            isPresented: showSaved, feature: AppAnalytics.Feature.brush)
        .photosPicker(isPresented: $pickBackground, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { item in
            guard let item else { return }
            Task { await loadBackground(item) }
        }
    }

    private var topChrome: some View {
        VStack {
            HStack {
                Button {
                    AppAnalytics.tap("btn_close")
                    if !savedOnce { AppAnalytics.featureComplete(AppAnalytics.Feature.brush, status: "cancelled", errorReason: "closed_without_export") }
                    Router.shared.closeFeature()
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.45), in: Circle())
                }
                Spacer()
                Button(action: saveCanvas) {
                    Text(L("save"))
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Brand.primary, in: Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            Spacer()
        }
    }

    // MARK: - Canvas

    private var canvas: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                if let bg = model.background {
                    Image(uiImage: bg)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)
                } else {
                    Color(white: 0.08)
                }
                Canvas { ctx, canvasSize in
                    ctx.withCGContext { cg in
                        for s in model.strokes { s.draw(in: cg, size: canvasSize) }
                        model.live?.draw(in: cg, size: canvasSize)
                    }
                }
                Color.white.opacity(0.001)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            let n = CGPoint(x: g.location.x / size.width, y: g.location.y / size.height)
                            if model.live == nil { model.begin(at: n) } else { model.move(to: n) }
                        }
                        .onEnded { _ in model.end() })
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .ignoresSafeArea()
    }

    // MARK: - Floating ball (tap to show/hide panel, like Android)

    private var floatingBall: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    SoundFx.tick()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        panelVisible.toggle()
                        if !panelVisible { showPalette = false }
                    }
                } label: {
                    Image(systemName: "paintbrush.pointed.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(Brand.gradient, in: Circle())
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
                }
                .padding(.trailing, 18)
                .padding(.bottom, 28)
            }
        }
    }

    // MARK: - 2×5 toolbar (Android overlay_brush_toolbar)

    private var floatingPanel: some View {
        HStack(alignment: .top, spacing: 4) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.white.opacity(0.35))
                .frame(width: 16, height: 46)
                .padding(.top, 18)
                .gesture(DragGesture()
                    .onChanged { panelDrag = $0.translation }
                    .onEnded { g in
                        panelOffset.width += g.translation.width
                        panelOffset.height += g.translation.height
                        panelDrag = .zero
                    })

            VStack(spacing: 4) {
                HStack(spacing: 0) {
                    toolButton(.pen)
                    toolButton(.marker)
                    toolButton(.rect)
                    toolButton(.oval)
                    toolButton(.arrow)
                }
                HStack(spacing: 0) {
                    iconButton("square.fill", L("brush_tool_fill"), model.fill) {
                        model.fill.toggle()
                    }
                    iconButton("camera.viewfinder", L("action_screenshot"), false) {
                        saveCanvas()
                    }
                    iconButton("paintpalette.fill", L("brush_tool_color"), showPalette) {
                        showPalette.toggle()
                    }
                    toolButton(.eraser)
                    iconButton("arrow.uturn.backward", L("undo"), false, enabled: !model.strokes.isEmpty) {
                        model.undo()
                    }
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        model.clear()
                    })
                }
                if showPalette { paletteBlock }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .background(Color(hex: 0x121216).opacity(0.92), in: RoundedRectangle(cornerRadius: 18))

            Button {
                withAnimation { panelVisible = false; showPalette = false }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.18), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .offset(x: panelOffset.width + panelDrag.width, y: panelOffset.height + panelDrag.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .topLeading)))
    }

    private var paletteBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ForEach(Brand.brushSwatches, id: \.self) { c in
                    Circle().fill(Color(UIColor(argb: c))).frame(width: 26, height: 26)
                        .overlay(Circle().stroke(
                            model.color == c ? selectedOrange : Color.white.opacity(0.35),
                            lineWidth: model.color == c ? 3 : 1
                        ))
                        .onTapGesture { model.color = c }
                }
            }
            Text(L("brush_size")).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
            HStack {
                Slider(value: $model.width, in: 0.006...0.045).tint(selectedOrange)
                Circle().fill(Color(UIColor(argb: model.color)))
                    .frame(width: max(6, model.width * 500), height: max(6, model.width * 500))
                    .frame(width: 26, height: 26)
            }
            Button {
                pickBackground = true
            } label: {
                Label(L("ios_choose_from_photos"), systemImage: "photo")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
            }
        }
        .padding(.top, 6)
    }

    private func toolButton(_ tool: BrushTool) -> some View {
        iconButton(tool.icon, L(tool.labelKey), model.tool == tool, danger: tool == .eraser && model.tool == .eraser) {
            model.tool = tool
        }
    }

    private func iconButton(
        _ system: String,
        _ label: String,
        _ selected: Bool,
        danger: Bool = false,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: { SoundFx.tick(); action() }) {
            Image(systemName: system)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(
                    !enabled ? Color.white.opacity(0.3)
                        : danger ? Brand.record
                        : selected ? selectedOrange : Color.white
                )
                .frame(width: 40, height: 40)
                .background(
                    selected ? selectedOrange.opacity(0.2) : Color.clear,
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - Actions

    @State private var savedOnce = false

    private func saveCanvas() {
        AppAnalytics.tap("btn_save", feature: AppAnalytics.Feature.brush)
        guard let image = model.renderImage() else {
            notice = L("export_failed")
            AppAnalytics.exportFailed(editor: "brush", reason: "render_failed")
            return
        }
        let started = Date()
        AppAnalytics.exportStarted(editor: "brush", durationMs: 0, resolution: Int(min(image.size.width, image.size.height)))
        Task {
            if let saved = await MediaLibrary.shared.addImage(image, prefix: "Brush") {
                Engagement.shared.onEditCompleted()
                savedOnce = true
                AppAnalytics.exportCompleted(editor: "brush",
                                             elapsedMs: Int64(Date().timeIntervalSince(started) * 1000),
                                             sizeKb: AppAnalytics.fileSizeKb(saved))
                showSaved = true
            } else {
                notice = L("export_failed")
                AppAnalytics.exportFailed(editor: "brush", reason: "library_add_failed")
            }
        }
    }

    private func loadBackground(_ item: PhotosPickerItem) async {
        if let data = try? await item.loadTransferable(type: Data.self),
           let img = UIImage(data: data) {
            model.background = img
            photoItem = nil
        }
    }
}

// MARK: - Model

@MainActor
final class BrushCanvasModel: ObservableObject {
    @Published var strokes: [Stroke] = []
    @Published var live: Stroke?
    @Published var tool: BrushTool = .pen
    @Published var color: UInt32 = Brand.brushSwatches[2]
    @Published var width: CGFloat = 0.014
    @Published var fill = false
    @Published var background: UIImage?

    func begin(at n: CGPoint) {
        if tool == .eraser { erase(at: n); return }
        live = Stroke(tool: tool, points: [n], colorARGB: color, width: width, fill: fill)
    }

    func move(to n: CGPoint) {
        if tool == .eraser { erase(at: n); return }
        guard var s = live else { return }
        if s.tool.isShape {
            s.points = [s.points[0], n]
        } else if let last = s.points.last, hypot(last.x - n.x, last.y - n.y) > 0.002 {
            s.points.append(n)
        }
        live = s
    }

    func end() {
        if let s = live { strokes.append(s) }
        live = nil
    }

    func undo() { if !strokes.isEmpty { strokes.removeLast() } }
    func clear() { strokes.removeAll(); live = nil }

    private func erase(at n: CGPoint) {
        let radius = max(width, 0.03)
        strokes.removeAll { $0.hit(n, radius: radius) }
    }

    func renderImage() -> UIImage? {
        let size: CGSize
        if let bg = background, bg.size.width > 0 {
            size = bg.size
        } else {
            let bounds = UIScreen.main.bounds
            size = CGSize(width: bounds.width * UIScreen.main.scale,
                          height: bounds.height * UIScreen.main.scale)
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            if let bg = background {
                bg.draw(in: CGRect(origin: .zero, size: size))
            } else {
                UIColor(white: 0.08, alpha: 1).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }
            for s in strokes { s.draw(in: ctx.cgContext, size: size) }
        }
    }
}
