import SwiftUI
import UIKit

// LOCAL (PadSlice): a control's name when Apple Pencil (or a pointer) hovers over it.
// iPadOS draws `.help` tooltips only for a trackpad or mouse, never for Pencil hover,
// so icon-only controls had no way to show their name without tapping them.

extension View {
    /// `.help(text)`, and the same text in a small label while something hovers here.
    /// Empty text shows nothing.
    func studioHelp(_ text: String) -> some View {
        modifier(StudioHoverLabelModifier(text: text)).help(text)
    }

    /// The hover label alone (the control already has its `.help`).
    func studioHoverLabel(_ text: String?) -> some View {
        modifier(StudioHoverLabelModifier(text: text ?? ""))
    }
}

private struct StudioHoverLabelModifier: ViewModifier {
    let text: String
    @State private var id = UUID()
    @State private var anchor = StudioHoverAnchor()

    func body(content: Content) -> some View {
        if text.isEmpty {
            content
        } else {
            content
                .background(StudioHoverAnchorView(anchor: anchor).allowsHitTesting(false).accessibilityHidden(true))
                .onHover { inside in
                    if inside { StudioHoverLabelCenter.shared.hover(id, text: text, anchor: anchor) }
                    else { StudioHoverLabelCenter.shared.end(id) }
                }
                .onChange(of: text) { _, now in StudioHoverLabelCenter.shared.retitle(id, text: now) }
                .onDisappear { StudioHoverLabelCenter.shared.end(id) }
        }
    }
}

/// Holds the UIView behind the hovered control, to read its frame in the window.
@MainActor final class StudioHoverAnchor {
    weak var view: UIView?
}

private struct StudioHoverAnchorView: UIViewRepresentable {
    let anchor: StudioHoverAnchor
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        anchor.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}

/// Shows one label at a time, in a see-through window above everything
/// (sheets and popovers included), so no toolbar or scroll view clips it.
@MainActor final class StudioHoverLabelCenter {
    static let shared = StudioHoverLabelCenter()
    /// How long the hover rests before the name appears.
    static let delay: Duration = .milliseconds(400)

    private var owner: UUID?
    private var shownText: String?
    private var showTask: Task<Void, Never>?
    private var window: UIWindow?
    private var host: UIHostingController<StudioHoverLabelBubble>?

    func hover(_ id: UUID, text: String, anchor: StudioHoverAnchor) {
        guard owner != id else { return }
        owner = id
        showTask?.cancel()
        hide()
        showTask = Task { [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled, let self, self.owner == id else { return }
            self.show(text, anchor: anchor)
        }
    }

    func retitle(_ id: UUID, text: String) {
        guard owner == id, shownText != nil else { return }
        if text.isEmpty { end(id) } else { shownText = text; host?.rootView = StudioHoverLabelBubble(text: text); place() }
    }

    func end(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
        showTask?.cancel(); showTask = nil
        hide()
    }

    private weak var anchorView: UIView?

    private func show(_ text: String, anchor: StudioHoverAnchor) {
        guard let view = anchor.view, let appWindow = view.window, let scene = appWindow.windowScene else { return }
        let overlay: UIWindow
        if let window, window.windowScene === scene {
            overlay = window
        } else {
            overlay = StudioHoverPassthroughWindow(windowScene: scene)
            overlay.windowLevel = .alert + 1
            overlay.backgroundColor = .clear
            overlay.isUserInteractionEnabled = false
            let host = UIHostingController(rootView: StudioHoverLabelBubble(text: text))
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            let root = UIViewController()
            root.view.backgroundColor = .clear
            root.view.isUserInteractionEnabled = false
            root.addChild(host); root.view.addSubview(host.view); host.didMove(toParent: root)
            overlay.rootViewController = root
            window = overlay; self.host = host
        }
        anchorView = view
        shownText = text
        host?.rootView = StudioHoverLabelBubble(text: text)
        overlay.isHidden = false
        place()
        StudioDiag.log("hoverLabel", "shown: \(text)")
    }

    /// Centred above the control; below it when there's no room above. Kept on screen.
    private func place() {
        guard let window, let host, let view = anchorView, let appWindow = view.window else { return }
        let frame = appWindow.convert(view.convert(view.bounds, to: nil), to: window)
        let bounds = window.bounds
        let insets = window.safeAreaInsets
        let size = host.sizeThatFits(in: CGSize(width: min(320, bounds.width - 16), height: 200))
        let gap: CGFloat = 8
        var y = frame.minY - gap - size.height
        if y < insets.top + 4 { y = frame.maxY + gap }
        var x = frame.midX - size.width / 2
        x = min(max(x, insets.left + 8), bounds.maxX - insets.right - 8 - size.width)
        host.view.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func hide() {
        shownText = nil
        anchorView = nil
        window?.isHidden = true
    }
}

/// Never takes a touch or a hover: everything passes to the app below.
private final class StudioHoverPassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    override var canBecomeKey: Bool { false }
}

struct StudioHoverLabelBubble: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(StudioColor.textPrimary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StudioColor.chromeHairline, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .padding(4)
            .accessibilityHidden(true)
    }
}
