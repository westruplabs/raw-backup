import AppKit
import Foundation

struct LiveStatus: Equatable {
    enum Kind { case progress, note }
    var kind: Kind
    var phase = ""
    var job = ""
    var isNAS = false
    var percent = 0.0
    var doneBytes = 0.0
    var totalBytes = 0.0
    var rate = 0.0
    var remaining = -1
    var files = 0
    var totalFiles = 0
    var noteCode = ""
    var noteText = ""
    var value1 = ""
    var value2 = ""
}

struct JobResult: Identifiable {
    let id = UUID()
    var job: String
    var isNAS: Bool
    var mode: String
    var rc: Int
    var copied: Int
    var bytes: Double
    var deleted: Int
    var deletedBytes: Double
    var failed: Int
    var seconds: Int
    var fullCheck: Bool
    var checked: Int
    var bad: Int
    var fixed: Int
    var fast: Bool
    var ok: Bool { rc == 0 && failed == 0 }
}

struct RunEvent: Identifiable {
    let id = UUID()
    var code: String
    var job: String
    var value1: String
    var value2: String
}

struct LastRun {
    var date: Date
    var mode: String
    var jobs: [JobResult]
    var events: [RunEvent]
    var hadProblem: Bool {
        jobs.contains { !$0.ok } || events.contains { $0.code == "nas_mount_failed" }
    }
}

final class BackupController: ObservableObject {
    static let shared = BackupController()

    @Published var running = false
    @Published var live: LiveStatus?
    @Published var lastRun: LastRun?
    @Published var pendingFiles = 0
    @Published var pendingBytes = 0.0
    @Published var config = BackupConfig()
    @Published var mountedVolumes: [String] = []
    @Published var requestBusy = false
    @Published var outputText = ""
    @Published var infoMessage: String?
    @Published var installState: Installer.State = .notInstalled

    private var timer: Timer?
    private var ticks = 0
    private var wasRunning = false
    private var progressShownForRun = false
    private var configDate: Date?
    private var lastRunDate: Date?
    private var showOutputWhenDone = false

    // MARK: - Start

