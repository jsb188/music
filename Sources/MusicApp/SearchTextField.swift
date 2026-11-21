import AppKit
import SwiftUI

/// Exposes the native editor so type-to-search can transfer focus and deliver
/// the original event synchronously, including dead keys and input methods.
struct SearchTextField: NSViewRepresentable {
    @ObservedObject var model: AppModel
    @Binding var focused: Bool
    @Environment(\.playerPalette) private var palette

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: model.searchText)
        field.placeholderString = "Search music"
        field.setAccessibilityLabel("Search your music")
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        model.searchField = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.textColor = palette.foreground.nsColor
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           field.stringValue != model.searchText {
            field.stringValue = model.searchText
        }
        // Focus changes requested by SwiftUI must happen after its update.
        context.coordinator.focusTask?.cancel()
        context.coordinator.focusTask = Task { @MainActor [weak field, weak coordinator = context.coordinator] in
            await Task.yield()
            guard !Task.isCancelled, let field, let coordinator, let window = field.window else { return }
            if coordinator.parent.focused {
                if field.currentEditor() == nil { window.makeFirstResponder(field) }
            } else if field.currentEditor() != nil {
                window.makeFirstResponder(nil)
            }
        }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.focusTask?.cancel()
        field.delegate = nil
        if coordinator.parent.model.searchField === field { coordinator.parent.model.searchField = nil }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchTextField
        var focusTask: Task<Void, Never>?
        init(_ parent: SearchTextField) { self.parent = parent }

        func controlTextDidBeginEditing(_ notification: Notification) { parent.focused = true }
        func controlTextDidEndEditing(_ notification: Notification) { parent.focused = false }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.model.searchText = field.stringValue
        }
    }
}
