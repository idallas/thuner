import AppKit
import SwiftUI

/// The ⋯ button in the panel header. A SwiftUI `Menu` becomes the panel's focused control when it opens and
/// draws a blue highlight; a plain NSButton that refuses first responder and pops an NSMenu doesn't.
struct MoreMenuButton: NSViewRepresentable {
    struct Item {
        var title: String
        var symbol: String?
        var isOn: Bool?
        var isEnabled = true
        /// Set for the Share item: macOS's own Share submenu (Messages, Mail, Notes, Ivory's share extension…)
        /// with this text.
        var shareText: String?
        var action: () -> Void

        static let separator = Item(title: "", action: {})

        static func share(_ text: String?) -> Item {
            Item(title: "Share", isEnabled: text != nil, shareText: text ?? "", action: {})
        }
        var isSeparator: Bool { title.isEmpty }
    }

    var items: [Item]

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")!,
                              target: context.coordinator, action: #selector(Coordinator.showMenu(_:)))
        button.isBordered = false
        button.refusesFirstResponder = true
        button.imageScaling = .scaleProportionallyUpOrDown
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        button.contentTintColor = .secondaryLabelColor
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.items = items
    }

    func makeCoordinator() -> Coordinator { Coordinator(items: items) }

    final class Coordinator: NSObject {
        var items: [Item]
        /// Kept while the menu is open: the Share item's submenu belongs to it.
        private var sharePicker: NSSharingServicePicker?
        init(items: [Item]) { self.items = items }

        @objc func showMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, item) in items.enumerated() {
                if item.isSeparator {
                    menu.addItem(.separator())
                    continue
                }
                if let text = item.shareText {
                    let picker = NSSharingServicePicker(items: [text])
                    sharePicker = picker
                    let menuItem = picker.standardShareMenuItem
                    menuItem.isEnabled = item.isEnabled && !text.isEmpty
                    menu.addItem(menuItem)
                    continue
                }
                let menuItem = NSMenuItem(title: item.title, action: #selector(run(_:)), keyEquivalent: "")
                menuItem.target = self
                menuItem.tag = index
                menuItem.isEnabled = item.isEnabled
                if let symbol = item.symbol { menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
                if let isOn = item.isOn { menuItem.state = isOn ? .on : .off }
                menu.addItem(menuItem)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc func run(_ sender: NSMenuItem) {
            items[sender.tag].action()
        }
    }
}
