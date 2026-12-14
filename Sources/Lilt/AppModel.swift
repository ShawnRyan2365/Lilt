import SwiftUI
import Observation
import LiltCore

/// Identify the running bundle consistently across the window, diagnostics and exports.
enum AppBuild {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
    static let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未打包"
    static let revision = Bundle.main.object(forInfoDictionaryKey: "LiltSourceRevision") as? String ?? "未记录"
    static let timestamp = Bundle.main.object(forInfoDictionaryKey: "LiltBuildTime") as? String ?? "未记录"
    static var title: String { "Lilt \(version)" }
    static var description: String { "\(title)（构建 \(number)）" }
    static var date: String {
        guard let date = ISO8601DateFormatter().date(from: timestamp) else { return timestamp }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

/// What the authorization sheet was opened for. One value, so "add" and "replace" cannot leak into each other.
struct AddRequest: Identifiable {
    let id = UUID()
    var replacing: UUID?
    var kind: AuthKind = .oauth
    /// Opens on saving the current login rather than on a way of authorizing anew.
    var current = false
    /// Opens on importing an official full-login JSON document.
    var credential = false
}
/// The one thing the user most needs to know about the applied account, with the next step when there is one.
struct Notice: Equatable {
    enum Action: Equatable {
        case reauthorize(UUID), refresh(UUID), refreshAll, openScope, confirmApplied, adoptScope, resolveDual
        var title: String {
            switch self {
            case .reauthorize: "重新授权"
            case .refresh: "刷新"
            case .refreshAll: "刷新全部额度"
            case .openScope: "查看接入"
            case .confirmApplied: "知道了"
            case .adoptScope, .resolveDual: "处理"
            }
        }
        /// These continue in the management window, so the menu bar panel has to open it.
        var needsWindow: Bool { switch self { case .reauthorize, .openScope, .adoptScope, .resolveDual: true; default: false } }
    }
    var symbol: String
    var text: String
    var detail: String?
    var warning = false
    var action: Action?
}

@MainActor @Observable
final class AppModel {
    var library = Library()
    /// Projects with an account of their own (see `ProjectBinding`). Kept in `projects.json`, apart from the accounts.
    private(set) var projectCatalog = ProjectCatalog()
    /// Projects with an operation under way: bind, rebind, unbind or launch. Their buttons wait.
    private(set) var projectBusy: Set<UUID> = []
    /// `projects.json` could not be read or trusted. Projects are left as they are on disk and none is launched.
    private(set) var projectsAvailable = true
    var demo = false
    var loading = false
    var busy = false
    var loggingIn = false
    /// The sign-in link of the browser login under way, once the CLI has printed it. Shown, never logged or saved.
    var loginLink: URL?
    private(set) var autoRelay = false
    var status = "准备就绪"
    var message: String?
    var version = "检测中…"
    var selectedPage: Page = .overview
    var addRequest: AddRequest?
    /// The user asked to keep the scope's current credential; the window asks once more before it happens.
    var confirmingAdopt = false
    var confirmingDual = false
    private(set) var dualConflict = false
    var appliedPending = false
    var lastEvent = "尚无接力记录"
    var shortcutIssue: String?
    var storageAvailable = true
    /// Advanced by the monitor so time-dependent views (staleness, backoff) re-evaluate without their own timers.
    private(set) var clock = Date.now
    private(set) var scopeIssue: String?
    /// Why the scope could not be read on the last pass, and since when. Nothing is known to be wrong meanwhile, so
    /// relay stays on and nothing is written until a pass reads it again.
    private(set) var scopeUnreadable: String?
    private var scopeUnreadableSince: Date?
    private(set) var relayPause: String?
    private(set) var apiModeDetected = false
    var keepsAPIMode: Bool { library.preferences.keepAPIMode == true }
    var displayedActiveID: UUID? { apiModeDetected || keepsAPIMode || dualConflict || scopeIssue != nil ? nil : library.activeID }
    private(set) var relayRetryAt: Date?
    private let retryClock: () -> Date
    /// Where the selected account's login goes. Files from before there was a choice always meant Lilt's own directory;
    /// anything set up now takes over Claude Code's default login.
    var scopeTarget: ScopeTarget { library.preferences.scopeTarget ?? (library.preferences.scopeEnabled ? .dedicated : .system) }
    var runtime: RuntimeScope { fixtureRuntime ?? RuntimeScope(target: scopeTarget) }
    private var fixtureRuntime: RuntimeScope?
    /// Lilt is putting logins into Claude Code's default login, so a plain `claude` in any terminal uses them.
    var managesDefaultLogin: Bool { library.preferences.scopeEnabled && scopeTarget == .system }
    /// What the place Lilt writes to is called on screen.
    var scopeName: String { scopeTarget == .system ? "默认登录" : "Lilt 作用域" }
    let login = CLILogin()
    private var savedLibrary: Library?
    private var savedPending = false
    private var savedAPIMode = false
    private var backoffs: [UUID: Backoff] = [:]
    private var failures: [UUID: UsageFailure] = [:]
    /// Lilt's own usage requests in the last hour, and when each account was last seen active; both only feed the
    /// `usage-429` lines in `switches.log`.
    private var requestTally = UsageRequestTally()
    private var lastActiveAt: [UUID: Date] = [:]
    /// A 429 holds back the account it was for; refusals of two accounts close together pause every read (`UsageRateLimit`).
    private var rateLimit = UsageRateLimit()
    private var rateLimitedUntil: Date { rateLimit.pausedUntil }
    /// A login about to expire is renewed while its quota reads wait; failed renewals back off here, apart from reads.
    private var renewalBackoffs: [UUID: Backoff] = [:]
    /// When the monitor last renewed a spare login because its token was refused (`UsagePolling.renewsAfterRefusal`).
    private var refusalRenewals: [UUID: Date] = [:]
    /// Requests for one account share one answer (`refreshes`); requests of any account start two seconds apart.
    private let spacing = RequestSpacing()
    private var refreshes: [UUID: Task<Void, Never>] = [:]
    /// Status line events went missing for these accounts; their next pass asks the endpoint unless exhaustion says to wait.
    private var forcePoll: Set<UUID> = []
    /// Live quota from Claude Code's status line (see `StatusLineBridge`).
    var liveUsageEnabled: Bool { library.preferences.liveUsage != false }
    private(set) var statusLineIssue: String?
    private var reportedLiveGap = false
    private var lastSwitchAt = Date.distantPast
    private var lastFailureLogged: (text: String, at: Date)?
    private var lastStatusLineCheck = Date.distantPast
    private var lastStatusLineRepair = Date.distantPast
    private var latch = RelayLatch()
    /// One automatic hand-off at a time, from trigger through the reads to the write. A newer reading that arrives
    /// meanwhile asks for another pass (`relayAgain`) instead of starting a second operation. Turning relay off, a
    /// switch by hand or another account taking over bumps `relayGeneration`, which ends the running one.
    private var relayRunning = false
    private var relayAgain = false
    private var relayGeneration = 0
    private var noCandidateFailures = 0
    /// What the last switch was seen to cost (see `UsagePace.switchAllowance`), and the reading it is measured from.
    private var switchAllowance: Thresholds = 0
    private var pendingJump: (account: UUID, confirmed: UsageSnapshot)?
    /// A session reported quota of the account just switched to. That is one session; others may not have followed.
    private(set) var sessionConfirmed = false
    /// Who automatic relay just left, and when. `RelayPolicy.coolingDown` decides whether that still blocks them.
    private var departedID: UUID?
    private var departedAt: Date?
    /// Recent readings of the account in use, oldest first, for `UsagePace`. Emptied when another account takes over.
    private var paceReadings: [UsageSnapshot] = []
    private var paceAccount: UUID?
    private var scopeCheckedAt = Date.distantPast
    private var scopeRetryAt = Date.distantPast
    private var scopeReadFailures = 0
    private var preparedAt = Date.distantPast
    /// When the last status line reading was taken, for the 接入 page. Kept here so drawing the page reads no file.
    private(set) var liveUsageSampledAt: Date?
    /// One scope sequence at a time: a check and what it takes in, or a switch. Their reads and writes run on the I/O
    /// queue, so without this a pass of the monitor and a switch by hand could each read the scope halfway through the
    /// other changing it.
    private var scopeHeld = false
    private var scopeWaiting: [CheckedContinuation<Void, Never>] = []
    /// Renewals in flight, one per account. A switch and a background read of the same account share one, so the two
    /// never spend the same refresh token: the second spend is refused, and the account would need a new login.
    private var renewals: [UUID: Task<Credential, Error>] = [:]
    /// The library as it should be on disk, waiting for the I/O queue. Updates arriving meanwhile fold into one write.
    private var unsaved: Library?
    private var saving = false
    private var monitor: Task<Void, Never>?
    private var liveMonitor: Task<Void, Never>?
    private var usageFetch: (Credential) async throws -> UsageSnapshot = { try await UsageClient().fetch($0) }
    private var tokenRenew: (Credential) async throws -> Credential = { try await TokenRenewer().renew($0) }
    /// Where a project's login goes. Regression checks replace it with in-memory credential stores.
    private var projectRuntime: (ProjectBinding) -> RuntimeScope = { RuntimeScope(project: $0) }
    /// Terminal sessions `lilt` opened (`sessions.json`); see the extension at the end of this file.
    private(set) var sessionCatalog = SessionCatalog()
    private(set) var sessionsAvailable = true
    private var sessionBusy: Set<UUID> = []
    /// Recent readings of the account each session holds, for the session's own pace (`UsagePace`).
    private var sessionPace: [UUID: (account: UUID, readings: [UsageSnapshot])] = [:]
    private var sessionRuntime: (UUID) -> RuntimeScope = { RuntimeScope(session: $0) }
    private var leaseAlive: (SessionLease) -> Bool = { ProcessLease.alive($0) }
    /// Asks a terminal's Claude Code to quit, for `lilt end` when the user said to close the terminals still on it.
    private var leaseEnd: (SessionLease) -> Void = { ProcessLease.terminate($0) }
    private var requestGap: TimeInterval = 2
    /// The profile endpoint, asked only when a scope's own records cannot say whose login it holds. Regression checks
    /// replace it so that no fixture token ever leaves the machine.
    private var identityFetch: (Credential) async -> Data? = { await IdentityClient().fetch($0) }
    let updater = Updater()
    enum Page: String, CaseIterable { case overview = "概览", accounts = "账号", projects = "项目", scope = "接入", diagnostics = "诊断"
        var symbol: String {
            switch self {
            case .overview: "square.grid.2x2"; case .accounts: "person.2"; case .projects: "folder"; case .scope: "terminal"; case .diagnostics: "waveform.path.ecg"
            }
        }
    }
    init() {
        retryClock = { .now }
        // An account import a crash interrupted is finished or undone before the library is read.
        do { try AccountVaultTransfer.recover() } catch { message = (error as? ImportFailure)?.message ?? "上次导入的现场无法自动收尾，请检查后再导入。" }
        do { library = try Disk.load() } catch { storageAvailable = false; message = "账号资料无法读取，已停止写入。请先检查本地数据；不会以空列表覆盖。" }
        loadProjects()
        loadSessions()
        let held = restoreUsageHolds()
        // Being told to wait, or a dropped connection, is not a lasting problem with an account; earlier versions kept it as one.
        // An account still serving a server 429's wait keeps saying so.
        let passing: Set<String> = ["额度接口限流，已按服务端要求延后重试。", UsageFailure.rateLimited(0).message, UsageFailure.network.message]
        for index in library.accounts.indices where library.accounts[index].issue.map(passing.contains) == true && !held.contains(library.accounts[index].id) {
            library.accounts[index].issue = nil
        }
        if storageAvailable {
            do { try CLILogin.cleanupStaleLogins() } catch { message = "上次授权的临时资料未能清理，请检查钥匙串与目录权限。" }
        }
        restoreRelayPreference()
        if storageAvailable, library.preferences.scopeEnabled {
            do { observeAPIMode(try runtime.hasAPIOverride()) } catch { noteUnreadable(error) }
        }
        if storageAvailable, managesDefaultLogin, liveUsageEnabled, !apiModeDetected { connectStatusLine() }
        Task { version = await CLILogin.version() }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                self.updater.checkIfDue(enabled: self.autoUpdateCheck)
                await self.tick()
            }
        }
        // Status line events are taken in every second, on their own: a usage request, a switch or a stalled
        // keychain in the 15-second pass never delays them.
        liveMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.ingestLiveUsage()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    /// A fully local model for previews and regression checks: no disk, keychain, network or monitor task.
    init(preview library: Library, retryClock: @escaping () -> Date = { .now }) {
        self.retryClock = retryClock
        demo = true
        self.library = library
        restoreRelayPreference()
    }
    /// A live model whose scope is an in-memory fixture, for regression checks of how the scope is watched. Lilt's own
    /// files still go under `Disk.root`, so the caller must point the home directory at a fixture first.
    init(fixture library: Library, runtime: RuntimeScope, usageFetch: ((Credential) async throws -> UsageSnapshot)? = nil,
         projects: ProjectCatalog = ProjectCatalog(), projectRuntime: ((ProjectBinding) -> RuntimeScope)? = nil,
         identityFetch: ((Credential) async -> Data?)? = nil, tokenRenew: ((Credential) async throws -> Credential)? = nil,
         sessions: SessionCatalog = SessionCatalog(), sessionRuntime: ((UUID) -> RuntimeScope)? = nil,
         leaseAlive: ((SessionLease) -> Bool)? = nil, leaseEnd: ((SessionLease) -> Void)? = nil) {
        retryClock = { .now }
        self.library = library
        fixtureRuntime = runtime
        projectCatalog = projects
        sessionCatalog = sessions
        if let sessionRuntime { self.sessionRuntime = sessionRuntime }
        if let leaseAlive { self.leaseAlive = leaseAlive }
        if let leaseEnd { self.leaseEnd = leaseEnd }
        if let usageFetch { self.usageFetch = usageFetch }
        if let tokenRenew { self.tokenRenew = tokenRenew }
        if let projectRuntime { self.projectRuntime = projectRuntime }
        self.identityFetch = identityFetch ?? { _ in nil }
        restoreUsageHolds()
        restoreRelayPreference()
    }
    private func restoreRelayPreference() {
        autoRelay = library.preferences.autoRelay == true && relayBlocker == nil
        relayPause = library.preferences.autoRelay == true ? relayBlocker : library.preferences.autoRelayStopReason
    }
    /// The relay order: the user's own, or the sorted one while automatic sorting is on. `library.accounts` keeps the
    /// user's arrangement either way, so turning sorting off brings it back.
    var accounts: [Account] { autoSort ? RelayOrder.sorted(library.accounts, at: max(clock, .now)) : library.accounts }
    /// Looked up in the stored list: the order does not matter here, and sorting on every lookup was most of its cost.
    var active: Account? { library.accounts.first { $0.id == library.activeID } }
    var enabledCount: Int { accounts.filter(\.enabled).count }
    var thresholds: Thresholds { library.preferences.thresholds }
    /// When relay hands off, in the words the overview and the panel use.
    var handOffRule: String {
        let t = thresholds
        if t.fiveHour == t.sevenDay { return "剩余 ≤\(t.fiveHour.formatted())% 时换下一个" }
        return "5 小时剩余 ≤\(t.fiveHour.formatted())% 或 7 天剩余 ≤\(t.sevenDay.formatted())% 时换下一个"
    }
    /// Off unless the user turns it on. Nil in an older preferences file means off.
    var soonerWeekly: Bool { library.preferences.soonerWeekly == true }
    /// Off unless the user turns it on. Nil in an older preferences file means off.
    var autoSort: Bool { library.preferences.autoSort == true }
    var canAdd: Bool { !demo && !busy && storageAvailable }
    var setupComplete: Bool { !accounts.isEmpty && library.preferences.scopeEnabled && active != nil }
    func save() {
        guard !demo else { return }
        persist(library)
    }
    /// Written on the I/O queue; every quota reading saves, and a write waits for `fsync`.
    private func persist(_ value: Library) {
        guard storageAvailable else { return }
        unsaved = value
        guard !saving else { return }
        saving = true
        Task {
            while let next = unsaved, storageAvailable {
                unsaved = nil
                do { try await IOQueue.run { try Disk.save(next) } } catch { failStorage() }
            }
            unsaved = nil; saving = false
        }
    }
    /// For the few changes whose caller has to know at once that they reached the disk.
    private func saveNow() {
        guard !demo, storageAvailable else { return }
        unsaved = nil
        do { try IOQueue.sync { try Disk.save(library) } } catch { failStorage() }
    }
    /// Lilt is quitting: what is still waiting is written before it goes.
    func flushSaves() {
        guard let next = unsaved else { return }
        unsaved = nil
        IOQueue.sync { try? Disk.save(next) }
    }
    private func failStorage() {
        autoRelay = false; storageAvailable = false
        relayPause = "本地数据保存失败，请检查存储后重新打开 Lilt。"
        lastEvent = relayPause!; message = "本地数据保存失败，自动接力已停止。"
    }
    /// Preferences belong to the real library even while a demo is on screen, so a change made there still sticks.
    private func updatePreferences(_ change: (inout Preferences) -> Void) {
        change(&library.preferences)
        if demo, var real = savedLibrary { change(&real.preferences); savedLibrary = real; persist(real) } else { save() }
    }
    // Setting one keeps the other where it was: until now files without a weekly figure used the 5-hour one for both.
    func setFiveHourThreshold(_ value: Double) {
        updatePreferences { $0.weeklyThreshold = $0.weeklyThreshold ?? $0.threshold; $0.threshold = min(20, max(0, value)) }
    }
    func setSevenDayThreshold(_ value: Double) { updatePreferences { $0.weeklyThreshold = min(20, max(0, value)) } }
    /// The two cannot both be on. Sorting keeps an account until it reaches the threshold; the weekly preference
    /// would hand it off while it still has room.
    func setSoonerWeekly(_ on: Bool) { updatePreferences { $0.soonerWeekly = on; if on { $0.autoSort = false } } }
    func setAutoSort(_ on: Bool) { updatePreferences { $0.autoSort = on; if on { $0.soonerWeekly = false } } }
    func setShortcut(_ key: UInt32) { updatePreferences { $0.shortcutKey = key } }
    /// On unless the user turns it off. Nil in an older preferences file means on.
    var autoUpdateCheck: Bool { library.preferences.autoUpdateCheck != false }
    func setAutoUpdateCheck(_ on: Bool) { updatePreferences { $0.autoUpdateCheck = on } }
    /// The early hand-off tiers in force (`EarlyHandOff`).
    var earlyRules: EarlyHandOff { library.preferences.earlyRules }
    func setEarlyHandOff(_ rules: EarlyHandOff) { updatePreferences { $0.earlyHandOff = rules } }
    /// Points a minute the account in use is being spent, as relay measures it; nil while no pace is measured.
    var activePace: Thresholds? {
        let now = max(clock, .now)
        guard !demo, let active, paceAccount == active.id, let usage = active.usage else { return nil }
        let rate = UsagePace.perMinute(usage, after: paceReadings, at: now, lifetime: lifetime(of: usage))
        return rate.fiveHour > 0 || rate.sevenDay > 0 ? rate : nil
    }

    // MARK: Accounts other CLIs hold, and the `lilt` command

    /// Accounts the default login leaves alone: fixed to a project, or taken by a terminal session (`lilt`), whether
    /// in its scope or waiting in its pool. Relay never hands off to them and a manual switch to one is refused.
    var reservedAccountIDs: Set<UUID> { projectCatalog.reservedAccountIDs.union(sessionCatalog.reservedAccountIDs) }
    /// A CLI holds this account's login and renews it itself: the default login's, a project's or a terminal session's.
    /// Lilt never renews such a login, so the two never spend the same refresh token; it reads back what the CLI renewed.
    func heldByCLI(_ id: UUID) -> Bool {
        id == library.activeID || projectCatalog.reservedAccountIDs.contains(id) || sessionCatalog.heldAccountIDs.contains(id)
    }
    /// Whether terminal sessions skip permission prompts (`lilt bypass`), as `ccl` does by default.
    var sessionBypass: Bool { library.preferences.sessionBypass != false }
    func setSessionBypass(_ on: Bool) { updatePreferences { $0.sessionBypass = on } }
    /// What `lilt ls` prints: every account in relay order, and the terminal sessions running.
    func commandLineList() -> ControlReply {
        let projects = projectCatalog.reservedAccountIDs, held = sessionCatalog.heldAccountIDs, pooled = sessionCatalog.reservedAccountIDs
        let now = Date.now
        let rows = accounts.map { account in
            let usage = account.usage
            return ControlAccount(id: account.id, label: account.label, active: account.id == displayedActiveID && managesDefaultLogin,
                                  enabled: account.enabled, project: projects.contains(account.id),
                                  sessionHeld: held.contains(account.id), sessionSpare: pooled.contains(account.id) && !held.contains(account.id),
                                  fiveHour: usage.flatMap { $0.lastKnownRemaining($0.fiveHour, at: now) },
                                  sevenDay: usage.flatMap { $0.lastKnownRemaining($0.sevenDay, at: now) },
                                  noWeeklyLimit: usage?.hasNoWeeklyLimit == true, sampledAt: usage?.sampledAt,
                                  fable: usage.flatMap { $0.lastKnownRemaining($0.fable, at: now) })
        }
        return ControlReply(ok: true, accounts: rows, sessions: sessionSummaries, bypass: sessionBypass)
    }
    /// Work that quitting for an update must not cut off. A token renewal runs under both flags, and stopping halfway
    /// through one could lose the only copy of a newly issued refresh token.
    var updateBlocker: String? {
        if loggingIn { return "正在添加账号，完成后再更新" }
        if busy { return "正在切换账号，完成后再更新" }
        if loading { return "正在读取额度，稍后再更新" }
        if saving || unsaved != nil { return "正在保存账号资料，稍后再更新" }
        return nil
    }
    func checkForUpdates() {
        Task {
            await updater.check(manual: true)
            switch updater.phase {
            case .current: status = "已是最新版本"
            case .available(let release): status = "发现新版本 \(release.version)"
            case .failed(let reason, _): status = reason
            default: break
            }
        }
    }
    func installUpdate() {
        Task {
            await updater.install { [weak self] in self?.updateBlocker }
            if case .failed(let reason, _) = updater.phase { status = "更新没有完成：\(reason)" }
        }
    }
    /// What still stands between the user and live automatic relay, in a few words; nil when it can be turned on.
    /// The demo has no prerequisites.
    var relayBlocker: String? {
        guard !demo else { return nil }
        if !storageAvailable { return "先恢复本地数据存储" }
        if apiModeDetected || keepsAPIMode { return "先选择订阅账号切回订阅模式" }
        if !library.preferences.scopeEnabled { return "先接管 Claude Code 默认登录" }
        guard let active else { return "先选一个账号" }
        // Without a reading for the account in use there is nothing to tell Lilt when to hand off.
        if active.usageCapability == .unavailable { return "当前账号读不到额度" }
        // Accounts fixed to a project never take over the default login, so they do not count as spares.
        if !accounts.contains(where: { $0.id != active.id && !reservedAccountIDs.contains($0.id) && $0.enabled && $0.usageCapability != .unavailable }) { return "还需要一个能读额度的备用账号（项目和独立会话用着的不算）" }
        return nil
    }
    /// Turning it on is the user's standing consent for Lilt to write the next account's credentials into the scope at the threshold.
    func setAutoRelay(_ on: Bool) {
        if on, let relayBlocker { status = relayBlocker; return }
        relayGeneration += 1
        noCandidateFailures = 0
        autoRelay = on
        relayPause = nil; relayRetryAt = nil
        if on { latch = RelayLatch() }
        if demo { library.preferences.autoRelay = on; library.preferences.autoRelayStopReason = nil }
        else { updatePreferences { $0.autoRelay = on; $0.autoRelayStopReason = nil } }
    }
    /// Relay stopped itself. The saved switch goes off too, so a relaunch does not quietly resume it.
    func stopRelay(because reason: String) {
        relayGeneration += 1
        autoRelay = false
        relayRetryAt = nil
        relayPause = reason; status = "自动接力已停止：\(reason)"; lastEvent = reason
        library.preferences.autoRelay = false
        library.preferences.autoRelayStopReason = reason
        if !demo { logFailure("relay-stopped", reason) }
        if !demo, storageAvailable { save() }
    }
    /// Waiting for quota or a cooldown is not withdrawal of the user's consent.
    private func waitForRelay(because reason: String, until retryAt: Date) {
        relayPause = reason; relayRetryAt = retryAt
        status = "自动接力等待中"; lastEvent = reason
    }
    var relayExplanation: String? {
        guard let relayPause else { return nil }
        return "\(autoRelay ? "等待" : "已停止")：\(relayPause)"
    }
    /// The monitor only observes API settings. It never clears them without a manual account selection.
    /// True when Lilt must not write this pass: API mode, or a settings file that could not be read. Another tool
    /// writing the file in place can be caught halfway, so that waits for the next pass rather than stopping relay.
    @discardableResult private func checkAPIMode() async -> Bool {
        let runtime = self.runtime
        do { observeAPIMode(try await IOQueue.run { try runtime.hasAPIOverride() }); return apiModeDetected }
        catch { noteUnreadable(error); return true }
    }
    /// Runs `work` once no other scope sequence is running (see `scopeHeld`). Sequences already inside one call the
    /// parts they need directly, never this, so it is never waited for from inside itself.
    private func exclusively<T>(_ work: () async throws -> T) async rethrows -> T {
        if scopeHeld { await withCheckedContinuation { scopeWaiting.append($0) } } else { scopeHeld = true }
        defer { if scopeWaiting.isEmpty { scopeHeld = false } else { scopeWaiting.removeFirst().resume() } }
        return try await work()
    }
    private func noteUnreadable(_ error: Error) {
        if scopeUnreadableSince == nil { scopeUnreadableSince = .now; status = "暂时读不到\(scopeName)，稍后重试" }
        scopeUnreadable = (error as? LocalizedError)?.errorDescription ?? "读取失败，稍后重试。"
        if let since = scopeUnreadableSince, Date.now.timeIntervalSince(since) >= 120 {
            logFailure("scope-unreadable", scopeUnreadable)
        }
    }
    private func noteDualConflict(_ error: DualRuntimeConflict) {
        dualConflict = true; scopeIssue = error.message
        if managesDefaultLogin { Task { await IOQueue.perform { StatusLineBridge.setLabel(nil) } } }
        stopRelay(because: "钥匙串与本地文件中的登录不一致，需要选择唯一登录。")
    }
    func observeAPIMode(_ detected: Bool) {
        guard detected != apiModeDetected else { return }
        apiModeDetected = detected
        if detected {
            relayPause = "检测到 API 配置；选择保留 API，或点击订阅账号切回。"
            relayRetryAt = nil; status = "检测到 API 模式，等待你的选择"
        } else {
            relayPause = keepsAPIMode ? "API 配置已移除；点击订阅账号恢复管理。" : nil
            status = "API 配置已移除"
        }
    }
    func keepAPI() {
        guard apiModeDetected, !busy else { return }
        setAutoRelay(false)
        updatePreferences { $0.keepAPIMode = true }
        status = "已保留 API 模式；点击任一订阅账号即可切回"
    }
    func requestAdd(_ kind: AuthKind = .oauth, replacing id: UUID? = nil) {
        guard canAdd else { return }
        if let id {
            guard let account = accounts.first(where: { $0.id == id }) else { return }
            // A long-lived token that cannot read quota is replaced by a browser login, not by another token.
            addRequest = AddRequest(replacing: id, kind: account.usageCapability == .unavailable ? .oauth : account.kind)
        } else { addRequest = AddRequest(kind: kind) }
    }
    func update(_ id: UUID, _ change: (inout Account) -> Void) {
        guard let index = library.accounts.firstIndex(where: { $0.id == id }) else { return }
        change(&library.accounts[index]); save()
    }
    /// Turns the 429 waits saved before a relaunch back into backoffs, so no waiting account is asked again early.
    @discardableResult
    private func restoreUsageHolds() -> Set<UUID> {
        let holds = UsageHold.restore(&library.accounts, at: .now)
        for (id, until) in holds { backoffs[id] = Backoff(heldUntil: until); failures[id] = .rateLimited(nil) }
        return Set(holds.keys)
    }
    /// Turning an account off says which projects can no longer start; turning one on lets a paused hand-off look again
    /// at once rather than at its retry time.
    func setEnabled(_ enabled: Bool, id: UUID) {
        update(id) { $0.enabled = enabled }
        if enabled { relayRetryAt = nil; return }
        let bound = projectCatalog.projects(using: id)
        if !bound.isEmpty { message = "已停用。固定给它的 \(bound.count) 个项目在重新启用或换绑前无法启动。" }
    }
    /// Manual moves only apply to the user's own order; while sorting is on the list is not theirs to arrange.
    func move(_ id: UUID, by offset: Int) {
        guard !busy, !autoSort, let index = library.accounts.firstIndex(where: { $0.id == id }) else { return }
        let next = index + offset; guard library.accounts.indices.contains(next) else { return }
        library.accounts.swapAt(index, next); save()
    }
    /// Drop semantics: the dragged account takes the target's place and the ones between shift by one.
    func move(_ id: UUID, to target: UUID) {
        guard !busy, !autoSort, id != target, let from = library.accounts.firstIndex(where: { $0.id == id }),
              let to = library.accounts.firstIndex(where: { $0.id == target }) else { return }
        let account = library.accounts.remove(at: from); library.accounts.insert(account, at: to); save()
    }
    func remove(_ id: UUID) {
        guard !busy else { return }
        guard library.activeID != id else { message = "此账号正在使用。请先切换到另一个账号，再删除本地记录。"; return }
        let bound = projectCatalog.projects(using: id)
        guard bound.isEmpty else {
            message = "这个账号固定给了 \(bound.count) 个项目（\(bound.map(\.name).joined(separator: "、"))）。先在项目页换绑或解绑，再删除。"; return
        }
        guard sessionCatalog.session(containing: id) == nil else { message = "这个账号正在终端的独立会话里用；会话结束后再删除。"; return }
        do {
            if !demo { try AccountVault.delete(account: id.uuidString) }
            if !demo { try? AccountVault.delete(account: Keychain.identityAccount(id)) }
            library.accounts.removeAll { $0.id == id }; backoffs[id] = nil; failures[id] = nil
            save()
        } catch { message = "本地凭据未能删除。" }
    }
    /// Returns the reason when nothing was saved, so the sheet can show it in place.
    func addToken(label: String, token: String, replacing id: UUID? = nil) async -> String? {
        guard canAdd else { return "当前无法保存凭据。" }
        do {
            let credential = try Credential.manual(token)
            try store(credential, label: label, kind: .setupToken, replacing: id)
            status = "Token 已安全保存；能力待验证"
            await syncScope(afterReplacing: id)
            return nil
        } catch { return (error as? AppFailure)?.message ?? "无法保存凭据。" }
    }
    /// Imports a full-login JSON document without making it the active account. The profile endpoint is used for
    /// duplicate detection when the access token is valid; wrapper metadata alone never proves a duplicate. Renewal
    /// and quota verification happen only after the credential is safely stored.
    func importOAuthCredential(from url: URL, label: String, replacing id: UUID? = nil) async -> String? {
        guard canAdd else { return "当前无法保存凭据。" }
        busy = true; status = "正在读取登录凭证…"
        defer { busy = false }
        var saved: UUID?
        do {
            let data = try await IOQueue.run {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= OAuthCredentialFile.maximumBytes else {
                    throw ImportFailure("凭证文件不存在、为空或超过 64 KB。")
                }
                return try Data(contentsOf: url)
            }
            let parsed = try OAuthCredentialFile.parseDocument(data)
            let credential = Credential(data: parsed.credential)
            let ids = accounts.map(\.id)
            let identical = await IOQueue.perform {
                ids.first { account in
                    guard let stored = try? AccountVault.read(account: account.uuidString) else { return false }
                    return OAuthDocument.accessToken(stored) == credential.token
                        && OAuthDocument.refreshToken(stored) == OAuthDocument.refreshToken(credential.data)
                }
            }
            if let identical, let owner = accounts.first(where: { $0.id == identical }) {
                status = "凭证未导入"
                return "这份登录已经保存为“\(owner.label)”，不用再导入。"
            }
            status = "正在核对账号身份…"
            let verified = await identityFetch(credential)
            if let twin = twin(of: verified, besides: id) {
                status = "凭证未导入"
                return "文件里是和“\(twin.label)”同一个 Claude 账号，没有重复保存。"
            }
            let identity = CurrentLoginPlan.identityRecord(verified: verified, recorded: parsed.identity)
            let fileLabel = url.deletingPathExtension().lastPathComponent
            let suggested = parsed.suggestedLabel ?? (fileLabel == ".credentials" ? nil : fileLabel)
            try store(credential, label: label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? suggested ?? "" : label,
                      kind: .oauth, replacing: id, identity: identity)
            saved = id ?? accounts.last?.id
            guard saved != nil else { throw AppFailure("账号资料写入失败。") }
            status = id == nil ? "登录凭证已安全保存；当前账号没有改动" : "登录凭证已安全保存"
        } catch {
            status = "凭证未导入"
            return (error as? ImportFailure)?.message ?? (error as? AppFailure)?.message ?? "无法读取登录凭证，现有账号没有改动。"
        }
        busy = false
        await syncScope(afterReplacing: id)
        if let saved, accounts.first(where: { $0.id == saved })?.usageCapability != .unavailable { await refresh(saved, manually: true) }
        else if saved != nil { status = "凭证已保存；它没有读额度的权限（缺 user:profile）" }
        return nil
    }
    /// A new credential for the account in use belongs in the scope too; otherwise Lilt and the CLI would hold
    /// two different logins under one name without anyone being told.
    private func syncScope(afterReplacing id: UUID?) async {
        guard let id, !demo else { return }
        // A new login for an account fixed to projects goes into their scopes too, or they would keep the old one.
        if let account = accounts.first(where: { $0.id == id }) {
            for project in projectCatalog.projects(using: id) where project.phase != .preparing {
                do { try await syncProject(project, target: account, reauthorized: true) } catch { failProject(project.id, error) }
            }
        }
        // Likewise a terminal session holding it.
        await reauthorizeSession(holding: id)
        guard id == library.activeID, library.preferences.scopeEnabled else { return }
        // Whatever the scope held for this account is superseded by what the user just saved.
        let runtime = self.runtime
        await exclusively { await IOQueue.perform { if (try? runtime.check()) == nil { try? runtime.rebaseline() } } }
        await apply(id)
    }
    /// True while `credential` is still what is stored for the account. An answer that arrives after the stored
    /// credential was replaced describes the old one and must not be recorded against the new one.
    private func isCurrent(_ credential: Credential, for id: UUID) async -> Bool {
        guard let stored = await IOQueue.perform({ (try? AccountVault.read(account: id.uuidString)) ?? nil }) else { return false }
        return OAuthDocument.accessToken(stored) == credential.token
    }
    /// The other account, if any, that is the same Claude account as this identity.
    private func twin(of identity: Data?, besides id: UUID?) -> Account? {
        guard let account = OAuthDocument.Identity(oauthAccount: identity).account else { return nil }
        return accounts.first { $0.id != id && OAuthDocument.Identity(oauthAccount: self.identity(for: $0.id)).account == account }
    }
    private func store(_ credential: Credential, label: String, kind: AuthKind, replacing id: UUID? = nil, identity: Data? = nil) throws {
        try credential.validate()
        if let id, !accounts.contains(where: { $0.id == id }) { throw AppFailure("要更新的账号已不存在，未保存任何凭据。") }
        // Without a server-verified stable identity, do not deduplicate by nickname or token.
        let accountID = id ?? UUID()
        try AccountVault.write(credential.data, account: accountID.uuidString)
        // Whose login this is, when the CLI recorded it. A credential without one must not inherit the previous owner's.
        if let identity { try AccountVault.write(identity, account: Keychain.identityAccount(accountID)) }
        else { try? AccountVault.delete(account: Keychain.identityAccount(accountID)) }
        // A login that states its scopes without user:profile is refused by the usage endpoint every time. Saying so
        // now spares it a read that can only fail, or earn a 429.
        let usage: Capability = OAuthDocument.lacksUsageScope(credential.data) ? .unavailable : .unknown
        let issue = usage == .unavailable ? UsageFailure.permission.message : nil
        if let id {
            update(id) { $0.kind = kind; $0.usageCapability = usage; $0.hotSwitchCapability = .unknown; $0.usage = nil; $0.expiresAt = credential.expiresAt; $0.issue = issue; $0.refreshRejected = nil; $0.usageRetryAt = nil }
            failures[id] = nil; backoffs[id] = nil; renewalBackoffs[id] = nil; refusalRenewals[id] = nil
        } else {
            var account = Account(id: accountID, label: label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "新账号 \(accounts.count + 1)" : label, kind: kind)
            account.expiresAt = credential.expiresAt
            account.usageCapability = usage; account.issue = issue
            library.accounts.append(account)
        }
        // A new login has to be on disk before the caller is told it was saved.
        saveNow()
        if !storageAvailable {
            if id == nil { try? AccountVault.delete(account: accountID.uuidString); library.accounts.removeAll { $0.id == accountID } }
            throw AppFailure("凭据保存后账号资料写入失败，请检查存储。")
        }
    }
    func browserLogin(label: String, replacing id: UUID? = nil) async -> String? {
        guard canAdd else { return "当前无法发起授权。" }
        let failure = await login(label: label, replacing: id)
        if failure == nil { await syncScope(afterReplacing: id) }
        return failure
    }
    private func login(label: String, replacing id: UUID?) async -> String? {
        busy = true; loggingIn = true; loginLink = nil; status = "正在向官方 CLI 要授权链接"
        defer { busy = false; loggingIn = false; loginLink = nil }
        do {
            let (credential, recorded) = try await login.login { [weak self] link in
                self?.loginLink = link; self?.status = "请打开授权链接完成官方授权"
            }
            // Normally the CLI has written it down; if not, the profile endpoint says whose login this is.
            let identity = if let recorded { recorded } else { await IdentityClient().fetch(credential) }
            // The browser decides which account signs in. Two entries for one Claude account share one quota,
            // so relaying between them would achieve nothing.
            if let twin = twin(of: identity, besides: id) {
                status = "授权未保存"
                return "浏览器里登录的是和“\(twin.label)”同一个 Claude 账号，没有保存。先在浏览器里退出或换到另一个账号，再授权一次。"
            }
            try store(credential, label: label, kind: .oauth, replacing: id, identity: identity)
            status = "授权已保存"; return nil
        } catch { status = "授权未完成"; return (error as? AppFailure)?.message ?? "官方授权未完成。" }
    }
    /// Reads a stored secret, and the first time it still lives in the login keychain says so. That move can
    /// ask for the Mac password once; after the file exists, switching does not touch that item again.
    private func storedSecret(_ account: String) throws -> Data? {
        if !demo, !AccountVault.hasFile(account: account) {
            status = "正在把凭据从钥匙串移到本机，这一次之后切换不再询问密码"
        }
        return try AccountVault.read(account: account)
    }
    /// The stored login, read on the I/O queue.
    private func credential(for id: UUID) async throws -> Credential {
        if !demo, !AccountVault.hasFile(account: id.uuidString) { status = "正在把凭据从钥匙串移到本机，这一次之后切换不再询问密码" }
        let data: Data?
        do { data = try await IOQueue.run({ try AccountVault.read(account: id.uuidString) }) }
        catch let failure as ScopeUnreadable { throw failure }
        catch { throw ScopeUnreadable(AppFailure("本地凭据暂时读不出来，稍后自动重试。")) }
        guard let data else { throw AppFailure("没有找到这个账号的本地凭据，请重新授权。") }
        let result = Credential(data: data); try result.validate(); return result
    }
    private func identity(for id: UUID) -> Data? { (try? storedSecret(Keychain.identityAccount(id))) ?? nil }
    /// A stored full login, renewed first when it is about to expire. Never for the account in the scope: there the
    /// official CLI renews it and Lilt reads the result back, so the two cannot spend the same refresh token.
    /// The lead is `RelayPolicy.renewalLead` (one hour), leaving time for retries before expiry and keeping
    /// the token written into the scope well outside the CLI's own five-minute refresh buffer.
    /// `refused` is a credential the usage endpoint just refused (`readAfterRefusal`): it is renewed whatever its
    /// expiry, as long as it is still the stored one.
    private func renewedCredential(for id: UUID, refused: Credential? = nil) async throws -> Credential {
        let renewal: Task<Credential, Error>
        if let running = renewals[id] { renewal = running } else {
            let stored = try await credential(for: id)
            let due = refused.map { $0.data == stored.data } ?? stored.expires(within: RelayPolicy.renewalLead)
            // An account in a project's or a terminal session's scope is renewed by that CLI, like the default login's.
            guard !demo, !heldByCLI(id), stored.refreshable,
                  due else { return stored }
            if let running = renewals[id] { renewal = running } else {
                let renew = tokenRenew
                renewal = Task {
                    let fresh = try await renew(stored)
                    // Saved before anything else uses it: the old refresh token may already be spent.
                    try await IOQueue.run { try AccountVault.write(fresh.data, account: id.uuidString) }
                    return fresh
                }
                renewals[id] = renewal
            }
        }
        defer { if renewals[id] == renewal { renewals[id] = nil } }
        do {
            let fresh = try await renewal.value
            update(id) { $0.expiresAt = fresh.expiresAt; $0.refreshRejected = nil }
            return fresh
        } catch TokenRenewer.Failure.rejected {
            // A dead refresh token leaves automatic relay until the user authorizes again.
            // A later usage sample must not put it back. Network failures and 429 are not this error.
            update(id) { $0.refreshRejected = true }
            throw UsageFailure.authentication
        }
        catch is TokenRenewer.Failure { throw UsageFailure.network }
    }
    /// Compare the scope with what Lilt last wrote there. A renewal by the official CLI is taken in silently when it is
    /// provably the same login; anything else stops automatic work and waits for the user. True when the scope is in order.
    /// Only what was actually read can stop relay. A read that failed (the keychain stalls around sleep and wake) is
    /// tried again on the next pass; earlier versions took it for an outside change and switched relay off.
    @discardableResult
    func reconcileScope() async -> Bool {
        if scopeRetryAt > .now { return false }
        let settled = await exclusively { await reconcileScopeHeld() }
        if settled {
            scopeReadFailures = 0; scopeRetryAt = .distantPast
        } else if scopeUnreadable != nil {
            scopeReadFailures += 1
            let delay = scopeReadFailures < 2 ? 0 : min(60, 15 * pow(2, Double(min(scopeReadFailures - 2, 2))))
            scopeRetryAt = .now.addingTimeInterval(delay)
        }
        return settled
    }
    /// Checks the default login now, whatever retry wait a failed read left, for a caller that must know it is in order.
    func confirmScope() async -> Bool {
        scopeRetryAt = .distantPast
        return await reconcileScope() && !dualConflict && scopeIssue == nil
    }
    /// `reconcileScope` for a caller already running exclusively.
    private func reconcileScopeHeld() async -> Bool {
        guard !demo, library.preferences.scopeEnabled, let active else { return true }
        if await checkAPIMode() || keepsAPIMode { return false }
        let runtime = self.runtime
        do { try await IOQueue.run { try runtime.check() } }
        catch let failure as ScopeUnreadable { noteUnreadable(failure); return false }
        catch let conflict as DualRuntimeConflict { noteDualConflict(conflict); return false }
        catch {
            guard let settled = await settleInterrupted() else { return false }
            if !settled {
                switch await readBack(into: active) {
                case .adopt, .unchanged: break
                case nil: return false // could not tell this time (no network, or the scope did not read); look again on the next pass
                case .unverifiable, .foreign:
                    stopRelay(because: "无法确认当前登录仍属于所选账号，请到“接入”检查并决定采纳还是改回。")
                    scopeIssue = (error as? AppFailure)?.message ?? "登录检查失败。"; status = "\(scopeName)被别处改了，管理已暂停"
                    return false
                }
            }
        }
        // Assigned only when something changes: every assignment redraws whatever reads it, even an equal value.
        dualConflict = false
        if scopeIssue != nil || scopeUnreadable != nil || scopeUnreadableSince != nil { scopeIssue = nil; scopeUnreadable = nil; scopeUnreadableSince = nil }
        return true
    }
    /// A switch the selected storage left halfway leaves its journal pending. Once the scope reads again and holds,
    /// byte for byte, the login Lilt keeps for one of its accounts, the
    /// switch either never landed or landed on that account. Lilt wrote what is there either way, so it is settled
    /// without asking. Nil while the scope does not read; false when nothing is pending or the scope holds anything
    /// else, which the usual checks then look at.
    private func settleInterrupted() async -> Bool? {
        enum Outcome: Sendable { case settled(UUID), other, unreadable(ScopeUnreadable) }
        let runtime = self.runtime, ids = accounts.map(\.id), current = library.activeID
        let outcome: Outcome = await IOQueue.perform {
            guard runtime.transactionPending else { return .other }
            do {
                guard let held = try runtime.currentCredential() else { return .other }
                var matched: UUID?
                for id in ids where AccountVault.hasFile(account: id.uuidString) {
                    let saved = try AccountVault.read(account: id.uuidString)
                    if saved == held.data { matched = id; break }
                }
                guard let id = matched else { return .other }
                try runtime.settle()
                if id != current { try? runtime.writeIdentity((try? AccountVault.read(account: Keychain.identityAccount(id))) ?? nil) }
                return .settled(id)
            } catch let failure as ScopeUnreadable { return .unreadable(failure) }
            catch { return .unreadable(ScopeUnreadable(AppFailure("上次切换暂时无法收尾，稍后自动重试。"))) }
        }
        switch outcome {
        case .unreadable(let failure): noteUnreadable(failure); return nil
        case .other: return false
        case .settled(let id):
            SwitchLog.record("settled")
            // The reading that started the switch may start it again.
            latch = RelayLatch()
            guard id != library.activeID, let target = accounts.first(where: { $0.id == id }) else { status = "上次没切换成功，仍是原来的账号"; return true }
            departedID = library.activeID; departedAt = .now
            library.activeID = id; appliedPending = true; lastSwitchAt = .now; relayPause = nil; relayRetryAt = nil; save()
            if managesDefaultLogin, liveUsageEnabled { let label = target.label; await IOQueue.perform { StatusLineBridge.setLabel(label) } }
            status = "已切换到“\(target.label)”"
            return true
        }
    }
    /// What the scope holds relative to `account`'s stored login, taking it in when it is the same login renewed.
    /// The CLI's own note of who is logged in is checked first, as ORCA does; when that cannot settle it, the official
    /// profile endpoint is asked. Nil when the question could not be answered at all.
    private func readBack(into account: Account) async -> OAuthDocument.ReadBack? {
        enum Read: Sendable { case found(stored: Data, held: Credential, mine: Data?, theirs: Data?), unverifiable, unreadable(ScopeUnreadable) }
        let runtime = self.runtime, id = account.id
        // Everything needed from local files and the selected runtime storage, in one trip to the I/O queue.
        let read: Read = await IOQueue.perform {
            guard !runtime.transactionPending else { return .unverifiable }
            do {
                guard let stored = try AccountVault.read(account: id.uuidString) else { return .unverifiable }
                guard let held = try runtime.currentCredential(), (try? held.validate()) != nil else { return .unverifiable }
                let mine = try AccountVault.read(account: Keychain.identityAccount(id))
                return .found(stored: stored, held: held, mine: mine, theirs: runtime.readIdentity())
            } catch let failure as ScopeUnreadable { return .unreadable(failure) }
            catch { return .unreadable(ScopeUnreadable(AppFailure("本地登录资料暂时读不出来，稍后自动重试。"))) }
        }
        let stored: Data, found: Credential, mine: OAuthDocument.Identity, theirs: Data?
        switch read {
        case .unreadable(let failure): noteUnreadable(failure); return nil
        case .unverifiable: return .unverifiable
        case .found(let s, let h, let m, let t): stored = s; found = h; mine = .init(oauthAccount: m); theirs = t
        }
        var verdict = OAuthDocument.readBack(stored: stored, runtime: found.data, storedIdentity: mine,
                                             runtimeIdentity: .init(oauthAccount: theirs))
        if verdict == .unverifiable || verdict == .foreign, mine.account != nil, found.refreshable {
            // The config file can be stale; the server's answer for this very token cannot.
            guard let asked = await identityFetch(found) else { return nil }
            verdict = OAuthDocument.readBack(stored: stored, runtime: found.data, storedIdentity: mine, runtimeIdentity: .init(oauthAccount: asked))
        }
        guard verdict == .adopt || verdict == .unchanged else { return verdict }
        let adopt = verdict == .adopt
        do {
            try await IOQueue.run {
                if adopt { try AccountVault.write(found.data, account: id.uuidString) }
                try runtime.rebaseline()
            }
            if verdict == .adopt {
                update(account.id) { $0.expiresAt = found.expiresAt; $0.issue = nil; $0.refreshRejected = nil; $0.usageRetryAt = nil }
                failures[account.id] = nil; backoffs[account.id] = nil; status = "已同步官方 CLI 续期的凭据"
            }
            return verdict
        } catch let conflict as DualRuntimeConflict {
            noteDualConflict(conflict); return nil
        } catch let failure as ScopeUnreadable {
            // What was taken in is already saved; the next pass finds it unchanged and records the baseline then.
            noteUnreadable(failure); return nil
        } catch {
            noteUnreadable(ScopeUnreadable(AppFailure("本地登录资料暂时无法保存，稍后自动重试。")))
            return nil
        }
    }
    static func wait(until date: Date, from now: Date = .now) -> String {
        let seconds = max(0, date.timeIntervalSince(now))
        return seconds < 60 ? "约 \(Int(seconds.rounded(.up))) 秒" : "约 \(Int((seconds / 60).rounded(.up))) 分钟"
    }
    private func isRateLimited(_ id: UUID) -> Bool {
        if case .rateLimited = failures[id] { return true }
        return false
    }
    private func globallyRateLimited(at now: Date = .now) -> Bool { rateLimitedUntil > now }
    /// True while every read waits. Only a person who asked hears about it: the monitor meets the pause on every
    /// pass, and announcing it each time (the minutes in the text change) kept flashing the same notice.
    private func pauseForRateLimit(announce: Bool) -> Bool {
        guard globallyRateLimited() else { return false }
        if announce { status = "额度接口限流，\(Self.wait(until: rateLimitedUntil))后自动重试；保留上次读数" }
        return true
    }
    /// When the monitor asks this account again. A credential that cannot read quota is never asked again on its own,
    /// so it is not promised a retry.
    func usageRetryText(_ id: UUID, at now: Date = .now) -> String? {
        guard accounts.first(where: { $0.id == id })?.usageCapability != .unavailable,
              let next = backoffs[id]?.nextAttempt, next > now else { return nil }
        return "\(Self.wait(until: next, from: now))后重试"
    }
    /// The read of a spare login is waiting (a 429 or another backoff), but its token is about to expire. Renewal goes
    /// to another endpoint, so it goes ahead: a long wait used to let these logins run out. It backs off on its own.
    private func renewWhileWaiting(_ id: UUID) async {
        guard !demo, let account = accounts.first(where: { $0.id == id }),
              UsagePolling.renewalDue(account, active: heldByCLI(id), at: .now),
              (renewalBackoffs[id]?.nextAttempt ?? .distantPast) <= .now else { return }
        do {
            _ = try await renewedCredential(for: id)
            renewalBackoffs[id] = nil
        } catch UsageFailure.authentication {
            // The refresh token was refused; `renewedCredential` has taken the account out of relay.
            failures[id] = .authentication
            update(id) { $0.issue = UsageFailure.authentication.message }
        } catch {
            renewalBackoffs[id, default: Backoff()].fail(.network, at: .now)
        }
    }
    /// Whether a token the usage endpoint refused is renewed before the read gives up (`UsagePolling.renewsAfterRefusal`).
    private func renewsAfterRefusal(_ id: UUID, _ credential: Credential, manually: Bool) -> Bool {
        guard !demo, credential.refreshable, let account = accounts.first(where: { $0.id == id }) else { return false }
        return UsagePolling.renewsAfterRefusal(account, active: heldByCLI(id),
                                               lastTried: manually ? nil : refusalRenewals[id], at: .now)
    }
    /// The usage endpoint refused `refused`, a spare login's token that had not expired. It is renewed at once and quota
    /// is read again with the new one; the attempt and its outcome go to `switches.log` as `usage-401`. Throws what the
    /// renewal or the second read threw. `asked` follows the credential that the outcome is about.
    private func readAfterRefusal(_ id: UUID, refused: Credential, asked: inout Credential?) async throws -> UsageSnapshot {
        // Replaced while the request was out: the refusal says nothing about the new login, which the next pass reads.
        guard await isCurrent(refused, for: id) else { throw UsageFailure.authentication }
        refusalRenewals[id] = .now
        let expiresIn = refused.expiresAt.map { $0.timeIntervalSinceNow }
        let fresh: Credential
        do { fresh = try await renewedCredential(for: id, refused: refused) }
        catch {
            let renewal: RefusalRenewal = error as? UsageFailure == .authentication ? .rejected : .failed
            SwitchLog.record("usage-401", detail: tokenRefusal(renewal: renewal, read: nil, expiresIn: expiresIn))
            throw error
        }
        // Nothing was renewed (the account went into a scope meanwhile, where its CLI renews it): the refusal stands.
        guard fresh.data != refused.data else { throw UsageFailure.authentication }
        asked = fresh
        requestTally.note(id, at: .now)
        do {
            let snapshot = try await usageFetch(fresh)
            SwitchLog.record("usage-401", detail: tokenRefusal(renewal: .renewed, read: nil, expiresIn: expiresIn))
            return snapshot
        } catch {
            SwitchLog.record("usage-401", detail: tokenRefusal(renewal: .renewed, read: error as? UsageFailure ?? .network, expiresIn: expiresIn))
            throw error
        }
    }
    func refresh(_ id: UUID, manually: Bool = false) async {
        if demo { touchDemoSamples(); status = "已刷新演示数据"; return }
        if busy {
            if manually { status = "正在切换账号，完成后即可刷新" }
            return
        }
        if pauseForRateLimit(announce: manually) { await renewWhileWaiting(id); return }
        if !manually, let account = accounts.first(where: { $0.id == id }),
           UsagePolling.holdsForExhaustion(account, active: heldByCLI(id), threshold: thresholds, at: .now) { return }
        // A request already out for this account answers this one too. Manual refresh may override an ordinary
        // backoff, never a server 429.
        if let running = refreshes[id] {
            await running.value
            if refreshes[id] == running { refreshes[id] = nil; loading = !refreshes.isEmpty }
            if pauseForRateLimit(announce: manually) { return }
            guard manually, let next = backoffs[id]?.nextAttempt, next > .now, !isRateLimited(id), refreshes[id] == nil else { return }
        }
        if let next = backoffs[id]?.nextAttempt, next > .now, !manually || isRateLimited(id) {
            // The monitor meets a waiting account on every pass; only a person who asked is told.
            if manually { status = isRateLimited(id) ? "额度接口要求这个账号稍后再查，\(Self.wait(until: next))后重试" : "额度暂未更新，\(Self.wait(until: next))后重试" }
            await renewWhileWaiting(id)
            return
        }
        let task = Task { await self.performRefresh(id, manually: manually) }
        refreshes[id] = task; loading = true
        await task.value
        // Every waiter reaches this cleanup; only the task still registered may remove itself.
        if refreshes[id] == task { refreshes[id] = nil; loading = !refreshes.isEmpty }
    }

    private func performRefresh(_ id: UUID, manually: Bool) async {
        await spacing.reserve(gap: requestGap)
        if pauseForRateLimit(announce: manually) { return }
        if let next = backoffs[id]?.nextAttempt, next > .now, isRateLimited(id) {
            if manually { status = "额度暂未更新，\(Self.wait(until: next))后重试" }
            return
        }
        // A project's CLI may have renewed this account's login; the stored copy could be expired or spent.
        if let project = projectCatalog.projects.first(where: { $0.accountID == id && $0.phase == .ready }), !projectBusy.contains(project.id) {
            try? await syncProject(project, target: nil)
        }
        // Likewise a terminal session's CLI.
        await readBackSession(holding: id)
        var asked: Credential?
        do {
            var credential = try await renewedCredential(for: id)
            asked = credential
            requestTally.note(id, at: .now)
            let snapshot: UsageSnapshot
            do { snapshot = try await usageFetch(credential) }
            catch UsageFailure.authentication where renewsAfterRefusal(id, credential, manually: manually) {
                snapshot = try await readAfterRefusal(id, refused: credential, asked: &asked)
                credential = asked ?? credential
            }
            guard accounts.contains(where: { $0.id == id }), await isCurrent(credential, for: id) else { return }
            update(id) { $0.usage = snapshot; $0.usageCapability = .verified; $0.lastChecked = .now; $0.issue = nil; $0.usageRetryAt = nil }
            if id == library.activeID { notePace(snapshot, for: id) }
            if let session = sessionCatalog.session(holding: id) { noteSessionPace(snapshot, session: session.id, account: id) }
            if let backoff = backoffs[id], backoff.failures > 0 || backoff.nextAttempt != .distantPast { backoffs[id]?.succeed() }
            if failures[id] != nil { failures[id] = nil }
            rateLimit.answered()
            if status != "额度已更新" { status = "额度已更新" }
            // Logins added before Lilt kept identities get theirs once, while the token is known to work.
            let identityMissing = await IOQueue.perform { !AccountVault.hasFile(account: Keychain.identityAccount(id)) }
            if credential.refreshable && identityMissing, let record = await IdentityClient().fetch(credential), await isCurrent(credential, for: id) {
                _ = try? await IOQueue.run { try AccountVault.write(record, account: Keychain.identityAccount(id)) }
            }
        } catch let failure as ScopeUnreadable {
            status = failure.message
        } catch let failure as AppFailure {
            status = failure.message
        } catch {
            // Likewise a failure: if the credential was replaced while the request was out, it says nothing about the new one.
            if let asked, await !isCurrent(asked, for: id) { return }
            let failure = error as? UsageFailure ?? .network
            backoffs[id, default: Backoff()].fail(failure, at: .now); failures[id] = failure
            var retryAt: Date?
            if case .rateLimited(let server) = failure, let next = backoffs[id]?.nextAttempt {
                retryAt = next
                let pausedAll = rateLimit.refused(id, until: next, at: .now)
                // Each line is a request the server refused, and an account asks again only after its wait: no flood.
                let active = id == library.activeID
                SwitchLog.record("usage-429", detail: usageRefusal(retryAfter: server, wait: next.timeIntervalSinceNow, active: active,
                                                                   pausedAll: pausedAll, left: lastActiveAt[id].map { Date.now.timeIntervalSince($0) },
                                                                   requests: requestTally.count(id, at: .now), allRequests: requestTally.total(at: .now)))
            }
            // A failed attempt is not a fresh measurement. Keep the last reading and its original sampling time.
            update(id) {
                $0.usageRetryAt = retryAt
                if failure == .permission { $0.usageCapability = .unavailable }
                $0.issue = UsageFailure.shown(failure.message, capability: $0.usageCapability)
            }
            // A spare account's failure stays on its row; announcing each one, unnamed, read as the whole list failing.
            guard manually || id == library.activeID else { return }
            if let retry = usageRetryText(id) { status = "额度暂未更新，\(retry)；保留上次读数" }
            else { status = failure.message }
        }
    }
    /// A one-off pass the user asked for; never run on a timer.
    func refreshAll() async {
        if demo { touchDemoSamples(); status = "已刷新演示数据"; return }
        // A credential that cannot read quota is left out: asking it again only earns a refusal, or a 429. Its own row
        // can still be refreshed by hand.
        for account in accounts where account.enabled && account.usageCapability != .unavailable { await refresh(account.id, manually: true) }
    }
    /// The panel just opened or the window came forward: refresh the active account promptly and any idle accounts due.
    func refreshIfStale() async {
        guard !demo else { return }
        await pollUsage(activeStaleness: 120)
    }
    @discardableResult
    func apply(_ id: UUID, automatically: Bool = false) async -> Bool {
        // A quota read running in the background is no reason to hold up the user's own switch. Earlier versions waited
        // up to 30 seconds for it with nothing on screen; the two now share any renewal (`renewals`) and take turns at
        // the scope (`exclusively`), which is all the waiting was for.
        guard !busy, storageAvailable, let target = accounts.first(where: { $0.id == id }), target.enabled else { return false }
        if automatically, apiModeDetected || keepsAPIMode { return false }
        // The default login does not take an account fixed to a project, by hand or by relay. Re-applying the account
        // already in it (after a new login, say) is not a switch and stays allowed.
        if projectCatalog.reservedAccountIDs.contains(id), id != library.activeID {
            if !automatically { message = "“\(target.label)”已固定给项目，默认登录不能使用它。先在项目页换绑或解绑。"; selectedPage = .projects }
            return false
        }
        // Nor one a terminal session holds or keeps in its pool: two places renewing one login log one of them out.
        if sessionCatalog.reservedAccountIDs.contains(id), id != library.activeID {
            if !automatically { message = "“\(target.label)”正在终端的独立会话里用；会话结束后才能给默认登录用。" }
            return false
        }
        if !demo && !library.preferences.scopeEnabled { selectedPage = .scope; message = "请先接管 Claude Code 默认登录。"; return false }
        // A manual choice invalidates any relay operation still confirming candidates. A scope write already in progress
        // is never interrupted; its transaction still settles by the usual rules.
        if !automatically { relayGeneration += 1 }
        busy = true
        defer { busy = false }
        if !automatically, !demo { status = "正在切换到“\(target.label)”…" }
        do {
            if !demo {
                let credential: Credential
                // A network hiccup is no reason to refuse: the CLI can renew an expired login itself.
                do { credential = try await renewedCredential(for: id) } catch UsageFailure.network { credential = try await self.credential(for: id) }
                let runtime = self.runtime, leaving = active
                let wrote = try await exclusively { () async throws -> Bool in
                    if automatically {
                        // The CLI may have renewed the login in use while the other accounts were being read. Take that in
                        // right before writing. What cannot be settled now is left as it is for the next pass, which stops
                        // relay only when the scope provably holds something else.
                        guard await reconcileScopeHeld() else { return false }
                    } else if let leaving, leaving.id != id,
                              await IOQueue.perform({ (try? runtime.hasAPIOverride()) == false && (try? runtime.check()) == nil }) {
                        // Keep whatever the CLI renewed for the account being left; without this its stored login would go stale.
                        _ = await readBack(into: leaving)
                    }
                    // A failure here goes to the catch below, which keeps relay on whether or not anything was written.
                    try await IOQueue.run { try runtime.apply(credential, replacingExternalState: !automatically) }
                    await IOQueue.perform {
                        try? runtime.writeIdentity((try? AccountVault.read(account: Keychain.identityAccount(id))) ?? nil)
                    }
                    return true
                }
                guard wrote else { return false }
            }
            library.activeID = id; appliedPending = !demo; sessionConfirmed = false; relayPause = nil; relayRetryAt = nil; scopeIssue = nil
            noCandidateFailures = 0
            apiModeDetected = false; library.preferences.keepAPIMode = nil
            library.preferences.autoRelayStopReason = nil; save()
            if !demo {
                lastSwitchAt = .now
                SwitchLog.record(automatically ? "auto" : "manual")
                if managesDefaultLogin, liveUsageEnabled { let label = target.label; await IOQueue.perform { StatusLineBridge.setLabel(label) } }
                // Status line readings are matched to the account by when its windows reset, so the account just put in
                // place needs one current reading of its own.
                if !(target.usage?.isFresh(at: .now) ?? false) { Task { await self.refresh(id) } }
            }
            status = demo ? "演示账号已应用" : "已切换到“\(target.label)”"
            // The relay card records relays; a switch made by hand is not one.
            if demo { lastEvent = "演示：已接力至 \(target.label)" }
            dualConflict = false
            return true
        } catch let conflict as DualRuntimeConflict {
            noteDualConflict(conflict); message = conflict.message
            return false
        } catch {
            let reason = Self.reason(error) ?? "凭据应用失败。"
            logFailure(automatically ? "auto-failed" : "manual-failed", reason)
            status = "切换未完成"
            // Relay stays on, as it does when a read fails. What stops a switch here passes by itself: the keychain not
            // answering for a while, another writer in the same moment, a renewal turned down for a moment. A switch
            // left halfway is finished or undone by the next scope check (`settleInterrupted`), and that check still
            // stops relay when the scope holds a login Lilt cannot account for. Earlier versions stopped relay here,
            // and it stayed off until the user came back.
            if automatically { waitForRelay(because: "没能换到“\(target.label)”：\(reason)稍后自动重试。", until: retryClock().addingTimeInterval(15)) }
            else { message = reason }
            return false
        }
    }
    /// Runs `work` up to three times, two seconds apart, while the scope does not read: the keychain stops answering
    /// for a while when many sessions use it, and a step the user asked for is better late than refused. Only for
    /// steps that can be repeated as they are.
    private static func patiently<T>(_ work: () async throws -> T) async throws -> T {
        for _ in 1..<3 {
            do { return try await work() } catch is ScopeUnreadable { try? await Task.sleep(for: .seconds(2)) }
        }
        return try await work()
    }
    /// Writes a failure to `switches.log`, once per kind and text in ten minutes: relay tries again every 15 seconds,
    /// and a failure that lasts would otherwise push the record of past switches out of the 200 lines kept.
    private func logFailure(_ kind: String, _ reason: String?) {
        let text = kind + (reason ?? "")
        if let last = lastFailureLogged, last.text == text, Date.now.timeIntervalSince(last.at) < 600 { return }
        lastFailureLogged = (text, .now)
        SwitchLog.record(kind, detail: reason)
    }
    /// The text an error of Lilt's own carries. Nil for anything else, whose description may name files and so is
    /// neither shown nor written to `switches.log`.
    private static func reason(_ error: Error) -> String? {
        switch error {
        case let failure as AppFailure: failure.message
        case let failure as ScopeUnreadable: failure.message
        case let failure as UsageFailure: failure.message
        default: nil
        }
    }
    /// The user's own check in the CLI. Lilt records it and does not present it as independent verification.
    func confirmApplied() {
        appliedPending = false; sessionConfirmed = false
    }
    /// Take over the official keychain login. A file-only fallback is imported and normalized to the keychain signal.
    func takeOverDefaultLogin() async {
        guard !demo, !busy, storageAvailable else { return }
        let scope = fixtureRuntime ?? RuntimeScope(target: .system)
        let wanted = library.activeID
        busy = true; status = "正在接管默认登录…"
        var adopted: UUID?
        do {
            try await exclusively {
                let current = try await Self.patiently {
                    try await IOQueue.run { () throws -> (Credential, Data?, RuntimeScope.DualAuthority)? in
                        let key = try scope.currentCredential(), file = try scope.fileCredential()
                        if key != nil, file != nil, key!.data != file!.data { throw DualRuntimeConflict() }
                        guard let found = key ?? file, (try? found.validate()) != nil else { return nil }
                        return (found, scope.readIdentity(), key != nil ? .keychain : .file)
                    }
                }
                if let (found, identity, authority) = current {
                    let twin = twin(of: identity, besides: nil)
                    try store(found, label: "当前登录", kind: found.refreshable ? .oauth : .setupToken, replacing: twin?.id, identity: identity)
                    adopted = twin?.id ?? accounts.last?.id
                    try await Self.patiently { try await IOQueue.run {
                        if authority == .file { try scope.resolveDual(using: .file, expected: found) }
                        else { try scope.rebaseline() }
                    } }
                } else {
                    try await Self.patiently { try await IOQueue.run { try scope.rebaseline() } }
                }
            }
        } catch let conflict as DualRuntimeConflict {
            updatePreferences { $0.scopeTarget = .system; $0.scopeEnabled = true }
            noteDualConflict(conflict); busy = false; selectedPage = .scope; message = conflict.message; return
        } catch {
            busy = false; status = "接管未完成"
            let reason = Self.reason(error)
            logFailure("takeover-failed", reason)
            message = "无法接管默认登录。" + (reason.map { $0 + "默认登录没有改动，稍后再试。" } ?? "没有改动任何东西。"); return
        }
        updatePreferences { $0.scopeTarget = .system; $0.scopeEnabled = true }
        dualConflict = false; scopeIssue = nil; relayPause = nil; latch = RelayLatch(); appliedPending = false
        busy = false
        if liveUsageEnabled { connectStatusLine() }
        if let adopted {
            library.activeID = adopted; save()
            status = "已接管默认登录"
            await refresh(adopted)
        } else if let wanted, accounts.contains(where: { $0.id == wanted && $0.enabled }) {
            library.activeID = nil
            if await apply(wanted) { status = "已接管默认登录" }
        } else {
            library.activeID = nil; save(); status = "已接管默认登录"
        }
    }
    /// Saves Claude Code's default login, as `/login` in a terminal left it, as one of Lilt's accounts. Returns the
    /// reason when nothing was saved. While Lilt manages the default login, the account found there becomes the one
    /// in use: that is what the CLI is running on, and it ends the pause a login from elsewhere caused. Otherwise the
    /// login is copied and the default login is left as it is.
    func saveCurrentLogin(label: String) async -> String? {
        guard canAdd else { return "当前无法保存凭据。" }
        let scope = fixtureRuntime ?? RuntimeScope(target: .system)
        let managing = managesDefaultLogin, reserved = projectCatalog.reservedAccountIDs, inSession = sessionCatalog.reservedAccountIDs
        busy = true; status = "正在读取当前登录…"
        defer { busy = false }
        var saved: (id: UUID, record: Data?, recorded: Data?)?
        do {
            let failure: String? = try await exclusively {
                let current = try await Self.patiently {
                    try await IOQueue.run { () throws -> (Credential, Data?, RuntimeScope.DualAuthority)? in
                        let key = try scope.currentCredential(), file = try scope.fileCredential()
                        if let key, let file, key.data != file.data { throw DualRuntimeConflict() }
                        guard let found = key ?? file else { return nil }
                        try found.validate()
                        return (found, scope.readIdentity(), key != nil ? .keychain : .file)
                    }
                }
                guard let (credential, recorded, authority) = current else {
                    return "Claude Code 现在没有登录。先在终端运行 claude 并用 /login 登录，再回来保存。"
                }
                let ids = accounts.map(\.id)
                let identical = await IOQueue.perform {
                    ids.first { AccountVault.hasFile(account: $0.uuidString) && (try? AccountVault.read(account: $0.uuidString)) == credential.data }
                }
                let kept = accounts.map { (id: $0.id, identity: OAuthDocument.Identity(oauthAccount: identity(for: $0.id))) }
                // The profile endpoint says whose login this is; the config beside it only says who last claimed it.
                let verified = await IdentityClient().fetch(credential)
                let plan = CurrentLoginPlan.decide(identical: identical, verified: verified.map { OAuthDocument.Identity(oauthAccount: $0) },
                                                   recorded: OAuthDocument.Identity(oauthAccount: recorded), kept: kept)
                let labels = Dictionary(accounts.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
                func name(_ id: UUID) -> String { labels[id] ?? "已有账号" }
                let record = CurrentLoginPlan.identityRecord(verified: verified, recorded: recorded)
                let kind: AuthKind = credential.refreshable ? .oauth : .setupToken
                let id: UUID
                switch plan {
                case .unconfirmed(let owner):
                    return "暂时确认不了这份登录是谁的（官方资料接口没有回应）。它看起来是“\(name(owner))”，为免存错名下，这次没有保存，稍后再试。"
                case .alreadySaved(let owner), .replaces(let owner):
                    // A project's account stays out of the default login; its login lives in the project's own scope.
                    if reserved.contains(owner) {
                        return "这是固定给项目的“\(name(owner))”。项目账号不进默认登录，请到项目页更新它的授权。"
                    }
                    if inSession.contains(owner) {
                        return "这是终端独立会话正在用的“\(name(owner))”；会话结束后再保存。"
                    }
                    if case .alreadySaved = plan, !managing || (owner == library.activeID && scopeIssue == nil) {
                        return "这份登录已经保存为“\(name(owner))”，不用再存。"
                    }
                    if case .replaces = plan { try store(credential, label: "", kind: kind, replacing: owner, identity: record) }
                    id = owner
                case .new:
                    try store(credential, label: label.isEmpty ? "当前登录" : label, kind: kind, identity: record)
                    guard let added = accounts.last?.id else { throw AppFailure("账号资料写入失败。") }
                    id = added
                }
                if managing {
                    try await Self.patiently { try await IOQueue.run {
                        if authority == .file { try scope.resolveDual(using: .file, expected: credential) } else { try scope.rebaseline() }
                    } }
                }
                saved = (id, record, recorded)
                return nil
            }
            if let failure { status = "当前登录未保存"; return failure }
        } catch let conflict as DualRuntimeConflict {
            if managing { noteDualConflict(conflict) }
            status = "当前登录未保存"; return conflict.message
        } catch {
            status = "当前登录未保存"
            return Self.reason(error).map { $0 + "当前登录没有改动。" } ?? "无法保存当前登录，当前登录没有改动。"
        }
        guard let saved else { return nil }
        if managing {
            library.activeID = saved.id
            dualConflict = false; scopeIssue = nil; scopeUnreadable = nil; scopeUnreadableSince = nil
            latch = RelayLatch(); appliedPending = false
            updatePreferences { $0.autoRelayStopReason = nil }
            relayPause = library.preferences.autoRelay == true ? nil : library.preferences.autoRelayStopReason
            // The CLI's own record stays unless it named someone else.
            if saved.record != saved.recorded, let record = saved.record { await IOQueue.perform { try? scope.writeIdentity(record) } }
            if liveUsageEnabled, let label = active?.label { await IOQueue.perform { StatusLineBridge.setLabel(label) } }
        }
        status = managing ? "已保存当前登录，并作为正在使用的账号" : "已保存当前登录"
        await refresh(saved.id)
        return nil
    }
    func resolveDualConflict(useFile: Bool) {
        guard !demo, !busy, storageAvailable else { return }
        let runtime = self.runtime
        busy = true; status = "正在统一为官方钥匙串登录…"
        Task {
            var adopted: UUID?
            do {
                try await exclusively {
                    let ids = accounts.map(\.id)
                    let found = try await IOQueue.run { () throws -> (Credential, UUID?, Data?) in
                        guard let credential = useFile ? try runtime.fileCredential() : try runtime.currentCredential() else {
                            throw AppFailure("要保留的登录不存在，请重新检查。")
                        }
                        try credential.validate()
                        var matched: UUID?, identity: Data?
                        for id in ids where AccountVault.hasFile(account: id.uuidString) {
                            if try AccountVault.read(account: id.uuidString) == credential.data {
                                matched = id
                                identity = try AccountVault.read(account: Keychain.identityAccount(id))
                                break
                            }
                        }
                        return (credential, matched, identity)
                    }
                    var identity = found.2
                    if found.1 == nil { identity = await IdentityClient().fetch(found.0) }
                    let existing = found.1 ?? twin(of: identity, besides: nil)?.id
                    try store(found.0, label: "当前登录", kind: found.0.refreshable ? .oauth : .setupToken, replacing: existing, identity: identity)
                    adopted = existing ?? accounts.last?.id
                    try await IOQueue.run { try runtime.resolveDual(using: useFile ? .file : .keychain, expected: found.0) }
                    let id = adopted ?? active?.id
                    await IOQueue.perform {
                        try? runtime.writeIdentity(id.flatMap { (try? AccountVault.read(account: Keychain.identityAccount($0))) ?? nil })
                    }
                }
                if let adopted { library.activeID = adopted }
                updatePreferences { $0.scopeEnabled = true; $0.autoRelayStopReason = nil }
                dualConflict = false; confirmingDual = false; scopeIssue = nil; scopeUnreadable = nil; scopeUnreadableSince = nil
                relayPause = nil; latch = RelayLatch(); appliedPending = true; lastSwitchAt = .now; save()
                if managesDefaultLogin, liveUsageEnabled, let label = active?.label {
                    await IOQueue.perform { StatusLineBridge.setLabel(label) }
                }
                status = "已统一为官方钥匙串登录"
                busy = false
                if let id = active?.id { await refresh(id) }
            } catch let conflict as DualRuntimeConflict {
                noteDualConflict(conflict); message = conflict.message
            } catch {
                status = "双登录处理未完成"
                message = Self.reason(error) ?? "双登录处理未完成，请稍后重试。"
            }
            busy = false
        }
    }
    func setLiveUsage(_ on: Bool) {
        guard !demo else { return }
        updatePreferences { $0.liveUsage = on }
        guard managesDefaultLogin else { return }
        if on { connectStatusLine() } else { disconnectStatusLine() }
    }
    private func connectStatusLine() {
        do { try StatusLineBridge.install(); statusLineIssue = nil; StatusLineBridge.setLabel(active?.label) }
        catch { statusLineIssue = (error as? AppFailure)?.message ?? "状态栏没有接上。" }
        lastStatusLineCheck = .now
    }
    private func disconnectStatusLine() {
        do { try StatusLineBridge.uninstall(); statusLineIssue = nil }
        catch { statusLineIssue = (error as? AppFailure)?.message ?? "原来的状态栏没能放回去。" }
    }
    /// Another tool (ORCA reinstalls its own) may put a different status line back. Lilt takes its place again at most
    /// every ten minutes, so the two never trade places in a loop.
    private func checkStatusLine() async {
        guard managesDefaultLogin, liveUsageEnabled, Date.now.timeIntervalSince(lastStatusLineCheck) >= 300 else { return }
        lastStatusLineCheck = .now
        guard !(await IOQueue.perform { StatusLineBridge.isInstalled }) else { statusLineIssue = nil; return }
        guard Date.now.timeIntervalSince(lastStatusLineRepair) >= 600 else {
            statusLineIssue = "状态栏被别的工具换掉了，Lilt 稍后再接上；在这之前按时查询额度。"; return
        }
        lastStatusLineRepair = .now
        connectStatusLine()
    }
    private static let liveGapText = "部分状态栏额度事件丢失或无法解析；缺失部分按未知处理，已改为主动查询。"
    /// Takes in every status line event since the last call, for the default login and each project, beside the I/O
    /// queue: a keychain call, a usage request or a switch never holds it up. A login proven to be someone else's
    /// keeps readings off the default login's account; one that merely did not read does not.
    func ingestLiveUsage() async {
        guard !demo, storageAvailable else { return }
        let watchDefault = managesDefaultLogin && liveUsageEnabled
        let projects = projectCatalog.projects.filter { $0.phase == .ready }
        let defaultSpool = StatusLineBridge.spoolDirectory
        let spools = projects.map { ($0.id, ProjectStatusLineBridge.spool($0), $0.eventScope) }
            + sessionCatalog.sessions.filter { $0.holding != nil }.map { ($0.id, Self.sessionSpool($0.id), $0.eventScope) }
        let (batch, projectBatches) = await Task.detached(priority: .userInitiated) { () -> (LiveUsageBatch?, [UUID: LiveUsageBatch]) in
            let batch = watchDefault ? LiveUsageSpool.drain(defaultSpool, scope: LiveUsageEvent.defaultScope) : nil
            var each: [UUID: LiveUsageBatch] = [:]
            for (id, spool, scope) in spools where FileManager.default.fileExists(atPath: spool.path) { each[id] = LiveUsageSpool.drain(spool, scope: scope) }
            return (batch, each)
        }.value
        var accepted = false
        if let batch {
            if batch.hasGaps, let active { forcePoll.insert(active.id) }
            if batch.hasGaps {
                if statusLineIssue == nil { statusLineIssue = Self.liveGapText }
                logFailure("live-gap", nil)
            }
            else if statusLineIssue == Self.liveGapText { statusLineIssue = nil }
            if let latest = batch.events.last?.snapshot.sampledAt, liveUsageSampledAt.map({ latest > $0 }) ?? true { liveUsageSampledAt = latest }
            if !dualConflict, scopeIssue == nil, !apiModeDetected, let current = active {
                let readings = LiveUsageFold.readings(batch.events, scope: LiveUsageEvent.defaultScope, known: current.usage, since: lastSwitchAt, at: .now)
                if let last = readings.last {
                    update(current.id) { $0.usage = last; $0.usageCapability = .verified; $0.issue = nil }
                    if failures[current.id] != nil { failures[current.id] = nil }
                    for reading in readings { notePace(reading, for: current.id) }
                    // One session reported the account switched to. That proves one session, not all of them: the note
                    // stays until the user dismisses it, and says only this much.
                    if appliedPending, !sessionConfirmed { sessionConfirmed = true }
                    accepted = true
                }
            }
        }
        var projectsChanged = false
        for project in projects {
            guard let batch = projectBatches[project.id] else { continue }
            if batch.hasGaps { forcePoll.insert(project.accountID) }
            guard let account = library.accounts.first(where: { $0.id == project.accountID }) else { continue }
            let readings = LiveUsageFold.readings(batch.events, scope: project.eventScope, known: account.usage, since: project.updatedAt, at: .now)
            guard let last = readings.last else { continue }
            update(account.id) { $0.usage = last; $0.usageCapability = .verified; $0.issue = nil }
            if project.appliedPending, let index = projectCatalog.projects.firstIndex(where: { $0.id == project.id }) {
                projectCatalog.projects[index].appliedPending = false; projectsChanged = true
            }
        }
        if projectsChanged { saveProjects() }
        if takeSessionUsage(projectBatches) { Task { await self.relaySessions() } }
        if accepted {
            Task { await self.relay() }
            Task { await self.prepareHandOff() }
        }
    }
    private func notePace(_ reading: UsageSnapshot, for id: UUID) {
        if paceAccount != id { paceAccount = id; paceReadings = [] }
        paceReadings.removeAll { $0.sampledAt >= reading.sampledAt || reading.sampledAt.timeIntervalSince($0.sampledAt) > UsagePace.span }
        paceReadings.append(reading)
        // The first reading after taking over says what the switch cost; it is kept as margin, not as pace.
        if let jump = pendingJump, jump.account == id, reading.sampledAt > lastSwitchAt {
            switchAllowance = UsagePace.switchAllowance(confirmed: jump.confirmed, first: reading)
            pendingJump = nil
        }
    }
    /// Stop managing the default login. It keeps whatever account is in it; nothing is logged out.
    func releaseDefaultLogin() {
        guard !demo, managesDefaultLogin else { return }
        let runtime = self.runtime
        setAutoRelay(false)
        updatePreferences { $0.scopeEnabled = false }
        scopeIssue = nil; appliedPending = false
        disconnectStatusLine()
        Task { await exclusively { await IOQueue.perform { runtime.removeSignal() } } }
        status = "Lilt 不再管理默认登录"
    }
    func startDemo() {
        // Not while a scope check is out on the I/O queue: it would come back to the demo's accounts.
        guard !busy, !loading, !scopeHeld, !demo else { return }
        savedLibrary = library; savedPending = appliedPending; demo = true; library = Library(); autoRelay = false; appliedPending = false; relayPause = nil
        savedAPIMode = apiModeDetected; apiModeDetected = false
        relayRetryAt = nil
        departedID = nil; departedAt = nil
        library.preferences = savedLibrary?.preferences ?? Preferences()
        library.preferences.keepAPIMode = nil
        // Realistic staggered windows so the demo looks like three real subscriptions instead of copy-pasted fixtures.
        let demoAccounts: [(label: String, fiveUsed: Double, fiveReset: TimeInterval, sevenUsed: Double, sevenReset: TimeInterval, fableUsed: Double?)] = [
            ("个人号", 34, 5760, 48, 2.2 * 86400, 62),
            ("工作号", 9, 14760, 22, 5.4 * 86400, 16),
            ("备用号", 52, 11520, 61, 3.8 * 86400, nil),
        ]
        for item in demoAccounts {
            var account = Account(label: item.label, kind: .oauth)
            let sevenReset = Date.now.addingTimeInterval(item.sevenReset)
            account.usage = UsageSnapshot(fiveHour: UsageWindow(used: item.fiveUsed, resetsAt: .now.addingTimeInterval(item.fiveReset)),
                                          sevenDay: UsageWindow(used: item.sevenUsed, resetsAt: sevenReset),
                                          source: "本地演示数据",
                                          fable: item.fableUsed.map { UsageWindow(used: $0, resetsAt: sevenReset) })
            account.usageCapability = .verified; account.hotSwitchCapability = .verified
            library.accounts.append(account)
        }
        library.activeID = library.accounts.first?.id; selectedPage = .overview; status = "演示模式 · 不读取或写入真实凭据"
    }
    func endDemo() {
        guard demo else { return }
        library = savedLibrary ?? Library(); savedLibrary = nil; demo = false; relayPause = nil; appliedPending = savedPending
        apiModeDetected = savedAPIMode
        departedID = nil; departedAt = nil
        relayRetryAt = nil; restoreRelayPreference()
        lastEvent = "尚无接力记录"; status = "已退出演示"; selectedPage = .overview
    }
    /// Demo samples stay current the way a live poll would keep them, so the walkthrough does not expire mid-read.
    private func touchDemoSamples() {
        guard demo else { return }
        for index in library.accounts.indices {
            library.accounts[index].usage?.sampledAt = .now; library.accounts[index].lastChecked = .now
            if library.accounts[index].usage?.fable != nil { library.accounts[index].usage?.fableSampledAt = .now }
        }
    }
    func simulateThreshold() async {
        guard demo, let id = active?.id else { return }
        touchDemoSamples()
        let used = 100 - thresholds.fiveHour // read before `update` takes exclusive access to the library
        update(id) {
            let old = $0.usage
            $0.usage = UsageSnapshot(fiveHour: UsageWindow(used: used, resetsAt: old?.fiveHour?.resetsAt), sevenDay: UsageWindow(used: old?.sevenDay?.used ?? 45, resetsAt: old?.sevenDay?.resetsAt), source: "本地演示数据",
                                     fable: old?.fable)
        }
        if autoRelay { await relay() } else { status = "演示额度已到阈值，开启自动接力可查看结果" }
    }
    func relay() async {
        guard !relayRunning else { relayAgain = true; return }
        relayRunning = true
        defer { relayRunning = false }
        repeat { relayAgain = false; await relayOnce() } while relayAgain
    }
    private func relayOnce() async {
        guard autoRelay, !busy, let active, let snapshot = active.usage else { return }
        guard storageAvailable, library.preferences.scopeEnabled || demo, !dualConflict, scopeIssue == nil, scopeUnreadable == nil,
              !apiModeDetected, !keepsAPIMode else { return }
        let generation = relayGeneration, started = ContinuousClock.now
        let triggered = snapshot.exhausted(threshold: thresholds, at: .now, lifetime: lifetime(of: snapshot))
        // At the pace the account is being spent it would pass the threshold before the next readings and the hand-off
        // are through, and a session that runs into the limit stops mid-task. Starting now keeps it running.
        let ahead = !demo && !triggered && paceAccount == active.id
            && UsagePace.nearing(snapshot, after: paceReadings, threshold: thresholds, at: .now, lifetime: lifetime(of: snapshot), rules: earlyRules)
        let due = triggered || ahead
        // The weekly preference may move before the threshold, but only off a fresh reading of the account in use.
        // Once a hand-off is due that preference stays out of the decision.
        let early = library.preferences.soonerWeekly == true && !due && snapshot.isFresh(at: .now)
        guard due || early else {
            if snapshot.available(threshold: thresholds, at: .now), relayPause != nil || relayRetryAt != nil {
                relayPause = nil; relayRetryAt = nil; noCandidateFailures = 0
            }
            return
        }
        if let relayRetryAt, relayRetryAt > retryClock() { return }
        if globallyRateLimited() {
            waitForRelay(because: "额度接口限流，\(Self.wait(until: rateLimitedUntil))后重新确认候选账号。", until: rateLimitedUntil)
            return
        }
        let policy = relayPolicy(soonerWeekly: early, requiredMargin: early || demo ? 0 : candidateMargin(active))
        if !demo {
            if due {
                // The baton goes to the emptiest account, read right before unless read in the last two minutes
                // (`RelayPolicy.confirmLifetime`). When a reading shows less room than Lilt knew of, the order changes and
                // the account now in front is read instead, up to `handOffReads`. New readings of the account in use keep
                // arriving meanwhile; only another account taking over or a user action ends this run.
                var asked = Set<UUID>()
                while asked.count < RelayPolicy.handOffReads, relayOperationValid(generation, active: active.id),
                      let next = policy.nextRead(relayCandidates(policy, besides: active.id), leaving: self.active, asked: asked, readable: readable, at: .now) {
                    asked.insert(next.id)
                    await refresh(next.id)
                }
            } else if let activeReset = snapshot.sevenDay?.resetsAt, activeReset > .now {
                // Only a stored weekly reset that is already earlier can justify a read, and only a couple of them.
                var reads = 0
                for candidate in relayCandidates(policy, besides: active.id) where reads < RelayPolicy.preparationReads {
                    guard let reset = candidate.usage?.sevenDay?.resetsAt, reset > .now, reset < activeReset else { continue }
                    if policy.obstacle(for: candidate, at: .now) == nil { continue }
                    if Date.now.timeIntervalSince(candidate.lastChecked ?? .distantPast) < RelayPolicy.confirmLifetime { continue }
                    reads += 1; await refresh(candidate.id)
                }
            }
            guard relayOperationValid(generation, active: active.id) else { return }
        }
        if globallyRateLimited() {
            waitForRelay(because: "额度接口限流，\(Self.wait(until: rateLimitedUntil))后重新确认候选账号。", until: rateLimitedUntil)
            return
        }
        // Decided on the newest reading of the account in use: readings that arrived during the reads are taken into
        // account, rather than making the hand-off give up and start over each time one comes in.
        guard let current = self.active, let latest = current.usage else { return }
        let paceTrigger = !demo && !triggered && paceAccount == current.id
            ? UsagePace.trigger(latest, after: paceReadings, threshold: thresholds, at: .now, lifetime: lifetime(of: latest), rules: earlyRules) : nil
        let aheadNow = paceTrigger?.due == true
        switch policy.decide(active: current, candidates: relayCandidates(policy, besides: current.id), at: .now,
                             holdActiveReading: !demo && triggered, ahead: aheadNow) {
        case .select(let id):
            // Claim only once a candidate is actually chosen. A failed operation that never touched the scope gives it back.
            guard latch.claim(account: current.id, snapshot: latest) else { return }
            noCandidateFailures = 0
            let name = accounts.first { $0.id == id }?.label ?? ""
            let confirmed = accounts.first { $0.id == id }?.usage
            let confirming = (ContinuousClock.now - started).seconds, writing = ContinuousClock.now
            let applied = await apply(id, automatically: true)
            if applied {
                departedID = current.id; departedAt = .now
                if !demo {
                    SwitchLog.record("auto-timing", detail: relayTiming(paced: !triggered, readingAge: Date.now.timeIntervalSince(latest.sampledAt),
                                                                        confirm: confirming, write: (ContinuousClock.now - writing).seconds,
                                                                        pace: paceTrigger.map { ($0.left, $0.perMinute, $0.early) }))
                    pendingJump = confirmed.map { (id, $0) }
                    lastEvent = "已自动接力至 \(name)"; status = "已自动接力至 \(name)"
                }
            } else if autoRelay, generation == relayGeneration, demo || !runtime.transactionPending {
                latch.release(account: current.id, snapshot: latest)
            }
        case .pause(let reason):
            guard due else { break }
            noCandidateFailures += 1
            let others = accounts.filter { $0.id != current.id && !reservedAccountIDs.contains($0.id) }
            let blocked = others.compactMap { account in policy.obstacle(for: account, at: .now).map { (account.label, $0) } }
            // With many accounts, one line per account is a wall of text that mostly repeats one reason.
            let detail: String
            if blocked.isEmpty { detail = reason }
            else if blocked.count <= 3 { detail = blocked.map { "\($0.0)：\($0.1)" }.joined(separator: "；") }
            else {
                detail = Dictionary(grouping: blocked, by: \.1).sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }
                    .map { "\($0.value.count) 个账号\($0.key)" }.joined(separator: "，")
            }
            // Look again when the first of them may qualify: a reset, the end of a backoff or a cooldown, or after a
            // short, growing wait for anything a fresh reading could change. Not after a fixed two minutes.
            let ordinary = min(120, 15 * pow(2, Double(min(noCandidateFailures - 1, 3))))
            let retry = policy.retryAt(others, at: retryClock(), ordinary: ordinary, backoffUntil: { self.backoffs[$0]?.nextAttempt },
                                       cooldownEnds: departedAt?.addingTimeInterval(RelayPolicy.departureCooldown))
            let reset = policy.nextReset(of: others, at: .now)
            let next = reset.flatMap { Wording.resetAmount($0, now: .now) }.map { "最早 \($0)后有账号恢复，到时重新确认。" } ?? "保持开启，稍后自动重查。"
            let sentence = detail.hasSuffix("。") ? detail : detail + "。"
            waitForRelay(because: sentence + next, until: retry)
        case .wait: break
        }
    }
    private func lifetime(of snapshot: UsageSnapshot) -> TimeInterval {
        // A status-line reading is the session's own report, and the endpoint is not asked again while sessions keep
        // reporting. The hand-off may start from one for five minutes; an endpoint reading only while it is a minute old.
        (!demo && snapshot.source == UsageParser.statusLineSource) ? 300 : 60
    }
    private func relayOperationValid(_ generation: Int, active id: UUID) -> Bool {
        autoRelay && generation == relayGeneration && !busy && active?.id == id && storageAvailable && !dualConflict &&
        scopeIssue == nil && scopeUnreadable == nil && !apiModeDetected && !keepsAPIMode
    }
    /// What an account taking over from `active` must have above its threshold (see `UsagePace.candidateMargin`).
    private func candidateMargin(_ active: Account) -> Thresholds {
        var pace: Thresholds = 0
        if paceAccount == active.id, let usage = active.usage {
            pace = UsagePace.earlyPoints(usage, after: paceReadings, at: .now, lifetime: lifetime(of: usage), rules: earlyRules)
        }
        return UsagePace.candidateMargin(pace: pace, allowance: switchAllowance)
    }
    /// Who may take over from the account in use, in relay order. A rejected refresh token stays out until the user
    /// authorizes again, the account just left is not read in order to come back to it, accounts fixed to a project
    /// never serve the default login, and neither do the accounts of a terminal session (`reservedAccountIDs`).
    private func relayCandidates(_ policy: RelayPolicy, besides activeID: UUID) -> [Account] {
        let reserved = reservedAccountIDs
        return accounts.filter { $0.id != activeID && $0.enabled && $0.usageCapability != .unavailable && $0.refreshRejected != true
            && $0.id != policy.leftRecently && !reserved.contains($0.id) }
    }
    private func relayPolicy(soonerWeekly: Bool = false, requiredMargin: Thresholds = 0) -> RelayPolicy {
        RelayPolicy(threshold: thresholds, allowUnverifiedHotSwitch: !demo,
                    leftRecently: RelayPolicy.coolingDown(departedID, since: departedAt, at: .now),
                    soonerWeekly: soonerWeekly, requiredMargin: requiredMargin, noWeeklyLimitFirst: autoSort)
    }
    /// The account is not in a backoff; asking now would only be refused.
    private func readable(_ id: UUID) -> Bool {
        !globallyRateLimited() && (backoffs[id]?.nextAttempt ?? .distantPast) <= .now
    }
    /// A window of the account in use is within `RelayPolicy.preparationMargin` points of its threshold on its last reading.
    var nearThreshold: Bool {
        guard let usage = active?.usage else { return false }
        let t = thresholds
        return [(usage.fiveHour, t.fiveHour), (usage.sevenDay, t.sevenDay)].contains { window, limit in
            usage.lastKnownRemaining(window, at: .now).map { $0 <= limit + RelayPolicy.preparationMargin } ?? false
        }
    }
    private var urgentPolling: Bool {
        guard autoRelay, !demo, let active, let usage = active.usage, paceAccount == active.id,
              let seconds = UsagePace.secondsToThreshold(usage, after: paceReadings, threshold: thresholds, at: .now, lifetime: UsagePolling.paceLifetime(of: usage))
        else { return false }
        return seconds <= RelayPolicy.confirmLifetime
    }
    /// Reads ahead the account a hand-off would take, and one fallback, so that one of them is still confirmed when the
    /// hand-off comes and it does not have to be read first (see `RelayPolicy.preparationRead`). At most every 15 seconds.
    private func prepareHandOff() async {
        guard autoRelay, !demo, !busy, !relayRunning, let active, let usage = active.usage,
              (relayRetryAt ?? .distantPast) <= retryClock(), Date.now.timeIntervalSince(preparedAt) >= 15 else { return }
        let seconds = paceAccount == active.id
            ? UsagePace.secondsToThreshold(usage, after: paceReadings, threshold: thresholds, at: .now, lifetime: UsagePolling.paceLifetime(of: usage)) : nil
        let policy = relayPolicy(requiredMargin: candidateMargin(active))
        let near = nearThreshold
        let due = policy.handOffOrder(relayCandidates(policy, besides: active.id), leaving: active, at: .now).filter { readable($0.id) }
            .prefix(RelayPolicy.preparationReads).filter {
                RelayPolicy.preparationRead(age: Date.now.timeIntervalSince($0.usage?.sampledAt ?? .distantPast), secondsToThreshold: seconds, nearThreshold: near)
            }
        guard !due.isEmpty else { return }
        preparedAt = .now
        for candidate in due { await refresh(candidate.id) }
    }
    /// Someone is likely reading or spending quota right now: a terminal or editor is frontmost, or Lilt itself is on screen.
    private var watching: Bool {
        if NSApp.isActive { return true }
        let foreground = (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "").lowercased()
        return ["terminal", "iterm", "warp", "orca", "ghostty", "kitty", "alacritty", "wezterm", "hyper", "tabby", "vscode", "cursor", "zed"].contains { foreground.contains($0) }
    }
    private func pollUsage(activeStaleness: TimeInterval? = nil) async {
        if let active {
            let stale = activeStaleness.map { Date.now.timeIntervalSince(active.lastChecked ?? .distantPast) >= $0 } ?? false
            if forcePoll.remove(active.id) != nil || stale || UsagePolling.due(active, active: true, autoRelay: autoRelay, urgent: urgentPolling, watching: watching, at: .now) {
                await refresh(active.id)
            }
        }
        // A session's waiting accounts are spares like any other; the one it holds is read by `pollSessions`.
        let reserved = projectCatalog.reservedAccountIDs.union(sessionCatalog.heldAccountIDs)
        let alternates = UsagePolling.refreshOrder(accounts.filter { $0.id != library.activeID && !reserved.contains($0.id) }, at: .now)
        var reads = 0
        for account in alternates where reads < UsagePolling.alternatesPerPass {
            guard forcePoll.remove(account.id) != nil || UsagePolling.due(account, active: false, autoRelay: autoRelay, urgent: false, watching: watching, at: .now) else { continue }
            // Only an account that sends a read takes a slot. Exhausted accounts awaiting their reset are never read, so
            // they keep the oldest reading and sort first; with two of them the two slots went to them on every pass and
            // no other spare account was read at all. Logins due for renewal sort first too, and one in a backoff sends
            // nothing either; `refresh` still renews it if its token is about to run out.
            if UsagePolling.holdsForExhaustion(account, active: false, threshold: thresholds, at: .now) { continue }
            if readable(account.id) { reads += 1 }
            await refresh(account.id)
        }
    }
    private func tick() async {
        // Everything on screen that depends on time reads `clock`, and with sorting on so does the order of every
        // account, so each change redraws the whole window. The figures that depend on time change by the minute, so
        // the clock moves at most every 15 seconds.
        if Date.now.timeIntervalSince(clock) >= 15 || Date.now < clock { clock = .now }
        if let active = library.activeID { lastActiveAt[active] = .now }
        // A switch in progress has the scope; reads that are out (`loading`) no longer hold the pass up.
        guard !busy else { return }
        if demo { touchDemoSamples(); await relay(); return }
        // A scope that did not read, or holds something to look at, only stops writing; quota is still read. A pass
        // right after a check skips it: keychain checks start a process, and a hand-off checks again before writing.
        var writable = true
        if Date.now.timeIntervalSince(scopeCheckedAt) >= 10 {
            writable = await reconcileScope()
            if writable { scopeCheckedAt = .now }
        }
        await checkStatusLine()
        await reapSessions()
        await pollUsage()
        await pollProjects()
        await pollSessions()
        if writable { await relay(); await prepareHandOff() }
        await relaySessions()
    }
    func notice(at now: Date = .now) -> Notice? {
        if !storageAvailable { return Notice(symbol: "externaldrive.badge.exclamationmark", text: "本地数据不可用，已停止写入", detail: "检查 ~/Library/Application Support/Lilt 的权限后重新打开 Lilt。", warning: true) }
        if dualConflict {
            return Notice(symbol: "exclamationmark.triangle", text: "检测到两份不同的登录",
                          detail: "钥匙串与本地文件中的登录不一致，Claude Code 可能使用另一个账号。选择唯一保留的登录后再恢复管理。", warning: true, action: .resolveDual)
        }
        if apiModeDetected {
            return Notice(symbol: "arrow.triangle.branch", text: keepsAPIMode ? "已保留 API 模式" : "检测到 API 模式",
                          detail: "点击订阅账号会清除用户配置中的 API 覆盖项并应用所选登录。", warning: !keepsAPIMode)
        }
        if let scopeIssue {
            // The usual cause is harmless: the official CLI renewed the token of the account in use.
            guard let active else { return Notice(symbol: "exclamationmark.triangle", text: "\(scopeName)管理已暂停", detail: scopeIssue, warning: true, action: .openScope) }
            let cause = scopeTarget == .system ? "可能是 ORCA、/login 或别的工具换了账号。" : ""
            return Notice(symbol: "exclamationmark.triangle", text: "\(scopeName)被别处改了", detail: "\(cause)Lilt 没法确认它还是“\(active.label)”。在终端运行 claude 后用 /status 看是谁，再决定采纳还是改回。", warning: true, action: .adoptScope)
        }
        // A read can fail for a moment around sleep and wake; only one that lasts is worth a word.
        if library.preferences.scopeEnabled, let scopeUnreadable, let since = scopeUnreadableSince, now.timeIntervalSince(since) >= 120 {
            return Notice(symbol: "hourglass", text: "暂时读不到\(scopeName)", detail: "\(scopeUnreadable)Lilt 会继续重试\(autoRelay ? "，自动接力保持开启" : "")。", warning: true)
        }
        guard let active else {
            return accounts.isEmpty ? nil : Notice(symbol: "person.crop.circle.badge.questionmark", text: "尚未切换到任何账号", detail: "在账号列表里选择一个，点“切换”。")
        }
        if globallyRateLimited(at: now) {
            return Notice(symbol: "exclamationmark.circle", text: UsageFailure.rateLimited(0).message,
                          detail: "已暂停全部额度查询，\(Self.wait(until: rateLimitedUntil, from: now))后自动重试；自动接力会重新确认候选账号。", warning: true)
        }
        if let issue = active.issue {
            var notice = Notice(symbol: "exclamationmark.circle", text: issue, warning: true)
            switch failures[active.id] {
            case .authentication: notice.action = .reauthorize(active.id)
            case .permission: notice.detail = Self.unreadableQuotaDetail(active.kind); notice.action = .reauthorize(active.id)
            case .accessExpired: notice.detail = "官方 CLI 下次请求时会自动续期，之后这里会提示采纳新凭据。"
            default:
                // After a relaunch the failure kind is gone but the capability it left behind is not.
                if active.usageCapability == .unavailable { notice.detail = Self.unreadableQuotaDetail(active.kind); notice.action = .reauthorize(active.id) }
                else if let next = backoffs[active.id]?.nextAttempt, next > now { notice.detail = "\(Self.wait(until: next, from: now))后自动重试。" }
                else { notice.action = .refresh(active.id) }
            }
            return notice
        }
        if let relayPause { return Notice(symbol: "pause.circle", text: autoRelay ? "自动接力等待中" : "自动接力已停止", detail: relayPause, warning: true, action: autoRelay ? .refreshAll : .openScope) }
        // Not a problem to fix: the switch is done on Lilt's side. What Lilt cannot see is whether a CLI that was
        // already running has picked the new login up, so it says so once and leaves it at that.
        if appliedPending {
            let detail = sessionConfirmed
                ? "至少一个会话已报告这个账号的额度。其他同时运行的会话是否都已跟上，Lilt 看不到；想确认就在里面运行 /status。"
                : scopeTarget == .system ? "新开的终端运行 claude 就是这个账号。已经在运行的会话有没有跟着换，Lilt 看不到；想确认就在里面运行 /status。"
                                         : "登录已写入 Lilt 作用域。正在运行的 CLI 有没有跟着换，Lilt 看不到；想确认就在 CLI 里运行 /status。"
            return Notice(symbol: "checkmark.circle", text: "已切换到“\(active.label)”", detail: detail, action: .confirmApplied)
        }
        // Readings are a few minutes apart by design; only one that has not been renewed for over half an hour is worth a word.
        if let usage = active.usage, now.timeIntervalSince(usage.sampledAt) > 1800 {
            return Notice(symbol: "clock", text: "额度是\(Wording.age(usage.sampledAt, now: now).replacingOccurrences(of: "更新", with: ""))的读数",
                          detail: "接力前会重新读取。", action: .refresh(active.id))
        }
        return nil
    }
    static func unreadableQuotaDetail(_ kind: AuthKind) -> String {
        kind == .setupToken ? "长效 Token 只能发模型请求，官方额度接口不认它。改用浏览器登录后才能看额度、参与自动接力；模型请求本身不受影响。"
                            : "这个凭据没有读额度的权限（缺 user:profile），只给模型请求用的长效令牌就是这样。模型请求不受影响；要看额度、参与自动接力，用浏览器重新登录这个账号。"
    }
    /// Whether the notice's button has to wait for work in progress. Dismissing a note or opening a page never does:
    /// the monitor reads quota in the background every few minutes, more often near the threshold, and those reads
    /// left the button greyed out while the notice stayed on screen.
    func blocks(_ action: Notice.Action) -> Bool {
        switch action {
        case .confirmApplied, .openScope, .refresh, .refreshAll: false
        case .reauthorize, .adoptScope, .resolveDual: busy
        }
    }
    func perform(_ action: Notice.Action) {
        switch action {
        case .reauthorize(let id): requestAdd(replacing: id)
        case .refresh(let id): Task { await refresh(id, manually: true) }
        case .refreshAll: Task { await refreshAll() }
        case .openScope: selectedPage = .scope
        case .confirmApplied: confirmApplied()
        case .adoptScope: confirmingAdopt = true
        case .resolveDual: confirmingDual = true
        }
    }
    /// The user has confirmed the scope still belongs to the account in use: keep what the CLI left there as that
    /// account's credential (a renewed token replaces the old one for good) and resume managing the scope.
    func adoptScopeCredential() {
        guard !demo, !busy, !dualConflict, let active else { return }
        let runtime = self.runtime, id = active.id, name = scopeName
        Task {
            do {
                let credential = try await exclusively {
                    try await IOQueue.run { () throws -> Credential in
                        guard let credential = try runtime.currentCredential() else { throw AppFailure("\(name)里没有可采纳的登录。") }
                        try credential.validate()
                        try AccountVault.write(credential.data, account: id.uuidString)
                        try runtime.rebaseline()
                        return credential
                    }
                }
                update(id) {
                    $0.expiresAt = credential.expiresAt; $0.issue = nil; $0.usageRetryAt = nil
                    // What was adopted decides what the account is: a login that can renew itself is a full login.
                    $0.kind = credential.refreshable ? .oauth : .setupToken; $0.usageCapability = .unknown
                }
                failures[id] = nil; backoffs[id] = nil
                scopeIssue = nil; status = "已采纳，继续管理\(name)"
                // Reading the quota also records whose login this is, so the next renewal can be taken in unasked.
                await refresh(id)
            } catch { message = (error as? AppFailure)?.message ?? "采纳失败，未改动任何凭据。" }
        }
    }
    /// The user says the scope should go back to the account Lilt put there, whatever is in it now.
    func reclaimScope() {
        guard !demo, !busy, !dualConflict, let active else { return }
        Task { if await apply(active.id) { status = "已改回“\(active.label)”" } }
    }
    func exportDiagnostics() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Lilt-diagnostics.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Fixed fields only: no nicknames, account IDs, paths, CLI output, or server error bodies.
        let text = "\(AppBuild.description)\nBuild: \(AppBuild.timestamp)\nSource: \(AppBuild.revision)\nmacOS: \(ProcessInfo.processInfo.operatingSystemVersionString)\nCLI: \(version)\nAccounts: \(accounts.count)\nScope enabled: \(library.preferences.scopeEnabled)\nScope target: \(scopeTarget.rawValue)\nRuntime storage: keychain\nDual login conflict: \(dualConflict ? "present" : "none")\nMode: \(demo ? "demo" : "live")\nNative Liquid Glass: enabled\nHot switch: NOT VALIDATED\nAutomatic live relay: available, hot switch not validated\nCache continuity: UNKNOWN\n"
        do { try Data(text.utf8).write(to: url, options: .atomic); status = "已导出脱敏诊断" } catch { message = "诊断文件保存失败。" }
    }
}

