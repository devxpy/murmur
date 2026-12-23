import AppKit
import Combine
import SwiftUI

/// Floating panel that never activates Murmur, so the text field the user is
/// dictating into keeps keyboard focus. In the pending state it can become key
/// (still without activating the app) so the transcript can be edited.
final class OverlayPanel: NSPanel {
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 260, height: 60),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
    }
}

final class OverlayController {
    let model = OverlayModel()
    private let panel = OverlayPanel()
    private let hosting: NSHostingView<OverlayView>
    private var screen: NSScreen?
    private var cancellables = Set<AnyCancellable>()
    private var autoHide: DispatchWorkItem?

    var frame: NSRect { panel.frame }
    var isVisible: Bool { panel.isVisible }
    var isKey: Bool { panel.isKeyWindow }

    init() {
        hosting = NSHostingView(rootView: OverlayView(model: model))
        // Only report an intrinsic size; min/max constraints would fight our manual frame.
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        model.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.layout() } }
            .store(in: &cancellables)
    }

    func showListening(targetAppName: String?, on screen: NSScreen?) {
        cancelAutoHide()
        model.reset()
        model.targetAppName = targetAppName
        model.phase = .listening
        self.screen = screen
        panel.allowsKey = false
        panel.ignoresMouseEvents = true
        present()
    }

    func update(committed: String, partial: String) {
        model.committed = committed
        model.partial = partial
    }

    func showFinalizing() { model.phase = .finalizing }

    func showPending(text: String, note: String) {
        cancelAutoHide()
        model.pendingText = text
        model.pendingNote = note
        model.copied = false
        model.phase = .pending
        panel.allowsKey = true
        panel.ignoresMouseEvents = false
        present()
    }

    func showError(_ message: String, for seconds: TimeInterval = 4) {
        cancelAutoHide()
        model.phase = .error(message)
        panel.allowsKey = false
        panel.ignoresMouseEvents = true
        present()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        autoHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func hide() {
        cancelAutoHide()
        if panel.isKeyWindow { panel.resignKey() }
        panel.allowsKey = false
        panel.orderOut(nil)
        model.phase = .hidden
    }

    private func present() {
        layout(force: true)
        panel.orderFrontRegardless()
    }

    private func layout(force: Bool = false) {
        guard force || panel.isVisible else { return }
        hosting.layoutSubtreeIfNeeded()
        var size = hosting.intrinsicContentSize
        if size.width <= 0 || size.height <= 0 { size = hosting.fittingSize }
        guard size.width > 0, size.height > 0 else { Log.info("overlay layout: no size yet"); return }
        let visible = (screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let frame = NSRect(x: (visible.midX - size.width / 2).rounded(),
                           y: (visible.midY - size.height / 2).rounded(),
                           width: size.width, height: size.height)
        if frame != panel.frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    private func cancelAutoHide() {
        autoHide?.cancel()
        autoHide = nil
    }
}
