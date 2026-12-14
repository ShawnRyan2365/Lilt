import Foundation
import LiltCore

/// The login shell block `lilt service install` uses where there is no systemd, and when it may start a daemon.
func shellAutostartChecks() {
    let path = "/home/fixture/.local/bin/lilt"
    let block = ShellAutostart.block(executable: path)
    expect(block.hasPrefix(ShellAutostart.begin + "\n"))
    expect(block.hasSuffix(ShellAutostart.end + "\n"))
    expect(block.contains("[ -x '/home/fixture/.local/bin/lilt' ] && '/home/fixture/.local/bin/lilt' service start --quiet >/dev/null 2>&1 || :"))
    // A quote in the path cannot end the word early.
    expectEqual(ShellAutostart.quote("/tmp/it's here/lilt"), "'/tmp/it'\\''s here/lilt'")

    // Added once, after a blank line, and taken out again byte for byte.
    let profile = "# ~/.profile\nexport PATH=\"$HOME/.local/bin:$PATH\"\n"
    let added = ShellAutostart.inserting(executable: path, into: profile)
    expectEqual(added, profile + "\n" + block)
    expect(ShellAutostart.installed(in: added))
    expectEqual(ShellAutostart.removing(from: added), profile)
    expectEqual(ShellAutostart.inserting(executable: path, into: added), added)
    expectFalse(ShellAutostart.installed(in: profile))
    expect(ShellAutostart.removing(from: profile) == nil)

    // Reinstalling from a new place replaces the block where the user left it and keeps what follows.
    let moved = ShellAutostart.inserting(executable: "/opt/lilt/lilt", into: added + "alias ll='ls -l'\n")
    expectEqual(moved.components(separatedBy: ShellAutostart.begin).count, 2)
    expect(moved.contains("'/opt/lilt/lilt' service start"))
    expectFalse(moved.contains(path))
    expect(moved.hasSuffix("alias ll='ls -l'\n"))
    expectEqual(ShellAutostart.removing(from: moved), profile + "alias ll='ls -l'\n")

    // An empty or missing profile gets the block alone; text without a final newline keeps the one it was given.
    expectEqual(ShellAutostart.inserting(executable: path, into: ""), block)
    expectEqual(ShellAutostart.removing(from: block), "")
    expectEqual(ShellAutostart.removing(from: ShellAutostart.inserting(executable: path, into: "umask 022")), "umask 022\n")
    // A marker that is not at the start of a line is someone's text, not the block.
    expectFalse(ShellAutostart.installed(in: "echo '\(ShellAutostart.begin)\n\(ShellAutostart.end)'\n"))

    // bash reads the first of these that exists, dash only .profile.
    expectEqual(ShellAutostart.profileName { _ in false }, ".profile")
    expectEqual(ShellAutostart.profileName { $0 == ".bash_login" }, ".bash_login")
    expectEqual(ShellAutostart.profileName { [".bash_profile", ".bash_login"].contains($0) }, ".bash_profile")

    // A start on demand only manages the directory the service was installed for.
    let home = "/home/fixture"
    let standard = ShellAutostart.Record(profile: home + "/.profile", claudeConfigDir: nil)
    expect(ShellAutostart.mayStart(standard, claudeConfigDir: nil, home: home))
    expect(ShellAutostart.mayStart(standard, claudeConfigDir: "", home: home))
    expect(ShellAutostart.mayStart(standard, claudeConfigDir: home + "/.claude/", home: home + "/"))
    expectFalse(ShellAutostart.mayStart(standard, claudeConfigDir: home + "/.local/share/orca/claude-profiles/fixture", home: home))
    let custom = ShellAutostart.Record(profile: home + "/.profile", claudeConfigDir: "/srv/claude")
    expect(ShellAutostart.mayStart(custom, claudeConfigDir: "/srv/claude/", home: home))
    expectFalse(ShellAutostart.mayStart(custom, claudeConfigDir: nil, home: home))
    expect(ShellAutostart.configuration(home + "/.claude", home: home) == nil)
}