// MARK: - Projects with an account of their own

extension AppModel {
    /// Reads `projects.json`. A file that cannot be read or names one directory twice is left as it is, and no project
    /// is launched or changed until it is fixed: it could otherwise hand one project's account to another.
    private func loadProjects() {
        guard storageAvailable else { return }
        do {
            let catalog = try Disk.loadProjects()
            if let problem = catalog.problem { projectsAvailable = false; message = "projects.json：\(problem)项目保持原样，暂不启动。"; return }
            projectCatalog = catalog
        } catch { projectsAvailable = false; message = "项目绑定无法读取；项目保持原样，暂不启动。" }
    }
    private func saveProjects() {
        guard !demo, storageAvailable, projectsAvailable, projectCatalog.problem == nil else { return }
        let catalog = projectCatalog
        do { try IOQueue.sync { try Disk.saveProjects(catalog) } } catch { message = "项目绑定保存失败，请检查本地存储。" }
    }
    private func failProject(_ id: UUID, _ error: Error) {
        guard let index = projectCatalog.projects.firstIndex(where: { $0.id == id }) else { return }
        projectCatalog.projects[index].phase = .conflict
        projectCatalog.projects[index].issue = Self.projectReason(error)
        projectCatalog.projects[index].updatedAt = .now
        saveProjects()
    }
    static func projectReason(_ error: Error) -> String {
        if error is DualRuntimeConflict { return "项目配置里钥匙串与文件中的登录不一致；没有改动。" }
        return reason(error) ?? "项目登录无法处理，没有改动。"
    }
    private func claimProject(_ id: UUID) throws {
        guard projectBusy.insert(id).inserted else { throw AppFailure("这个项目正在处理另一个操作，请稍后再试。") }
    }