    func start() {
        reloadConfig()
        refreshMounted()
        refreshLastRun()
        refreshPending()
        Installer.autoUpdate(backupRunning: isBackupRunning())
        installState = Installer.state()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.refreshMounted() }
        }
    }

    private func tick() {
        ticks += 1
        let isRunning = isBackupRunning()
        live = isRunning ? readStatus() : nil
        if isRunning != running { running = isRunning }

        // Open the progress window once per run, when there is real work (or a question)
        if isRunning, !progressShownForRun, config.progressWindow, let s = live,
           s.kind == .progress || ["nasask", "mirrorask"].contains(s.noteCode) {
            progressShownForRun = true
            WindowManager.showProgress()
        }
        if wasRunning && !isRunning {
            progressShownForRun = false
            refreshLastRun()
            refreshPending()
        }
        wasRunning = isRunning

        if requestBusy, FileManager.default.fileExists(atPath: Paths.requestDone.path) {
            requestFinished()
        }
        if ticks % 5 == 0 {
            refreshPending()
            refreshLastRun()
            reloadConfigIfChanged()
        }
        if ticks % 60 == 0 && !isRunning {
            Installer.autoUpdate(backupRunning: false)
            installState = Installer.state()
        }
    }

    // MARK: - State from the script

    func isBackupRunning() -> Bool {
        guard let s = try? String(contentsOf: Paths.lockPid, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
        return kill(pid, 0) == 0
    }

    private func readStatus() -> LiveStatus? {
        guard let text = try? String(contentsOf: Paths.status, encoding: .utf8) else { return nil }
        let line = text.components(separatedBy: "\n").first ?? ""
        let f = line.components(separatedBy: "\t")
        func at(_ i: Int) -> String { i < f.count ? f[i] : "" }
        switch at(0) {
        case "P":
            var s = LiveStatus(kind: .progress)
            s.percent = Double(at(4)) ?? 0
            s.files = Int(at(9)) ?? 0
            s.totalFiles = Int(at(10)) ?? 0
            if f.count >= 18 {
                s.doneBytes = Double(at(11)) ?? 0
                s.totalBytes = Double(at(12)) ?? 0
                s.rate = Double(at(13)) ?? 0
                s.remaining = Int(at(14)) ?? -1
                s.phase = at(15)
                s.job = at(16)
                s.isNAS = at(17) == "1"
            } else {
                s.phase = at(1)
            }
            return s
        case "N":
            var s = LiveStatus(kind: .note)
            s.noteText = at(1)
            s.noteCode = at(2)
            s.job = at(3)
            s.value1 = at(4)
            s.value2 = at(5)
            s.isNAS = at(6) == "1"
            return s
        default:
            return nil
        }
    }

    func refreshLastRun() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: Paths.lastRun.path)
        let date = attrs?[.modificationDate] as? Date
        if date != nil && date == lastRunDate { return }
        lastRunDate = date
        guard let text = try? String(contentsOf: Paths.lastRun, encoding: .utf8) else { lastRun = nil; return }
        var run = LastRun(date: date ?? Date(), mode: "", jobs: [], events: [])
        for line in text.components(separatedBy: "\n") {
            let f = line.components(separatedBy: "\t")
            func at(_ i: Int) -> String { i < f.count ? f[i] : "" }
            func n(_ i: Int) -> Int { Int(at(i)) ?? 0 }
            func d(_ i: Int) -> Double { Double(at(i)) ?? 0 }
            switch at(0) {
            case "T":
                if let t = Double(at(1)) { run.date = Date(timeIntervalSince1970: t) }
                run.mode = at(2)
            case "J":
                run.jobs.append(JobResult(job: at(1), isNAS: at(2) == "1", mode: at(3), rc: n(4), copied: n(5),
                                          bytes: d(6), deleted: n(7), deletedBytes: d(8), failed: n(9), seconds: n(10),
                                          fullCheck: at(11) == "true", checked: n(12), bad: n(13), fixed: n(14),
                                          fast: at(15) == "1"))
            case "E":
                run.events.append(RunEvent(code: at(1), job: at(2), value1: at(3), value2: at(4)))
            default:
                break
            }
        }
        lastRun = run
    }

    /// Files uploaded to a NAS in fast mode that have not been checked yet.
    func refreshPending() {
        let fm = FileManager.default
        var count = 0
        var total = 0.0
        if let files = try? fm.contentsOfDirectory(at: Paths.pendingDir, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension == "lst" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                var sizes: [String: Double] = [:]
                for line in text.components(separatedBy: "\n") {
                    let f = line.components(separatedBy: "\t")
                    if f.count >= 2 { sizes[f[1]] = Double(f[0]) ?? 0 }
                }
                count += sizes.count
                total += sizes.values.reduce(0, +)
            }
        }
        if count != pendingFiles { pendingFiles = count }
        if total != pendingBytes { pendingBytes = total }
    }

    func refreshMounted() {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        mountedVolumes = urls.filter { $0.path.hasPrefix("/Volumes/") }.map { $0.lastPathComponent }.sorted()
    }

    // MARK: - Config

    func reloadConfig() {
        config = BackupConfig.load()
        configDate = (try? FileManager.default.attributesOfItem(atPath: Paths.config.path))?[.modificationDate] as? Date
    }

    private func reloadConfigIfChanged() {
        let d = (try? FileManager.default.attributesOfItem(atPath: Paths.config.path))?[.modificationDate] as? Date
        if d != configDate { reloadConfig() }
    }

    func saveConfig(_ c: BackupConfig) throws {
        try c.save()
        reloadConfig()
    }

    // MARK: - Derived

    var anyUSBMounted: Bool { config.jobs.contains { !$0.isNAS && mountedVolumes.contains($0.target) } }
    var hasNASJobs: Bool { config.jobs.contains { $0.isNAS } }
    func isMounted(_ job: BackupJob) -> Bool { !job.isNAS && mountedVolumes.contains(job.target) }

    var headline: String {
        if running { return "Backup pågår" }
        if requestBusy { return "Startar…" }
        if let r = lastRun { return "Senaste körning \(Fmt.relative(r.date))" }
        return "Redo"
    }

    // MARK: - Actions

    /// Starts the script through the request LaunchAgent, so it runs with the same
    /// macOS permissions as the automatic backup.
    func run(_ args: [String], showOutput: Bool = false) {
        guard !isBackupRunning(), !requestBusy else {
            showInfo("En backup pågår redan.")
            return
        }
        if Installer.state() != .installed {
            do { try Installer.install() } catch {
                showInfo("Kunde inte installera bakgrundstjänsten: \(error.localizedDescription)")
                return
            }
            installState = Installer.state()
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        try? fm.removeItem(at: Paths.requestDone)
        try? fm.removeItem(at: Paths.requestOut)
        do {
            try (args.joined(separator: "\n") + "\n").write(to: Paths.requestArgs, atomically: true, encoding: .utf8)
        } catch {
            showInfo("Kunde inte starta: \(error.localizedDescription)")
            return
        }
        outputText = ""
        showOutputWhenDone = showOutput
        requestBusy = true
        let r = Shell.run("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(Paths.requestLabel)"])
        if r.status != 0 {
            requestBusy = false
            showInfo("Kunde inte starta backupen (launchctl: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))). Prova Installera om under Inställningar → Installation.")
        }
    }

    func dryRun() {
        run(["--dry-run"], showOutput: true)
        WindowManager.showOutput()
    }

    private func requestFinished() {
        requestBusy = false
        let out = (try? String(contentsOf: Paths.requestOut, encoding: .utf8)) ?? ""
        outputText = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !showOutputWhenDone, let msg = Fmt.requestMessage(out) { showInfo(msg) }
        refreshLastRun()
        refreshPending()
    }

    func stop() {
        guard let s = try? String(contentsOf: Paths.lockPid, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        // Stop the whole process group, so a running copy is interrupted too
        if getpgid(pid) == pid { kill(-pid, SIGTERM) } else { kill(pid, SIGTERM) }
    }

    func showInfo(_ text: String) {
        infoMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if self?.infoMessage == text { self?.infoMessage = nil }
        }
    }
}
