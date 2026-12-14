import Foundation

/// Where no systemd user manager runs (WSL without systemd, a container), `lilt service install` starts the daemon
/// from the login shell profile instead. These are the text rules for that block and for when it may start one, kept
/// apart from the file I/O so they can be checked without a real profile.
public enum ShellAutostart {
    public static let begin = "# >>> lilt daemon >>>"
    public static let end = "# <<< lilt daemon <<<"

    /// A word the shell reads back as exactly `value`, whatever it contains.
    public static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// POSIX sh, because `~/.profile` is read by dash as well as bash. It never fails the profile and prints nothing:
    /// `service start --quiet` only spawns the daemon and returns, so a new shell is not held up waiting for it.
    public static func block(executable: String) -> String {
        let path = quote(executable)
        return """
        \(begin)
        # Added by `lilt service install`: there is no systemd user manager here. `lilt service uninstall` removes it.
        [ -x \(path) ] && \(path) service start --quiet >/dev/null 2>&1 || :
        \(end)

        """
    }

    public static func installed(in text: String) -> Bool { range(in: text) != nil }

    /// The profile with exactly one block for `executable`: an existing block is replaced where it is, otherwise the
    /// block is appended after a blank line. Everything else is kept byte for byte.
    public static func inserting(executable: String, into text: String) -> String {
        let block = block(executable: executable)
        if let range = range(in: text) { return text.replacingCharacters(in: range, with: block) }
        if text.isEmpty { return block }
        return text + (text.hasSuffix("\n") ? "\n" : "\n\n") + block
    }

    /// The profile without the block, or nil when it has none. Removing what `inserting` added gives the file back as
    /// it was, blank line in front of the block included; a file that had no final newline keeps the one it was given.
    public static func removing(from text: String) -> String? {
        guard let range = range(in: text) else { return nil }
        var start = range.lowerBound
        if text[..<start].hasSuffix("\n\n") { start = text.index(before: start) }
        var result = text
        result.removeSubrange(start..<range.upperBound)
        return result
    }

    /// The block from its first line up to and including the newline after its last one.
    private static func range(in text: String) -> Range<String.Index>? {
        guard let first = text.range(of: begin + "\n"), let last = text.range(of: end, range: first.upperBound..<text.endIndex) else { return nil }
        // Only whole lines count: the begin marker must start a line.
        guard first.lowerBound == text.startIndex || text[text.index(before: first.lowerBound)] == "\n" else { return nil }
        var upper = last.upperBound
        if upper < text.endIndex, text[upper] == "\n" { upper = text.index(after: upper) }
        return first.lowerBound..<upper
    }

    /// The file a login shell reads: bash takes the first of these that exists and skips the others, and dash only
    /// knows `.profile`. Without any of them the block goes into a new `.profile`.
    public static func profileName(existing: (String) -> Bool) -> String {
        [".bash_profile", ".bash_login"].first(where: existing) ?? ".profile"
    }

    /// What `service install` recorded, so a later start can tell it is being asked from somewhere else.
    public struct Record: Codable, Equatable, Sendable {
        public var profile: String
        /// `CLAUDE_CONFIG_DIR` when the service was installed; nil for the default `~/.claude`.
        public var claudeConfigDir: String?
        public init(profile: String, claudeConfigDir: String?) { self.profile = profile; self.claudeConfigDir = claudeConfigDir }
    }

    /// The configuration directory a daemon started now would manage, with the default spelled as nil.
    public static func configuration(_ value: String?, home: String) -> String? {
        guard var value, !value.isEmpty else { return nil }
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        var base = home
        while base.count > 1, base.hasSuffix("/") { base.removeLast() }
        return value == base + "/.claude" ? nil : value
    }

    /// A daemon started on demand takes over the login in its configuration directory. It may only start from a
    /// shell that points at the same directory the service was installed for: a terminal inside a session that Orca
    /// or a project runs with its own `CLAUDE_CONFIG_DIR` must not start one that manages that login.
    public static func mayStart(_ record: Record, claudeConfigDir: String?, home: String) -> Bool {
        configuration(record.claudeConfigDir, home: home) == configuration(claudeConfigDir, home: home)
    }
}