    /// What `scope` holds relative to `account`'s stored login, taking it in when it is the same login renewed. The
    /// default login's state is never touched: a project's trouble stays the project's.
    private func projectReadBack(_ account: Account, in scope: RuntimeScope) async throws -> OAuthDocument.ReadBack {
        let id = account.id
        let found = try await IOQueue.run { () throws -> (Data, Credential, Data?, Data?)? in
            guard let stored = try AccountVault.read(account: id.uuidString), let held = try scope.currentCredential(),
                  (try? held.validate()) != nil else { return nil }
            return (stored, held, try AccountVault.read(account: Keychain.identityAccount(id)), scope.readIdentity())
        }
        guard let (stored, held, mine, theirs) = found else { return .unverifiable }
        let storedIdentity = OAuthDocument.Identity(oauthAccount: mine)
        var verdict = OAuthDocument.readBack(stored: stored, runtime: held.data, storedIdentity: storedIdentity, runtimeIdentity: .init(oauthAccount: theirs))
        if verdict == .unverifiable || verdict == .foreign, storedIdentity.account != nil, held.refreshable, let asked = await identityFetch(held) {
            verdict = OAuthDocument.readBack(stored: stored, runtime: held.data, storedIdentity: storedIdentity, runtimeIdentity: .init(oauthAccount: asked))
        }
        guard verdict == .adopt || verdict == .unchanged else { return verdict }
        let adopt = verdict == .adopt
        try await IOQueue.run {
            if adopt { try AccountVault.write(held.data, account: id.uuidString) }
            try scope.rebaseline()
        }
        if adopt { update(id) { $0.expiresAt = held.expiresAt; $0.issue = nil; $0.refreshRejected = nil } }
        return verdict
    }

