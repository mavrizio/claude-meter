import AppKit
import MeterCore
import SwiftUI

/// The window that drops down from the menu bar icon.
struct PanelView: View {
    @Environment(AppModel.self) private var model
    var inWindow = false

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            header
            if inWindow {
                Label("Claude Meter vive nella barra dei menu, in alto a destra. Puoi chiudere questa finestra: continua a funzionare. Per riaprirla, apri di nuovo l'app.",
                      systemImage: "menubar.arrow.up.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.setup != .ours { SetupCard() }
            if let up = model.availableUpdate { UpdateBanner(info: up) }
            if model.firmwareUpdateAvailable || model.firmwareFlash != .idle { FirmwareCard() }

            HStack(spacing: 22) {
                RingGauge(title: "SESSIONE 5H", window: valid(model.state?.fiveHour),
                          windowLength: UsageWindow.fiveHourLength, now: model.now)
                RingGauge(title: "SETTIMANA", window: valid(model.state?.sevenDay),
                          windowLength: UsageWindow.sevenDayLength, now: model.now)
            }
            .frame(maxWidth: .infinity)

            if let s = model.state {
                StatsRow(state: s)
                Text(updatedText(s))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Apri Claude Code nel terminale e invia un messaggio: i limiti compaiono dopo la prima risposta.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let n = model.notice {
                HStack(alignment: .top) {
                    Text(n).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            Toggle("Avvia al login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
            Toggle("Percentuali nella barra dei menu", isOn: $model.showPercentInMenuBar)
            Toggle("Controlla aggiornamenti", isOn: $model.checkForUpdates)
            AccountUsageSetting()

            HStack {
                Button(model.paused ? "Riprendi collegamento" : "Sospendi collegamento") { model.paused.toggle() }
                    .help("Libera la porta USB, per esempio per aggiornare il firmware")
                Spacer()
                Menu {
                    Toggle("Dati dimostrativi", isOn: $model.demo)
                    Divider()
                    if AppModel.hasBundledFirmware, case .connected = model.link {
                        Button("Riflasha il firmware del display") { model.updateFirmware() }
                        Divider()
                    }
                    Button("Rimuovi configurazione da Claude Code") { model.removeClaudeCodeConfiguration() }
                    Divider()
                    Text("Claude Meter \(MeterVersion.marketing) (\(MeterVersion.build))")
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button("Esci") { NSApp.terminate(nil) }
            }

            Text(versionLine)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(16)
        .frame(width: 340)
        .onAppear { model.refreshSetup() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(Palette.accent).frame(width: 11, height: 11)
            Text("Claude Meter").font(.headline)
            if model.demo {
                Text("DEMO").font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Palette.accent.opacity(0.2), in: Capsule())
            }
            Spacer()
            DeviceChip(status: model.link)
        }
    }

    private func valid(_ w: UsageWindow?) -> UsageWindow? {
        guard let w, w.isValid(at: model.now) else { return nil }
        return w
    }

    /// App version plus the display's firmware version when the board is connected.
    private var versionLine: String {
        var s = "Claude Meter \(MeterVersion.marketing)"
        if case let .connected(_, fw) = model.link { s += " · display \(fw)" }
        return s
    }

    private func updatedText(_ s: UsageState) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.unitsStyle = .full
        var lines: [String] = []
        if model.showsAccountUsage, let a = model.account {
            lines.append("Limiti dal tuo account, \(f.localizedString(for: a.fetchedAt, relativeTo: model.now))")
        }
        if s.updatedAt > 0 {
            let when = f.localizedString(for: s.updatedDate, relativeTo: model.now)
            lines.append(["Aggiornato da Claude Code \(when)", s.model].compactMap { $0 }.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }
}

/// Shown when a newer release is on GitHub; offers to download and open its DMG.
struct UpdateBanner: View {
    @Environment(AppModel.self) private var model
    let info: ReleaseInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Aggiornamento disponibile", systemImage: "arrow.down.circle")
                .font(.subheadline.bold())
            Text("Claude Meter \(info.version) e' disponibile (hai la \(MeterVersion.marketing)).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Scarica e installa") { model.installUpdate() }
                    .buttonStyle(.borderedProminent).tint(Palette.accent)
                Button("Note") { model.openReleasePage() }.buttonStyle(.link)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Shown when the display runs older firmware than the app carries, and during a flash.
struct FirmwareCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Firmware del display", systemImage: "cpu")
                .font(.subheadline.bold())
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var content: some View {
        switch model.firmwareFlash {
        case let .running(pct):
            Text("Aggiornamento in corso: non scollegare il display.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                ProgressView(value: Double(pct), total: 100).frame(width: 160).tint(Palette.accent)
                Text("\(pct)%").font(.caption).monospacedDigit()
            }
        case .done:
            Text("Aggiornato. Il display si riavvia.").font(.caption).foregroundStyle(.secondary)
        case let .failed(msg):
            Text("Non riuscito. \(msg)").font(.caption).foregroundStyle(Palette.amber.color)
                .fixedSize(horizontal: false, vertical: true)
            Button("Riprova") { model.updateFirmware() }.buttonStyle(.borderedProminent).tint(Palette.accent)
        case .idle:
            Text("Il display ha la \(boardFw), nell'app c'e' la \(MeterVersion.firmware).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Aggiorna") { model.updateFirmware() }.buttonStyle(.borderedProminent).tint(Palette.accent)
        }
    }

    private var boardFw: String {
        if case let .connected(_, fw) = model.link { return fw }
        return "?"
    }
}

struct DeviceChip: View {
    let status: DeviceLink.Status

    var body: some View {
        let (color, text, help): (Color, String, String) = {
            switch status {
            case let .connected(port, fw): return (Palette.green.color, "Display collegato", "\(port) · firmware \(fw)")
            case let .probing(port): return (Palette.amber.color, "Verifico...", port)
            case .searching: return (.secondary, "Display non trovato", "Collega il display con un cavo USB dati")
            case .paused: return (.secondary, "In pausa", "Collegamento sospeso")
            }
        }()
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .help(help)
    }
}

struct StatsRow: View {
    let state: UsageState

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            stat("CONTESTO") {
                HStack(spacing: 6) {
                    ProgressView(value: min(state.contextPct ?? 0, 100), total: 100)
                        .tint(Palette.level(state.contextPct ?? 0))
                        .frame(width: 60)
                    Text(state.contextPct.map { "\(Int($0.rounded()))%" } ?? "--").monospacedDigit()
                }
            }
            stat("COSTO") {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(state.costUsd.map { String(format: "$%.2f", $0) } ?? "--").monospacedDigit()
                    if state.costUsd != nil {
                        Text("stima").font(.system(size: 8)).foregroundStyle(.tertiary)
                    }
                }
            }
            .help("Stima di quanto costerebbe a prezzi di listino dell'API. In abbonamento (Pro/Max/Ultra) "
                + "non e' un addebito: il consumo reale del piano sono gli archi SESSIONE 5H e SETTIMANA.")
            stat("RIGHE") {
                HStack(spacing: 6) {
                    Text("+\(state.linesAdded ?? 0)").foregroundStyle(Palette.green.color)
                    Text("-\(state.linesRemoved ?? 0)").foregroundStyle(Palette.red.color)
                }
                .monospacedDigit()
            }
        }
        .font(.callout)
        .padding(10)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    }

    private func stat<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 9, weight: .semibold)).tracking(0.8).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Shown until Claude Code's statusLine points at this app.
struct SetupCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let (title, text, button): (String, String, String?) = {
            switch model.setup {
            case .missing:
                return ("Collega Claude Code",
                        "Claude Meter legge i limiti dalla barra di stato di Claude Code. Aggiungo la voce statusLine in ~/.claude/settings.json (ne faccio prima un backup).",
                        "Configura")
            case .oursOutdated:
                return ("Aggiorna la configurazione",
                        "La barra di stato di Claude Code usa una versione precedente di Claude Meter.",
                        "Aggiorna")
            case let .other(cmd):
                return ("Hai gia' una barra di stato",
                        "Claude Code usa: \(cmd)\nSe la sostituisci, la trovi nel backup di settings.json.",
                        "Sostituisci")
            case .unreadable:
                return ("settings.json non leggibile",
                        "~/.claude/settings.json non e' un JSON valido: correggilo, poi riapri questo pannello.",
                        nil)
            case .ours:
                return ("", "", nil)
            }
        }()
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "terminal").font(.subheadline.bold())
            Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let button {
                Button(button) { model.configureClaudeCode() }
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.accent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Opt-in for the experimental account source, with its current status.
struct AccountUsageSetting: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Limiti dal tuo account (sperimentale)", isOn: $model.useAccountUsage)
                .help("Legge le percentuali come /usage di Claude Code, da un servizio Anthropic non documentato, "
                    + "usando l'accesso di Claude Code salvato nel portachiavi. Il token non viene mai salvato "
                    + "ne' rinnovato. Se il servizio cambia, si torna ai dati della barra di stato.")
            Text(caption.text)
                .font(.caption)
                .foregroundStyle(caption.warning ? Palette.amber.color : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.useAccountUsage {
                Picker("Controlla ogni", selection: $model.accountIntervalMinutes) {
                    ForEach(AppModel.accountIntervalChoices, id: \.self) { m in
                        Text(m == 1 ? "1 minuto" : "\(m) minuti").tag(m)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .padding(.top, 2)
            }
        }
    }

    private var caption: (text: String, warning: Bool) {
        guard model.useAccountUsage else {
            return ("Include l'uso da chat, app Desktop e telefono. Usa l'accesso di Claude Code a un servizio non documentato.", false)
        }
        if let e = model.accountError { return (e.message, true) }
        guard let a = model.account else { return ("Richiesta in corso...", false) }
        let t = a.fetchedAt.formatted(date: .omitted, time: .shortened)
        return ("Aggiornati alle \(t). Includono chat, app e telefono.", false)
    }
}
