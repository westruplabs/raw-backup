import AppKit
import SwiftUI

@main
struct RawBackupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var controller = BackupController.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(controller)
        } label: {
            MenuBarLabel().environmentObject(controller)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        // Tells the script that the app shows progress (no Terminal window, no % notifications)
        try? String(ProcessInfo.processInfo.processIdentifier).write(to: Paths.appPid, atomically: true, encoding: .utf8)

        let c = BackupController.shared
        c.start()
        if Installer.state() == .notInstalled || c.config.jobs.isEmpty {
            WindowManager.showSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? FileManager.default.removeItem(at: Paths.appPid)
    }
}

/// The icon in the menu bar: shows the percentage while a backup runs.
struct MenuBarLabel: View {
    @EnvironmentObject var c: BackupController

    var body: some View {
        if c.running {
            if let s = c.live, s.kind == .progress {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("\(Int(s.percent)) %")
                }
            } else {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
        } else if c.lastRun?.hadProblem == true {
            Image(systemName: "externaldrive.badge.exclamationmark")
        } else if c.pendingFiles > 0 {
            Image(systemName: "externaldrive")
        } else {
            Image(systemName: "externaldrive.badge.checkmark")
        }
    }
}