    /// Brings a project's scope in line with its binding. First what the scope holds is accounted for: a login the
    /// project's CLI renewed is taken in when it provably is the same login (`projectReadBack`), while a login nobody
    /// can account for, a switch left halfway or two different logins in keychain and file stop everything without
    /// writing. Then `target`'s login is written, unless the scope already holds it, in which case nothing is written
    /// at all. `holder` is the account the binding says is there; `reauthorized` means the user just signed `target`
    /// in again, so the project's older copy of that same account is replaced rather than read back over the new one.
    /// Only this project's directory and keychain item are touched, never the default login.
    func syncProject(_ binding: ProjectBinding, target: Account?, holder: UUID? = nil, reauthorized: Bool = false) async throws {
        let scope = projectRuntime(binding)
        let holder = holder ?? projectCatalog.binding(id: binding.id)?.accountID
        let ids = library.accounts.map(\.id)
        if await IOQueue.perform({ scope.transactionPending }) {
            let settled = try await IOQueue.run { () throws -> Bool in
                guard let held = try scope.currentCredential() else { return false }
                for id in ids where AccountVault.hasFile(account: id.uuidString) {
                    if try AccountVault.read(account: id.uuidString) == held.data { try scope.settle(); return true }
                }
                return false
            }
            guard settled else { throw AppFailure("项目有未完成的切换，且其中的登录不属于已知账号；没有改动。") }
        }
        if await IOQueue.perform({ (try? scope.check()) == nil }) {
            if let held = try await IOQueue.run({ try scope.currentCredential() }) {
                if reauthorized, let target {
                    let id = target.id
                    let (theirs, mine) = await IOQueue.perform { (scope.readIdentity(), (try? AccountVault.read(account: Keychain.identityAccount(id))) ?? nil) }
                    let a = OAuthDocument.Identity(oauthAccount: theirs).account, b = OAuthDocument.Identity(oauthAccount: mine).account
                    guard a == nil || b == nil || a == b else { throw AppFailure("项目配置里是另一个账号的登录；没有覆盖。") }
                    try await IOQueue.run { try scope.rebaseline() }
                } else {
                    let exact = try await IOQueue.run { () throws -> UUID? in
                        for id in ids where AccountVault.hasFile(account: id.uuidString) {
                            if try AccountVault.read(account: id.uuidString) == held.data { return id }
                        }
                        return nil
                    }
                    let named = OAuthDocument.Identity(oauthAccount: await IOQueue.perform { scope.readIdentity() }).account
                    let byName = named.flatMap { name in library.accounts.first { OAuthDocument.Identity(oauthAccount: identity(for: $0.id)).account == name }?.id }
                    guard let ownerID = exact ?? byName ?? holder, let owner = library.accounts.first(where: { $0.id == ownerID }) else {
                        throw AppFailure("项目配置里已有无法确认归属的登录；Lilt 不会覆盖它。")
                    }
                    switch try await projectReadBack(owner, in: scope) {
                    case .adopt, .unchanged: break
                    case .unverifiable, .foreign: throw AppFailure("项目里的登录无法证明仍属于“\(owner.label)”；没有覆盖。")
                    }
                }
            } else {
                try await IOQueue.run { try scope.rebaseline() }
            }
        }
        guard let target else { return }
        // A renewal of the target under way finishes first, or its old refresh token would go into the scope.
        if let renewal = renewals[target.id] { _ = try? await renewal.value }
        let login = try await credential(for: target.id)
        let id = target.id, label = target.label
        try await IOQueue.run {
            if try scope.currentCredential()?.data != login.data {
                try scope.apply(login, replacingExternalState: false)
                try? scope.writeIdentity((try? AccountVault.read(account: Keychain.identityAccount(id))) ?? nil)
            }
        }
        if liveUsageEnabled {
            do { try await IOQueue.run { try ProjectStatusLineBridge.install(binding, accountLabel: label) } }
            catch { statusLineIssue = Self.reason(error) ?? "项目状态栏没有接上；额度会按时查询。" }
        }
    }

