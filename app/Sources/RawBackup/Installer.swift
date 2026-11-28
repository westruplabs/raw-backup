import Foundation

/// Installs the bundled raw-backup.sh and its two LaunchAgents:
///  - se.westruplabs.raw-backup          runs when a drive is mounted (automatic backup)
///  - se.westruplabs.raw-backup.request  runs when the app asks for it (buttons in the app)
/// Both run /bin/bash, so the Full Disk Access you gave /bin/bash covers them.
enum Installer {
    enum State { case notInstalled, outdated, installed }

    static var bundledScript: URL? { Bundle.main.url(forResource: "raw-backup", withExtension: "sh") }

    static func state() -> State {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Paths.script.path),
              fm.fileExists(atPath: Paths.agentPlist.path),
              fm.fileExists(atPath: Paths.requestPlist.path) else { return .notInstalled }
        if scriptOutdated() { return .outdated }
        return .installed
    }

    static func scriptOutdated() -> Bool {
        guard let b = bundledScript, let new = try? Data(contentsOf: b) else { return false }
        guard let old = try? Data(contentsOf: Paths.script) else { return true }
        return new != old
    }

    static func install() throws {
        try installScript()
        try writeAgent(label: Paths.agentLabel, url: Paths.agentPlist, extraArgs: [], startOnMount: true)
        try writeAgent(label: Paths.requestLabel, url: Paths.requestPlist, extraArgs: ["--request"], startOnMount: false)
        load(Paths.agentPlist)
        load(Paths.requestPlist)
    }

    /// Called at start and now and then: keeps the script up to date with the app,
    /// and adds the request agent to an installation made with install.sh.
    static func autoUpdate(backupRunning: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Paths.agentPlist.path) else { return }   // never installed: leave it to the user
        if !backupRunning && scriptOutdated() { try? installScript() }
        if !fm.fileExists(atPath: Paths.requestPlist.path) {
            if (try? writeAgent(label: Paths.requestLabel, url: Paths.requestPlist, extraArgs: ["--request"], startOnMount: false)) != nil {
                load(Paths.requestPlist)
            }
        }
    }

    private static func installScript() throws {
        guard let b = bundledScript else {
            throw NSError(domain: "RawBackup", code: 1, userInfo: [NSLocalizedDescriptionKey: "Skriptet saknas i appen."])
        }
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.script.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try Data(contentsOf: b)
        try data.write(to: Paths.script, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Paths.script.path)
    }

    private static func writeAgent(label: String, url: URL, extraArgs: [String], startOnMount: Bool) throws {
        var plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/bin/bash", Paths.script.path] + extraArgs,
            "StandardOutPath": Paths.launchdLog.path,
            "StandardErrorPath": Paths.launchdLog.path,
        ]
        if startOnMount { plist["StartOnMount"] = true }
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.launchAgents, withIntermediateDirectories: true)
        try fm.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    private static func load(_ plist: URL) {
        let domain = "gui/\(getuid())"
        Shell.run("/bin/launchctl", ["bootout", domain, plist.path])
        Shell.run("/bin/launchctl", ["bootstrap", domain, plist.path])
    }
}
