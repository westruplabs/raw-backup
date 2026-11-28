import SwiftUI

/// Opens automatically when a backup has something to copy.
struct ProgressWindowView: View {
    @EnvironmentObject var c: BackupController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if c.running {
                Text("Backup pågår").font(.title2.bold())
                LiveStatusView(large: true)
                Spacer(minLength: 0)
                HStack {
                    Text("Du kan stänga fönstret – backupen fortsätter i bakgrunden.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stoppa") { c.stop() }
                }
            } else {
                Text(c.requestBusy ? "Startar…" : "Klart").font(.title2.bold())
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        LastRunView(large: true)
                        if c.pendingFiles > 0 { PendingBox() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("Stäng") { WindowManager.close("progress") }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480, height: 330, alignment: .topLeading)
    }
}

/// Shows the result of a dry run.
struct OutputView: View {
    @EnvironmentObject var c: BackupController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Testkörning").font(.title2.bold())
            Text("Visar vad som skulle kopieras – och för speglade jobb tas bort – om backupen kördes nu. Ingenting ändras.")
                .font(.caption).foregroundStyle(.secondary)
            if c.requestBusy {
                VStack {
                    Spacer()
                    ProgressView("Jämför filer…")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    Text(c.outputText.isEmpty ? "Inget att visa." : c.outputText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
                HStack {
                    Text(Fmt.requestMessage(c.outputText) ?? "")
                        .font(.callout)
                    Spacer()
                    Button("Kör igen") { c.dryRun() }.disabled(c.running)
                    Button("Stäng") { WindowManager.close("output") }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 400)
    }
}
