use crate::config::Config;
use crate::handoff::{
    build_handoff_prompt, create_handoff, update_status, CreateHandoffInput, HandoffPacket,
    HandoffStatus,
};
use crate::paths::AppPaths;
use crate::router::{
    detect_quota_hit, find_in_path, prepare_command, select_next_profile, PreparedCommand,
};
use crate::secrets::SecretStore;
use crate::state::{RelayEvent, RuntimeState};
use anyhow::{bail, Context, Result};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LaunchMode {
    Auto,
    Tmux,
    Subprocess,
    Interactive,
    Print,
}

impl std::str::FromStr for LaunchMode {
    type Err = anyhow::Error;
    fn from_str(s: &str) -> Result<Self> {
        match s.trim().to_lowercase().as_str() {
            "auto" => Ok(Self::Auto),
            "tmux" => Ok(Self::Tmux),
            "subprocess" | "exec" => Ok(Self::Subprocess),
            "interactive" | "tty" => Ok(Self::Interactive),
            "print" | "dry" | "dry-run" => Ok(Self::Print),
            other => bail!("不支持的运行模式「{other}」，可选：auto, tmux, subprocess, interactive, print"),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DispatchOutcome {
    pub mode_used: String,
    pub launched: bool,
    pub exit_code: Option<i32>,
    pub detail: String,
    pub command_preview: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quota_hit: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output_tail: Option<String>,
}

/// Dispatches a handoff packet to the target profile using pure CLI / tmux / subprocess (no Orca needed).
pub fn dispatch_handoff(
    paths: &AppPaths,
    config: &Config,
    secrets: &SecretStore,
    packet: &HandoffPacket,
    mode: LaunchMode,
    detached: bool,
) -> Result<DispatchOutcome> {
    let Some(profile) = config.profiles.get(&packet.to_profile) else {
        bail!("找不到目标档位「{}」", packet.to_profile);
    };
    let Some(adapter) = config.agents.get(&profile.agent) else {
        bail!("找不到目标 Agent 适配器「{}」", profile.agent);
    };

    let effective_mode = resolve_mode(mode);
    let interactive = matches!(effective_mode, LaunchMode::Tmux | LaunchMode::Interactive);
    let prompt = build_handoff_prompt(packet);
    let brief_path = Path::new(&packet.brief_path);
    let workdir = Path::new(&packet.workdir);

    let prepared = prepare_command(
        profile,
        adapter,
        secrets,
        workdir,
        &prompt,
        Some(brief_path),
        interactive,
    )?;
    let preview = prepared.display_preview();

    match effective_mode {
        LaunchMode::Print => Ok(DispatchOutcome {
            mode_used: "print".to_string(),
            launched: false,
            exit_code: None,
            detail: format!("已生成交接单 {}，未自动启动进程。", packet.brief_path),
            command_preview: preview,
            quota_hit: None,
            output_tail: None,
        }),
        LaunchMode::Tmux => {
            let session_name = format!("lilt-{}", packet.id.trim_start_matches("ho_"));
            launch_in_tmux(&session_name, workdir, &prepared)?;
            let detail = format!("已在 tmux 会话 `{session_name}` 启动，查看：tmux attach -t {session_name}");
            let _ = update_status(
                paths,
                &packet.id,
                HandoffStatus::Dispatched,
                None,
                Some(detail.clone()),
            );
            Ok(DispatchOutcome {
                mode_used: "tmux".to_string(),
                launched: true,
                exit_code: None,
                detail,
                command_preview: preview,
                quota_hit: None,
                output_tail: None,
            })
        }
        LaunchMode::Interactive => {
            let _ = update_status(
                paths,
                &packet.id,
                HandoffStatus::Dispatched,
                None,
                Some("当前终端交互式接管".to_string()),
            );
            let code = run_interactive(workdir, &prepared)?;
            Ok(DispatchOutcome {
                mode_used: "interactive".to_string(),
                launched: true,
                exit_code: Some(code),
                detail: format!("交互进程已退出（exit={code}）"),
                command_preview: preview,
                quota_hit: None,
                output_tail: None,
            })
        }
        LaunchMode::Subprocess | LaunchMode::Auto => {
            if detached {
                let log_path = Path::new(&packet.brief_path)
                    .parent()
                    .unwrap_or(workdir)
                    .join("run.log");
                let pid = spawn_detached_subprocess(workdir, &prepared, &log_path)?;
                let detail = format!(
                    "已在后台子进程启动（pid={pid}），日志：{}",
                    log_path.display()
                );
                let _ = update_status(
                    paths,
                    &packet.id,
                    HandoffStatus::Dispatched,
                    None,
                    Some(detail.clone()),
                );
                Ok(DispatchOutcome {
                    mode_used: "subprocess-detached".to_string(),
                    launched: true,
                    exit_code: None,
                    detail,
                    command_preview: preview,
                    quota_hit: None,
                    output_tail: None,
                })
            } else {
                let _ = update_status(
                    paths,
                    &packet.id,
                    HandoffStatus::Dispatched,
                    None,
                    Some("前台子进程执行中".to_string()),
                );
                let (code, captured) = run_streaming_subprocess(workdir, &prepared, true)?;
                let quota_hit = detect_quota_hit(&captured, adapter);
                let tail = tail_excerpt(&captured, 2000);
                if code == 0 && quota_hit.is_none() {
                    let _ = update_status(
                        paths,
                        &packet.id,
                        HandoffStatus::Completed,
                        Some("交接子进程已正常退出（exit=0）。".to_string()),
                        None,
                    );
                } else if quota_hit.is_some() {
                    let _ = update_status(
                        paths,
                        &packet.id,
                        HandoffStatus::Failed,
                        quota_hit.clone(),
                        None,
                    );
                }
                Ok(DispatchOutcome {
                    mode_used: "subprocess".to_string(),
                    launched: true,
                    exit_code: Some(code),
                    detail: format!("子进程已结束（exit={code}）"),
                    command_preview: preview,
                    quota_hit,
                    output_tail: Some(tail),
                })
            }
        }
    }
}

/// Runs a prompt through the configured route, automatically relaying to the next Agent
/// with a generated Handoff Brief whenever the current Agent hits a quota / rate limit.
pub fn run_with_auto_relay(
    paths: &AppPaths,
    config: &Config,
    secrets: &SecretStore,
    state: &mut RuntimeState,
    route_name: &str,
    explicit_profile: Option<&str>,
    workdir: &Path,
    prompt: &str,
    mode: LaunchMode,
    max_hops: usize,
    stream_output: bool,
) -> Result<AutoRelaySummary> {
    let mut excluded = BTreeSet::new();
    let mut hops = Vec::new();
    let mut current_prompt = prompt.to_string();
    let mut prev_profile: Option<String> = None;
    let mut last_handoff_id: Option<String> = None;

    for hop_index in 0..max_hops.max(1) {
        let now = Utc::now();
        let chosen_id = if hop_index == 0 {
            if let Some(p) = explicit_profile {
                if !config.profiles.contains_key(p) {
                    bail!("未找到指定的账号档位「{p}」");
                }
                p.to_string()
            } else {
                let decision = select_next_profile(
                    config, secrets, state, route_name, &excluded, true, None, now,
                )?;
                match decision.selected {
                    Some(id) => id,
                    None => {
                        let reasons: Vec<String> = decision
                            .checks
                            .iter()
                            .map(|c| format!("{}: {}", c.profile_id, c.reason))
                            .collect();
                        bail!("路由「{route_name}」没有可用 Agent：{}", reasons.join("；"));
                    }
                }
            }
        } else {
            let decision = select_next_profile(
                config, secrets, state, route_name, &excluded, true, None, now,
            )?;
            match decision.selected {
                Some(id) => id,
                None => {
                    return Ok(AutoRelaySummary {
                        succeeded: false,
                        hops,
                        final_profile: prev_profile,
                        final_handoff_id: last_handoff_id,
                        message: format!("路由「{route_name}」所有备用 Agent 均已耗尽或不可用。"),
                    });
                }
            }
        };

        let profile = &config.profiles[&chosen_id];
        let adapter = config
            .agents
            .get(&profile.agent)
            .with_context(|| format!("找不到 Agent 适配器「{}」", profile.agent))?;

        let effective = resolve_mode(mode.clone());
        let interactive = matches!(effective, LaunchMode::Interactive | LaunchMode::Tmux);
        let brief_path = last_handoff_id.as_ref().map(|id| {
            paths.handoffs_dir().join(id).join("brief.md")
        });
        let prepared = prepare_command(
            profile,
            adapter,
            secrets,
            workdir,
            &current_prompt,
            brief_path.as_deref(),
            interactive,
        )?;

        if effective == LaunchMode::Print {
            hops.push(RelayHopRecord {
                profile_id: chosen_id.clone(),
                agent: profile.agent.clone(),
                exit_code: None,
                quota_hit: None,
                handoff_id: last_handoff_id.clone(),
                command_preview: prepared.display_preview(),
            });
            return Ok(AutoRelaySummary {
                succeeded: true,
                hops,
                final_profile: Some(chosen_id),
                final_handoff_id: last_handoff_id,
                message: "演练模式：未执行命令。".to_string(),
            });
        }

        if effective == LaunchMode::Tmux {
            let session_name = format!(
                "lilt-run-{}",
                &uuid::Uuid::new_v4().simple().to_string()[..6]
            );
            launch_in_tmux(&session_name, workdir, &prepared)?;
            hops.push(RelayHopRecord {
                profile_id: chosen_id.clone(),
                agent: profile.agent.clone(),
                exit_code: None,
                quota_hit: None,
                handoff_id: last_handoff_id.clone(),
                command_preview: prepared.display_preview(),
            });
            return Ok(AutoRelaySummary {
                succeeded: true,
                hops,
                final_profile: Some(chosen_id),
                final_handoff_id: last_handoff_id,
                message: format!("已在 tmux 会话 `{session_name}` 启动。"),
            });
        }

        if effective == LaunchMode::Interactive {
            let code = run_interactive(workdir, &prepared)?;
            hops.push(RelayHopRecord {
                profile_id: chosen_id.clone(),
                agent: profile.agent.clone(),
                exit_code: Some(code),
                quota_hit: None,
                handoff_id: last_handoff_id.clone(),
                command_preview: prepared.display_preview(),
            });
            return Ok(AutoRelaySummary {
                succeeded: code == 0,
                hops,
                final_profile: Some(chosen_id),
                final_handoff_id: last_handoff_id,
                message: format!("交互会话退出（exit={code}）。"),
            });
        }

        // Subprocess mode with live quota detection & automatic cross-Agent handoff!
        let (code, captured) = run_streaming_subprocess(workdir, &prepared, stream_output)?;
        let hit = detect_quota_hit(&captured, adapter);
        hops.push(RelayHopRecord {
            profile_id: chosen_id.clone(),
            agent: profile.agent.clone(),
            exit_code: Some(code),
            quota_hit: hit.clone(),
            handoff_id: last_handoff_id.clone(),
            command_preview: prepared.display_preview(),
        });

        if hit.is_none() {
            if let Some(ho_id) = &last_handoff_id {
                if code == 0 {
                    let _ = update_status(
                        paths,
                        ho_id,
                        HandoffStatus::Completed,
                        Some(format!("由 {} 接棒完成。", profile.label)),
                        None,
                    );
                }
            }
            return Ok(AutoRelaySummary {
                succeeded: code == 0,
                hops,
                final_profile: Some(chosen_id),
                final_handoff_id: last_handoff_id,
                message: if code == 0 {
                    format!("由「{}」顺利完成。", profile.label)
                } else {
                    format!("「{}」非额度原因退出（exit={code}）。", profile.label)
                },
            });
        }

        // Quota hit detected -> record circuit-breaker cooldown, pick next profile, pack handoff brief!
        let reason = hit.unwrap_or_else(|| "命中额度限制".to_string());
        let now2 = Utc::now();
        state.set_cooldown(&chosen_id, adapter.cooldown_secs, reason.clone(), now2);
        excluded.insert(chosen_id.clone());

        // Peek next candidate to build a targeted handoff packet.
        let next_decision = select_next_profile(
            config, secrets, state, route_name, &excluded, true, None, now2,
        )?;
        let Some(next_id) = next_decision.selected else {
            state.save(paths)?;
            return Ok(AutoRelaySummary {
                succeeded: false,
                hops,
                final_profile: Some(chosen_id),
                final_handoff_id: last_handoff_id,
                message: format!(
                    "「{}」命中限额（{}），但路由「{}」已无其他可用备用 Agent。",
                    profile.label, reason, route_name
                ),
            });
        };

        let next_profile = &config.profiles[&next_id];
        let packet = create_handoff(
            paths,
            CreateHandoffInput {
                from_profile: Some(chosen_id.clone()),
                from_agent: Some(profile.agent.clone()),
                to_profile: next_id.clone(),
                to_agent: next_profile.agent.clone(),
                workdir,
                reason: format!("{} 命中限额：{}", profile.label, reason),
                task_summary: Some(prompt.to_string()),
                extra_context: Some(tail_excerpt(&captured, 1600)),
                transcript_path: None,
                notify_target: config.defaults.notify_target.clone(),
            },
        )?;

        state.record_event(RelayEvent {
            at: now2,
            kind: "auto_handoff".to_string(),
            from_profile: Some(chosen_id.clone()),
            to_profile: next_id.clone(),
            handoff_id: Some(packet.id.clone()),
            reason: reason.clone(),
        });
        state.save(paths)?;

        if stream_output {
            eprintln!(
                "\n[lilt 接力] {} 命中限额，已生成交接单 {}，自动交接给 {} ({})…\n",
                profile.label, packet.id, next_profile.label, next_profile.agent
            );
        }

        prev_profile = Some(chosen_id);
        current_prompt = build_handoff_prompt(&packet);
        last_handoff_id = Some(packet.id);
    }

    Ok(AutoRelaySummary {
        succeeded: false,
        hops,
        final_profile: prev_profile,
        final_handoff_id: last_handoff_id,
        message: format!("已达到最大自动交接跳数（{max_hops}）。"),
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayHopRecord {
    pub profile_id: String,
    pub agent: String,
    pub exit_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quota_hit: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handoff_id: Option<String>,
    pub command_preview: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AutoRelaySummary {
    pub succeeded: bool,
    pub hops: Vec<RelayHopRecord>,
    pub final_profile: Option<String>,
    pub final_handoff_id: Option<String>,
    pub message: String,
}

fn resolve_mode(mode: LaunchMode) -> LaunchMode {
    match mode {
        LaunchMode::Auto => {
            if find_in_path("tmux").is_some() {
                LaunchMode::Tmux
            } else {
                LaunchMode::Subprocess
            }
        }
        other => other,
    }
}

fn apply_env(cmd: &mut Command, prepared: &PreparedCommand) {
    for (k, v) in &prepared.public_env {
        cmd.env(k, v);
    }
    for (k, v) in &prepared.secret_env {
        cmd.env(k, v);
    }
}

fn run_interactive(workdir: &Path, prepared: &PreparedCommand) -> Result<i32> {
    let mut cmd = Command::new(&prepared.program);
    cmd.current_dir(workdir).args(&prepared.args);
    apply_env(&mut cmd, prepared);
    let status = cmd
        .status()
        .with_context(|| format!("启动 `{}` 失败", prepared.program))?;
    Ok(status.code().unwrap_or(1))
}

fn spawn_detached_subprocess(
    workdir: &Path,
    prepared: &PreparedCommand,
    log_path: &Path,
) -> Result<u32> {
    let log_file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(log_path)
        .with_context(|| format!("failed to open log {}", log_path.display()))?;
    let err_file = log_file.try_clone()?;

    let mut cmd = Command::new(&prepared.program);
    cmd.current_dir(workdir)
        .args(&prepared.args)
        .stdin(Stdio::null())
        .stdout(Stdio::from(log_file))
        .stderr(Stdio::from(err_file));
    apply_env(&mut cmd, prepared);
    let child = cmd
        .spawn()
        .with_context(|| format!("后台启动 `{}` 失败", prepared.program))?;
    Ok(child.id())
}

fn run_streaming_subprocess(
    workdir: &Path,
    prepared: &PreparedCommand,
    stream_to_terminal: bool,
) -> Result<(i32, String)> {
    let mut cmd = Command::new(&prepared.program);
    cmd.current_dir(workdir)
        .args(&prepared.args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    apply_env(&mut cmd, prepared);

    let mut child = cmd
        .spawn()
        .with_context(|| format!("启动 `{}` 失败", prepared.program))?;

    let captured = Arc::new(Mutex::new(String::new()));
    let cap_out = Arc::clone(&captured);
    let cap_err = Arc::clone(&captured);

    let stdout = child.stdout.take();
    let stderr = child.stderr.take();

    let t_out = thread::spawn(move || {
        if let Some(out) = stdout {
            let reader = BufReader::new(out);
            for line in reader.lines().map_while(Result::ok) {
                if stream_to_terminal {
                    let _ = writeln!(std::io::stdout(), "{line}");
                }
                if let Ok(mut buf) = cap_out.lock() {
                    append_bounded(&mut buf, &line);
                }
            }
        }
    });

    let t_err = thread::spawn(move || {
        if let Some(err) = stderr {
            let reader = BufReader::new(err);
            for line in reader.lines().map_while(Result::ok) {
                if stream_to_terminal {
                    let _ = writeln!(std::io::stderr(), "{line}");
                }
                if let Ok(mut buf) = cap_err.lock() {
                    append_bounded(&mut buf, &line);
                }
            }
        }
    });

    let status = child.wait()?;
    let _ = t_out.join();
    let _ = t_err.join();

    let text = captured.lock().map(|g| g.clone()).unwrap_or_default();
    Ok((status.code().unwrap_or(1), text))
}

fn append_bounded(buf: &mut String, line: &str) {
    buf.push_str(line);
    buf.push('\n');
    const MAX_LEN: usize = 64 * 1024;
    if buf.len() > MAX_LEN {
        let mut cut = buf.len() - MAX_LEN;
        while !buf.is_char_boundary(cut) {
            cut += 1;
        }
        buf.drain(..cut);
    }
}

fn tail_excerpt(text: &str, max_chars: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= max_chars {
        text.to_string()
    } else {
        chars[chars.len() - max_chars..].iter().collect()
    }
}

fn launch_in_tmux(session_name: &str, workdir: &Path, prepared: &PreparedCommand) -> Result<()> {
    if find_in_path("tmux").is_none() {
        bail!("未安装 tmux，无法以 tmux 模式启动（请改用 `--mode subprocess` 或安装 tmux）。");
    }
    let mut cmd = Command::new("tmux");
    cmd.arg("new-session")
        .arg("-d")
        .arg("-s")
        .arg(session_name)
        .arg("-c")
        .arg(workdir);
    // Pass environment variables directly to tmux new-session (-e) so secrets stay out of shell strings.
    for (k, v) in &prepared.public_env {
        cmd.arg("-e").arg(format!("{k}={v}"));
    }
    for (k, v) in &prepared.secret_env {
        cmd.arg("-e").arg(format!("{k}={v}"));
    }
    cmd.arg(&prepared.program).args(&prepared.args);
    let out = cmd.output().context("执行 tmux new-session 失败")?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        bail!("tmux 启动失败：{}", err.trim());
    }
    Ok(())
}
