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
        if scriptOutdated() || agentOutdated(main: true) || agentOutdated(main: false) { return .outdated }
        return .installed
    }

    static func scriptOutdated() -> Bool {
        guard let b = bundledScript, let new = try? Data(contentsOf: b) else { return false }
        guard let old = try? Data(contentsOf: Paths.script) else { return true }
        return new != old
    }

    static func install() throws {
        try installScript()
        for main in [true, false] {
            try writeAgent(main: main)
            load(main ? Paths.agentPlist : Paths.requestPlist)
        }
    }

    /// Called at start and now and then while no backup runs: keeps the script and
    /// the LaunchAgents up to date with the app (also for installs made with install.sh).
    static func autoUpdate(backupRunning: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Paths.agentPlist.path) else { return }   // never installed: leave it to the user
        guard !backupRunning else { return }                                // reloading would stop a running backup
        if scriptOutdated() { try? installScript() }
        for main in [true, false] where agentOutdated(main: main) {
            if (try? writeAgent(main: main)) != nil { load(main ? Paths.agentPlist : Paths.requestPlist) }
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

    /// ProcessType Interactive: without it, macOS throttles CPU and I/O of LaunchAgents,
    /// which made uploads to the NAS several times slower than a copy in Finder.
    private static func agentDefinition(main: Bool) -> [String: Any] {
        var plist: [String: Any] = [
            "Label": main ? Paths.agentLabel : Paths.requestLabel,
            "ProgramArguments": ["/bin/bash", Paths.script.path] + (main ? [] : ["--request"]),
            "ProcessType": "Interactive",
            "StandardOutPath": Paths.launchdLog.path,
            "StandardErrorPath": Paths.launchdLog.path,
        ]
        if main { plist["StartOnMount"] = true }
        return plist
    }

    private static func agentOutdated(main: Bool) -> Bool {
        let url = main ? Paths.agentPlist : Paths.requestPlist
        guard let data = try? Data(contentsOf: url),
              let current = try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary
        else { return true }
        return !current.isEqual(to: agentDefinition(main: main))
    }

    private static func writeAgent(main: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.launchAgents, withIntermediateDirectories: true)
        try fm.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: agentDefinition(main: main), format: .xml, options: 0)
        try data.write(to: main ? Paths.agentPlist : Paths.requestPlist, options: .atomic)
    }

    private static func load(_ plist: URL) {
        let domain = "gui/\(getuid())"
        Shell.run("/bin/launchctl", ["bootout", domain, plist.path])
        Shell.run("/bin/launchctl", ["bootstrap", domain, plist.path])
    }
}
