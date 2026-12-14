use crate::mailbox::{send_mail, MailKind};
use crate::paths::{atomic_write_private, AppPaths};
use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HandoffStatus {
    Created,
    Dispatched,
    Accepted,
    Completed,
    Failed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandoffPacket {
    pub id: String,
    pub status: HandoffStatus,
    pub from_profile: Option<String>,
    pub from_agent: Option<String>,
    pub to_profile: String,
    pub to_agent: String,
    pub workdir: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_branch: Option<String>,
    pub reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_path: Option<String>,
    pub brief_path: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub launch_info: Option<String>,
}

#[derive(Debug, Default, Clone)]
pub struct TranscriptDigest {
    pub last_user_prompt: Option<String>,
    pub last_assistant_note: Option<String>,
    pub quota_notice: Option<String>,
}

#[derive(Debug, Default, Clone)]
pub struct GitSnapshot {
    pub branch: Option<String>,
    pub status_short: String,
    pub diff_stat: String,
}

pub fn collect_git_snapshot(dir: &Path) -> GitSnapshot {
    let run = |args: &[&str]| -> Option<String> {
        let out = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(args)
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        Some(String::from_utf8_lossy(&out.stdout).trim().to_string())
    };
    let branch = run(&["rev-parse", "--abbrev-ref", "HEAD"]);
    if branch.is_none() {
        return GitSnapshot::default();
    }
    let status_short = run(&["status", "--short"])
        .unwrap_or_default()
        .lines()
        .take(30)
        .collect::<Vec<_>>()
        .join("\n");
    let diff_stat = run(&["diff", "--stat"])
        .unwrap_or_default()
        .lines()
        .take(25)
        .collect::<Vec<_>>()
        .join("\n");
    GitSnapshot {
        branch,
        status_short,
        diff_stat,
    }
}

/// Reads the last `max_bytes` of a file and returns UTF-8 lines cleanly.
pub fn read_tail_lines(path: &Path, max_bytes: u64) -> Result<Vec<String>> {
    let mut file = fs::File::open(path)
        .with_context(|| format!("failed to open transcript {}", path.display()))?;
    let len = file.metadata()?.len();
    let start = len.saturating_sub(max_bytes);
    file.seek(SeekFrom::Start(start))?;
    let mut buf = Vec::new();
    file.read_to_end(&mut buf)?;
    let text = String::from_utf8_lossy(&buf);
    let mut lines: Vec<String> = text.lines().map(|l| l.to_string()).collect();
    if start > 0 && !lines.is_empty() {
        lines.remove(0);
    }
    Ok(lines)
}

/// Extracts high-signal progress from a Claude Code JSONL transcript (or generic text log)
/// so the receiving Agent knows the original goal, last completed step, and stop reason.
pub fn digest_transcript(path: &Path) -> TranscriptDigest {
    let Ok(lines) = read_tail_lines(path, 256 * 1024) else {
        return TranscriptDigest::default();
    };
    let mut digest = TranscriptDigest::default();

    if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
        for raw in lines.iter().rev() {
            let Ok(v) = serde_json::from_str::<serde_json::Value>(raw) else {
                continue;
            };
            let ty = v.get("type").and_then(|t| t.as_str()).unwrap_or("");
            if ty == "assistant" {
                let text = extract_jsonl_text(&v);
                if v.get("isApiErrorMessage").and_then(|b| b.as_bool()) == Some(true) {
                    if digest.quota_notice.is_none() && !text.trim().is_empty() {
                        digest.quota_notice = Some(truncate_chars(text.trim(), 200));
                    }
                } else if digest.last_assistant_note.is_none() && !text.trim().is_empty() {
                    digest.last_assistant_note = Some(truncate_chars(text.trim(), 900));
                }
            } else if ty == "system" {
                if v.get("subtype").and_then(|s| s.as_str()) == Some("informational") {
                    if let Some(c) = v.get("content").and_then(|s| s.as_str()) {
                        if digest.quota_notice.is_none() && !c.trim().is_empty() {
                            digest.quota_notice = Some(truncate_chars(c.trim(), 200));
                        }
                    }
                }
            } else if ty == "user" {
                let meta = v.get("isMeta").and_then(|b| b.as_bool()).unwrap_or(false)
                    || v.get("isCompactSummary")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false)
                    || v.get("isVisibleInTranscriptOnly")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(false);
                if !meta && digest.last_user_prompt.is_none() {
                    let text = extract_jsonl_text(&v);
                    if !text.trim().is_empty() {
                        digest.last_user_prompt = Some(truncate_chars(text.trim(), 700));
                    }
                }
            }
            if digest.last_user_prompt.is_some()
                && digest.last_assistant_note.is_some()
                && digest.quota_notice.is_some()
            {
                break;
            }
        }
        return digest;
    }

    // Plain log fallback: grab the last 25 non-empty lines.
    let tail: Vec<&str> = lines
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .rev()
        .take(25)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    if !tail.is_empty() {
        digest.last_assistant_note = Some(truncate_chars(&tail.join("\n"), 1200));
    }
    digest
}

