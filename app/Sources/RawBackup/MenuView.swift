import AppKit
import SwiftUI

struct MenuView: View {
    @EnvironmentObject var c: BackupController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.fill.badge.timemachine")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Raw Backup").font(.headline)
                    Text(c.headline).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let msg = c.infoMessage {
                Text(msg)
                    .font(.callout)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.yellow.opacity(0.18)))
            }

            if c.running {
                LiveStatusView()
                HStack {
                    Spacer()
                    Button("Stoppa") { c.stop() }
                }
            } else {
                LastRunView()
            }

            if c.pendingFiles > 0 && !c.running {
                PendingBox()
            }

            Divider()
            JobsStatusList()
            Divider()

            VStack(alignment: .leading, spacing: 1) {
                MenuButton("Kör backup nu", icon: "arrow.triangle.2.circlepath",
                           disabled: c.running || c.requestBusy || !c.anyUSBMounted) { c.run([]) }
                if c.hasNASJobs {
                    MenuButton("Ladda upp till NAS nu", icon: "server.rack",
                               disabled: c.running || c.requestBusy) { c.run(["--nas"]) }
                }
                MenuButton("Testkörning – visa vad som skulle hända", icon: "eye",
                           disabled: c.running || c.requestBusy) { c.dryRun() }
                MenuButton("Fullständig kontroll av USB-minnen", icon: "checkmark.shield",
                           disabled: c.running || c.requestBusy || !c.anyUSBMounted) { c.run(["--verify-all"]) }
                if c.hasNASJobs {
                    MenuButton("Fullständig kontroll av NAS", icon: "checkmark.shield",
                               disabled: c.running || c.requestBusy) { c.run(["--nas", "--verify-all"]) }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 1) {
                MenuButton("Visa förlopp", icon: "chart.bar.xaxis") { WindowManager.showProgress() }
                MenuButton("Visa logg", icon: "doc.text") { NSWorkspace.shared.open(Paths.log) }
                MenuButton("Inställningar…", icon: "gearshape") { WindowManager.showSettings() }
                MenuButton("Avsluta Raw Backup", icon: "power") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

struct MenuButton: View {
    let title: String
    let icon: String
    var disabled = false
    let action: () -> Void
    @State private var hover = false

    init(_ title: String, icon: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.disabled = disabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18)
                Text(title)
                Spacer()
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(hover && !disabled ? Color.accentColor.opacity(0.18) : Color.clear))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .onHover { hover = $0 }
    }
}

/// Live progress of a running backup (menu and progress window).
struct LiveStatusView: View {
    @EnvironmentObject var c: BackupController
    var large = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let s = c.live {
                switch s.kind {
                case .progress:
                    Text(s.job.isEmpty ? Fmt.phase(s.phase, isNAS: s.isNAS)
                                       : "\(Fmt.phase(s.phase, isNAS: s.isNAS)) – \(s.job)")
                        .font(large ? .title3.bold() : .subheadline.bold())
                    ProgressView(value: min(max(s.percent, 0), 100), total: 100)
                    HStack {
                        Text("\(Int(s.percent)) %")
                        Spacer()
                        Text(Fmt.eta(s.remaining))
                    }
                    .font(large ? .body : .caption)
                    if s.totalBytes > 0 {
                        Text("\(Fmt.bytes(s.doneBytes)) av \(Fmt.bytes(s.totalBytes)) · \(Fmt.speed(s.rate))")
                            .font(large ? .callout : .caption).foregroundStyle(.secondary)
                    }
                    Text("\(s.files) av \(Fmt.files(s.totalFiles))")
                        .font(large ? .callout : .caption).foregroundStyle(.secondary)
                case .note:
                    HStack(alignment: .top, spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(Fmt.note(s)).font(large ? .body : .callout)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Förbereder…")
                }
            }
        }
    }
}

/// Result of the last run.
struct LastRunView: View {
    @EnvironmentObject var c: BackupController
    var large = false

    var body: some View {
        if let r = c.lastRun {
            VStack(alignment: .leading, spacing: 5) {
                Text("Senaste körning \(Fmt.relative(r.date))")
                    .font(large ? .headline : .subheadline.bold())
                ForEach(r.jobs) { j in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: j.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(j.ok ? Color.green : Color.orange)
                        Text(Fmt.jobSummary(j)).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(large ? .callout : .caption)
                }
                ForEach(r.events) { e in
                    if let t = Fmt.event(e) {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "info.circle")
                            Text(t).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(large ? .callout : .caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            Text("Ingen backup har körts med appen ännu.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Uploads made in fast mode that have not been checked yet.
struct PendingBox: View {
    @EnvironmentObject var c: BackupController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(Fmt.files(c.pendingFiles)) (\(Fmt.bytes(c.pendingBytes))) på NAS:en är inte kontrollerade ännu.",
                  systemImage: "questionmark.circle")
                .font(.callout)
            Text("Kontrollen läser tillbaka filerna från NAS:en – gör den när du har bra uppkoppling.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Kontrollera nu") { c.run(["--nas", "--verify-new"]) }
                    .disabled(c.running || c.requestBusy)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.08)))
    }
}

struct JobsStatusList: View {
    @EnvironmentObject var c: BackupController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if c.config.jobs.isEmpty {
                Text("Inga jobb inställda – öppna Inställningar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(c.config.jobs) { j in
                HStack(spacing: 8) {
                    Image(systemName: j.isNAS ? "server.rack" : "externaldrive").frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(j.sourceName) → \(j.targetDisplay)").font(.callout).lineLimit(1)
                        Text(detail(j)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !j.isNAS {
                        Circle()
                            .fill(c.isMounted(j) ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
    }

    private func detail(_ j: BackupJob) -> String {
        var s = j.isNAS ? "NAS" : (c.isMounted(j) ? "Anslutet" : "Inte anslutet")
        if j.mirror { s += " · spegling" }
        return s
    }
}
