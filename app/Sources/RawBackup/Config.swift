import Foundation

struct BackupJob: Identifiable, Equatable {
    var id = UUID()
    var source: String      // as written in the config, e.g. ~/WORK/Raw
    var target: String      // drive name, or smb://server/share
    var folder: String      // folder on the drive/share
    var mirror: Bool = false

    static func isURL(_ s: String) -> Bool { s.hasPrefix("smb://") || s.hasPrefix("afp://") }
    var isNAS: Bool { Self.isURL(target) }

    var expandedSource: String { (source as NSString).expandingTildeInPath }
    var sourceName: String { (expandedSource as NSString).lastPathComponent }

    /// "server/share" for a NAS, the drive name otherwise (same as the script's labels).
    var targetDisplay: String {
        guard isNAS else { return target }
        var rest = target.components(separatedBy: "://").dropFirst().joined(separator: "://")
        if rest.hasSuffix("/") { rest.removeLast() }
        let parts = rest.split(separator: "/", maxSplits: 1).map(String.init)
        var host = parts.first ?? ""
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        return parts.count > 1 ? "\(host)/\(parts[1])" : host
    }

    var effectiveFolder: String { folder.trimmingCharacters(in: .whitespaces).isEmpty ? sourceName : folder }
}

struct BackupConfig: Equatable {
    var jobs: [BackupJob] = []
    var fullVerifyDays = 30
    var ejectWhenDone = false
    var notify = true
    var progressWindow = true
    var mirrorMaxDeletePercent = 20
    var nasUpload = "ask"            // ask | auto | off
    var nasAskTimeout = 120
    var nasFullVerifyDays = 0
    var nasVerifyAfterCopy = true
    var nasParallel = 8
    var extraLines: [String] = []    // settings the app does not know, kept as they are

    static let knownKeys: Set<String> = [
        "JOBS", "FULL_VERIFY_DAYS", "EJECT_WHEN_DONE", "NOTIFY", "PROGRESS_WINDOW",
        "MIRROR_MAX_DELETE_PERCENT", "NAS_UPLOAD", "NAS_ASK_TIMEOUT", "NAS_FULL_VERIFY_DAYS",
        "NAS_VERIFY_AFTER_COPY", "NAS_PARALLEL", "SRC", "VOLUME_NAME", "DEST_SUBDIR",
    ]

    // MARK: - Reading

    static func load() -> BackupConfig {
        guard let text = try? String(contentsOf: Paths.config, encoding: .utf8) else { return BackupConfig() }
        return parse(text)
    }

