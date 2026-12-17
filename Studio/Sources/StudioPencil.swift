import SwiftUI

// LOCAL (PadSlice): Apple Pencil squeeze and double-tap on the Prepare canvas.
// Both follow the choice in iPad Settings > Apple Pencil, as Apple asks:
// "Show palette" opens a ring of the toolbar's tools under the Pencil tip,
// "Switch to previous tool" flips between the current and last canvas tool,
// "Switch to eraser" flips Paint between painting and Erase. Anything else does nothing.

struct StudioPencilActions: ViewModifier {
    /// Prepare with objects and nothing modal open.
    let enabled: Bool
    /// The Prepare toolbar's items (same tools, reasons and actions).
    let items: [StudioCanvasToolItem]
    /// Undo's title, or nil when there's nothing to undo.
    let undoTitle: String?
    let undo: () -> Void
    /// The canvas tool that's on now, and how to switch to another (.select turns tools off).
    let mode: StudioCanvasMode
    let goTo: (StudioCanvasMode) -> Void
    /// Paint's eraser flip; nil outside Paint.
    let toggleEraser: (() -> Void)?

    @Environment(\.preferredPencilSqueezeAction) private var squeezeAction
    @Environment(\.preferredPencilDoubleTapAction) private var doubleTapAction
    @State private var palette: CGPoint?
    @State private var canvasSize: CGSize = .zero
    @State private var opened = 0
    @State private var previousMode: StudioCanvasMode = .select

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = $0 }
            .overlay {
                if let center = palette, enabled {
                    ZStack {
                        // A tap anywhere else closes the palette.
                        Color.black.opacity(0.001)
                            .contentShape(Rectangle())
                            .onTapGesture { close() }
                            .accessibilityHidden(true)
                        StudioPencilPalette(items: paletteItems, close: close)
                            .position(Self.clamped(center, in: canvasSize, radius: StudioPencilPalette.outerRadius))
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: palette)
            .sensoryFeedback(.impact(weight: .light), trigger: opened)
            .onPencilSqueeze { phase in
                guard case .ended(let value) = phase else { return }
                perform(squeezeAction, at: value.hoverPose?.location, gesture: "squeeze")
            }
            .onPencilDoubleTap { value in
                perform(doubleTapAction, at: value.hoverPose?.location, gesture: "doubleTap")
            }
            .onChange(of: enabled) { _, now in if !now { palette = nil } }
            .onChange(of: mode) { old, _ in previousMode = old }
    }

    private func perform(_ action: PencilPreferredAction, at location: CGPoint?, gesture: String) {
        StudioDiag.trace("pencil", "\(gesture) action=\(String(describing: action)) enabled=\(enabled) hover=\(location.map { "\(Int($0.x)),\(Int($0.y))" } ?? "none")")
        guard enabled else { return }
        if palette != nil { close(); return }
        switch action {
        case .showContextualPalette:
            palette = location ?? CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            opened += 1
        case .switchPrevious:
            if previousMode != mode { goTo(previousMode) }
        case .switchEraser:
            toggleEraser?()
        default:
            break
        }
    }

    private func close() { palette = nil }

    /// Undo first, then every toolbar tool a tap can run (not the Add menu).
    private var paletteItems: [StudioPencilPalette.Item] {
        var result = [StudioPencilPalette.Item(id: "pencil.undo", title: undoTitle ?? "Undo", symbol: "arrow.uturn.backward",
                                               active: false, reason: undoTitle == nil ? "Nothing to undo" : nil, run: undo)]
        for item in items {
            switch item.kind {
            case .action(let run), .split(let run, _):
                result.append(.init(id: "pencil." + item.id, title: item.title, symbol: item.symbol,
                                    active: item.active, reason: item.reason, run: run))
            case .menu:
                continue
            }
        }
        return result
    }

    /// Keeps the whole ring on the canvas.
    static func clamped(_ point: CGPoint, in size: CGSize, radius: CGFloat) -> CGPoint {
        guard size.width > radius * 2, size.height > radius * 2 else { return CGPoint(x: size.width / 2, y: size.height / 2) }
        return CGPoint(x: min(max(point.x, radius), size.width - radius), y: min(max(point.y, radius), size.height - radius))
    }
}