pub fn extract_jsonl_text(v: &serde_json::Value) -> String {
    let content = v
        .get("message")
        .and_then(|m| m.get("content"))
        .or_else(|| v.get("content"));
    match content {
        Some(serde_json::Value::String(s)) => s.clone(),
        Some(serde_json::Value::Array(arr)) => arr
            .iter()
            .filter_map(|item| {
                if item.get("type").and_then(|t| t.as_str()) == Some("text") {
                    item.get("text").and_then(|t| t.as_str())
                } else {
                    None
                }
            })
            .collect::<Vec<_>>()
            .join("\n"),
        _ => String::new(),
    }
}

pub fn truncate_chars(s: &str, max_chars: usize) -> String {
    let count = s.chars().count();
    if count <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars).collect();
        out.push_str("…");
        out
    }
}

pub struct CreateHandoffInput<'a> {
    pub from_profile: Option<String>,
    pub from_agent: Option<String>,
    pub to_profile: String,
    pub to_agent: String,
    pub workdir: &'a Path,
    pub reason: String,
    pub task_summary: Option<String>,
    pub extra_context: Option<String>,
    pub transcript_path: Option<&'a Path>,
    pub notify_target: Option<String>,
}

/// Creates a self-contained Orca-inspired handoff packet (`packet.json` + `brief.md`)
/// and posts a matching `handoff` message to the local mailbox.
pub fn create_handoff(paths: &AppPaths, input: CreateHandoffInput<'_>) -> Result<HandoffPacket> {
    let now = Utc::now();
    let short = &uuid::Uuid::new_v4().simple().to_string()[..10];
    let id = format!("ho_{short}");
    let dir = paths.handoffs_dir().join(&id);
    crate::paths::ensure_private_dir(&dir)?;

    let git = collect_git_snapshot(input.workdir);
    let digest = input
        .transcript_path
        .map(digest_transcript)
        .unwrap_or_default();

    let brief_path = dir.join("brief.md");
    let brief_md = render_brief(&id, &input, &git, &digest);
    atomic_write_private(&brief_path, brief_md.as_bytes())?;

    let packet = HandoffPacket {
        id: id.clone(),
        status: HandoffStatus::Created,
        from_profile: input.from_profile.clone(),
        from_agent: input.from_agent.clone(),
        to_profile: input.to_profile.clone(),
        to_agent: input.to_agent.clone(),
        workdir: input.workdir.to_string_lossy().to_string(),
        git_branch: git.branch,
        reason: input.reason.clone(),
        transcript_path: input
            .transcript_path
            .map(|p| p.to_string_lossy().to_string()),
        brief_path: brief_path.to_string_lossy().to_string(),
        created_at: now,
        updated_at: now,
        summary: None,
        launch_info: None,
    };
    save_packet(paths, &packet)?;

    let sender = input
        .from_profile
        .clone()
        .unwrap_or_else(|| "lilt-relay".to_string());
    let _ = send_mail(
        paths,
        MailKind::Handoff,
        sender.clone(),
        input.to_profile.clone(),
        format!("跨 Agent 交接：{id}（{}）", input.reason),
        format!(
            "请接手目录 `{}` 中的未完成任务。\n完整交接单：`{}`\n接手后可运行：`lilt handoff accept {id}`\n完成后运行：`lilt handoff done {id} --summary \"<结果摘要>\"`",
            input.workdir.display(),
            brief_path.display()
        ),
        Some(id.clone()),
        None,
    );

    if let Some(target) = input.notify_target {
        if !target.is_empty() && target != input.to_profile {
            let _ = send_mail(
                paths,
                MailKind::Status,
                sender,
                target,
                format!("已触发跨 Agent 交接：{id}"),
                format!(
                    "从 `{}` 交接至 `{}`（{}）。\n目录：`{}`\n交接单：`{}`",
                    input.from_profile.as_deref().unwrap_or("unknown"),
                    input.to_profile,
                    input.reason,
                    input.workdir.display(),
                    brief_path.display()
                ),
                Some(id.clone()),
                None,
            );
        }
    }

    Ok(packet)
}

