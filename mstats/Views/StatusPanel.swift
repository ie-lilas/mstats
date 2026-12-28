import AppKit
import SwiftUI

struct PanelPlacement {
    private let right: CGFloat
    private let top: CGFloat
    private let bottom: CGFloat

    init(screenFrame: NSRect, visibleFrame: NSRect, menuBarHeight: CGFloat) {
        // Use the clicked display's physical edge. The cards provide their own shadow inset.
        right = screenFrame.maxX
        top = min(visibleFrame.maxY, screenFrame.maxY - menuBarHeight) - 2
        bottom = visibleFrame.minY
    }

    func frame(width: CGFloat, height: CGFloat) -> NSRect {
        let fitted = min(ceil(height), top - bottom)
        return NSRect(x: right - width, y: top - fitted, width: width, height: fitted)
    }
}

final class StatusPanel: NSPanel {
    private let placement: PanelPlacement
    private let onDismiss: () -> Void
    private(set) var isDismissing = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(model: StatusModel, placement: PanelPlacement, settings: RefreshSettings,
         onDismiss: @escaping () -> Void) {
        self.placement = placement
        self.onDismiss = onDismiss
        super.init(contentRect: placement.frame(width: StatusCards.width, height: StatusCards.collapsedHeight),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.animationBehavior = .none
        self.isOpaque = false
        // WindowServer passes clicks through fully transparent pixels, even inside a glass card.
        self.backgroundColor = NSColor(white: 0, alpha: 1.0 / 255.0)
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.level = .popUpMenu
        self.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        let cards = StatusCards(onHeight: { [weak self] height, settled in
            self?.fit(height, settled: settled)
        }, model: model, settings: settings, dismiss: onDismiss)
        let hosting = NSHostingView(rootView: cards)
        let scroll = NSScrollView(frame: self.contentView!.bounds)
        scroll.drawsBackground = false
        scroll.verticalScrollElasticity = .none
        hosting.frame = NSRect(x: 0, y: 0, width: StatusCards.width, height: StatusCards.collapsedHeight)
        if #available(macOS 13, *) { hosting.sizingOptions = [] }
        scroll.documentView = hosting
        self.contentView = scroll
    }

    // Fade the window as a whole, including the glass behind the SwiftUI content.
    func present() {
        isDismissing = false
        ignoresMouseEvents = false
        if !isVisible { alphaValue = 0 }
        makeKeyAndOrderFront(nil)
        fade(to: 1)
    }

    func fadeOut(completion: @escaping () -> Void) {
        isDismissing = true
        ignoresMouseEvents = true
        fade(to: 0) { [weak self] in
            // A second click can reverse the fade before AppKit finishes it.
            guard let self, self.isDismissing, self.alphaValue == 0 else { return }
            self.orderOut(nil)
            completion()
        }
    }

    private func fade(to opacity: CGFloat, completion: (() -> Void)? = nil) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = opacity
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = opacity == 1 ? 0.18 : 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = opacity
        }, completionHandler: completion)
    }

    private func fit(_ height: CGFloat, settled: Bool) {
        guard let document = (contentView as? NSScrollView)?.documentView else { return }
        // Grow before the first frame, shrink only after the last visible frame.
        let target = ceil(height)
        guard target > document.frame.height || (settled && target != document.frame.height) else { return }
        document.setFrameSize(NSSize(width: StatusCards.width, height: target))
        let frame = placement.frame(width: StatusCards.width, height: height)
        if self.frame != frame { self.setFrame(frame, display: true) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command && event.charactersIgnoringModifiers == "q" {
            NSApp.terminate(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { self.onDismiss() }
}
