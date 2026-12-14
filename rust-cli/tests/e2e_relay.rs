use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

fn lilt_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_lilt"))
}

fn make_temp_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("lilt-e2e-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

#[cfg(unix)]
fn write_executable(path: &Path, body: &str) {
    use std::os::unix::fs::PermissionsExt;
    fs::write(path, body).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

#[test]
#[cfg(unix)]
fn e2e_cross_agent_auto_relay_watch_mailbox_and_legacy_passthrough() {
    let root = make_temp_dir("full");
    let home = root.join("lilt_home");
    let workdir = root.join("project");
    let bin_dir = root.join("fake_bin");
    let projects_dir = root.join("claude_projects");
    fs::create_dir_all(&workdir).unwrap();
    fs::create_dir_all(&bin_dir).unwrap();
    fs::create_dir_all(&projects_dir).unwrap();

    // Fake Agent A: simulates hitting a 5-hour quota limit.
    let fake_a = bin_dir.join("fake-claude");
    write_executable(
        &fake_a,
        "#!/bin/sh\necho \"working on step 1...\"\necho \"You've hit your 5-hour limit · resets 2:40pm\" >&2\nexit 1\n",
    );

    // Fake Agent B: simulates Gemini/omy picking up the handoff and recording received prompt + env.
    let marker_b = root.join("agent_b_ran.txt");
    let fake_b = bin_dir.join("fake-omy");
    write_executable(
        &fake_b,
        &format!(
            "#!/bin/sh\nprintf 'PROMPT=%s\\nAPI_KEY=%s\\n' \"$*\" \"${{FAKE_API_KEY:-}}\" > '{}'\necho \"Agent B finished handoff cleanly.\"\nexit 0\n",
            marker_b.display()
        ),
    );

    // Fake macOS Lilt.app binary to verify legacy passthrough (`lilt 001 -c` -> `--lilt-cli 001 -c`).
    let fake_app = bin_dir.join("fake-lilt-app");
    write_executable(
        &fake_app,
        "#!/bin/sh\necho \"LEGACY_PASSTHROUGH:$*\"\nexit 0\n",
    );

    let run_lilt = |args: &[&str], stdin_data: Option<&str>| -> std::process::Output {
        let mut cmd = Command::new(lilt_bin());
        cmd.env("LILT_HOME", &home)
            .env("LILT_CLAUDE_PROJECTS", &projects_dir)
            .env("LILT_APP_BINARY", &fake_app)
            .args(args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if stdin_data.is_some() {
            cmd.stdin(Stdio::piped());
        } else {
            cmd.stdin(Stdio::null());
        }
        let mut child = cmd.spawn().unwrap();
        if let Some(data) = stdin_data {
            child
                .stdin
                .as_mut()
                .unwrap()
                .write_all(data.as_bytes())
                .unwrap();
        }
        child.wait_with_output().unwrap()
    };

    // 1. Init config
    let out = run_lilt(&["init", "--json"], None);
    assert!(out.status.success(), "init failed: {:?}", String::from_utf8_lossy(&out.stderr));

    // 2. Register two fake agents & profiles (with a vault secret passed via stdin)
    let out = run_lilt(
        &[
            "agent",
            "add",
            "mock-claude",
            "--command",
            fake_a.to_str().unwrap(),
            "--exec-arg",
            "{prompt}",
            "--quota-pattern",
            "hit your .+ limit",
            "--json",
        ],
        None,
    );
    assert!(out.status.success());

    let out = run_lilt(
        &[
            "agent",
            "add",
            "mock-omy",
            "--command",
            fake_b.to_str().unwrap(),
            "--exec-arg",
            "{prompt}",
            "--json",
        ],
        None,
    );
    assert!(out.status.success());

    let out = run_lilt(
        &[
            "profile",
            "add",
            "p-claude",
            "--agent",
            "mock-claude",
            "--kind",
            "subscription",
            "--label",
            "Mock Claude",
            "--json",
        ],
        None,
    );
    assert!(out.status.success());

    let out = run_lilt(
        &[
            "profile",
            "add",
            "p-omy",
            "--agent",
            "mock-omy",
            "--kind",
            "api",
            "--label",
            "Mock omy Gemini",
            "--secret-env",
            "FAKE_API_KEY",
            "--secret-stdin",
            "--json",
        ],
        Some("fixture-secret-token-999\n"),
    );
    assert!(out.status.success());

    // Verify secret never leaks into config.toml or `lilt ls --json`.
    let cfg_raw = fs::read_to_string(home.join("config/config.toml")).unwrap();
    assert!(!cfg_raw.contains("fixture-secret-token-999"));
    let ls_out = run_lilt(&["ls", "--json"], None);
    assert!(ls_out.status.success());
    assert!(!String::from_utf8_lossy(&ls_out.stdout).contains("fixture-secret-token-999"));

    // 3. Configure route `default`: p-claude -> p-omy
    let out = run_lilt(&["route", "set", "default", "p-claude", "p-omy", "--json"], None);
    assert!(out.status.success());

    // 4. `lilt run`: p-claude hits quota -> auto-relays to p-omy with Handoff Brief + secret env!
    let run_out = run_lilt(
        &[
            "run",
            "--route",
            "default",
            "--mode",
            "subprocess",
            "-C",
            workdir.to_str().unwrap(),
            "--json",
            "完成支付模块单元测试",
        ],
        None,
    );
    assert!(
        run_out.status.success(),
        "auto relay failed: stdout={} stderr={}",
        String::from_utf8_lossy(&run_out.stdout),
        String::from_utf8_lossy(&run_out.stderr)
    );
    let summary: serde_json::Value = serde_json::from_slice(&run_out.stdout).unwrap();
    assert_eq!(summary["succeeded"], true);
    assert_eq!(summary["final_profile"], "p-omy");
    assert_eq!(summary["hops"].as_array().unwrap().len(), 2);
    let handoff_id = summary["final_handoff_id"].as_str().unwrap();
    assert!(handoff_id.starts_with("ho_"));

    let b_seen = fs::read_to_string(&marker_b).unwrap();
    assert!(b_seen.contains(handoff_id));
    assert!(b_seen.contains("API_KEY=fixture-secret-token-999"));

    // Verify mailbox received handoff + done notifications.
    let mail_out = run_lilt(&["mail", "list", "--to", "coordinator", "--json"], None);
    assert!(mail_out.status.success());
    let mails: serde_json::Value = serde_json::from_slice(&mail_out.stdout).unwrap();
    assert!(mails.as_array().unwrap().len() >= 2);

    // 5. `lilt watch scan` & `watch tick` on a quota-hit Claude JSONL transcript.
    let proj_sub = projects_dir.join("-tmp-demo");
    fs::create_dir_all(&proj_sub).unwrap();
    let transcript = proj_sub.join("s1.jsonl");
    let jl = format!(
        "{}\n{}\n",
        serde_json::json!({
            "type": "user",
            "cwd": workdir.to_string_lossy(),
            "message": {"role": "user", "content": "修复构建脚本"}
        }),
        serde_json::json!({
            "type": "assistant",
            "cwd": workdir.to_string_lossy(),
            "isApiErrorMessage": true,
            "timestamp": "2026-11-30T02:00:00Z",
            "message": {"content": [{"type": "text", "text": "You've hit your 5-hour limit · resets 5pm"}]}
        })
    );
    fs::write(&transcript, jl).unwrap();

    let scan_out = run_lilt(&["watch", "scan", "--json"], None);
    assert!(scan_out.status.success());
    let hits: serde_json::Value = serde_json::from_slice(&scan_out.stdout).unwrap();
    assert_eq!(hits.as_array().unwrap().len(), 1);

    let tick_out = run_lilt(
        &["watch", "tick", "--mode", "print", "--dry-run", "--json"],
        None,
    );
    assert!(tick_out.status.success());
    let tick_res: serde_json::Value = serde_json::from_slice(&tick_out.stdout).unwrap();
    assert_eq!(tick_res[0]["action"], "dry_run");
    assert_eq!(tick_res[0]["to_profile"], "p-omy");

    // 6. Legacy macOS Lilt.app passthrough (`lilt 001 -c` -> `--lilt-cli 001 -c`).
    let leg_out = run_lilt(&["001", "-c"], None);
    assert!(leg_out.status.success());
    assert_eq!(
        String::from_utf8_lossy(&leg_out.stdout).trim(),
        "LEGACY_PASSTHROUGH:--lilt-cli 001 -c"
    );

    let _ = fs::remove_dir_all(&root);
}
