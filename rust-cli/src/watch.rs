use crate::config::Config;
use crate::handoff::{create_handoff, extract_jsonl_text, read_tail_lines, CreateHandoffInput};
use crate::lilt_bridge;
use crate::paths::{atomic_write_private, AppPaths};
use crate::router::{detect_quota_hit, select_next_profile};
use crate::runner::{dispatch_handoff, LaunchMode};
use crate::secrets::SecretStore;
use crate::state::{RelayEvent, RuntimeState};
use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

const LOOKBACK_SECS: u64 = 72 * 3600;

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct WatchState {
    #[serde(default)]
    pub handled: BTreeMap<String, HandledHit>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandledHit {
    pub handoff_id: String,
    pub to_profile: String,
    pub at: DateTime<Utc>,
}

impl WatchState {
    pub fn load(paths: &AppPaths) -> Result<Self> {
        let f = paths.watch_state_file();
        if !f.exists() {
            return Ok(Self::default());
        }
        let raw = fs::read_to_string(&f)?;
        Ok(serde_json::from_str(&raw).unwrap_or_default())
    }

    pub fn save(&self, paths: &AppPaths) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(self)?;
        atomic_write_private(&paths.watch_state_file(), &bytes)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedHit {
    pub signature: String,
    pub agent: String,
    pub workdir: String,
    pub transcript_path: String,
    pub notice: String,
    pub notice_ts: String,
    pub already_handled: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WatchActionResult {
    pub signature: String,
    pub workdir: String,
    pub action: String,
    pub detail: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handoff_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub to_profile: Option<String>,
}

/// Scans recent Claude Code transcripts (overridable via `LILT_CLAUDE_PROJECTS`)
/// to find sessions whose very last meaningful event is a quota/rate-limit hit.
pub fn scan_quota_hits(
    config: &Config,
    watch_state: &WatchState,
    filter_dir: Option<&Path>,
) -> Result<Vec<DetectedHit>> {
    let projects_root = match std::env::var("LILT_CLAUDE_PROJECTS") {
        Ok(val) if !val.trim().is_empty() => PathBuf::from(val),
        _ => dirs::home_dir()
            .context("unable to resolve home directory")?
            .join(".claude/projects"),
    };

    if !projects_root.is_dir() {
        return Ok(Vec::new());
    }

    let claude_adapter = config.agents.get("claude");
    let now_sys = SystemTime::now();
    let filter_canon = filter_dir.map(|d| fs::canonicalize(d).unwrap_or_else(|_| d.to_path_buf()));
    let mut hits = Vec::new();

    for proj_entry in fs::read_dir(&projects_root)? {
        let proj_entry = proj_entry?;
        let proj_path = proj_entry.path();
        if !proj_path.is_dir() {
            continue;
        }
        let Ok(files) = fs::read_dir(&proj_path) else {
            continue;
        };
        for fentry in files.flatten() {
            let path = fentry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("jsonl") || !path.is_file() {
                continue;
            }
            let Ok(meta) = fentry.metadata() else {
                continue;
            };
            if let Ok(mtime) = meta.modified() {
                if let Ok(age) = now_sys.duration_since(mtime) {
                    if age.as_secs() > LOOKBACK_SECS {
                        continue;
                    }
                }
            }
            let Ok(lines) = read_tail_lines(&path, 256 * 1024) else {
                continue;
            };
            let Some((notice, notice_ts, cwd)) = inspect_claude_tail(&lines, claude_adapter) else {
                continue;
            };

            let workdir = cwd.unwrap_or_else(|| decode_project_dir_fallback(&proj_path));
            if let Some(ref fdir) = filter_canon {
                let wcanon = fs::canonicalize(&workdir).unwrap_or_else(|_| PathBuf::from(&workdir));
                if wcanon != *fdir && !wcanon.starts_with(fdir) {
                    continue;
                }
            }

            let sig = format!("{}|{}", path.display(), notice_ts);
            let already_handled = watch_state.handled.contains_key(&sig);
            hits.push(DetectedHit {
                signature: sig,
                agent: "claude".to_string(),
                workdir,
                transcript_path: path.to_string_lossy().to_string(),
                notice,
                notice_ts,
                already_handled,
            });
        }
    }

    hits.sort_by(|a, b| a.notice_ts.cmp(&b.notice_ts));
    Ok(hits)
}

/// Checks if the very end of a Claude JSONL transcript is a quota limit notice (matching `jieli.py`'s rule).
fn inspect_claude_tail(
    lines: &[String],
    adapter: Option<&crate::config::AgentAdapter>,
) -> Option<(String, String, Option<String>)> {
    let mut found_notice: Option<(String, String)> = None;
    let mut found_cwd: Option<String> = None;

    for raw in lines.iter().rev() {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(raw) else {
            continue;
        };
        if found_cwd.is_none() {
            if let Some(c) = v.get("cwd").and_then(|s| s.as_str()) {
                if !c.trim().is_empty() {
                    found_cwd = Some(c.to_string());
                }
            }
        }
        let ty = v.get("type").and_then(|t| t.as_str()).unwrap_or("");
        match ty {
            "assistant" => {
                if v.get("isApiErrorMessage").and_then(|b| b.as_bool()) == Some(true) {
                    let txt = extract_jsonl_text(&v);
                    if is_quota_line(&txt, adapter) {
                        if found_notice.is_none() {
                            let ts = v
                                .get("timestamp")
                                .and_then(|s| s.as_str())
                                .unwrap_or("unknown")
                                .to_string();
                            found_notice = Some((txt.trim().to_string(), ts));
                        }
                        continue;
                    }
                }
                break;
            }
            "system" => {
                if v.get("subtype").and_then(|s| s.as_str()) == Some("informational") {
                    let txt = v.get("content").and_then(|s| s.as_str()).unwrap_or("");
                    if is_quota_line(txt, adapter) && found_notice.is_none() {
                        let ts = v
                            .get("timestamp")
                            .and_then(|s| s.as_str())
                            .unwrap_or("unknown")
                            .to_string();
                        found_notice = Some((txt.trim().to_string(), ts));
                    }
                }
                continue;
            }
            "user" => {
                let meta = v.get("isMeta").and_then(|b| b.as_bool()).unwrap_or(false)
                    || v.get("isCompactSummary")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false)
                    || v.get("isVisibleInTranscriptOnly")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false);
                if meta {
                    continue;
                }
                break;
            }
            _ => continue,
        }
    }

    found_notice.map(|(n, ts)| (n, ts, found_cwd))
}

fn is_quota_line(text: &str, adapter: Option<&crate::config::AgentAdapter>) -> bool {
    if let Some(ad) = adapter {
        if detect_quota_hit(text, ad).is_some() {
            return true;
        }
    }
    let lower = text.to_lowercase();
    lower.contains("hit your") && lower.contains("limit")
        || lower.contains("usage limit reached")
        || lower.contains("automatic continue stopped")
}

fn decode_project_dir_fallback(proj_path: &Path) -> String {
    let name = proj_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(".");
    if let Some(rest) = name.strip_prefix('-') {
        format!("/{}", rest.replace('-', "/"))
    } else {
        name.to_string()
    }
}

/// Runs one watcher pass: detects quota-hit sessions and hands them off to the next routed Agent.
pub fn run_tick(
    paths: &AppPaths,
    config: &Config,
    secrets: &SecretStore,
    state: &mut RuntimeState,
    mode: LaunchMode,
    dry_run: bool,
    force_cross_agent: bool,
    filter_dir: Option<&Path>,
    notify_to: Option<String>,
) -> Result<Vec<WatchActionResult>> {
    let mut watch_state = WatchState::load(paths)?;
    let hits = scan_quota_hits(config, &watch_state, filter_dir)?;
    let lilt_pool = lilt_bridge::claude_pool_summary();
    let now = Utc::now();
    let mut results = Vec::new();

    for hit in hits {
        if hit.already_handled {
            results.push(WatchActionResult {
                signature: hit.signature,
                workdir: hit.workdir,
                action: "skipped".to_string(),
                detail: "该次限额中断已处理过交接".to_string(),
                handoff_id: None,
                to_profile: None,
            });
            continue;
        }

        // If macOS Lilt.app is connected and still has Claude spares with quota, let Lilt handle same-Agent relay first.
        if hit.agent == "claude"
            && !force_cross_agent
            && lilt_pool.connected
            && (lilt_pool.active_has_room == Some(true) || lilt_pool.spares_with_room > 0)
        {
            results.push(WatchActionResult {
                signature: hit.signature,
                workdir: hit.workdir,
                action: "wait_same_agent".to_string(),
                detail: format!(
                    "Lilt.app 同池仍有余量（{}），暂不跨 Agent 切换；如需强制跨 Agent 请加 --force-cross-agent",
                    lilt_pool.note
                ),
                handoff_id: None,
                to_profile: None,
            });
            continue;
        }

        let workdir = Path::new(&hit.workdir);
        if !workdir.is_dir() {
            results.push(WatchActionResult {
                signature: hit.signature,
                workdir: hit.workdir,
                action: "skipped".to_string(),
                detail: "原工作目录已不存在，跳过自动交接".to_string(),
                handoff_id: None,
                to_profile: None,
            });
            continue;
        }

        let route_name = config.resolve_route_name(None, Some(workdir));
        // Exclude profiles belonging to the exhausted agent so we truly hand off to another Agent.
        let mut exclude = BTreeSet::new();
        for (pid, p) in &config.profiles {
            if p.agent == hit.agent {
                exclude.insert(pid.clone());
            }
        }

        let decision = select_next_profile(
            config,
            secrets,
            state,
            &route_name,
            &exclude,
            !dry_run,
            Some(&lilt_pool),
            now,
        )?;

        let Some(target_pid) = decision.selected else {
            let reasons: Vec<String> = decision
                .checks
                .iter()
                .map(|c| format!("{}:{}", c.profile_id, c.reason))
                .collect();
            results.push(WatchActionResult {
                signature: hit.signature,
                workdir: hit.workdir,
                action: "no_candidate".to_string(),
                detail: format!("路由「{route_name}」无可用跨 Agent 候选（{}）", reasons.join("；")),
                handoff_id: None,
                to_profile: None,
            });
            continue;
        };

        let target_profile = &config.profiles[&target_pid];
        if dry_run {
            results.push(WatchActionResult {
                signature: hit.signature,
                workdir: hit.workdir,
                action: "dry_run".to_string(),
                detail: format!(
                    "【演练】将按路由「{}」交接给 {} ({})",
                    route_name, target_profile.label, target_profile.agent
                ),
                handoff_id: None,
                to_profile: Some(target_pid),
            });
            continue;
        }

        let notify = notify_to
            .clone()
            .or_else(|| config.defaults.notify_target.clone());
        let packet = create_handoff(
            paths,
            CreateHandoffInput {
                from_profile: Some(format!("{}-exhausted", hit.agent)),
                from_agent: Some(hit.agent.clone()),
                to_profile: target_pid.clone(),
                to_agent: target_profile.agent.clone(),
                workdir,
                reason: format!("哨兵检测到 {} 限额中断：{}", hit.agent, hit.notice),
                task_summary: None,
                extra_context: None,
                transcript_path: Some(Path::new(&hit.transcript_path)),
                notify_target: notify,
            },
        )?;

        let dispatch = dispatch_handoff(paths, config, secrets, &packet, mode.clone(), true)?;

        watch_state.handled.insert(
            hit.signature.clone(),
            HandledHit {
                handoff_id: packet.id.clone(),
                to_profile: target_pid.clone(),
                at: now,
            },
        );
        watch_state.save(paths)?;

        state.record_event(RelayEvent {
            at: now,
            kind: "watch_handoff".to_string(),
            from_profile: Some(hit.agent.clone()),
            to_profile: target_pid.clone(),
            handoff_id: Some(packet.id.clone()),
            reason: hit.notice.clone(),
        });
        state.save(paths)?;

        append_watch_log(
            paths,
            &format!(
                "handoff={} from={} to={} dir={} mode={} detail={}",
                packet.id, hit.agent, target_pid, hit.workdir, dispatch.mode_used, dispatch.detail
            ),
        );

        results.push(WatchActionResult {
            signature: hit.signature,
            workdir: hit.workdir,
            action: "handed_off".to_string(),
            detail: dispatch.detail,
            handoff_id: Some(packet.id),
            to_profile: Some(target_pid),
        });
    }

    Ok(results)
}

fn append_watch_log(paths: &AppPaths, line: &str) {
    let log_path = paths.watch_log_file();
    if let Ok(meta) = fs::metadata(&log_path) {
        if meta.len() > 1_000_000 {
            let rotated = log_path.with_extension("log.1");
            let _ = fs::rename(&log_path, rotated);
        }
    }
    if let Ok(mut f) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
    {
        let _ = writeln!(f, "{} {}", Utc::now().to_rfc3339(), line);
    }
}

/// Installs a zero-AI-cost OS background service (`launchd` on macOS, `systemd --user` on Linux).
pub fn install_service(interval_secs: u64, mode: &str) -> Result<String> {
    let exe = std::env::current_exe().context("cannot determine current lilt executable path")?;
    let interval = interval_secs.max(30);

    #[cfg(target_os = "macos")]
    {
        let label = "local.lilt.watch";
        let agents_dir = dirs::home_dir()
            .context("no home dir")?
            .join("Library/LaunchAgents");
        fs::create_dir_all(&agents_dir)?;
        let plist_path = agents_dir.join(format!("{label}.plist"));
        let log_out = dirs::home_dir()
            .context("no home dir")?
            .join("Library/Logs/lilt-watch.log");
        let path_env = std::env::var("PATH").unwrap_or_else(|_| "/usr/local/bin:/usr/bin:/bin".into());

        let plist = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>{exe}</string>
    <string>watch</string>
    <string>tick</string>
    <string>--mode</string>
    <string>{mode}</string>
  </array>
  <key>StartInterval</key><integer>{interval}</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>{path_env}</string>
  </dict>
  <key>StandardOutPath</key><string>{log}</string>
  <key>StandardErrorPath</key><string>{log}</string>
</dict>
</plist>
"#,
            exe = exe.display(),
            log = log_out.display(),
        );
        atomic_write_private(&plist_path, plist.as_bytes())?;

        let uid = current_uid();
        let _ = std::process::Command::new("launchctl")
            .args(["bootout", &format!("gui/{uid}/{label}")])
            .output();
        let out = std::process::Command::new("launchctl")
            .args(["bootstrap", &format!("gui/{uid}"), &plist_path.to_string_lossy()])
            .output()
            .context("failed to run launchctl bootstrap")?;
        if !out.status.success() {
            bail!(
                "安装 launchd 任务失败：{}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
        Ok(format!(
            "已安装 macOS 定时哨兵（{}），每 {} 秒巡检一次，日志：{}",
            plist_path.display(),
            interval,
            log_out.display()
        ))
    }

    #[cfg(target_os = "linux")]
    {
        let unit_dir = dirs::config_dir()
            .or_else(|| dirs::home_dir().map(|h| h.join(".config")))
            .context("no config dir")?
            .join("systemd/user");
        fs::create_dir_all(&unit_dir)?;
        let service = format!(
            "[Unit]\nDescription=Lilt cross-Agent quota relay watch\n\n[Service]\nType=oneshot\nExecStart={} watch tick --mode {}\n",
            exe.display(),
            mode
        );
        let timer = format!(
            "[Unit]\nDescription=Run Lilt watch every {}s\n\n[Timer]\nOnBootSec=30s\nOnUnitActiveSec={}s\n\n[Install]\nWantedBy=timers.target\n",
            interval, interval
        );
        fs::write(unit_dir.join("lilt-watch.service"), service)?;
        fs::write(unit_dir.join("lilt-watch.timer"), timer)?;
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .output();
        let out = std::process::Command::new("systemctl")
            .args(["--user", "enable", "--now", "lilt-watch.timer"])
            .output()
            .context("failed to run systemctl --user")?;
        if !out.status.success() {
            bail!(
                "启用 systemd --user 定时器失败：{}（可直接前台运行 `lilt watch daemon --interval {}`）",
                String::from_utf8_lossy(&out.stderr).trim(),
                interval
            );
        }
        Ok(format!("已启用 systemd --user 定时哨兵（每 {} 秒巡检一次）。", interval))
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        Ok(format!(
            "当前系统请使用系统计划任务或前台运行：`{} watch daemon --interval {} --mode {}`",
            exe.display(),
            interval,
            mode
        ))
    }
}

pub fn uninstall_service() -> Result<String> {
    #[cfg(target_os = "macos")]
    {
        let label = "local.lilt.watch";
        let uid = current_uid();
        let _ = std::process::Command::new("launchctl")
            .args(["bootout", &format!("gui/{uid}/{label}")])
            .output();
        let plist_path = dirs::home_dir()
            .context("no home dir")?
            .join("Library/LaunchAgents")
            .join(format!("{label}.plist"));
        if plist_path.exists() {
            fs::remove_file(&plist_path)?;
        }
        Ok("已卸载 macOS 定时哨兵（local.lilt.watch）。".to_string())
    }

    #[cfg(target_os = "linux")]
    {
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "disable", "--now", "lilt-watch.timer"])
            .output();
        let unit_dir = dirs::config_dir()
            .or_else(|| dirs::home_dir().map(|h| h.join(".config")))
            .context("no config dir")?
            .join("systemd/user");
        let _ = fs::remove_file(unit_dir.join("lilt-watch.timer"));
        let _ = fs::remove_file(unit_dir.join("lilt-watch.service"));
        let _ = std::process::Command::new("systemctl")
            .args(["--user", "daemon-reload"])
            .output();
        Ok("已卸载 systemd --user 定时哨兵。".to_string())
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        Ok("当前系统无内置后台服务记录。".to_string())
    }
}

