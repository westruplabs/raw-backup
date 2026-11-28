import AppKit
import SwiftUI

/// Plain AppKit windows hosting SwiftUI views (works reliably for a menu bar app).
enum WindowManager {
    private static var windows: [String: NSWindow] = [:]

    static func show<V: View>(id: String, title: String, size: NSSize, resizable: Bool = false,
                              @ViewBuilder content: () -> V) {
        NSApp.activate(ignoringOtherApps: true)
        if let w = windows[id], w.isVisible {
            w.makeKeyAndOrderFront(nil)
            return
        }
        let view = AnyView(content().environmentObject(BackupController.shared))
        let w: NSWindow
        if let existing = windows[id] {
            w = existing
        } else {
            var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
            if resizable { style.insert(.resizable) }
            w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style,
                         backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.title = title
            windows[id] = w
        }
        // Fresh content each time the window is opened, so it shows current values
        w.contentView = NSHostingView(rootView: view)
        w.setContentSize(size)
        w.center()
        w.makeKeyAndOrderFront(nil)
    }

    static func close(_ id: String) { windows[id]?.close() }

    static func showSettings() {
        show(id: "settings", title: "Raw Backup – Inställningar", size: NSSize(width: 660, height: 600)) { SettingsView() }
    }

    static func showProgress() {
        show(id: "progress", title: "Raw Backup", size: NSSize(width: 480, height: 330)) { ProgressWindowView() }
    }

    static func showOutput() {
        show(id: "output", title: "Raw Backup – Testkörning", size: NSSize(width: 620, height: 460), resizable: true) { OutputView() }
    }
}
