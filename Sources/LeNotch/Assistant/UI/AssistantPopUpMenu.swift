import AppKit

/// A plain AppKit menu popped at the pointer, so the Assistant's icon buttons keep their exact look
/// (SwiftUI `Menu` labels get restyled on macOS).
@MainActor
enum AssistantPopUpMenu {
    enum Entry {
        case item(String, symbol: String? = nil, checked: Bool = false, action: () -> Void)
        case submenu(String, symbol: String? = nil, [Entry])
        case separator
    }

    static func show(_ entries: [Entry]) {
        build(entries).popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private static func build(_ entries: [Entry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .item(let title, let symbol, let checked, let action):
                let item = ClosureMenuItem(title: title, handler: action)
                item.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                item.state = checked ? .on : .off
                menu.addItem(item)
            case .submenu(let title, let symbol, let children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
                item.submenu = build(children)
                menu.addItem(item)
            }
        }
        return menu
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func fire() { handler() }
}