fn render_brief(
    id: &str,
    input: &CreateHandoffInput<'_>,
    git: &GitSnapshot,
    digest: &TranscriptDigest,
) -> String {
    let mut md = String::new();
    md.push_str(&format!("# 跨 Agent 交接单（{id}）\n\n"));
    md.push_str(&format!(
        "- **交接原因**：{}\n",
        input.reason
    ));
    md.push_str(&format!(
        "- **交接链路**：`{}` → `{}`（Agent: `{}`）\n",
        input.from_profile.as_deref().unwrap_or("手动/外部"),
        input.to_profile,
        input.to_agent
    ));
    md.push_str(&format!("- **工作目录**：`{}`\n", input.workdir.display()));
    if let Some(branch) = &git.branch {
        md.push_str(&format!("- **Git 分支**：`{branch}`\n"));
    }
    if let Some(tp) = input.transcript_path {
        md.push_str(&format!("- **原会话记录**：`{}`\n", tp.display()));
    }

    md.push_str("\n## 任务目标与断点\n\n");
    if let Some(task) = &input.task_summary {
        md.push_str(task.trim());
        md.push_str("\n\n");
    } else if let Some(u) = &digest.last_user_prompt {
        md.push_str("### 原用户指令摘录\n\n");
        md.push_str(u);
        md.push_str("\n\n");
    } else {
        md.push_str("（未提供显式任务摘要，请结合下方 Git 改动与原会话记录续做。）\n\n");
    }

    if let Some(note) = &digest.last_assistant_note {
        md.push_str("### 上一任 Agent 最近进展\n\n");
        md.push_str(note);
        md.push_str("\n\n");
    }

    if let Some(notice) = &digest.quota_notice {
        md.push_str("### 中断信号\n\n```\n");
        md.push_str(notice);
        md.push_str("\n```\n\n");
    }

    if let Some(extra) = &input.extra_context {
        if !extra.trim().is_empty() {
            md.push_str("### 附加现场输出\n\n```\n");
            md.push_str(extra.trim());
            md.push_str("\n```\n\n");
        }
    }

    if !git.status_short.is_empty() || !git.diff_stat.is_empty() {
        md.push_str("## 当前工作区 Git 现场\n\n");
        if !git.status_short.is_empty() {
            md.push_str("### `git status --short`\n```\n");
            md.push_str(&git.status_short);
            md.push_str("\n```\n\n");
        }
        if !git.diff_stat.is_empty() {
            md.push_str("### `git diff --stat`\n```\n");
            md.push_str(&git.diff_stat);
            md.push_str("\n```\n\n");
        }
    }

    md.push_str("## 接棒执行规范\n\n");
    md.push_str("1. 直接从断点往下推进，先检查已有文件改动，**不要重做已经完成且验证通过的部分**。\n");
    md.push_str(&format!(
        "2. 接手后可运行 `lilt handoff accept {id}` 登记状态；遇到阻塞可用 `lilt mail send --to coordinator --kind question --subject \"阻塞\" --body \"...\"` 协作。\n"
    ));
    md.push_str(&format!(
        "3. 全部完成后运行 `lilt handoff done {id} --summary \"<一句话总结改动与验证结果>\"`。\n"
    ));
    md
}

pub fn build_handoff_prompt(packet: &HandoffPacket) -> String {
    format!(
        "这是一次跨 Agent 自动交接（交接单 {}）。请先阅读完整交接单文件 `{}`，然后直接在 `{}` 从断点继续完成未完任务；已经完成的部分不要重做。完成后运行 `lilt handoff done {} --summary \"<结果摘要>\"`。",
        packet.id, packet.brief_path, packet.workdir, packet.id
    )
}

pub fn save_packet(paths: &AppPaths, packet: &HandoffPacket) -> Result<()> {
    let path = paths
        .handoffs_dir()
        .join(&packet.id)
        .join("packet.json");
    let bytes = serde_json::to_vec_pretty(packet)?;
    atomic_write_private(&path, &bytes)
}

pub fn load_packet(paths: &AppPaths, id: &str) -> Result<HandoffPacket> {
    let path = paths.handoffs_dir().join(id).join("packet.json");
    if !path.exists() {
        bail!("未找到交接单「{id}」。");
    }
    let raw = fs::read_to_string(&path)?;
    let packet: HandoffPacket = serde_json::from_str(&raw)?;
    Ok(packet)
}