    static func parse(_ text: String) -> BackupConfig {
        var c = BackupConfig()
        var values: [String: String] = [:]
        var jobsText: String?
        let lines = text.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let raw = lines[i]
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("JOBS=") {
                var rest = String(line.dropFirst(5))
                guard let quote = rest.first, quote == "'" || quote == "\"" else { i += 1; continue }
                rest.removeFirst()
                var body: [String] = []
                if let end = rest.firstIndex(of: quote) {
                    body.append(String(rest[..<end]))
                } else {
                    body.append(rest)
                    i += 1
                    while i < lines.count {
                        let l = lines[i]
                        if let end = l.firstIndex(of: quote) { body.append(String(l[..<end])); break }
                        body.append(l)
                        i += 1
                    }
                }
                jobsText = body.joined(separator: "\n")
                i += 1
                continue
            }
            if line.isEmpty || line.hasPrefix("#") { i += 1; continue }
            if !line.contains(";"), let eq = line.firstIndex(of: "="),
               line[..<eq].allSatisfy({ $0.isUppercase || $0 == "_" || $0.isNumber }) {
                let key = String(line[..<eq])
                var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if let hash = val.range(of: " #") { val = String(val[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
                if val.count >= 2, (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    val = String(val.dropFirst().dropLast())
                }
                values[key] = val
                if !knownKeys.contains(key) { c.extraLines.append(raw) }
            } else {
                c.extraLines.append(raw)
            }
            i += 1
        }

        if let jt = jobsText {
            for l in jt.components(separatedBy: "\n") {
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty || t.hasPrefix("#") || !t.contains("|") { continue }
                let parts = t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                let src = homeToTilde(parts[0])
                let tgt = parts.count > 1 ? parts[1] : ""
                let dir = parts.count > 2 ? parts[2] : ""
                let mirror = parts.count > 3 && parts[3].lowercased() == "mirror"
                c.jobs.append(BackupJob(source: src, target: tgt, folder: dir, mirror: mirror))
            }
        } else if let src = values["SRC"], let vol = values["VOLUME_NAME"], !src.isEmpty, !vol.isEmpty {
            // First version of the script: one folder, one drive
            let s = homeToTilde(src)
            let d = values["DEST_SUBDIR"] ?? ((s as NSString).expandingTildeInPath as NSString).lastPathComponent
            c.jobs.append(BackupJob(source: s, target: vol, folder: d))
        }

        func int(_ k: String, _ d: Int) -> Int { values[k].flatMap { Int($0) } ?? d }
        func bool(_ k: String, _ d: Bool) -> Bool { values[k].map { $0 == "true" } ?? d }
        c.fullVerifyDays = int("FULL_VERIFY_DAYS", 30)
        c.ejectWhenDone = bool("EJECT_WHEN_DONE", false)
        c.notify = bool("NOTIFY", true)
        c.progressWindow = bool("PROGRESS_WINDOW", true)
        c.mirrorMaxDeletePercent = int("MIRROR_MAX_DELETE_PERCENT", 20)
        if let u = values["NAS_UPLOAD"], ["ask", "auto", "off"].contains(u) { c.nasUpload = u }
        c.nasAskTimeout = int("NAS_ASK_TIMEOUT", 120)
        c.nasFullVerifyDays = int("NAS_FULL_VERIFY_DAYS", 0)
        c.nasVerifyAfterCopy = bool("NAS_VERIFY_AFTER_COPY", true)
        c.nasParallel = min(max(int("NAS_PARALLEL", 8), 1), 16)
        return c
    }

    private static func homeToTilde(_ s: String) -> String {
        for prefix in ["$HOME", "${HOME}"] where s.hasPrefix(prefix) {
            return "~" + s.dropFirst(prefix.count)
        }
        let home = Paths.home.path
        if s == home { return "~" }
        if s.hasPrefix(home + "/") { return "~" + s.dropFirst(home.count) }
        return s
    }

    // MARK: - Checking

    /// Returns a message (Swedish) if something is wrong, otherwise nil.
    func validate() -> String? {
        var seen = Set<String>()
        for (index, j) in jobs.enumerated() {
            let n = "Jobb \(index + 1)"
            let src = j.source.trimmingCharacters(in: .whitespaces)
            let tgt = j.target.trimmingCharacters(in: .whitespaces)
            if src.isEmpty { return "\(n): välj en källmapp." }
            if tgt.isEmpty || tgt == "smb://" || tgt == "afp://" {
                return "\(n): ange \(j.isNAS ? "NAS-adress" : "minnets namn")."
            }
            for f in [j.source, j.target, j.folder] where f.contains("|") || f.contains("'") {
                return "\(n): tecknen | och ' kan inte användas i namn och sökvägar."
            }
            if j.isNAS {
                let rest = tgt.components(separatedBy: "://").dropFirst().joined(separator: "://")
                let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
                if parts.count < 2 || parts[0].isEmpty || parts[1].isEmpty {
                    return "\(n): NAS-adressen ska se ut som smb://server/share."
                }
                if parts.count > 2 && !(parts.count == 3 && parts[2].isEmpty) {
                    return "\(n): skriv bara smb://server/share i adressen – undermappar anges under \"Mapp på målet\"."
                }
            } else if tgt.contains("/") {
                return "\(n): minnets namn ska vara namnet som syns i Finder, inte en sökväg."
            }
            if j.folder.contains("..") { return "\(n): mappen på målet får inte innehålla \"..\"." }
            let key = tgt.lowercased() + "|" + j.effectiveFolder.lowercased()
            if seen.contains(key) { return "\(n): två jobb skriver till samma mapp på samma mål." }
            seen.insert(key)
        }
        return nil
    }

    // MARK: - Writing

    func serialize() -> String {
        let w0 = jobs.map { $0.source.count }.max() ?? 0
        let w1 = jobs.map { $0.target.count }.max() ?? 0
        func pad(_ s: String, _ w: Int) -> String { s + String(repeating: " ", count: max(0, w - s.count)) }

        var o = """
        # raw-backup configuration  (~/.config/raw-backup.conf)
        # Written by the Raw Backup app - you can still edit it by hand.

        # Backup jobs, one per line:
        #   source folder | drive name or smb://server/share | folder on the drive | mirror (optional)
        # "mirror" deletes files on the copy that are no longer in the source.
        JOBS='

        """
        for j in jobs {
            var l = pad(j.source.trimmingCharacters(in: .whitespaces), w0) + " | "
                + pad(j.target.trimmingCharacters(in: .whitespaces), w1) + " | "
                + j.effectiveFolder.trimmingCharacters(in: .whitespaces)
            if j.mirror { l += " | mirror" }
            o += l + "\n"
        }
        o += """
        '

        # Full read-back check of USB copies every N days (0 = never automatically)
        FULL_VERIFY_DAYS=\(fullVerifyDays)

        # Eject the USB drive when its backup succeeded
        EJECT_WHEN_DONE=\(ejectWhenDone)

        # macOS notifications
        NOTIFY=\(notify)

        # Show a progress window when there is something to copy
        PROGRESS_WINDOW=\(progressWindow)

        # Mirror jobs: ask before deleting more than this share (%) of the copy at once
        MIRROR_MAX_DELETE_PERCENT=\(mirrorMaxDeletePercent)

        # NAS jobs after the USB backup: ask | auto | off  (off = only when you choose it)
        NAS_UPLOAD=\(nasUpload)

        # Seconds to wait for an answer before skipping the NAS
        NAS_ASK_TIMEOUT=\(nasAskTimeout)

        # Full read-back check of NAS copies every N days (0 = only when you choose it)
        NAS_FULL_VERIFY_DAYS=\(nasFullVerifyDays)

        # Read each file back from the NAS right after upload (false = faster)
        NAS_VERIFY_AFTER_COPY=\(nasVerifyAfterCopy)

        # Files uploaded to the NAS at the same time (1 = one at a time)
        NAS_PARALLEL=\(nasParallel)

        """
        if !extraLines.isEmpty {
            o += "\n# Other settings\n" + extraLines.joined(separator: "\n") + "\n"
        }
        return o
    }

    func save() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.config.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: Paths.config.path) && !fm.fileExists(atPath: Paths.configBackup.path) {
            try? fm.copyItem(at: Paths.config, to: Paths.configBackup)
        }
        try serialize().write(to: Paths.config, atomically: true, encoding: .utf8)
    }
}
