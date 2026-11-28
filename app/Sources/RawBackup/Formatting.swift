import Foundation

/// Swedish texts for numbers, times and the script's status codes.
enum Fmt {
    static let sv = Locale(identifier: "sv_SE")

    static func bytes(_ b: Double) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f.string(fromByteCount: Int64(max(0, b)))
    }

    static func speed(_ rate: Double) -> String { rate > 0 ? bytes(rate) + "/s" : "–" }

    static func files(_ n: Int) -> String { n == 1 ? "1 fil" : "\(n) filer" }

    static func duration(_ s: Int) -> String {
        if s < 60 { return "under en minut" }
        if s < 3600 { return "ca \((s + 30) / 60) min" }
        return "ca \(s / 3600) h \((s % 3600) / 60) min"
    }

    static func eta(_ remaining: Int) -> String {
        if remaining < 0 { return "Beräknar tid…" }
        if remaining == 0 { return "Klart" }
        return duration(remaining) + " kvar"
    }

    static func relative(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = sv
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }

    static func ordinal(_ n: Int) -> String {
        let a = (n % 10 == 1 || n % 10 == 2) && !(n % 100 == 11 || n % 100 == 12)
        return "\(n):\(a ? "a" : "e")"
    }

    static func phase(_ p: String, isNAS: Bool) -> String {
        switch p {
        case "Copying": return isNAS ? "Laddar upp" : "Kopierar"
        case "Checking": return "Kontrollerar"
        case "Repairing": return "Reparerar"
        default: return p
        }
    }

    static func note(_ s: LiveStatus) -> String {
        let v1 = Int(s.value1) ?? 0
        let v2 = Double(s.value2) ?? 0
        switch s.noteCode {
        case "prepare": return s.job.isEmpty ? "Jämför filer…" : "Jämför filer – \(s.job)…"
        case "nascheck": return "Kontrollerar om NAS:en går att nå…"
        case "nasask": return "Väntar på ditt svar: ladda upp \(files(v1)) (\(bytes(v2))) till NAS:en?"
        case "mirrorask": return "Väntar på ditt svar: ta bort \(files(v1)) (\(bytes(v2))) som inte längre finns i källmappen?"
        case "mirrordelete": return "Tar bort \(files(v1)) som inte längre finns i källmappen…"
        default: return s.noteText
        }
    }

    static func jobSummary(_ j: JobResult) -> String {
        if j.rc == 2 { return "\(j.job): avbruten – fortsätter nästa gång" }
        var parts: [String] = []
        switch j.mode {
        case "verifynew":
            if j.bad == 0 { return "\(j.job): \(files(j.checked)) kontrollerade – allt OK" }
            return "\(j.job): \(files(j.bad)) var skadade, \(j.fixed) laddades upp igen"
        case "verify":
            parts.append("fullständig kontroll klar")
        default:
            if j.copied > 0 {
                parts.append("\(files(j.copied)) \(j.isNAS ? "uppladdade" : "kopierade") (\(bytes(j.bytes)))")
                if j.fast { parts.append("inte kontrollerade ännu") }
            }
            if j.deleted > 0 { parts.append("\(files(j.deleted)) borttagna (spegling)") }
            if j.fullCheck { parts.append("fullständig kontroll gjord") }
            if parts.isEmpty { parts.append("allt var redan uppdaterat") }
        }
        if j.failed > 0 { parts.append("\(files(j.failed)) misslyckades") }
        else if j.rc != 0 { parts.append("fel – se loggen") }
        return "\(j.job): " + parts.joined(separator: ", ")
    }

    static func event(_ e: RunEvent) -> String? {
        let v1 = Int(e.value1) ?? 0
        switch e.code {
        case "stopped": return "Stoppades av dig."
        case "nas_unreachable": return "NAS:en gick inte att nå – hoppades över."
        case "nas_mount_failed": return "Kunde inte ansluta till NAS:en. Är lösenordet sparat i nyckelringen?"
        case "nas_skipped": return "Uppladdning till NAS:en hoppades över (\(files(v1)), \(bytes(Double(e.value2) ?? 0)))."
        case "nas_uptodate": return "NAS:en var redan uppdaterad."
        case "mirror_kept": return "\(files(v1)) behölls på minnet (\(e.value2) % av kopian) – inget togs bort."
        case "mirror_unreadable": return "En del av källmappen gick inte att läsa – inget togs bort."
        default: return nil
        }
    }

    /// Translates the short messages the script prints when nothing was started.
    static func requestMessage(_ output: String) -> String? {
        if output.contains("CONFIG ERROR") {
            let line = output.components(separatedBy: "\n").first { $0.contains("CONFIG ERROR") } ?? ""
            return "Fel i inställningarna: " + line.replacingOccurrences(of: "CONFIG ERROR: ", with: "")
        }
        if output.contains("None of the configured drives is mounted") { return "Inget av dina USB-minnen är anslutet." }
        if output.contains("No NAS jobs configured") { return "Det finns inga NAS-jobb i inställningarna." }
        if output.contains("All uploads to the NAS are already checked") { return "Alla uppladdningar till NAS:en är redan kontrollerade." }
        if output.contains("Another run is already in progress") { return "En backup pågår redan." }
        if output.contains("NAS not reachable") { return "NAS:en går inte att nå just nu." }
        return nil
    }
}