    /// Fixes `accountID` to the project at `root`. Returns false and says why when nothing was bound.
    func bindProject(root: String, accountID: UUID, allowShared: Bool) async -> Bool {
        guard !demo, storageAvailable, projectsAvailable else { message = "当前无法修改项目绑定。"; return false }
        do {
            let (normalized, name) = try ProjectSupport.validate(root: root)
            let account = library.accounts.first { $0.id == accountID }
            if sessionCatalog.reservedAccountIDs.contains(accountID) { throw AppFailure("这个账号正在终端的独立会话里用；会话结束后再绑定。") }
            if let problem = ProjectRules.bindingProblem(root: normalized, account: account, catalog: projectCatalog,
                                                         defaultLoginAccount: managesDefaultLogin ? library.activeID : nil, allowShared: allowShared) {
                throw AppFailure(problem)
            }
            var binding = ProjectBinding(name: name, rootPath: normalized, accountID: accountID, phase: .preparing, appliedPending: true)
            try claimProject(binding.id)
            defer { projectBusy.remove(binding.id) }
            relayGeneration += 1
            projectCatalog.projects.append(binding); saveProjects()
            do {
                try await syncProject(binding, target: account)
                guard let index = projectCatalog.projects.firstIndex(where: { $0.id == binding.id }) else { throw AppFailure("项目绑定在准备期间被移除。") }
                binding.phase = .ready; binding.issue = nil; binding.updatedAt = .now
                projectCatalog.projects[index] = binding; saveProjects()
                status = "已绑定“\(name)”；默认登录没有改动"
                if !(account?.usage?.isFresh(at: .now, lifetime: 300) ?? false) { Task { await self.refresh(accountID) } }
                return true
            } catch { failProject(binding.id, error); throw error }
        } catch { message = Self.projectReason(error); return false }
    }

