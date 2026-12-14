use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ControlAccount {
    pub id: String,
    pub label: String,
    pub active: bool,
    pub enabled: bool,
    pub project: bool,
    #[serde(default, rename = "sessionHeld")]
    pub session_held: bool,
    #[serde(default, rename = "sessionSpare")]
    pub session_spare: bool,
    #[serde(default, rename = "fiveHour")]
    pub five_hour: Option<f64>,
    #[serde(default, rename = "sevenDay")]
    pub seven_day: Option<f64>,
    #[serde(default, rename = "noWeeklyLimit")]
    pub no_weekly_limit: bool,
    #[serde(default)]
    pub fable: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ControlSessionSummary {
    pub pool: Vec<String>,
    pub holding: Option<String>,
    pub terminals: i32,
    pub note: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ControlReply {
    pub ok: bool,
    #[serde(default)]
    pub lines: Vec<String>,
    pub accounts: Option<Vec<ControlAccount>>,
    pub sessions: Option<Vec<ControlSessionSummary>>,
    pub bypass: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LiltAppPoolSummary {
    pub connected: bool,
    pub total_accounts: usize,
    pub active_label: Option<String>,
    pub active_has_room: Option<bool>,
    pub spares_with_room: usize,
    pub sessions_count: usize,
    pub note: String,
}

impl LiltAppPoolSummary {
    pub fn unavailable(note: impl Into<String>) -> Self {
        Self {
            connected: false,
            total_accounts: 0,
            active_label: None,
            active_has_room: None,
            spares_with_room: 0,
            sessions_count: 0,
            note: note.into(),
        }
    }

    /// True only when Lilt.app answered and proved both the active login and all relayable spares are exhausted.
    pub fn all_exhausted(&self) -> bool {
        self.connected
            && self.total_accounts > 0
            && self.active_has_room == Some(false)
            && self.spares_with_room == 0
    }
}

/// Checks whether a ControlAccount still has usable quota (>1% threshold matching Lilt's default).
/// Missing quota is treated as unknown (`None`), never assumed plentiful or exhausted.
fn account_has_room(acc: &ControlAccount) -> Option<bool> {
    let fh = acc.five_hour?;
    if fh <= 1.0 {
        return Some(false);
    }
    if acc.no_weekly_limit {
        return Some(true);
    }
    match acc.seven_day {
        Some(sd) if sd <= 1.0 => Some(false),
        Some(_) => Some(true),
        None => None,
    }
}

/// Default macOS control socket path used by Lilt.app.
/// Returns `None` when `LILT_HOME` is set (isolated test mode) or on non-macOS systems.
pub fn control_socket_path() -> Option<PathBuf> {
    if std::env::var("LILT_HOME")
        .ok()
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false)
    {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        dirs::home_dir().map(|h| h.join("Library/Application Support/Lilt/control.sock"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// Queries the running macOS Lilt.app over its local Unix domain socket (`control.sock`).
#[cfg(unix)]
pub fn query_lilt_app_list() -> Option<ControlReply> {
    use std::io::{BufRead, BufReader, Write};
    use std::net::Shutdown;
    use std::os::unix::net::UnixStream;
    use std::time::Duration;

    let path = control_socket_path()?;
    if !path.exists() {
        return None;
    }
    let mut stream = UnixStream::connect(&path).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    stream.write_all(b"{\"action\":\"list\"}\n").ok()?;
    let _ = stream.shutdown(Shutdown::Write);
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    if line.trim().is_empty() {
        return None;
    }
    serde_json::from_str::<ControlReply>(line.trim()).ok()
}

#[cfg(not(unix))]
pub fn query_lilt_app_list() -> Option<ControlReply> {
    None
}

pub fn claude_pool_summary() -> LiltAppPoolSummary {
    let Some(reply) = query_lilt_app_list() else {
        return LiltAppPoolSummary::unavailable("Lilt.app 未连接或当前非 macOS 桌面模式");
    };
    if !reply.ok {
        let msg = reply.lines.join(" ");
        return LiltAppPoolSummary::unavailable(if msg.is_empty() {
            "Lilt.app 返回失败".to_string()
        } else {
            msg
        });
    }
    let accounts = reply.accounts.unwrap_or_default();
    let sessions_count = reply.sessions.as_ref().map(|s| s.len()).unwrap_or(0);
    let active = accounts.iter().find(|a| a.active);
    let active_label = active.map(|a| a.label.clone());
    let active_has_room = active.and_then(account_has_room);
    let spares_with_room = accounts
        .iter()
        .filter(|a| {
            !a.active
                && a.enabled
                && !a.project
                && !a.session_held
                && !a.session_spare
                && account_has_room(a) == Some(true)
        })
        .count();

    let note = match active_has_room {
        Some(true) => format!(
            "默认登录有余量，另有 {} 个可用备用号",
            spares_with_room
        ),
        Some(false) if spares_with_room > 0 => format!(
            "默认登录已达阈值，但 Lilt.app 还有 {} 个备用号可接力",
            spares_with_room
        ),
        Some(false) => "Lilt.app 中默认登录与可用备用号均已耗尽".to_string(),
        None => format!(
            "默认登录额度未知，备用号有 {} 个已知可用",
            spares_with_room
        ),
    };

    LiltAppPoolSummary {
        connected: true,
        total_accounts: accounts.len(),
        active_label,
        active_has_room,
        spares_with_room,
        sessions_count,
        note,
    }
}

/// Locates the installed macOS Lilt.app executable for legacy `lilt 001` / `end` / `bypass` passthrough.
pub fn find_lilt_app_binary() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("LILT_APP_BINARY") {
        let p = PathBuf::from(explicit);
        if p.is_file() {
            return Some(p);
        }
    }
    #[cfg(target_os = "macos")]
    {
        let mut candidates = Vec::new();
        if let Some(home) = dirs::home_dir() {
            candidates.push(home.join("Applications/Lilt.app/Contents/MacOS/Lilt"));
        }
        candidates.push(PathBuf::from("/Applications/Lilt.app/Contents/MacOS/Lilt"));
        for p in candidates {
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

/// Delegates legacy macOS session commands (`lilt 001`, `lilt end`, `lilt bypass`, `lilt _names`)
/// directly to `Lilt.app --lilt-cli ...` so existing macOS workflows stay 100% intact.
pub fn exec_legacy_lilt_app(args: &[String]) -> Result<i32> {
    let Some(bin) = find_lilt_app_binary() else {
        bail!(
            "当前系统未安装 macOS Lilt.app，无法转发旧版独立会话命令；请使用 `lilt status`、`lilt run` 或 `lilt handoff`。"
        );
    };

    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let mut cmd = std::process::Command::new(&bin);
        cmd.arg("--lilt-cli").args(args);
        let err = cmd.exec();
        bail!("调用 {} 失败：{}", bin.display(), err);
    }

    #[cfg(not(unix))]
    {
        let status = std::process::Command::new(&bin)
            .arg("--lilt-cli")
            .args(args)
            .status()?;
        Ok(status.code().unwrap_or(1))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn account_room_respects_threshold_and_unknowns() {
        let mut acc = ControlAccount {
            id: "1".into(),
            label: "fixture-1".into(),
            active: true,
            enabled: true,
            project: false,
            session_held: false,
            session_spare: false,
            five_hour: Some(50.0),
            seven_day: Some(40.0),
            no_weekly_limit: false,
            fable: None,
        };
        assert_eq!(account_has_room(&acc), Some(true));

        acc.five_hour = Some(1.0);
        assert_eq!(account_has_room(&acc), Some(false));

        acc.five_hour = Some(50.0);
        acc.seven_day = None;
        assert_eq!(account_has_room(&acc), None);

        acc.no_weekly_limit = true;
        assert_eq!(account_has_room(&acc), Some(true));
    }
}
