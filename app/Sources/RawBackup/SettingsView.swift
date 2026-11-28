import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var c: BackupController
    @State private var draft = BackupConfig()
    @State private var error: String?
    @State private var saved = false
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                JobsTab(draft: $draft).tabItem { Text("Jobb") }
                GeneralTab(draft: $draft).tabItem { Text("Allmänt") }
                NASTab(draft: $draft).tabItem { Text("NAS") }
                InstallTab().tabItem { Text("Installation") }
            }
            .padding([.top, .horizontal], 12)

            Divider().padding(.top, 8)
            HStack {
                if let e = error {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).font(.callout)
                } else if saved {
                    Label("Sparat", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.callout)
                }
                Spacer()
                Button("Ångra ändringar") { draft = c.config; error = nil; saved = false }
                    .disabled(draft == c.config)
                Button("Spara") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft == c.config)
            }
            .padding(12)
        }
        .frame(width: 660, height: 600)
        .onAppear {
            if !loaded {
                c.reloadConfig()
                draft = c.config
                loaded = true
            }
        }
        .onChange(of: draft) { _ in saved = false }
    }

    private func save() {
        if let e = draft.validate() { error = e; return }
        do {
            try c.saveConfig(draft)
            draft = c.config
            error = nil
            saved = true
        } catch {
            self.error = "Kunde inte spara: \(error.localizedDescription)"
        }
    }
}

// MARK: - Jobs

struct JobsTab: View {
    @Binding var draft: BackupConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Varje jobb kopierar en mapp till ett USB-minne eller en NAS. Bara nya och ändrade filer kopieras, och varje fil kontrolleras med checksumma. USB-jobb startar automatiskt när minnet sätts i.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 12) {
                    ForEach($draft.jobs) { $job in
                        JobEditor(job: $job, maxDeletePercent: draft.mirrorMaxDeletePercent) {
                            let id = job.id
                            draft.jobs.removeAll { $0.id == id }
                        }
                    }
                    if draft.jobs.isEmpty {
                        Text("Inga jobb ännu. Lägg till ett för att komma igång.")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 30)
                    }
                }
                .padding(.vertical, 4)
            }
            HStack {
                Button {
                    draft.jobs.append(BackupJob(source: "", target: "", folder: ""))
                } label: {
                    Label("Lägg till jobb", systemImage: "plus")
                }
                Spacer()
            }
        }
        .padding(8)
    }
}

struct JobEditor: View {
    @Binding var job: BackupJob
    var maxDeletePercent: Int
    var onDelete: () -> Void
    @EnvironmentObject var c: BackupController

