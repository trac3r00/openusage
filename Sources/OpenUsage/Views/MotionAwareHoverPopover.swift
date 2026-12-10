import AppKit
import SwiftUI

extension View {
    /// SwiftUI does not expose the backing `NSPopover.animates` flag, so reduced motion crosses the
    /// AppKit boundary only for presentation. The normal path stays on SwiftUI's standard popover.
    func motionAwareHoverPopover<PopoverContent: View>(
        isPresented: Binding<Bool>,
        reduceAnimations: Bool,
        arrowEdge: Edge = .top,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        modifier(MotionAwareHoverPopoverModifier(
            isPresented: isPresented,
            reduceAnimations: reduceAnimations,
            arrowEdge: arrowEdge,
            popoverContent: content
        ))
    }
}

private struct MotionAwareHoverPopoverModifier<PopoverContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let reduceAnimations: Bool
    /// The anchor edge the popover opens from: `.top` opens it above the anchor, `.bottom` below.
    let arrowEdge: Edge
    @ViewBuilder let popoverContent: () -> PopoverContent

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceAnimations {
            content.background {
                ReducedMotionPopoverPresenter(isPresented: $isPresented, edge: arrowEdge, popoverContent: popoverContent)
            }
        } else {
            content.popover(isPresented: $isPresented, arrowEdge: arrowEdge, content: popoverContent)
        }
    }
}

private struct ReducedMotionPopoverPresenter<PopoverContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let edge: Edge
    @ViewBuilder let popoverContent: () -> PopoverContent

    func makeCoordinator() -> ReducedMotionPopoverController {
        ReducedMotionPopoverController(isPresented: $isPresented)
    }

    func makeNSView(context: Context) -> PopoverAnchorView {
        let view = PopoverAnchorView()
        view.onWindowChange = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.synchronize(with: view)
        }
        return view
    }

    func updateNSView(_ nsView: PopoverAnchorView, context: Context) {
        context.coordinator.isPresented = $isPresented
        context.coordinator.preferredEdge = Self.rectEdge(edge)
        context.coordinator.update(content: AnyView(popoverContent()), anchor: nsView)
    }

    /// The anchor view isn't flipped, so `.minY` is its bottom edge.
    private static func rectEdge(_ edge: Edge) -> NSRectEdge {
        switch edge {
        case .top: .maxY
        case .bottom: .minY
        case .leading: .minX
        case .trailing: .maxX
        }
    }

    static func dismantleNSView(_ nsView: PopoverAnchorView, coordinator: ReducedMotionPopoverController) {
        nsView.onWindowChange = nil
        coordinator.dismissWithoutUpdatingBinding()
    }

    @MainActor
    final class PopoverAnchorView: NSView {
        var onWindowChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }
    }
}

@MainActor
final class ReducedMotionPopoverController: NSObject, NSPopoverDelegate {
    private static let live = NSHashTable<ReducedMotionPopoverController>.weakObjects()

    var isPresented: Binding<Bool>
    var preferredEdge: NSRectEdge = .maxY
    let popover: NSPopover

    private let host = NSHostingController(rootView: AnyView(EmptyView()))
    private var ignoreNextClose = false

    init(isPresented: Binding<Bool>) {
        self.isPresented = isPresented
        self.popover = NSPopover()
        super.init()
        popover.animates = false
        popover.behavior = .transient
        popover.contentViewController = host
        popover.delegate = self
        Self.live.add(self)
    }

    func update(content: AnyView, anchor: NSView) {
        host.rootView = AnyView(content.animationReduction(true))
        guard isPresented.wrappedValue else {
            synchronize(with: anchor)
            return
        }
        host.view.layoutSubtreeIfNeeded()
        let size = host.view.fittingSize
        if size.width > 0, size.height > 0 {
            popover.contentSize = size
        }
        synchronize(with: anchor)
    }

    /// The dashboard tree survives its panel being ordered out, so closing the panel must close the
    /// AppKit presentation synchronously instead of waiting for another SwiftUI representable update.
    static func dismissAll() {
        for controller in live.allObjects where controller.popover.isShown {
            controller.popover.performClose(nil)
        }
    }

    func synchronize(with anchor: NSView) {
        guard isPresented.wrappedValue else {
            if popover.isShown { popover.performClose(nil) }
            return
        }
        guard anchor.window != nil, !popover.isShown else { return }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: preferredEdge)
    }

    func dismissWithoutUpdatingBinding() {
        guard popover.isShown else { return }
        ignoreNextClose = true
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        if ignoreNextClose {
            ignoreNextClose = false
            return
        }
        if isPresented.wrappedValue {
            isPresented.wrappedValue = false
        }
    }
}