    /// Changes the project's account. CLIs already running on this project follow it, as they follow the default
    /// login; other projects and the default login are not touched.
    func rebindProject(_ id: UUID, accountID: UUID, allowShared: Bool) async -> Bool {
        guard !demo, storageAvailable, projectsAvailable, var binding = projectCatalog.binding(id: id) else { message = "当前无法修改项目绑定。"; return false }
        do {
            guard FileManager.default.fileExists(atPath: binding.rootPath) else { throw AppFailure("项目目录已不存在；请解绑后在新位置重新绑定。") }
            if let problem = ProjectRules.repositoryProblem(root: binding.rootPath) { throw AppFailure(problem) }
            let account = library.accounts.first { $0.id == accountID }
            if sessionCatalog.reservedAccountIDs.contains(accountID) { throw AppFailure("这个账号正在终端的独立会话里用；会话结束后再绑定。") }
            if let problem = ProjectRules.bindingProblem(root: binding.rootPath, account: account, catalog: projectCatalog,
                                                         defaultLoginAccount: managesDefaultLogin ? library.activeID : nil,
                                                         allowShared: allowShared, replacing: id) {
                throw AppFailure(problem)
            }
            try claimProject(id)
            defer { projectBusy.remove(id) }
            let previous = binding.accountID
            binding.accountID = accountID; binding.phase = .preparing; binding.appliedPending = true; binding.issue = nil; binding.updatedAt = .now
            guard let index = projectCatalog.projects.firstIndex(where: { $0.id == id }) else { throw AppFailure("项目绑定已变化，请重试。") }
            projectCatalog.projects[index] = binding; saveProjects()
            do {
                try await syncProject(binding, target: account, holder: previous)
                guard let index = projectCatalog.projects.firstIndex(where: { $0.id == id }) else { throw AppFailure("项目绑定在准备期间被移除。") }
                binding.phase = .ready; binding.issue = nil; binding.updatedAt = .now
                projectCatalog.projects[index] = binding; saveProjects()
                status = "已更换“\(binding.name)”的账号；这个项目里正在运行的 CLI 会一起换到它"
                if !(account?.usage?.isFresh(at: .now, lifetime: 300) ?? false) { Task { await self.refresh(accountID) } }
                return true
            } catch { failProject(id, error); throw error }
        } catch { message = Self.projectReason(error); return false }
    }

