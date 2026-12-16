import Observation

/// Each file tab and each visit to the clipboard has its own search field.
@MainActor
@Observable
final class PanelSearch {
    private(set) var isVisible: Bool
    var isFocused = false
    var query = "" {
        didSet {
            if query != oldValue { queryDidChange?() }
        }
    }
    private let queryDidChange: (() -> Void)?

    init(visible: Bool = false, queryDidChange: (() -> Void)? = nil) {
        isVisible = visible
        self.queryDidChange = queryDidChange
    }

    func focus() {
        isVisible = true
        isFocused = true
    }

    func toggle() {
        if isVisible { hide() }
        else { focus() }
    }

    func clearOrHide() {
        if query.isEmpty { hide() }
        else {
            query = ""
            focus()
        }
    }

    func hide() {
        isFocused = false
        isVisible = false
        query = ""
    }

    func restoreAfterTabSwitch() {
        isFocused = false
        isVisible = !query.isEmpty
    }
}