pub fn list_packets(paths: &AppPaths, limit: usize) -> Result<Vec<HandoffPacket>> {
    let dir = paths.handoffs_dir();
    if !dir.exists() {
        return Ok(Vec::new());
    }
    let mut packets = Vec::new();
    for entry in fs::read_dir(&dir)? {
        let entry = entry?;
        let pf = entry.path().join("packet.json");
        if pf.is_file() {
            if let Ok(raw) = fs::read_to_string(&pf) {
                if let Ok(p) = serde_json::from_str::<HandoffPacket>(&raw) {
                    packets.push(p);
                }
            }
        }
    }
    packets.sort_by_key(|p| p.created_at);
    if limit > 0 && packets.len() > limit {
        let drop_n = packets.len() - limit;
        packets.drain(0..drop_n);
    }
    Ok(packets)
}

pub fn update_status(
    paths: &AppPaths,
    id: &str,
    status: HandoffStatus,
    summary: Option<String>,
    launch_info: Option<String>,
) -> Result<HandoffPacket> {
    let mut packet = load_packet(paths, id)?;
    packet.status = status.clone();
    packet.updated_at = Utc::now();
    if summary.is_some() {
        packet.summary = summary.clone();
    }
    if launch_info.is_some() {
        packet.launch_info = launch_info;
    }
    save_packet(paths, &packet)?;

    if status == HandoffStatus::Completed {
        let _ = send_mail(
            paths,
            MailKind::Done,
            packet.to_profile.clone(),
            "coordinator".to_string(),
            format!("交接任务已完成：{}", packet.id),
            summary.unwrap_or_else(|| "已完成交接任务。".to_string()),
            Some(packet.id.clone()),
            None,
        );
    }
    Ok(packet)
}

/// Finds the newest Claude Code JSONL transcript for a given working directory.
pub fn find_latest_claude_transcript(workdir: &Path) -> Option<PathBuf> {
    let home = dirs::home_dir()?;
    let encoded: String = workdir
        .to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    let project_dir = home.join(".claude/projects").join(encoded);
    if !project_dir.is_dir() {
        return None;
    }
    let mut best: Option<(std::time::SystemTime, PathBuf)> = None;
    for entry in fs::read_dir(project_dir).ok()? {
        let entry = entry.ok()?;
        let p = entry.path();
        if p.extension().and_then(|e| e.to_str()) != Some("jsonl") {
            continue;
        }
        let mtime = entry.metadata().ok()?.modified().ok()?;
        if best.as_ref().map(|(t, _)| mtime > *t).unwrap_or(true) {
            best = Some((mtime, p));
        }
    }
    best.map(|(_, p)| p)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn handoff_extracts_claude_jsonl_and_writes_brief() {
        let tmp = std::env::temp_dir().join(format!("lilt-ho-test-{}", uuid::Uuid::new_v4()));
        let paths = AppPaths {
            config_dir: tmp.join("cfg"),
            state_dir: tmp.join("state"),
        };
        paths.ensure_dirs().unwrap();

        let jsonl = tmp.join("session.jsonl");
        let sample = [
            r#"{"type":"user","message":{"role":"user","content":"重构路由器单测"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"已完成前两个模块，正在补第三个测试。"}]}}"#,
            r#"{"type":"assistant","isApiErrorMessage":true,"message":{"content":[{"type":"text","text":"You've hit your 5-hour limit · resets 2:40pm"}]}}"#,
        ]
        .join("\n");
        fs::write(&jsonl, sample).unwrap();

        let packet = create_handoff(
            &paths,
            CreateHandoffInput {
                from_profile: Some("claude-default".into()),
                from_agent: Some("claude".into()),
                to_profile: "omy-gemini".into(),
                to_agent: "omy".into(),
                workdir: &tmp,
                reason: "Claude 5小时额度耗尽".into(),
                task_summary: None,
                extra_context: None,
                transcript_path: Some(&jsonl),
                notify_target: Some("coordinator".into()),
            },
        )
        .unwrap();

        let brief = fs::read_to_string(&packet.brief_path).unwrap();
        assert!(brief.contains("重构路由器单测"));
        assert!(brief.contains("正在补第三个测试"));
        assert!(brief.contains("You've hit your 5-hour limit"));

        let done = update_status(
            &paths,
            &packet.id,
            HandoffStatus::Completed,
            Some("已补完单测并通过".into()),
            None,
        )
        .unwrap();
        assert_eq!(done.status, HandoffStatus::Completed);

        let _ = fs::remove_dir_all(&tmp);
    }
}