    /// Stops managing the project. Its configuration, login and session history stay where they are, and binding the
    /// same directory again finds them; the project's status line goes back to what it was.
    func unbindProject(_ id: UUID) {
        guard !demo, projectsAvailable, let binding = projectCatalog.binding(id: id), !projectBusy.contains(id) else { return }
        projectCatalog.projects.removeAll { $0.id == id }
        saveProjects()
        Task { await IOQueue.perform { try? ProjectStatusLineBridge.uninstall(binding) } }
        status = "已解绑“\(binding.name)”；项目配置和登录保留，账号可重新用于默认登录"
    }

    /// Everything a launch needs, checked, and the command that starts the official CLI on the project's own
    /// configuration. The scope is written only when it does not hold the bound login yet. Nothing falls back to the
    /// default login.
    func projectLaunchPlan(_ id: UUID, executable: String? = nil) async throws -> ProjectLaunchPlan {
        guard projectsAvailable, let binding = projectCatalog.binding(id: id) else { throw AppFailure("项目绑定已不存在。") }
        guard FileManager.default.fileExists(atPath: binding.rootPath) else { throw AppFailure("项目目录已不存在；目录移动后需要在新位置重新绑定。") }
        let account = library.accounts.first { $0.id == binding.accountID }
        if let problem = ProjectRules.launchProblem(binding, account: account) { throw AppFailure(problem) }
        if let problem = ProjectRules.repositoryProblem(root: binding.rootPath) { throw AppFailure(problem) }
        try claimProject(id)
        defer { projectBusy.remove(id) }
        let scope = projectRuntime(binding)
        do {
            try await syncProject(binding, target: account)
            guard try await IOQueue.run({ try scope.hasAPIOverride() }) == false else {
                throw AppFailure("项目配置含 API 或供应商覆盖；固定订阅账号不会覆盖它。")
            }
        } catch { failProject(id, error); throw error }
        return try ProjectSupport.launchPlan(for: binding, runtime: scope, executable: executable ?? CLILogin.executable?.path)
    }

    /// Opens Terminal on the project with the official CLI.
    func launchProject(_ id: UUID) async {
        do {
            let plan = try await projectLaunchPlan(id)
            try await ProjectSupport.openTerminal(plan)
            status = "已在终端启动项目"
        } catch { message = Self.projectReason(error) }
    }

    /// The same command for the user's own terminal or editor. It holds paths, never a secret.
    func copyProjectLaunchCommand(_ id: UUID) async {
        do {
            let plan = try await projectLaunchPlan(id)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(plan.command, forType: .string)
            status = "已复制启动命令"
        } catch { message = Self.projectReason(error) }
    }

    /// Project accounts never relay, so they are read only to show where they stand: when sessions have not reported
    /// for a while, at the idle pace, or after events went missing, unless a known exhausted window is awaiting reset.
    private func pollProjects() async {
        var reads = 0
        for project in projectCatalog.projects where project.phase == .ready && reads < 2 {
            guard let account = library.accounts.first(where: { $0.id == project.accountID }), account.enabled,
                  account.usageCapability != .unavailable else { continue }
            let fresh = account.usage.map { Date.now.timeIntervalSince($0.sampledAt) < 300 } ?? false
            if forcePoll.remove(account.id) != nil || (!fresh && Date.now.timeIntervalSince(account.lastChecked ?? .distantPast) >= 900) {
                reads += 1; await refresh(account.id)
            }
        }
    }
}

// MARK: - Terminal sessions (`lilt`)

extension AppModel {
    private func loadSessions() {
        guard storageAvailable else { return }
        do {
            let catalog = try Disk.loadSessions()
            sessionCatalog = catalog
            // Its accounts stay reserved as recorded, so nothing else takes them; only new sessions wait for a fix.
            if let problem = catalog.problem { sessionsAvailable = false; message = "sessions.json：\(problem)暂不打开新的独立会话。" }
        } catch { sessionsAvailable = false; message = "独立会话记录无法读取；暂不打开新的独立会话。" }
    }
    private func saveSessions() {
        guard !demo, storageAvailable, sessionsAvailable else { return }
        let catalog = sessionCatalog
        do { try IOQueue.sync { try Disk.saveSessions(catalog) } } catch { message = "独立会话记录保存失败，请检查本地存储。" }
    }
    private func updateSession(_ id: UUID, _ change: (inout TerminalSession) -> Void) {
        guard let index = sessionCatalog.sessions.firstIndex(where: { $0.id == id }) else { return }
        change(&sessionCatalog.sessions[index])
    }
    static func sessionSpool(_ id: UUID) -> URL { RuntimeScope.sessionBase(id).appendingPathComponent("spool", isDirectory: true) }
    private static func sessionLabel(_ id: UUID) -> URL { RuntimeScope.sessionBase(id).appendingPathComponent("statusline-label.txt") }

    /// An account as a session uses it. A session takes an account the user named even while it is switched off for
    /// the default login, so it is treated as switched on here.
    private func sessionAccount(_ id: UUID) -> Account? {
        guard var account = library.accounts.first(where: { $0.id == id }) else { return nil }
        account.enabled = true
        return account
    }
    private func label(_ id: UUID) -> String { library.accounts.first { $0.id == id }?.label ?? "已删除的账号" }
    var sessionSummaries: [ControlSessionSummary] {
        sessionCatalog.sessions.map { session in
            let alive = session.leases.filter(leaseAlive)
            return ControlSessionSummary(pool: session.pool.map(label), holding: session.holding.map(label), terminals: alive.count,
                                         note: session.note, id: session.id, accounts: session.pool, pids: alive.map(\.pid))
        }
    }
    /// How an account row names its part in a session: in its scope, or waiting in its pool. Nil for neither.
    func sessionRole(_ id: UUID) -> String? {
        if sessionCatalog.heldAccountIDs.contains(id) { return "独立会话" }
        return sessionCatalog.reservedAccountIDs.contains(id) ? "会话备用" : nil
    }

