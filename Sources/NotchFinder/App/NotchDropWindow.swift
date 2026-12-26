import AppKit

/// Accepts files dropped on the notch itself. The panel opens below it and cannot receive them there.
@MainActor
final class NotchDropWindow: NSPanel {
    private static let releaseDelay: TimeInterval = 0.5
    private var releasedAt: TimeInterval?

    init(shelf: FileShelf) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let receiver = ShelfDropRegion.Receiver()
        receiver.shelf = shelf
        receiver.registerForDraggedTypes([.fileURL])
        receiver.setAccessibilityElement(false)
        contentView = receiver
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        // A clear window otherwise lets the drag through to the menu bar.
        ignoresMouseEvents = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func show(over trigger: NSRect) {
        releasedAt = nil
        setFrame(trigger, display: false)
        orderFrontRegardless()
    }

    /// The pointer poll can see the released button before AppKit delivers the drop.
    func mouseIsUp(now: TimeInterval) {
        guard isVisible else { return }
        guard let releasedAt else { releasedAt = now; return }
        if now - releasedAt >= Self.releaseDelay { orderOut(nil) }
    }
}
