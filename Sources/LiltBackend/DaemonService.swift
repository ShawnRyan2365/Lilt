import Foundation
import LiltCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Keeps the daemon running. With a systemd user manager that is `SystemdService`. Without one (WSL without systemd,
/// a container) `service install` puts a `ShellAutostart` block in the login shell profile instead, and from then on
/// any `lilt` command that finds nothing listening starts the daemon too, the way the macOS command opens the app.
public enum DaemonService {
    public enum OnDemand: Sendable { case notInstalled, refused(String), started }

    /// systemd runs as PID 1 (the test `sd_booted` makes) and its CLI is there. WSL without systemd fails both.
    public static var systemdAvailable: Bool {
        var directory: ObjCBool = false
        return FileManager.default.isExecutableFile(atPath: "/usr/bin/systemctl")
            && FileManager.default.fileExists(atPath: "/run/systemd/system", isDirectory: &directory) && directory.boolValue
    }

    /// This binary's own path. argv[0] is only the name that was typed when the shell found `lilt` on PATH, which
    /// gave a unit or profile line pointing at `<current directory>/lilt`.
    public static var executable: String {
        if let path = Bundle.main.executablePath, path.hasPrefix("/") { return URL(fileURLWithPath: path).standardized.path }
        let argument = ProcessInfo.processInfo.arguments.first ?? "lilt"
        return argument.hasPrefix("/") ? argument : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(argument).standardized.path
    }

    static func recordURL(_ paths: BackendPaths) -> URL { paths.configRoot.appendingPathComponent("autostart.json") }
    public static func logURL(_ paths: BackendPaths) -> URL { paths.stateRoot.appendingPathComponent("daemon.log") }

    /// What `service install` recorded when it chose the login shell; nil when it did not (or used systemd).
    public static func record(_ paths: BackendPaths) -> ShellAutostart.Record? {
        guard let data = try? Data(contentsOf: recordURL(paths)) else { return nil }
        return try? JSONDecoder().decode(ShellAutostart.Record.self, from: data)
    }

    private static func display(_ url: URL, _ paths: BackendPaths) -> String {
        let home = paths.home.standardized.path
        return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
    }

    // MARK: install, uninstall, status

    public static func install(paths: BackendPaths) async throws -> String {
        if systemdAvailable {
            try SystemdService.install(paths: paths)
            return "已安装并启动 liltd 用户服务。"
        }
        let manager = FileManager.default
        let name = ShellAutostart.profileName { manager.fileExists(atPath: paths.home.appendingPathComponent($0).path) }
        let profile = paths.home.appendingPathComponent(name)
        let record = ShellAutostart.Record(profile: profile.path,
                                           claudeConfigDir: ShellAutostart.configuration(paths.environment["CLAUDE_CONFIG_DIR"], home: paths.home.path))
        try BackendStore(paths: paths).prepare()
        // Installed before into a profile the shell no longer reads (a `.bash_profile` created since): take it out there.
        if let previous = self.record(paths), previous.profile != profile.path, manager.fileExists(atPath: previous.profile) {
            try editProfile(URL(fileURLWithPath: previous.profile), paths: paths) { ShellAutostart.removing(from: $0) ?? $0 }
        }
        // The record first: a profile that starts the daemon while the record is missing would start nothing.
        try SecureFiles.write(try JSONEncoder().encode(record), to: recordURL(paths))
        let path = executable
        try editProfile(profile, paths: paths) { ShellAutostart.inserting(executable: path, into: $0) }
        let (pid, started) = try await start(paths: paths)
        let location = display(profile, paths)
        let running = pid.map { "（pid \($0)）" } ?? ""
        return started
            ? "这里没有 systemd 用户服务：已在 \(location) 加入登录时启动 daemon 的一段，daemon 已启动\(running)。"
            : "这里没有 systemd 用户服务：已在 \(location) 加入登录时启动 daemon 的一段。daemon 本来就在运行\(running)；换了新版本请运行 `lilt service restart`。"
    }

    public static func uninstall(paths: BackendPaths) async throws -> String {
        guard let record = record(paths) else {
            guard systemdAvailable else { throw BackendFailure("没有安装 daemon 自动启动；没有修改任何文件。") }
            try SystemdService.uninstall(paths: paths)
            return "已停止并移除 liltd 用户服务；账号和当前登录未删除。"
        }
        let profile = URL(fileURLWithPath: record.profile)
        if FileManager.default.fileExists(atPath: profile.path) { try editProfile(profile, paths: paths) { ShellAutostart.removing(from: $0) ?? $0 } }
        try FileManager.default.removeItem(at: recordURL(paths))
        let stopped = try await stop(paths: paths)
        return "已从 \(display(profile, paths)) 移除自动启动\(stopped ? "并停止了 daemon" : "")；账号和当前登录未删除。"
    }

    public static func status(paths: BackendPaths) async throws -> String {
        let record = record(paths)
        if record == nil, systemdAvailable { return try SystemdService.status() }
        let answer = await answer(paths)
        let daemon = answer.map { status in status.processID.map { "正在运行（pid \($0)）" } ?? "正在运行" } ?? "未运行"
        guard let record else { return "没有安装自动启动；daemon \(daemon)。运行 `lilt service install` 安装。" }
        return """
        自动启动：登录 shell（\(display(URL(fileURLWithPath: record.profile), paths))）
        daemon：\(daemon)
        日志：\(display(logURL(paths), paths))
        """
    }

    // MARK: start and stop

    /// Starts a daemon unless one answers, and waits until it does. Returns its process ID when it reports one, and
    /// whether this call started it.
    @discardableResult
    public static func start(paths: BackendPaths) async throws -> (pid: Int32?, started: Bool) {
        if let status = await answer(paths) { return (status.processID, false) }
        try spawn(paths)
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if let status = await answer(paths) { return (status.processID, true) }
        }
        throw BackendFailure("daemon 没有在 5 秒内启动；错误在 \(display(logURL(paths), paths))。")
    }

    /// For the profile block: spawn and return, print nothing, never fail. A new shell must not wait for the daemon.
    public static func startQuietly(paths: BackendPaths) async {
        guard let record = record(paths), ShellAutostart.mayStart(record, claudeConfigDir: paths.environment["CLAUDE_CONFIG_DIR"], home: paths.home.path) else { return }
        guard await answer(paths) == nil else { return }
        try? spawn(paths)
    }

    /// For any command that found nothing listening. Only once the service is installed for the shell: otherwise a
    /// daemon that systemd should own, or none at all, is what the user chose.
    public static func startOnDemand(paths: BackendPaths) async -> OnDemand {
        guard let record = record(paths) else { return .notInstalled }
        guard ShellAutostart.mayStart(record, claudeConfigDir: paths.environment["CLAUDE_CONFIG_DIR"], home: paths.home.path) else {
            return .refused("这个终端的 CLAUDE_CONFIG_DIR 和安装自动启动时不同，没有启动 daemon，免得它接管另一份 Claude 登录；在普通终端里运行任意 lilt 命令即可启动。没有执行任何操作。")
        }
        do { try await start(paths: paths); return .started } catch { return .refused(backendReason(error)) }
    }

    /// Asks the daemon that answers to finish and waits until the socket goes quiet. False when none was running.
    @discardableResult
    public static func stop(paths: BackendPaths) async throws -> Bool {
        guard let status = await answer(paths) else { return false }
        guard let pid = status.processID, pid > 1 else { throw BackendFailure("正在运行的 daemon 是旧版本，不报告进程号；请自己结束它。") }
        guard kill(pid, SIGTERM) == 0 else { throw BackendFailure("无法结束 daemon（pid \(pid)）。") }
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            if await answer(paths) == nil { return true }
        }
        throw BackendFailure("daemon（pid \(pid)）10 秒内没有退出。")
    }

    private static func answer(_ paths: BackendPaths) async -> DaemonStatus? {
        guard let response = try? await LocalSocketClient(paths: paths).send(DaemonRequest(action: "status")), response.ok else { return nil }
        return response.status ?? DaemonStatus()
    }

    /// `lilt daemon --detached` in a session of its own, stdin and stdout on /dev/null and stderr appended to a 0600
    /// log. The daemon prints no secrets; the log is for a crash or a refusal to start. Foundation's `Process` puts the
    /// child in a process group of its own, after which it can no longer call `setsid()` itself, so this spawns
    /// directly with `POSIX_SPAWN_SETSID`.
    private static func spawn(_ paths: BackendPaths) throws {
        try BackendStore(paths: paths).prepare()
        let log = logURL(paths)
        try SecureFiles.rejectSymlinks(log)
        if let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? NSNumber, size.intValue > 1_048_576 {
            try? FileManager.default.removeItem(at: log)
        }
        let descriptor = open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BackendFailure("无法打开 daemon 日志。") }
        defer { _ = close(descriptor) }
        #if canImport(Darwin)
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        let newSession: Int32 = 0x400   // POSIX_SPAWN_SETSID in <spawn.h>
        #else
        var attributes = posix_spawnattr_t()
        var actions = posix_spawn_file_actions_t()
        let newSession: Int32 = 0x80    // POSIX_SPAWN_SETSID in glibc's and musl's <spawn.h>
        #endif
        guard posix_spawnattr_init(&attributes) == 0 else { throw BackendFailure("无法启动 daemon。") }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw BackendFailure("无法启动 daemon。") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attributes, Int16(newSession)) == 0,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, descriptor, 2) == 0 else { throw BackendFailure("无法启动 daemon。") }
        let path = executable
        let arguments = [path, "daemon", "--detached"]
        let environment = paths.environment.map { "\($0.key)=\($0.value)" }
        var argv = arguments.map { strdup($0) } + [nil]
        var envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid = pid_t()
        let result = posix_spawn(&pid, path, &actions, &attributes, &argv, &envp)
        guard result == 0 else { throw BackendFailure("无法启动 daemon（\(String(cString: strerror(result)))）。") }
    }

    // MARK: the profile

    /// Rewrites a shell profile in place of the old one, keeping its mode. A symlinked profile belongs to a dotfiles
    /// manager: replacing it would cut the link, so it is refused with the line to add by hand.
    private static func editProfile(_ url: URL, paths: BackendPaths, _ change: (String) -> String) throws {
        let manager = FileManager.default
        var mode: Int = 0o644
        var text = ""
        if let attributes = try? manager.attributesOfItem(atPath: url.path) {
            guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
                throw BackendFailure("\(display(url, paths)) 不是普通文件（可能是符号链接），没有修改；请自己加入：\n\(ShellAutostart.block(executable: executable))")
            }
            mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? mode
            guard let existing = String(data: try Data(contentsOf: url), encoding: .utf8) else {
                throw BackendFailure("\(display(url, paths)) 不是 UTF-8 文本，没有修改。")
            }
            text = existing
        }
        let changed = change(text)
        guard changed != text else { return }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".lilt-profile-\(UUID().uuidString)")
        let descriptor = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(mode & 0o7777))
        guard descriptor >= 0 else { throw BackendFailure("无法修改 \(display(url, paths))。") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(changed.utf8))
            try handle.synchronize()
            try handle.close()
            // The mode as it was, not as the umask left it.
            _ = chmod(temp.path, mode_t(mode & 0o7777))
            guard rename(temp.path, url.path) == 0 else { throw BackendFailure("无法修改 \(display(url, paths))。") }
        } catch {
            try? manager.removeItem(at: temp)
            throw error
        }
    }
}
