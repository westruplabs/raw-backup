import Foundation

/// Locations shared with raw-backup.sh. Keep in sync with the script.
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    static let config = home.appendingPathComponent(".config/raw-backup.conf")
    static let configBackup = home.appendingPathComponent(".config/raw-backup.conf.before-app")

    static let support = home.appendingPathComponent("Library/Application Support/raw-backup")
    static let appPid = support.appendingPathComponent("app.pid")
    static let lastRun = support.appendingPathComponent("last-run.tsv")
    static let requestArgs = support.appendingPathComponent("request.args")
    static let requestOut = support.appendingPathComponent("request.out")
    static let requestDone = support.appendingPathComponent("request.done")
    static let pendingDir = support.appendingPathComponent("unchecked")

    static let logs = home.appendingPathComponent("Library/Logs")
    static let log = logs.appendingPathComponent("raw-backup.log")
    static let status = logs.appendingPathComponent("raw-backup.status")
    static let launchdLog = logs.appendingPathComponent("raw-backup.launchd.log")

    static let script = home.appendingPathComponent("Library/Scripts/raw-backup.sh")
    static let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    static let agentLabel = "se.westruplabs.raw-backup"
    static let requestLabel = "se.westruplabs.raw-backup.request"
    static var agentPlist: URL { launchAgents.appendingPathComponent("\(agentLabel).plist") }
    static var requestPlist: URL { launchAgents.appendingPathComponent("\(requestLabel).plist") }

    static var lockPid: URL { URL(fileURLWithPath: "/tmp/raw-backup-\(getuid()).lock/pid") }
}

enum Shell {
    /// Runs a program and returns exit code and combined output.
    @discardableResult
    static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
