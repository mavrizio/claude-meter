import AppKit
import Foundation
import MeterCore
import Network
import Observation
import ServiceManagement

/// Progress of a display-firmware flash.
enum FirmwareFlash: Equatable {
    case idle
    case running(Int) // percent
    case done
    case failed(String)
}

/// App state. Everything here runs on the main thread (timer + main-queue callbacks); background
/// work (account fetch) only hops back through DispatchQueue.main, hence @unchecked Sendable.
@Observable
final class AppModel: @unchecked Sendable {
    static let shared = AppModel(live: !Snapshot.requested)

    private(set) var state: UsageState?
    private(set) var now = Date()
    private(set) var link: DeviceLink.Status = .searching
    private(set) var setup: ClaudeSettings.Status = .missing
    private(set) var launchAtLogin = false
    var notice: String?

    /// A newer release found on GitHub (nil = none yet / checking off). The panel offers to install it.
    private(set) var availableUpdate: ReleaseInfo?
    /// Whether the app checks GitHub for a newer release (daily). On by default; contacts only github.com,
    /// a public repository, with no personal data.
    var checkForUpdates: Bool = UserDefaults.standard.object(forKey: "checkForUpdates") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(checkForUpdates, forKey: "checkForUpdates")
            if checkForUpdates { nextUpdateCheck = Date().addingTimeInterval(2) }
            else { availableUpdate = nil }
            tick()
        }
    }

    /// Progress of a display-firmware flash (shown in the panel).
    private(set) var firmwareFlash: FirmwareFlash = .idle
    @ObservationIgnored private var firmwareFlashing = false

    /// True when the connected display runs an older firmware than the one bundled in the app.
    var firmwareUpdateAvailable: Bool {
        guard !demo, Self.hasBundledFirmware, case let .connected(_, fw) = link else { return false }
        return UpdateCheck.isNewer(MeterVersion.firmware, than: fw)
    }

    static let hasBundledFirmware = Bundle.main.url(forResource: "firmware", withExtension: "bin") != nil

    var paused = false { didSet { device.paused = paused } }
    var demo = false { didSet { if !demo { stateMTime = nil } ; tick() } }
    var showPercentInMenuBar: Bool = UserDefaults.standard.object(forKey: "showPercent") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showPercentInMenuBar, forKey: "showPercent") }
    }

    /// Experimental: take the 5h/7d limits from the account (see MeterCore/AccountUsage.swift).
    var useAccountUsage: Bool = UserDefaults.standard.bool(forKey: "useAccountUsage") {
        didSet {
            UserDefaults.standard.set(useAccountUsage, forKey: "useAccountUsage")
            account = nil
            accountError = nil
            nextAccountPoll = .distantPast
            tick()
        }
    }
    /// How often the account is polled (minutes); longer = fewer requests to the undocumented endpoint.
    var accountIntervalMinutes: Int = UserDefaults.standard.object(forKey: "accountIntervalMin") as? Int ?? 2 {
        didSet {
            UserDefaults.standard.set(accountIntervalMinutes, forKey: "accountIntervalMin")
            accountBackoff = accountInterval
            // apply now: next poll one interval after the last fetch
            nextAccountPoll = (account?.fetchedAt ?? .distantPast).addingTimeInterval(accountInterval)
            tick()
        }
    }
    static let accountIntervalChoices = [1, 2, 5, 10, 15, 30]
    var accountInterval: TimeInterval { TimeInterval(max(accountIntervalMinutes, 1) * 60) }
    /// Account data older than this falls back to the statusLine (a couple of missed polls).
    var accountMaxAge: TimeInterval { max(10 * 60, accountInterval * 2.5) }

    /// Last successful account fetch (nil = none yet / feature off) and last error, for the panel.
    private(set) var account: AccountUsage?
    private(set) var accountError: AccountUsageError?

    @ObservationIgnored private let live: Bool
    @ObservationIgnored private let device = DeviceLink()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var stateMTime: Date?
    @ObservationIgnored private let demoStart = Date()
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var fileState: UsageState?
    @ObservationIgnored private var nextAccountPoll = Date.distantPast
    @ObservationIgnored private var accountPolling = false
    @ObservationIgnored private var accountBackoff: TimeInterval = 120
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var nextUpdateCheck = Date.distantPast
    @ObservationIgnored private var updateChecking = false

    /// The statusLine helper sits next to the app executable (Contents/MacOS, or .build/debug in dev).
    static var helperPath: String {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return exe.deletingLastPathComponent().appendingPathComponent("claude-meter-statusline").path
    }

    /// `live: false` = no USB, no timer: used by `--snapshot` to render the panel with demo data.
    init(live: Bool = true) {
        self.live = live
        guard live else {
            demo = true
            setup = .ours
            link = .connected(port: "/dev/cu.usbserial-demo", firmware: "0.1.0")
            return
        }
        // A menu bar app is a prime App Nap candidate: keep the 1 s refresh punctual.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                         reason: "Aggiornamento del display claude-meter")
        device.onStatus = { [weak self] s in
            NSLog("claude-meter link: %@", String(describing: s))
            self?.link = s
        }
        device.start()
        // At login the first fetch often runs before Wi-Fi is up, and after sleep the data is stale:
        // fetch again as soon as the network comes back and right after wake.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            DispatchQueue.main.async { self?.pollAccountSoon(after: 2) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.pollAccountSoon(after: 5)
        }
        refreshSetup()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        nextUpdateCheck = Date().addingTimeInterval(8) // let launch settle before the first check
        tick()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: refresh

    func tick() {
        now = Date()
        if demo {
            state = DemoData.state(start: demoStart, now: now)
        } else {
            reloadStateIfChanged()
            pollAccountIfDue()
            state = UsageState.combined(file: fileState, account: useAccountUsage ? account : nil, now: now,
                                        maxAge: accountMaxAge)
        }
        pollUpdateIfDue()
        device.setMessage(DeviceMessage.build(state: state, now: now))
    }

    private func reloadStateIfChanged() {
        let url = MeterPaths.stateFile
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard mtime != stateMTime else { return }
        stateMTime = mtime
        fileState = mtime == nil ? nil : UsageState.load(from: url)
    }

    /// True when the gauges currently show account data (fresh fetch, feature on).
    var showsAccountUsage: Bool {
        guard useAccountUsage, !demo, let a = account else { return false }
        return now.timeIntervalSince(a.fetchedAt) <= accountMaxAge
    }

    private func pollAccountIfDue() {
        guard live, useAccountUsage, !accountPolling, now >= nextAccountPoll else { return }
        accountPolling = true
        Task.detached {
            let result: Result<AccountUsage, AccountUsageError>
            do { result = .success(try await AccountUsageClient.fetch()) } catch let e as AccountUsageError {
                result = .failure(e)
            } catch {
                result = .failure(.network(error.localizedDescription))
            }
            DispatchQueue.main.async { [weak self] in self?.accountDidFetch(result) }
        }
    }

    /// Brings the next account fetch forward (never later than already planned).
    private func pollAccountSoon(after delay: TimeInterval) {
        guard useAccountUsage else { return }
        let fresh = account.map { Date().timeIntervalSince($0.fetchedAt) < 60 } ?? false
        guard !fresh else { return } // just fetched: no need
        nextAccountPoll = min(nextAccountPoll, Date().addingTimeInterval(delay))
    }

    private func accountDidFetch(_ result: Result<AccountUsage, AccountUsageError>) {
        accountPolling = false
        guard useAccountUsage else { return } // switched off while the request was running
        switch result {
        case let .success(a):
            account = a
            accountError = nil
            accountBackoff = accountInterval
        case let .failure(e):
            accountError = e
            NSLog("claude-meter account usage: %@", String(describing: e)) // never contains the token
        }
        nextAccountPoll = Date().addingTimeInterval(retryDelay(after: result))
        tick()
    }

    func refreshSetup() {
        guard live else { return }
        setup = ClaudeSettings.status(helper: Self.helperPath)
    }

    // MARK: app updates

    private func pollUpdateIfDue() {
        guard live, checkForUpdates, !demo, !updateChecking, now >= nextUpdateCheck else { return }
        updateChecking = true
        let current = MeterVersion.marketing
        Task.detached { [weak self] in
            var found: ReleaseInfo?
            var ok = true
            do { found = try await UpdateCheck.latestIfNewer(than: current) }
            catch { ok = false; NSLog("claude-meter update check: %@", String(describing: error)) }
            DispatchQueue.main.async { self?.updateDidCheck(found, ok: ok) }
        }
    }

    private func updateDidCheck(_ found: ReleaseInfo?, ok: Bool) {
        updateChecking = false
        guard checkForUpdates else { return } // switched off while the request was running
        if let found { availableUpdate = found }
        // Re-check daily; after a transient failure (offline) try again within the hour.
        nextUpdateCheck = Date().addingTimeInterval(ok ? 24 * 3600 : 3600)
    }

    /// Downloads the release DMG and opens it, so the user drags the new app onto Applications.
    func installUpdate() {
        guard let up = availableUpdate else { return }
        notice = "Scarico Claude Meter \(up.version)…"
        let url = up.dmgURL, version = up.version
        Task.detached { [weak self] in
            do {
                let (tmp, _) = try await URLSession.shared.download(from: url)
                let dest = FileManager.default.temporaryDirectory.appendingPathComponent("ClaudeMeter-\(version).dmg")
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(dest)
                    self?.notice = "Scaricato. Nella finestra che si apre, trascina Claude Meter su Applicazioni "
                        + "(sostituendo la versione attuale), poi riapri l'app."
                }
            } catch {
                DispatchQueue.main.async { self?.notice = "Download non riuscito: \(error.localizedDescription)" }
            }
        }
    }

    func openReleasePage() {
        guard let up = availableUpdate else { return }
        NSWorkspace.shared.open(up.pageURL)
    }

    // MARK: display firmware

    static func bundledFirmwareImage() -> [UInt8]? {
        guard let url = Bundle.main.url(forResource: "firmware", withExtension: "bin"),
              let data = try? Data(contentsOf: url) else { return nil }
        return [UInt8](data)
    }

    private var connectedPort: String? {
        if case let .connected(p, _) = link { return p }
        return nil
    }

    /// Flashes the bundled firmware onto the connected display over USB. Pauses the normal link to free
    /// the port, flashes on a background thread reporting progress, then resumes (the board reboots).
    func updateFirmware() {
        guard !firmwareFlashing, let path = connectedPort else { return }
        guard let image = Self.bundledFirmwareImage() else {
            notice = "Firmware non incluso in questa build dell'app."
            return
        }
        firmwareFlashing = true
        firmwareFlash = .running(0)
        let wasPaused = paused
        paused = true // release the USB port for the flasher
        Task.detached { [weak self] in
            Thread.sleep(forTimeInterval: 1.0) // let the normal link close the port first
            let result: Result<Void, Error>
            do {
                let port = try SerialPort(path: path)
                defer { port.close() }
                let flasher = EspFlasher(port: port)
                try flasher.connect()
                try flasher.flash(image: image) { written, total in
                    let pct = total > 0 ? written * 100 / total : 0
                    DispatchQueue.main.async { self?.firmwareFlash = .running(pct) }
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { self?.firmwareDidFlash(result, restorePaused: wasPaused) }
        }
    }

    private func firmwareDidFlash(_ result: Result<Void, Error>, restorePaused: Bool) {
        firmwareFlashing = false
        paused = restorePaused // resume the link; the board reboots into the new firmware
        switch result {
        case .success:
            firmwareFlash = .done
            notice = "Firmware del display aggiornato. Il display si riavvia."
        case let .failure(e):
            firmwareFlash = .failed(String(describing: e))
            notice = "Aggiornamento firmware non riuscito: \(String(describing: e))"
            NSLog("claude-meter firmware flash: %@", String(describing: e))
        }
    }

    /// When to try again. Local problems retry soon and never escalate; only the service's own
    /// refusals back off (doubling up to 15 min), so we never hammer the endpoint.
    private func retryDelay(after result: Result<AccountUsage, AccountUsageError>) -> TimeInterval {
        switch result {
        case .success:
            return accountInterval
        case .failure(.network):
            return 30                      // offline / Wi-Fi not up yet (the path monitor may come first)
        case .failure(.tokenExpired), .failure(.noCredentials):
            return 60                      // keychain only, no request: resumes as soon as Claude Code refreshes
        case .failure:
            accountBackoff = min(accountBackoff * 2, max(15 * 60, accountInterval))
            return accountBackoff
        }
    }

    // MARK: actions

    func configureClaudeCode() {
        do {
            let backup = try ClaudeSettings.install(helper: Self.helperPath)
            notice = "Fatto. Le sessioni di Claude Code gia' aperte vanno riavviate."
                + (backup.map { "\nBackup: \($0.lastPathComponent)" } ?? "")
        } catch {
            notice = error.localizedDescription
        }
        refreshSetup()
    }

    func removeClaudeCodeConfiguration() {
        do {
            let removed = try ClaudeSettings.uninstall()
            notice = removed ? "Barra di stato rimossa da Claude Code." : "Nessuna configurazione di Claude Meter da rimuovere."
        } catch {
            notice = error.localizedDescription
        }
        refreshSetup()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            notice = "Avvio al login non disponibile: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: derived

    var menuBarSymbol: String {
        let worst = [state?.fiveHour, state?.sevenDay].compactMap { $0 }.filter { $0.isValid(at: now) }.map(\.pct).max() ?? 0
        switch worst {
        case ..<34: return "gauge.with.dots.needle.0percent"
        case ..<67: return "gauge.with.dots.needle.33percent"
        case ..<90: return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.100percent"
        }
    }
}