    /// Who the default login is on when Lilt does not manage it: the account whose identity matches `~/.claude.json`.
    private func defaultLoginOwner(among pool: [UUID]) async -> UUID? {
        guard let theirs = OAuthDocument.Identity(oauthAccount: RuntimeScope.identity(at: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude.json"))).account else { return nil }
        return pool.first { OAuthDocument.Identity(oauthAccount: identity(for: $0)).account == theirs }
    }
    /// A key, provider or base URL in `~/.claude/settings.json` would win over the session's login, as over the default one.
    private func sessionAPIProblem() async -> String? {
        let scope = RuntimeScope(target: .system)
        do {
            guard try await IOQueue.run({ try scope.hasAPIOverride() }) else { return nil }
            return "~/.claude/settings.json 里设置了 API 或供应商，独立会话也会被它覆盖，用不上订阅账号。先在 Lilt 里切回订阅。"
        } catch { return Self.reason(error) ?? "~/.claude/settings.json 暂时读不出来，稍后再试。" }
    }

    /// `lilt <account>…` in a terminal: a session on these accounts for the process `lease` names, which then replaces
    /// itself with Claude Code. Accounts already running in a session together are joined; otherwise the first one with
    /// room is written into a scope of the session's own. From here until the session ends, its accounts are out of the
    /// default login's reach. The reply names the directory the terminal's CLI keeps its login in, never the login.
    func startSession(_ requested: [UUID], lease: SessionLease?) async -> ControlReply {
        var pool: [UUID] = []
        for id in requested where !pool.contains(id) { pool.append(id) }
        guard !demo else { return .failure("Lilt 正在演示模式；先在 Lilt 里退出演示。") }
        guard storageAvailable, sessionsAvailable else { return .failure("Lilt 的本地数据不可用，没有打开独立会话。") }
        guard let lease else { return .failure("认不出这个终端的进程，没有打开独立会话。") }
        // A switch of the default login under way may be writing one of these accounts right now.
        for _ in 0..<60 where busy { try? await Task.sleep(for: .milliseconds(500)) }
        guard !busy else { return .failure("Lilt 正在切换默认登录，稍后再试。") }
        // A terminal that just closed must not keep its accounts until the next pass: `lilt 001` again right after
        // leaving a session is the usual case.
        await reapSessions()
        let owner = library.preferences.scopeEnabled ? library.activeID : await defaultLoginOwner(among: pool)
        if let problem = SessionRules.startProblem(pool: pool, accounts: library.accounts, sessions: sessionCatalog,
                                                   projects: projectCatalog, defaultLogin: owner) { return .failure(problem) }
        if let problem = await sessionAPIProblem() { return .failure(problem) }
        let id = SessionRules.scopeID(pool: pool)
        guard sessionBusy.insert(id).inserted else { return .failure("这组账号的独立会话正在准备，稍后再试。") }
        defer { sessionBusy.remove(id) }
        let scope = sessionRuntime(id)
        if let session = sessionCatalog.session(id: id), let holder = session.holding {
            // Another terminal on the same accounts, or one that just ended and whose login is still in place. The
            // order the first terminal gave stays: a terminal joining does not reorder the relay of one already running.
            let alive = session.leases.filter(leaseAlive)
            updateSession(id) { $0.leases = alive.filter { $0 != lease } + [lease]; $0.endedAt = nil }
            saveSessions()
            SwitchLog.record("session-join")
            return launchReply(session: id, holder: holder, joined: !alive.isEmpty, scope: scope)
        }
        let members = pool.compactMap(sessionAccount)
        guard let first = SessionRules.firstHolder(members, threshold: thresholds, at: .now) else { return .failure("没有指定账号。") }
        // Reserved before anything is written, so the default login's relay stops considering these accounts now.
        sessionCatalog.sessions.removeAll { $0.id == id }
        sessionCatalog.sessions.append(TerminalSession(pool: pool, leases: [lease]))
        relayGeneration += 1
        saveSessions()
        do {
            // A scope left behind (sessions.json lost, say) is read back where it can be, then cleared.
            try await clearLeftover(scope, pool: members)
            try await writeSession(id, to: first, scope: scope)
        } catch {
            sessionCatalog.sessions.removeAll { $0.id == id }
            saveSessions()
            let reason = Self.reason(error) ?? "没能把登录写入独立会话。"
            logFailure("session-failed", reason)
            return .failure("没有打开独立会话：\(reason)")
        }
        saveSessions()
        SwitchLog.record("session-start", detail: "accounts=\(pool.count)")
        status = "已在终端打开“\(first.label)”的独立会话"
        if !(first.usage?.isFresh(at: .now, lifetime: 300) ?? false) { Task { await self.refresh(first.id) } }
        return launchReply(session: id, holder: first.id, joined: false, scope: scope)
    }
    private func launchReply(session id: UUID, holder: UUID, joined: Bool, scope: RuntimeScope) -> ControlReply {
        let pool = sessionCatalog.session(id: id)?.pool ?? [holder]
        let launch = ControlLaunch(secureDirectory: scope.directory.path, account: label(holder), pool: pool.map(label), joined: joined, bypass: sessionBypass)
        return ControlReply(ok: true, launch: launch, bypass: sessionBypass)
    }
    private func clearLeftover(_ scope: RuntimeScope, pool: [Account]) async throws {
        guard try await IOQueue.run({ try scope.currentCredential() }) != nil else {
            try await IOQueue.run { try scope.discard() }
            return
        }
        for account in pool {
            if let verdict = try? await projectReadBack(account, in: scope), verdict == .adopt || verdict == .unchanged { break }
        }
        try await IOQueue.run { try scope.discard() }
        SwitchLog.record("session-leftover")
    }
    /// Writes `account`'s login into the session's scope: renewed first if it is about to expire, while it is still a
    /// spare Lilt renews; from the moment it is held, only the session's CLI renews it.
    private func writeSession(_ id: UUID, to account: Account, scope: RuntimeScope) async throws {
        let login: Credential
        do { login = try await renewedCredential(for: account.id) } catch UsageFailure.network { login = try await credential(for: account.id) }
        let previous = sessionCatalog.session(id: id)?.holding
        updateSession(id) { $0.holding = account.id }
        do {
            let label = Data("Lilt · \(account.label)".utf8), labelFile = Self.sessionLabel(id)
            try await IOQueue.run {
                try scope.apply(login)
                try? Disk.write(label, to: labelFile)
            }
        } catch {
            updateSession(id) { $0.holding = previous }
            throw error
        }
        updateSession(id) { $0.switchedAt = .now }
        sessionPace[id] = nil
    }

    /// A read of an account a session holds starts from what the session's CLI renewed, as for a project.
    private func readBackSession(holding account: UUID) async {
        guard let session = sessionCatalog.session(holding: account), let held = library.accounts.first(where: { $0.id == account }),
              sessionBusy.insert(session.id).inserted else { return }
        defer { sessionBusy.remove(session.id) }
        _ = try? await projectReadBack(held, in: sessionRuntime(session.id))
    }

    /// Terminals that ended leave their session. A session with none left has its login read back and its scope
    /// cleared, and its accounts go back to the default login. A login that cannot be accounted for yet is tried again
    /// on later passes, up to `SessionRules.readBackGrace`.
    func reapSessions() async {
        guard !demo, storageAvailable else { return }
        var changed = false
        for session in sessionCatalog.sessions where !sessionBusy.contains(session.id) {
            let alive = session.leases.filter(leaseAlive)
            if alive != session.leases || (alive.isEmpty && session.endedAt == nil) {
                updateSession(session.id) { $0.leases = alive; if alive.isEmpty, $0.endedAt == nil { $0.endedAt = .now } }
                changed = true
            }
            if alive.isEmpty, case .ended = await endSession(session.id) { changed = true }
        }
        if changed { saveSessions() }
    }
    enum SessionEnding: Equatable {
        /// Cleared. `lost` names the account whose login in the scope could not be accounted for and was dropped.
        case ended(lost: String?)
        /// Not yet: a read-back that may still succeed (`waiting`), or another step on this session under way (`busy`).
        case waiting, busy
        case failed(String)
    }
    /// Reads back the login of a session whose terminals are gone, clears its scope and gives its accounts back. A
    /// login that cannot be accounted for yet is waited for up to `SessionRules.readBackGrace`, unless `forced`
    /// (`lilt end`) or the user has since saved a newer login for that account, which leaves nothing to keep.
    /// `replaced` means the user just did so: the older copy is then not read back at all, so it cannot go over the new one.
    private func endSession(_ id: UUID, forced: Bool = false, replaced: Bool = false) async -> SessionEnding {
        guard sessionBusy.insert(id).inserted else { return .busy }
        defer { sessionBusy.remove(id) }
        guard let session = sessionCatalog.session(id: id) else { return .ended(lost: nil) }
        let scope = sessionRuntime(id)
        let held: Credential?
        do { held = try await IOQueue.run { try scope.currentCredential() } }
        catch { return .failed(Self.reason(error) ?? "会话的登录暂时读不出来。") }
        var lost: String?
        if !replaced, let held, let holder = session.holding, let account = library.accounts.first(where: { $0.id == holder }) {
            // Nil when the read-back itself failed (a keychain or disk read): like an unproven login, worth another try.
            let verdict = try? await projectReadBack(account, in: scope)
            if verdict != .adopt, verdict != .unchanged {
                let stored = await IOQueue.perform { (try? AccountVault.read(account: holder.uuidString)) ?? nil }
                let outdated = stored.map { SessionRules.superseded(stored: $0, held: held.data) } ?? false
                let unproven = verdict == nil || verdict == .unverifiable
                if unproven, !outdated, !forced, Date.now.timeIntervalSince(session.endedAt ?? .now) < SessionRules.readBackGrace { return .waiting }
                if !outdated {
                    SwitchLog.record("session-unverified")
                    if unproven { lost = account.label }
                }
            }
        }
        do { try await IOQueue.run { try scope.discard() } }
        catch { return .failed(Self.reason(error) ?? "会话的登录没能清掉。") }
        sessionCatalog.sessions.removeAll { $0.id == id }
        sessionPace[id] = nil
        SwitchLog.record("session-end", detail: forced ? "forced" : replaced ? "replaced" : nil)
        return .ended(lost: lost)
    }

    /// `lilt end`: closes a session now rather than when it finishes by itself. Terminals still on it are closed first,
    /// and only when the user said so (`closingTerminals`): their CLI has to be gone before its login is read back, or
    /// it could renew that login after Lilt let it go. A login that cannot be accounted for is not waited for; the
    /// reply says which account it was.
    func endSessionNow(_ id: UUID, closingTerminals: Bool) async -> ControlReply {
        guard !demo else { return .failure("Lilt 正在演示模式；先在 Lilt 里退出演示。") }
        guard storageAvailable else { return .failure("Lilt 的本地数据不可用，没有改动。") }
        guard let session = sessionCatalog.session(id: id) else { return ControlReply(ok: true, lines: ["这个独立会话已经结束了。"]) }
        let names = session.pool.map(label).joined(separator: "、")
        let alive = session.leases.filter(leaseAlive)
        if !alive.isEmpty {
            guard closingTerminals else {
                return .failure("还有 \(alive.count) 个终端在用这个会话；先退出那里的 claude，或者用 lilt end -f 连它们一起关掉。")
            }
            for lease in alive { leaseEnd(lease) }
            let deadline = Date.now.addingTimeInterval(10)
            while Date.now < deadline, alive.contains(where: leaseAlive) { try? await Task.sleep(for: .milliseconds(250)) }
            let left = alive.filter(leaseAlive)
            guard left.isEmpty else {
                return .failure("claude（pid \(left.map { String($0.pid) }.joined(separator: "、"))）没有退出；在那个终端里退出它后再试。")
            }
        }
        updateSession(id) { $0.leases = []; if $0.endedAt == nil { $0.endedAt = .now } }
        // A hand-off under way finishes first.
        var outcome = await endSession(id, forced: true), tries = 0
        while outcome == .busy, tries < 60 {
            try? await Task.sleep(for: .milliseconds(500))
            outcome = await endSession(id, forced: true); tries += 1
        }
        saveSessions()
        switch outcome {
        case .ended(let lost):
            status = "已结束独立会话（\(names)）"
            var lines = ["已结束独立会话（\(names)），这些账号回到 Lilt 里可用。"]
            if let lost { lines.append("会话里“\(lost)”的登录没能确认是同一个，已丢弃；之后它若读不到额度，在 Lilt 里重新授权。") }
            return ControlReply(ok: true, lines: lines)
        case .waiting, .busy: return .failure("这个独立会话正在换号，稍后再试。")
        case .failed(let reason): return .failure("没能结束独立会话：\(reason)")
        }
    }

    /// The user just saved a new login for `id`. A terminal session holding it takes the new one as a project would: a
    /// running session's CLI moves to it, and a session whose terminals are gone is closed now. Either way the older
    /// copy in the session is never read back over the new one.
    private func reauthorizeSession(holding id: UUID) async {
        guard !demo, storageAvailable, let session = sessionCatalog.session(holding: id), let account = sessionAccount(id) else { return }
        guard session.leases.contains(where: leaseAlive) else {
            updateSession(session.id) { $0.leases = []; if $0.endedAt == nil { $0.endedAt = .now } }
            var outcome = await endSession(session.id, replaced: true), tries = 0
            while outcome == .busy, tries < 60 {
                try? await Task.sleep(for: .milliseconds(500))
                outcome = await endSession(session.id, replaced: true); tries += 1
            }
            saveSessions()
            return
        }
        var tries = 0
        while sessionBusy.contains(session.id), tries < 60 { try? await Task.sleep(for: .milliseconds(500)); tries += 1 }
        guard sessionCatalog.session(id: session.id)?.holding == id, sessionBusy.insert(session.id).inserted else { return }
        defer { sessionBusy.remove(session.id) }
        let scope = sessionRuntime(session.id)
        do {
            // What the scope holds was replaced on purpose, so it is taken as the baseline instead of read back.
            try await IOQueue.run { try scope.rebaseline() }
            try await writeSession(session.id, to: account, scope: scope)
            updateSession(session.id) { $0.note = nil; $0.retryAt = nil }
            SwitchLog.record("session-reauthorized")
        } catch {
            let reason = Self.reason(error) ?? "凭据应用失败。"
            logFailure("session-reauthorize-failed", reason)
            updateSession(session.id) { $0.note = "新的登录没能写进独立会话：\(reason)结束这个会话（lilt end）后重新打开。" }
        }
        saveSessions()
    }

    /// Takes in the status line events of each session's terminals, as for the default login. True when one moved.
    func takeSessionUsage(_ batches: [UUID: LiveUsageBatch]) -> Bool {
        var moved = false
        for session in sessionCatalog.sessions {
            guard let batch = batches[session.id], let holder = session.holding,
                  let account = library.accounts.first(where: { $0.id == holder }) else { continue }
            if batch.hasGaps { forcePoll.insert(holder) }
            let readings = LiveUsageFold.readings(batch.events, scope: session.eventScope, known: account.usage, since: session.switchedAt, at: .now)
            guard let last = readings.last else { continue }
            update(holder) { $0.usage = last; $0.usageCapability = .verified; $0.issue = nil }
            for reading in readings { noteSessionPace(reading, session: session.id, account: holder) }
            moved = true
        }
        return moved
    }
    func noteSessionPace(_ reading: UsageSnapshot, session: UUID, account: UUID) {
        var readings = sessionPace[session].flatMap { $0.account == account ? $0.readings : nil } ?? []
        readings.removeAll { $0.sampledAt >= reading.sampledAt || reading.sampledAt.timeIntervalSince($0.sampledAt) > UsagePace.span }
        readings.append(reading)
        sessionPace[session] = (account, readings)
    }

    /// The account each running session holds is read like the default login's: when its terminals have not reported
    /// for a while, faster while the session relays.
    private func pollSessions() async {
        for session in sessionCatalog.sessions where session.endedAt == nil {
            guard let holder = session.holding, let account = sessionAccount(holder), account.usageCapability != .unavailable else { continue }
            if forcePoll.remove(holder) != nil
                || UsagePolling.due(account, active: true, autoRelay: session.relays, urgent: false, watching: watching, at: .now) {
                await refresh(holder)
            }
        }
    }

    /// A session on several accounts hands off down its list, by the same thresholds and early hand-off tiers as the
    /// default login, whatever the default login's own relay is set to: the user asked for it by naming them.
    func relaySessions() async {
        guard !demo, storageAvailable else { return }
        for session in sessionCatalog.sessions where session.relays && session.endedAt == nil { await relaySession(session.id) }
    }
    private func sessionCandidates(_ id: UUID, _ policy: RelayPolicy) -> [Account] {
        guard let session = sessionCatalog.session(id: id) else { return [] }
        return SessionRules.relayOrder(session.pool, after: session.holding).compactMap(sessionAccount)
            .filter { $0.usageCapability != .unavailable && $0.refreshRejected != true && $0.id != policy.leftRecently }
    }
    private func relaySession(_ id: UUID) async {
        guard !sessionBusy.contains(id), let session = sessionCatalog.session(id: id), let holder = session.holding,
              let held = sessionAccount(holder), let usage = held.usage else { return }
        let pace = sessionPace[id].flatMap { $0.account == holder ? $0.readings : nil } ?? []
        let life = lifetime(of: usage)
        let triggered = usage.exhausted(threshold: thresholds, at: .now, lifetime: life)
        let ahead = !triggered && UsagePace.nearing(usage, after: pace, threshold: thresholds, at: .now, lifetime: life, rules: earlyRules)
        guard triggered || ahead else {
            if session.note != nil, usage.available(threshold: thresholds, at: .now) { updateSession(id) { $0.note = nil; $0.retryAt = nil } }
            return
        }
        if let retryAt = session.retryAt, retryAt > retryClock() { return }
        if globallyRateLimited() {
            updateSession(id) { $0.note = "额度接口限流，稍后重新确认候选账号。"; $0.retryAt = self.rateLimitedUntil }
            return
        }
        let margin = UsagePace.candidateMargin(pace: UsagePace.earlyPoints(usage, after: pace, at: .now, lifetime: life, rules: earlyRules), allowance: 0)
        let policy = RelayPolicy(threshold: thresholds, allowUnverifiedHotSwitch: true,
                                 leftRecently: RelayPolicy.coolingDown(session.departed, since: session.departedAt, at: .now), requiredMargin: margin)
        var asked = Set<UUID>()
        while asked.count < RelayPolicy.handOffReads, sessionCatalog.session(id: id)?.holding == holder,
              let next = policy.nextRead(sessionCandidates(id, policy), leaving: held, asked: asked, readable: readable, at: .now) {
            asked.insert(next.id)
            await refresh(next.id)
        }
        guard !sessionBusy.contains(id), sessionCatalog.session(id: id)?.holding == holder, let current = sessionAccount(holder),
              let latest = current.usage else { return }
        let stillTriggered = latest.exhausted(threshold: thresholds, at: .now, lifetime: lifetime(of: latest))
        let paceTrigger = stillTriggered ? nil
            : UsagePace.trigger(latest, after: pace, threshold: thresholds, at: .now, lifetime: lifetime(of: latest), rules: earlyRules)
        switch policy.decide(active: current, candidates: sessionCandidates(id, policy), at: .now, holdActiveReading: triggered,
                             ahead: paceTrigger?.due == true) {
        case .select(let target): await switchSession(id, from: current, to: target)
        case .pause(let reason):
            let others = sessionCandidates(id, policy)
            let blocked = others.compactMap { account in policy.obstacle(for: account, at: .now).map { "\(account.label)：\($0)" } }
            let detail = blocked.isEmpty ? reason : blocked.prefix(3).joined(separator: "；") + "。"
            let retry = policy.retryAt(others, at: retryClock(), ordinary: 60, backoffUntil: { self.backoffs[$0]?.nextAttempt },
                                       cooldownEnds: session.departedAt?.addingTimeInterval(RelayPolicy.departureCooldown))
            updateSession(id) { $0.note = detail; $0.retryAt = retry }
        case .wait: break
        }
    }
    private func switchSession(_ id: UUID, from held: Account, to targetID: UUID) async {
        guard sessionBusy.insert(id).inserted, let target = sessionAccount(targetID) else { return }
        defer { sessionBusy.remove(id) }
        let scope = sessionRuntime(id)
        do {
            // Whatever the session's CLI renewed for the account being left is kept; a login nobody can account for
            // is never written over.
            switch try await projectReadBack(held, in: scope) {
            case .adopt, .unchanged: break
            case .unverifiable, .foreign:
                updateSession(id) { $0.note = "会话里的登录无法确认仍是“\(held.label)”，没有换号；结束这个会话后重新打开。"; $0.retryAt = self.retryClock().addingTimeInterval(120) }
                logFailure("session-auto-failed", "unverified")
                return
            }
            try await writeSession(id, to: target, scope: scope)
            updateSession(id) { $0.departed = held.id; $0.departedAt = .now; $0.note = nil; $0.retryAt = nil }
            saveSessions()
            SwitchLog.record("session-auto")
            status = "独立会话已接力至 \(target.label)"
        } catch {
            let reason = Self.reason(error) ?? "凭据应用失败。"
            logFailure("session-auto-failed", reason)
            updateSession(id) { $0.note = "没能换到“\(target.label)”：\(reason)稍后自动重试。"; $0.retryAt = self.retryClock().addingTimeInterval(15) }
        }
    }

    /// Demo only (`LILT_SESSION`): a session on the first `count` accounts, to look at how rows show it.
    func showDemoSession(count: Int) {
        guard demo, count > 0 else { return }
        let pool = Array(accounts.filter { $0.id != library.activeID }.prefix(count).map(\.id))
        sessionCatalog = SessionCatalog(sessions: [TerminalSession(pool: pool, holding: pool.first, leases: [SessionLease(pid: 0, started: 0)])])
    }
}

/// A terminal session's process, as the kernel knows it. `lilt` replaces itself with the CLI, which keeps the pid and
/// the start time; a pid that comes back with a different start time is some other process.
enum ProcessLease {
    static func startTime(_ pid: pid_t) -> Double? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
    }
    static func lease(pid: pid_t) -> SessionLease? { startTime(pid).map { SessionLease(pid: pid, started: $0) } }
    static func alive(_ lease: SessionLease) -> Bool { startTime(lease.pid) == lease.started }
    /// Asks the terminal's Claude Code to quit. Only the process the lease names: a pid that came back as some other
    /// process is left alone.
    static func terminate(_ lease: SessionLease) { if alive(lease) { kill(lease.pid, SIGTERM) } }
}
