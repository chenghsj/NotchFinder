import AppKit

@MainActor
protocol HistorySwipeHost: AnyObject {
    var swipeNavigation: PanelHistorySwipe.Navigation? { get }
    func horizontalScrollTarget(at point: NSPoint, forward: Bool) -> PanelHistorySwipe.HorizontalScrollTarget
    func cancelPendingScroll(matching event: NSEvent)
    func trackHistorySwipe(_ event: NSEvent, navigation: PanelHistorySwipe.Navigation,
                           update: @escaping (CGFloat, NSEvent.Phase, Bool) -> Bool)
    func navigateBySwipe(forward: Bool)
}

@MainActor
final class PanelHistorySwipe {
    struct Navigation {
        let tab: UUID
        let destination: FileBrowser.Destination
        let clipboard: Bool
        let canGoBack: Bool
        let canGoForward: Bool

        func allows(forward: Bool) -> Bool { forward ? canGoForward : canGoBack }

        func matchesLocation(_ other: Navigation?) -> Bool {
            tab == other?.tab && destination == other?.destination && clipboard == other?.clipboard
        }
    }

    private enum ScrollSwipeGesture {
        case idle
        case pending(deltaX: CGFloat, deltaY: CGFloat, forwardedToSubviews: Bool)
        case ignored
        case trackingSwipe(UUID)
    }

    enum HorizontalScrollTarget {
        case none, scrollable, deferred
    }

    private enum ScrollSwipeEvaluation {
        case consume
        case deferToResponder(forward: Bool, from: Navigation)
        case passThrough
    }

    private static let swipeStartThreshold: CGFloat = 3
    private static let verticalScrollLockThreshold: CGFloat = 6
    private unowned let host: any HistorySwipeHost
    private var scrollSwipeGesture: ScrollSwipeGesture = .idle
    private var ignoringSwipeMomentum = false
    private var forwarding: (event: NSEvent, outcome: ScrollSwipeEvaluation)?

    init(host: any HistorySwipeHost) {
        self.host = host
    }

    func reset() {
        scrollSwipeGesture = .idle
        ignoringSwipeMomentum = false
        forwarding = nil
    }

    func dispatch(_ event: NSEvent, passToAppKit: () -> Void) {
        let result = evaluate(event, checkScrollTarget: true)
        if case .consume = result { return }
        // A scroll view may synchronously pass this same event back through scrollWheel(with:).
        let previous = forwarding
        forwarding = (event, result)
        defer { forwarding = previous }
        passToAppKit()
    }

    func handleResponderEvent(_ event: NSEvent) -> Bool {
        if let dispatched = forwarding, dispatched.event === event {
            switch dispatched.outcome {
            case .deferToResponder(let forward, let origin):
                guard let current = host.swipeNavigation, origin.matchesLocation(current), current.allows(forward: forward) else {
                    scrollSwipeGesture = .ignored
                    forwarding = (event, .passThrough)
                    return false
                }
                forwarding = (event, .consume)
                startTracking(event, navigation: current, cancelPendingScroll: false)
                return true
            case .consume: return true
            case .passThrough: return false
            }
        }
        if case .consume = evaluate(event, checkScrollTarget: false) { return true }
        return false
    }

    private func evaluate(_ event: NSEvent, checkScrollTarget: Bool) -> ScrollSwipeEvaluation {
        if !event.phase.isEmpty || event.momentumPhase.isEmpty {
            ignoringSwipeMomentum = false
        } else if ignoringSwipeMomentum, event.hasPreciseScrollingDeltas {
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                ignoringSwipeMomentum = false
            }
            return .consume
        }
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return .passThrough }
        return evaluateScrollSwipe(event, checkScrollTarget: checkScrollTarget)
    }

    private func evaluateScrollSwipe(_ event: NSEvent, checkScrollTarget: Bool) -> ScrollSwipeEvaluation {
        if case .trackingSwipe = scrollSwipeGesture { return .passThrough }
        if event.phase == .mayBegin {
            scrollSwipeGesture = .pending(deltaX: 0, deltaY: 0, forwardedToSubviews: checkScrollTarget)
            return .passThrough
        }
        if event.phase == .ended || event.phase == .cancelled {
            scrollSwipeGesture = .idle
            return .passThrough
        }
        guard event.phase == .began || event.phase == .changed else { return .passThrough }

        let previous: (deltaX: CGFloat, deltaY: CGFloat, forwardedToSubviews: Bool)
        if event.phase == .began {
            let hadMayBegin = if case .pending(_, _, let forwarded) = scrollSwipeGesture { forwarded } else { false }
            previous = (0, 0, hadMayBegin)
        } else {
            switch scrollSwipeGesture {
            case .pending(let deltaX, let deltaY, let forwarded):
                previous = (deltaX, deltaY, forwarded)
            case .idle where !checkScrollTarget:
                // Scroll views can swallow the initial began event and forward only subsequent changed events.
                previous = (0, 0, false)
            case .idle, .ignored, .trackingSwipe:
                return .passThrough
            }
        }

        let totalX = previous.deltaX + event.scrollingDeltaX
        let totalY = previous.deltaY + event.scrollingDeltaY
        let absX = abs(totalX)
        let absY = abs(totalY)

        if absY >= Self.verticalScrollLockThreshold && absY >= absX {
            scrollSwipeGesture = .ignored
            return .passThrough
        }
        guard absX >= Self.swipeStartThreshold && absX > absY else {
            scrollSwipeGesture = .pending(deltaX: totalX, deltaY: totalY,
                                          forwardedToSubviews: previous.forwardedToSubviews || checkScrollTarget)
            return .passThrough
        }

        let forward = totalX < 0
        guard let navigation = host.swipeNavigation, navigation.allows(forward: forward) else {
            scrollSwipeGesture = .ignored
            return .passThrough
        }

        if checkScrollTarget {
            switch host.horizontalScrollTarget(at: event.locationInWindow, forward: forward) {
            case .scrollable:
                scrollSwipeGesture = .ignored
                return .passThrough
            case .deferred:
                scrollSwipeGesture = .pending(deltaX: totalX, deltaY: totalY, forwardedToSubviews: true)
                return .deferToResponder(forward: forward, from: navigation)
            case .none:
                break
            }
        }

        startTracking(event, navigation: navigation, cancelPendingScroll: checkScrollTarget && previous.forwardedToSubviews)
        return .consume
    }

    private func startTracking(_ event: NSEvent, navigation: Navigation, cancelPendingScroll: Bool) {
        if cancelPendingScroll { host.cancelPendingScroll(matching: event) }
        let id = UUID()
        scrollSwipeGesture = .trackingSwipe(id)
        host.trackHistorySwipe(event, navigation: navigation) { [weak self] amount, phase, complete in
            guard let self, case .trackingSwipe(id) = scrollSwipeGesture else { return true }
            guard phase != .cancelled, navigation.matchesLocation(host.swipeNavigation) else {
                scrollSwipeGesture = (phase == .cancelled || phase == .ended || complete) ? .idle : .ignored
                return true
            }
            let ended = phase == .ended && amount != 0
            guard ended || complete else { return false }
            scrollSwipeGesture = .idle
            let forward = amount < 0
            if (ended || abs(amount) >= 0.5) && navigation.allows(forward: forward) {
                ignoringSwipeMomentum = true
                host.navigateBySwipe(forward: forward)
            }
            return true
        }
    }
}
