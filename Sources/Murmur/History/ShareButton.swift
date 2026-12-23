import AppKit
import SwiftUI

/// Toolbar button that opens the native macOS share menu (AirDrop, Messages, Mail…)
/// anchored to itself. Shares the recording and its transcript together.
struct ShareButton: NSViewRepresentable {
    let items: () -> [Any]

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: "Share")!,
                              target: context.coordinator, action: #selector(Coordinator.share(_:)))
        button.bezelStyle = .texturedRounded
        button.isBordered = false
        button.toolTip = "Share"
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.items = items
    }

    func makeCoordinator() -> Coordinator { Coordinator(items: items) }

    final class Coordinator: NSObject {
        var items: () -> [Any]
        init(items: @escaping () -> [Any]) { self.items = items }

        @objc func share(_ sender: NSButton) {
            NSSharingServicePicker(items: items()).show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}