#[cfg(target_os = "macos")]
fn current_uid() -> String {
    std::process::Command::new("id")
        .arg("-u")
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "501".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inspect_claude_tail_detects_limit_and_ignores_resumed_session() {
        let cfg = Config::default();
        let ad = cfg.agents.get("claude");
        let hit_lines = vec![
            r#"{"type":"user","cwd":"/tmp/work","message":{"role":"user","content":"写单测"}}"#.into(),
            r#"{"type":"assistant","cwd":"/tmp/work","isApiErrorMessage":true,"timestamp":"2026-11-30T01:00:00Z","message":{"content":[{"type":"text","text":"You've hit your 5-hour limit · resets 2:40pm"}]}}"#.into(),
        ];
        let found = inspect_claude_tail(&hit_lines, ad);
        assert!(found.is_some());
        let (notice, ts, cwd) = found.unwrap();
        assert!(notice.contains("5-hour limit"));
        assert_eq!(ts, "2026-11-30T01:00:00Z");
        assert_eq!(cwd.as_deref(), Some("/tmp/work"));

        let mut resumed = hit_lines;
        resumed.push(
            r#"{"type":"user","cwd":"/tmp/work","message":{"role":"user","content":"继续"}}"#.into(),
        );
        assert!(inspect_claude_tail(&resumed, ad).is_none());
    }
}
