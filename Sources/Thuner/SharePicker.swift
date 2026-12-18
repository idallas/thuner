import AppKit

/// macOS's Share popover (Messages, Mail, Notes, Ivory's share extension…) for a piece of text. Shown from a view
/// that stays on screen: the Share item a menu offers (`standardShareMenuItem`, SwiftUI's `ShareLink` in a context
/// menu) now opens a popover from the menu item itself, which is gone once the menu closes, so nothing appeared.
@MainActor
enum SharePicker {
    /// Kept while the popover is open.
    private static var current: NSSharingServicePicker?

    static func show(_ text: String, from view: NSView, at rect: NSRect? = nil, edge: NSRectEdge = .minY) {
        let picker = NSSharingServicePicker(items: [text])
        current = picker
        picker.show(relativeTo: rect ?? view.bounds, of: view, preferredEdge: edge)
    }

    /// From wherever the pointer is: the window under it (a right-click on the panel's cover or the floating cover).
    static func showAtPointer(_ text: String) {
        let point = NSEvent.mouseLocation
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.contains(point) })
                ?? NSApp.keyWindow,
              let view = window.contentView else { return }
        let local = view.convert(window.convertPoint(fromScreen: point), from: nil)
        show(text, from: view, at: NSRect(x: local.x - 1, y: local.y - 1, width: 2, height: 2))
    }
}