    private var isNAS: Binding<Bool> {
        Binding(get: { job.isNAS },
                set: { nas in if nas != job.isNAS { job.target = nas ? "smb://" : "" } })
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Källmapp").gridColumnAlignment(.trailing)
                        HStack {
                            Text(job.source.isEmpty ? "Ingen mapp vald" : job.source)
                                .foregroundStyle(job.source.isEmpty ? Color.secondary : Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Välj…") { chooseFolder() }
                        }
                    }
                    GridRow {
                        Text("Kopiera till")
                        Picker("", selection: isNAS) {
                            Text("USB-minne").tag(false)
                            Text("NAS").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 200)
                    }
                    if job.isNAS {
                        GridRow {
                            Text("NAS-adress")
                            TextField("smb://server/share", text: $job.target)
                        }
                    } else {
                        GridRow {
                            Text("Minnets namn")
                            HStack {
                                TextField("t.ex. USB_1TB", text: $job.target)
                                Menu("Anslutna") {
                                    if c.mountedVolumes.isEmpty { Text("Inga minnen anslutna") }
                                    ForEach(c.mountedVolumes, id: \.self) { v in
                                        Button(v) { job.target = v }
                                    }
                                }
                                .fixedSize()
                            }
                        }
                    }
                    GridRow {
                        Text("Mapp på målet")
                        TextField(job.sourceName.isEmpty ? "t.ex. Raw" : job.sourceName, text: $job.folder)
                    }
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Toggle("Spegla källmappen – ta bort det som inte längre finns där", isOn: $job.mirror)
                    }
                    if job.mirror {
                        GridRow {
                            Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                            Text("Målet blir en exakt kopia, så att t.ex. ett USB-minne inte blir fullt. Ska mer än \(maxDeletePercent) % tas bort på en gång får du en fråga först.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                HStack {
                    if job.isNAS {
                        Text("Anslut en gång i Finder (Gå → Anslut till server) och spara lösenordet i nyckelringen.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive, action: onDelete) {
                        Label("Ta bort jobb", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(6)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Välj"
        panel.message = "Välj mappen som ska säkerhetskopieras"
        if !job.source.isEmpty { panel.directoryURL = URL(fileURLWithPath: job.expandedSource) }
        if panel.runModal() == .OK, let url = panel.url {
            job.source = (url.path as NSString).abbreviatingWithTildeInPath
            if job.folder.isEmpty { job.folder = url.lastPathComponent }
        }
    }
}

// MARK: - General

struct GeneralTab: View {
    @Binding var draft: BackupConfig

    var body: some View {
        Form {
            Section("Kontroll av USB-minnen") {
                Stepper(value: $draft.fullVerifyDays, in: 0...365) {
                    Text(draft.fullVerifyDays == 0
                         ? "Fullständig kontroll: bara när jag väljer det"
                         : "Fullständig kontroll var \(Fmt.ordinal(draft.fullVerifyDays)) dag")
                }
                Text("Läser tillbaka hela kopian och jämför med checksummorna. Tar ungefär lika lång tid som att läsa hela minnet. Skadade filer kopieras om.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Spegling") {
                Stepper(value: $draft.mirrorMaxDeletePercent, in: 1...100) {
                    Text("Fråga innan mer än \(draft.mirrorMaxDeletePercent) % av kopian tas bort på en gång")
                }
            }
            Section("Övrigt") {
                Toggle("Mata ut USB-minnet när backupen är klar", isOn: $draft.ejectWhenDone)
                Toggle("Visa notiser", isOn: $draft.notify)
                Toggle("Öppna förloppsfönstret automatiskt", isOn: $draft.progressWindow)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - NAS

struct NASTab: View {
    @Binding var draft: BackupConfig

    var body: some View {
        Form {
            Section("Efter USB-backupen") {
                Picker("Ladda upp till NAS", selection: $draft.nasUpload) {
                    Text("Fråga först").tag("ask")
                    Text("Automatiskt när NAS:en går att nå").tag("auto")
                    Text("Bara när jag väljer det i menyn").tag("off")
                }
                .pickerStyle(.radioGroup)
                if draft.nasUpload == "ask" {
                    Stepper(value: $draft.nasAskTimeout, in: 30...900, step: 30) {
                        Text("Vänta \(draft.nasAskTimeout) sekunder på svar – inget svar betyder \"inte nu\"")
                    }
                }
            }
            Section("Kontroll") {
                Toggle("Kontrollera varje fil direkt efter uppladdning", isOn: $draft.nasVerifyAfterCopy)
                Text(draft.nasVerifyAfterCopy
                     ? "Säkrast, men över internet kan det nästan dubbla tiden."
                     : "Snabbare. Filerna kontrolleras senare – appen påminner dig, och du startar kontrollen när du har bra uppkoppling.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(value: $draft.nasParallel, in: 1...16) {
                    Text(draft.nasParallel == 1 ? "Ladda upp en fil i taget" : "Ladda upp \(draft.nasParallel) filer samtidigt")
                }
                Text("Varje fil kräver flera anrop till NAS:en. Över internet går små filer mycket snabbare när flera laddas upp samtidigt.")
                    .font(.caption).foregroundStyle(.secondary)
                Stepper(value: $draft.nasFullVerifyDays, in: 0...365) {
                    Text(draft.nasFullVerifyDays == 0
                         ? "Fullständig kontroll av NAS-kopian: bara när jag väljer det"
                         : "Fullständig kontroll av NAS-kopian var \(Fmt.ordinal(draft.nasFullVerifyDays)) dag")
                }
            }
            Section("Bra att veta") {
                Text("Appen ansluter själv till NAS:en med lösenordet i nyckelringen och kopplar från när den är klar. Går NAS:en inte att nå hoppas den över efter några sekunder. På NAS:en tas aldrig något bort om du inte slagit på spegling för jobbet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Installation

struct InstallTab: View {
    @EnvironmentObject var c: BackupController
    @State private var loginEnabled = SMAppService.mainApp.status == .enabled
    @State private var message: String?

    var body: some View {
        Form {
            Section("Automatisk backup") {
                HStack {
                    Image(systemName: c.installState == .installed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(c.installState == .installed ? Color.green : Color.orange)
                    Text(stateText)
                    Spacer()
                    Button(c.installState == .installed ? "Installera om" : "Installera") { install() }
                        .disabled(c.running)
                }
                Text("Backupen startar av sig själv när ett USB-minne sätts i – även när appen inte är öppen.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behörighet i macOS") {
                Text("macOS måste tillåta att backupen läser och skriver på USB-minnen. Lägg till /bin/bash under Fullständig skivåtkomst: klicka +, tryck ⌘⇧G, skriv /bin/bash och slå på reglaget. Har backupen fungerat tidigare är det redan gjort.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Öppna Fullständig skivåtkomst") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            Section("Appen") {
                Toggle("Starta Raw Backup vid inloggning", isOn: Binding(
                    get: { loginEnabled },
                    set: { setLogin($0) }))
                HStack {
                    Button("Visa inställningsfilen i Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Paths.config])
                    }
                    Button("Visa logg") { NSWorkspace.shared.open(Paths.log) }
                }
            }
            if let m = message {
                Text(m).font(.callout)
            }
        }
        .formStyle(.grouped)
    }

    private var stateText: String {
        switch c.installState {
        case .installed: return "Installerad och aktiv"
        case .outdated: return "Installerad – skriptet uppdateras automatiskt"
        case .notInstalled: return "Inte installerad"
        }
    }

    private func install() {
        do {
            try Installer.install()
            c.installState = Installer.state()
            message = "Klart. Backupen startar nu automatiskt när ett minne sätts i."
        } catch {
            message = "Kunde inte installera: \(error.localizedDescription)"
        }
    }

    private func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginEnabled = on
            message = nil
        } catch {
            message = "Kunde inte ändra: \(error.localizedDescription)"
        }
    }
}
