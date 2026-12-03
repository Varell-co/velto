import AppKit
import SwiftUI

/// The status-item menu as a borderless glass panel instead of an `NSPopover`: no arrow, its own
/// corners and shadow, and an animated entrance. Opens under the menu-bar icon; closes on Esc, an
/// outside click, losing focus or a second click on the icon.
@MainActor
final class MenuWindow: NSObject, NSWindowDelegate {
    private var panel: MenuPanelWindow?
    private var monitors: [Any] = []
    /// When the Space or display last changed: focus-return checks it, since the panel can lose key before
    /// macOS reports the Space change.
    private var lastSpaceChange = Date.distantPast
    /// A click on the icon while open first closes the panel through focus loss; this stops the same
    /// click from opening it again.
    private var closedAt = Date.distantPast
    /// The app that was in front before the panel activated Velto: it gets focus back when the panel
    /// closes without the user moving elsewhere (Esc, the shortcut or the icon again).
    private var previousApp: NSRunningApplication?
    private let content: () -> AnyView
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}
    /// Room around the glass for the SwiftUI-drawn shadow.
    private static let shadowInset = EdgeInsets(top: 14, leading: 28, bottom: 40, trailing: 28)

    var isOpen: Bool { panel != nil }

    init(content: @escaping () -> AnyView) {
        self.content = content
        super.init()
        // Switching Space or display: close at once and leave focus alone. Giving it back to the previous
        // app would pull the user back to that app's Space.
        let leave: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                self?.lastSpaceChange = Date()
                self?.close(returnFocus: false)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: leave)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: leave)
    }

    /// Opens the panel unless it just closed (the click that closed it).
    func toggle(below button: NSStatusBarButton) {
        if isOpen { close() } else if Date().timeIntervalSince(closedAt) > 0.25 { open(below: button) }
    }

    func open(below button: NSStatusBarButton) {
        guard panel == nil else { return }
        let panel = MenuPanelWindow()
        let inset = Self.shadowInset
        let hosting = NSHostingView(rootView: content()
            .padding(inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        // The window is sized once, to all the room under the icon, and never resizes while open: the
        // glass grows and shrinks inside it. Following the content size made the window snap mid-animation.
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.delegate = self
        if let buttonWindow = button.window {
            let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let screen = buttonWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
            let width = MenuView.width + 2 * MenuPanel<EmptyView>.padding
            let glassX = min(max(anchor.midX - width / 2, screen.minX + 8), screen.maxX - width - 8)
            let glassTop = anchor.minY - 6
            let height = glassTop - screen.minY + inset.top
            panel.setFrame(NSRect(x: glassX - inset.leading, y: screen.minY,
                                  width: width + inset.leading + inset.trailing, height: height), display: true)
        }
        panel.alphaValue = 0
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        animate(panel, to: 1, duration: 0.2)
        self.panel = panel
        onOpen()

        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in self?.close() }
            },
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53 else { return event } // Esc
                self?.close()
                return nil
            },
            // Clicks in Velto's own windows don't reach the global monitor. Menus (the Notifications
            // submenu) and the status bar (the icon itself) live in their own windows and are left alone.
            NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let window = event.window, window !== self?.panel,
                      !window.className.contains("StatusBar"), !window.className.contains("Menu") else { return event }
                self?.close()
                return event
            },
        ].compactMap { $0 }
    }

    func close(returnFocus: Bool = true) {
        guard let panel else { return }
        let previous = returnFocus ? previousApp : nil
        previousApp = nil
        self.panel = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        closedAt = Date()
        onClose()
        // Closing is faster than opening: the system is responding, not the user deciding.
        guard returnFocus else { panel.orderOut(nil); return }
        animate(panel, to: 0, duration: 0.12) { [weak self] in
            MainActor.assumeIsolated {
                panel.orderOut(nil)
                self?.returnActivation(closing: panel, previous: previous)
            }
        }
    }

    /// An accessory app stays active with no window after its last one is ordered out, so keystrokes would
    /// go nowhere. Checked after the panel is gone: if the user clicked another app, Velto is no longer
    /// active; if an action opened one of Velto's windows, that window stays in front.
    private func returnActivation(closing panel: NSWindow, previous: NSRunningApplication?) {
        guard NSApp.isActive, self.panel == nil, Date().timeIntervalSince(lastSpaceChange) > 1 else { return }
        let otherWindow = NSApp.windows.contains { $0 !== panel && $0.isVisible && !$0.className.contains("StatusBar") }
        guard !otherWindow else { return }
        if let previous, !previous.isTerminated { previous.activate(options: []) } else { NSApp.hide(nil) }
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    private func animate(_ window: NSWindow, to alpha: CGFloat, duration: Double, completion: (@Sendable () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            window.animator().alphaValue = alpha
        }, completionHandler: completion)
    }
}

/// A borderless panel that can take keyboard focus (for ⌘R, ⌘, and Esc). Its transparent margin lets
/// clicks through to the windows below.
final class MenuPanelWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }

    override var canBecomeKey: Bool { true }
}

/// The menu inside its glass: 10 pt inset with 22 pt corners, so 12 pt row highlights stay concentric.
struct MenuPanel<Content: View>: View {
    static var padding: CGFloat { 10 }
    @ViewBuilder let content: Content
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .padding(Self.padding)
            .background(PanelBackground(cornerRadius: 22))
            .background(PanelShadow(cornerRadius: 22))
            // Opens from the icon above it: a slight scale from the top, never from nothing.
            .scaleEffect(appeared || reduceMotion ? 1 : 0.96, anchor: .top)
            .onAppear { withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.22)) { appeared = true } }
    }
}
