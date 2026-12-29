import SwiftUI
import UIKit

/// Brush as a floating overlay (Android `BrushService` look): a transparent
/// drawing layer over the app's own screens plus the draggable 2×5 toolbar
/// pill, colour palette, undo / clear and a one-tap screenshot of the screen
/// with the drawing on it. Shown from Home while `brushActive` is true.
struct BrushOverlay: View {
    let onClose: () -> Void

    @StateObject private var model = BrushCanvasModel()
    @ObservedObject private var rec = RecordingController.shared
    @State private var showPalette = false
    @State private var panelOffset = CGSize(width: 0, height: 0)
    @State private var panelDrag: CGSize = .zero
    @State private var panelPlaced = false
    @State private var flash = false
    @State private var notice: String?

    private let selectedOrange = Color(hex: 0xFF6A2B)

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                drawingLayer(size: geo.size)
                toolbar(in: geo.size).opacity(capturing || rec.capturingScreen ? 0 : 1)
                if flash { Color.white.ignoresSafeArea().transition(.opacity) }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear {
                if !panelPlaced {
                    panelOffset = CGSize(width: geo.size.width - 300, height: geo.size.height * 0.45)
                    panelPlaced = true
                }
            }
        }
        .ignoresSafeArea()
        .toast($notice)
        .analyticsToolScreen(AppAnalytics.Screen.brush, screenClass: "BrushOverlay",
                             feature: AppAnalytics.Feature.brush, entry: "home_card")
    }

    // MARK: - Drawing layer

    private func drawingLayer(size: CGSize) -> some View {
        ZStack {
            Canvas { ctx, canvasSize in
                ctx.withCGContext { cg in
                    for s in model.strokes { s.draw(in: cg, size: canvasSize) }
                    model.live?.draw(in: cg, size: canvasSize)
                }
            }
            .allowsHitTesting(false)
            Color.white.opacity(0.001)
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let n = CGPoint(x: g.location.x / size.width, y: g.location.y / size.height)
                        if model.live == nil { model.begin(at: n) } else { model.move(to: n) }
                    }
                    .onEnded { _ in model.end() })
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Toolbar pill

    private func toolbar(in size: CGSize) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    toolButton(.pen)
                    toolButton(.marker)
                    toolButton(.rect)
                    toolButton(.oval)
                    toolButton(.arrow)
                }
                HStack(spacing: 0) {
                    iconButton("square.fill", L("brush_tool_fill"), model.fill) { model.fill.toggle() }
                    iconButton("camera.viewfinder", L("action_screenshot"), false) { captureScreen(size: size) }
                    iconButton("paintpalette.fill", L("brush_tool_color"), showPalette) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { showPalette.toggle() }
                    }
                    toolButton(.eraser)
                    iconButton("arrow.uturn.backward", L("undo"), false, enabled: !model.strokes.isEmpty) { model.undo() }
                        .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in model.clear() })
                }
                if showPalette { paletteBlock }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(Color(hex: 0x121216).opacity(0.94), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(alignment: .topLeading) {
                // Current colour dot, like the reference toolbar.
                Circle().fill(Color(UIColor(argb: model.color)))
                    .frame(width: 8, height: 8)
                    .offset(x: 40, y: 6)
            }
            .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
            .gesture(DragGesture(minimumDistance: 6)
                .onChanged { panelDrag = $0.translation }
                .onEnded { g in
                    panelOffset.width = min(max(0, panelOffset.width + g.translation.width), size.width - 240)
                    panelOffset.height = min(max(40, panelOffset.height + g.translation.height), size.height - 140)
                    panelDrag = .zero
                })

            Button {
                SoundFx.tick()
                AppAnalytics.tap("btn_close", feature: AppAnalytics.Feature.brush)
                if model.strokes.isEmpty {
                    AppAnalytics.featureComplete(AppAnalytics.Feature.brush, status: "cancelled", errorReason: "closed_without_drawing")
                }
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            .buttonStyle(.plain)
            .offset(y: -10)
        }
        .offset(x: panelOffset.width + panelDrag.width, y: panelOffset.height + panelDrag.height)
    }

    private var paletteBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ForEach(Brand.brushSwatches, id: \.self) { c in
                    Circle().fill(Color(UIColor(argb: c))).frame(width: 24, height: 24)
                        .overlay(Circle().stroke(
                            model.color == c ? selectedOrange : Color.white.opacity(0.35),
                            lineWidth: model.color == c ? 3 : 1
                        ))
                        .onTapGesture { model.color = c }
                }
            }
            HStack {
                Text(L("brush_size")).font(.caption2.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
                Slider(value: $model.width, in: 0.004...0.04).tint(selectedOrange)
                Circle().fill(Color(UIColor(argb: model.color)))
                    .frame(width: max(5, model.width * 450), height: max(5, model.width * 450))
                    .frame(width: 22, height: 22)
            }
        }
        .padding(.top, 6)
        .padding(.horizontal, 4)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func toolButton(_ tool: BrushTool) -> some View {
        iconButton(tool.icon, L(tool.labelKey), model.tool == tool,
                   danger: tool == .eraser && model.tool == .eraser) { model.tool = tool }
    }

    private func iconButton(_ system: String, _ label: String, _ selected: Bool,
                            danger: Bool = false, enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: { SoundFx.tick(); action() }) {
            Image(systemName: system)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(!enabled ? Color.white.opacity(0.3) : danger ? Brand.record : selected ? selectedOrange : .white)
                .frame(width: 42, height: 38)
                .background(selected ? Color.white.opacity(0.14) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - Screenshot of the screen + drawing

    @State private var capturing = false

    private func captureScreen(size: CGSize) {
        AppAnalytics.tap("btn_brush_screenshot", feature: AppAnalytics.Feature.brush)
        guard !capturing, let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        // Hide the toolbar for one frame, then snapshot the window: the app's
        // screen plus the drawing, without the pill.
        capturing = true
        onMain(after: 0.06) {
            let bounds = window.bounds
            let format = UIGraphicsImageRendererFormat()
            format.scale = UIScreen.main.scale
            let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
                window.drawHierarchy(in: bounds, afterScreenUpdates: true)
            }
            capturing = false
            withAnimation(.easeOut(duration: 0.08)) { flash = true }
            onMain(after: 0.12) { withAnimation(.easeIn(duration: 0.2)) { flash = false } }
            SoundFx.shutter()
            AppAnalytics.featureStep(AppAnalytics.Feature.brush, step: 2, name: "processing_started")
            saveCapture(image)
        }
    }

    private func saveCapture(_ image: UIImage) {
        Task {
            if let saved = await MediaLibrary.shared.addImage(image, prefix: "Brush") {
                Engagement.shared.onEditCompleted()
                AppAnalytics.featureComplete(AppAnalytics.Feature.brush, status: "success",
                                             dataSizeMb: Double(AppAnalytics.fileSizeKb(saved)) / 1024,
                                             outputAction: "saved_to_device", dataTypes: "photos_videos")
                notice = L("screenshot_saved_title")
            } else {
                notice = L("export_failed")
                AppAnalytics.exportFailed(editor: "brush", reason: "library_add_failed")
            }
        }
    }
}