/// A ring of round tool buttons around the Pencil tip. Hover one for its name.
struct StudioPencilPalette: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let active: Bool
        let reason: String?
        let run: () -> Void
    }
    let items: [Item]
    let close: () -> Void

    static let button: CGFloat = 52
    static let ringRadius: CGFloat = 118
    static var outerRadius: CGFloat { ringRadius + button / 2 + 8 }

    var body: some View {
        let count = max(items.count, 1)
        ZStack {
            Circle()
                .fill(StudioColor.raised.opacity(0.35))
                .frame(width: Self.outerRadius * 2, height: Self.outerRadius * 2)
                .allowsHitTesting(false)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(StudioColor.textSecondary)
                    .frame(width: 40, height: 40)
                    .studioChrome(radius: 20)
            }
            .buttonStyle(.plain)
            .studioIconButton("Close palette", symbol: "xmark")
            .accessibilityIdentifier("pencil.palette.close")
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                // Undo at the top, the rest clockwise in toolbar order.
                let angle = -Double.pi / 2 + Double(index) * 2 * .pi / Double(count)
                button(item)
                    .offset(x: Self.ringRadius * cos(angle), y: Self.ringRadius * sin(angle))
            }
        }
        .frame(width: Self.outerRadius * 2, height: Self.outerRadius * 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tool palette")
        .accessibilityIdentifier("pencil.palette")
    }

    private func button(_ item: Item) -> some View {
        let disabled = item.reason != nil
        let color: Color = disabled ? StudioColor.textDisabled : (item.active ? StudioColor.segmentSelectedText : StudioColor.textPrimary)
        return Button {
            item.run(); close()
        } label: {
            Image(systemName: item.symbol)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(color)
                .frame(width: Self.button, height: Self.button)
                .background {
                    if item.active { Circle().fill(StudioColor.segmentSelected) }
                }
                .studioChrome(radius: Self.button / 2)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .studioIconButton(item.title, symbol: item.symbol)
        .accessibilityAddTraits(item.active ? .isSelected : [])
        .accessibilityIdentifier(item.id)
        .studioDisabledReason(item.reason, name: item.title)
    }
}

/// LOCAL (PadSlice): Settings > Apple Pencil (iPad).
struct StudioPencilSettingsSection: View {
    @AppStorage("pencil.barrelRoll") private var barrelRoll = true
    var body: some View {
        Section {
            Toggle(isOn: $barrelRoll) {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Rotate with barrel roll")
                        Text("Apple Pencil Pro: hover over Prepare with a part selected and roll the Pencil to spin it. Pause to apply.")
                            .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                    }
                } icon: { Image(systemName: "pencil.and.outline") }
            }
            .accessibilityIdentifier("app.settings.pencil.barrelRoll")
        } header: { StudioFormHeader("Apple Pencil") }
    }
}

/// LOCAL (PadSlice): Settings > Files (iPad and iPhone).
struct StudioFilesSettingsSection: View {
    @AppStorage("storage.autoLoadPreviews") private var autoLoad = false
    @ObservedObject private var store = StudioStorageStore.shared
    @State private var keptBytes: Int64 = 0
    @State private var confirmRemove = false
    var body: some View {
        Section {
            Toggle(isOn: $autoLoad) {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Load previews automatically")
                        Text("Files downloads each file without a preview once, saves its picture, then deletes the copy. Stops when you open a file or print.")
                            .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                    }
                } icon: { Image(systemName: "photo.on.rectangle") }
            }
            .accessibilityIdentifier("app.settings.files.autoPreviews")
            // Files kept with "Keep on this device" in a file's details.
            if !store.keptKeys.isEmpty {
                LabeledContent {
                    Button("Remove all", role: .destructive) { confirmRemove = true }
                        .accessibilityIdentifier("app.settings.files.removeKept")
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.keptKeys.count == 1 ? "1 file kept on this device" : "\(store.keptKeys.count) files kept on this device")
                            Text(ByteCountFormatter.string(fromByteCount: keptBytes, countStyle: .file))
                                .font(.subheadline).foregroundStyle(StudioColor.textSecondary)
                        }
                    } icon: { Image(systemName: "arrow.down.circle") }
                }
                .task(id: store.keptKeys) { keptBytes = await Task.detached { StudioStorageKeptFiles.size() }.value }
                .confirmationDialog("Remove all kept files?", isPresented: $confirmRemove, titleVisibility: .visible) {
                    Button("Remove all", role: .destructive) { store.removeAllKept() }
                } message: {
                    Text("They stay on the printer. Opening one downloads it again.")
                }
            }
        } header: { StudioFormHeader("Files") }
    }
}
