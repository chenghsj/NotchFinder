import AppKit
import SwiftUI

struct PanelTextField: NSViewRepresentable {
    enum Purpose {
        case search(focused: Binding<Bool>)
        case edit(selection: NSRange?, submit: () -> Void)
    }

    @Binding var text: String
    let purpose: Purpose
    let placeholder: String
    var accessibilityLabel: String?
    let textSize: CGFloat
    let fontStyle: PanelFontStyle

    private var font: NSFont {
        let systemFont = NSFont.systemFont(ofSize: textSize)
        let design: NSFontDescriptor.SystemDesign = switch fontStyle {
        case .system: .default
        case .rounded: .rounded
        case .serif: .serif
        case .monospaced: .monospaced
        }
        guard let descriptor = systemFont.fontDescriptor.withDesign(design) else { return systemFont }
        return NSFont(descriptor: descriptor, size: textSize) ?? systemFont
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(field: self)
    }

    func makeNSView(context: Context) -> TextField {
        let field = TextField()
        field.isEditable = true
        field.cell?.usesSingleLineMode = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        switch purpose {
        case .search:
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.didFocus = { [weak coordinator = context.coordinator, weak field] in
                guard let field else { return }
                (field.window as? NotchPanel)?.searchField = field
                coordinator?.readFocus(from: field)
            }
        case .edit(let selection, _):
            field.bezelStyle = .roundedBezel
            field.controlSize = .small
            // Wait for the new control to join the window. Never reselect on a text update.
            DispatchQueue.main.async { [weak field] in
                guard let field, field.delegate != nil else { return }
                field.focus(selecting: selection)
            }
        }
        return field
    }

    func updateNSView(_ field: TextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.field = self
        let font = font
        if field.font != font { field.font = font }
        field.placeholderString = placeholder
        field.setAccessibilityLabel(accessibilityLabel ?? placeholder)

        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true, field.stringValue != text {
            field.stringValue = text
            editor?.string = text
        }
        if case .search(let focused) = purpose, field.isFocused != focused.wrappedValue {
            DispatchQueue.main.async { [weak field, weak coordinator] in
                guard let field, let coordinator, field.delegate === coordinator,
                      case .search(let focused) = coordinator.field.purpose,
                      field.isFocused != focused.wrappedValue else { return }
                if focused.wrappedValue { field.focus(selecting: nil) }
                else { field.window?.makeFirstResponder(nil) }
            }
        }
    }

    static func dismantleNSView(_ field: TextField, coordinator: Coordinator) {
        field.delegate = nil
        field.didFocus = nil
    }

    final class TextField: NSTextField {
        var didFocus: (() -> Void)?
        var isFocused: Bool { currentEditor() != nil || window?.firstResponder === self }

        func focus(selecting selection: NSRange?) {
            guard let window, window.makeFirstResponder(self),
                  let editor = currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
            if let selection, NSMaxRange(selection) <= editor.string.utf16.count { editor.setSelectedRange(selection) }
            else { editor.selectAll(nil) }
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            didFocus?()
            return true
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: PanelTextField

        init(field: PanelTextField) {
            self.field = field
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let input = notification.object as? TextField,
                  (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            if field.text != input.stringValue { field.text = input.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText(),
                  case .edit(_, let submit) = field.purpose else { return false }
            submit()
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let input = notification.object as? TextField { readFocus(from: input) }
        }

        func readFocus(from input: TextField) {
            DispatchQueue.main.async { [weak input, weak self] in
                guard let self, let input, input.window != nil, input.delegate === self,
                      case .search(let focused) = field.purpose else { return }
                if focused.wrappedValue != input.isFocused { focused.wrappedValue = input.isFocused }
            }
        }
    }
}
