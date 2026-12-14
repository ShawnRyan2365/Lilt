use crate::paths::{atomic_write_private, AppPaths};
use anyhow::{bail, Context, Result};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::PathBuf;

/// Message semantics inspired by Orca's orchestration mailbox, implemented as zero-daemon atomic files.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MailKind {
    Handoff,
    Dispatch,
    Question,
    Status,
    Reply,
    Done,
    Escalation,
}

impl std::str::FromStr for MailKind {
    type Err = anyhow::Error;
    fn from_str(s: &str) -> Result<Self> {
        match s.trim().to_lowercase().as_str() {
            "handoff" => Ok(Self::Handoff),
            "dispatch" => Ok(Self::Dispatch),
            "question" => Ok(Self::Question),
            "status" => Ok(Self::Status),
            "reply" => Ok(Self::Reply),
            "done" => Ok(Self::Done),
            "escalation" => Ok(Self::Escalation),
            other => bail!(
                "不支持的消息类型「{other}」，可选：handoff, dispatch, question, status, reply, done, escalation"
            ),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailMessage {
    pub id: String,
    pub kind: MailKind,
    pub from: String,
    pub to: String,
    pub subject: String,
    pub body: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to: Option<String>,
    pub created_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_at: Option<DateTime<Utc>>,
}

pub fn send_mail(
    paths: &AppPaths,
    kind: MailKind,
    from: String,
    to: String,
    subject: String,
    body: String,
    handoff_id: Option<String>,
    reply_to: Option<String>,
) -> Result<MailMessage> {
    let now = Utc::now();
    let short_id = &uuid::Uuid::new_v4().simple().to_string()[..12];
    let msg = MailMessage {
        id: format!("msg_{short_id}"),
        kind,
        from,
        to,
        subject,
        body,
        handoff_id,
        reply_to,
        created_at: now,
        read_at: None,
    };
    let file_name = format!("{}-{}.json", now.timestamp_millis(), msg.id);
    let path = paths.mailbox_messages_dir().join(file_name);
    let bytes = serde_json::to_vec_pretty(&msg)?;
    atomic_write_private(&path, &bytes)?;
    Ok(msg)
}

fn load_all_with_paths(paths: &AppPaths) -> Result<Vec<(PathBuf, MailMessage)>> {
    let dir = paths.mailbox_messages_dir();
    if !dir.exists() {
        return Ok(Vec::new());
    }
    let mut items = Vec::new();
    for entry in fs::read_dir(&dir).with_context(|| format!("failed to read {}", dir.display()))? {
        let entry = entry?;
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(msg) = serde_json::from_str::<MailMessage>(&raw) {
                items.push((path, msg));
            }
        }
    }
    items.sort_by_key(|(_, m)| m.created_at);
    Ok(items)
}

pub fn list_mail(
    paths: &AppPaths,
    to: Option<&str>,
    unread_only: bool,
    limit: usize,
) -> Result<Vec<MailMessage>> {
    let items = load_all_with_paths(paths)?;
    let mut filtered: Vec<MailMessage> = items
        .into_iter()
        .map(|(_, m)| m)
        .filter(|m| {
            if unread_only && m.read_at.is_some() {
                return false;
            }
            if let Some(target) = to {
                return m.to == target || m.to == "*" || m.to == "all";
            }
            true
        })
        .collect();
    if limit > 0 && filtered.len() > limit {
        let drop_n = filtered.len() - limit;
        filtered.drain(0..drop_n);
    }
    Ok(filtered)
}

pub fn check_mail(paths: &AppPaths, to: Option<&str>, peek: bool) -> Result<Vec<MailMessage>> {
    let now = Utc::now();
    let items = load_all_with_paths(paths)?;
    let mut out = Vec::new();
    for (path, mut msg) in items {
        if msg.read_at.is_some() {
            continue;
        }
        if let Some(target) = to {
            if msg.to != target && msg.to != "*" && msg.to != "all" {
                continue;
            }
        }
        if !peek {
            msg.read_at = Some(now);
            let bytes = serde_json::to_vec_pretty(&msg)?;
            atomic_write_private(&path, &bytes)?;
        }
        out.push(msg);
    }
    Ok(out)
}

pub fn reply_mail(
    paths: &AppPaths,
    msg_id: &str,
    from: String,
    body: String,
) -> Result<MailMessage> {
    let items = load_all_with_paths(paths)?;
    let Some((_, orig)) = items.into_iter().find(|(_, m)| m.id == msg_id) else {
        bail!("未找到消息「{msg_id}」。");
    };
    let subject = if orig.subject.starts_with("Re: ") {
        orig.subject
    } else {
        format!("Re: {}", orig.subject)
    };
    send_mail(
        paths,
        MailKind::Reply,
        from,
        orig.from,
        subject,
        body,
        orig.handoff_id,
        Some(orig.id),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mailbox_send_check_and_reply_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("lilt-mail-test-{}", uuid::Uuid::new_v4()));
        let paths = AppPaths {
            config_dir: tmp.join("cfg"),
            state_dir: tmp.join("state"),
        };
        paths.ensure_dirs().unwrap();

        let sent = send_mail(
            &paths,
            MailKind::Handoff,
            "claude-default".into(),
            "omy-gemini".into(),
            "接棒修复测试".into(),
            "请从断点继续".into(),
            Some("ho_123".into()),
            None,
        )
        .unwrap();

        let peeked = check_mail(&paths, Some("omy-gemini"), true).unwrap();
        assert_eq!(peeked.len(), 1);

        let received = check_mail(&paths, Some("omy-gemini"), false).unwrap();
        assert_eq!(received.len(), 1);
        assert!(received[0].read_at.is_some());

        let again = check_mail(&paths, Some("omy-gemini"), false).unwrap();
        assert!(again.is_empty());

        let rep = reply_mail(&paths, &sent.id, "omy-gemini".into(), "已接手".into()).unwrap();
        assert_eq!(rep.to, "claude-default");
        assert_eq!(rep.reply_to.as_deref(), Some(sent.id.as_str()));

        let _ = fs::remove_dir_all(&tmp);
    }
}
