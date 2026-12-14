use crate::config::{AgentAdapter, Config, Profile, ProfileKind};
use crate::lilt_bridge::{self, LiltAppPoolSummary};
use crate::secrets::SecretStore;
use crate::state::RuntimeState;
use anyhow::{bail, Result};
use chrono::{DateTime, Utc};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CandidateCheck {
    pub profile_id: String,
    pub agent: String,
    pub label: String,
    pub available: bool,
    pub reason: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cooldown_until: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RouteDecision {
    pub route_name: String,
    pub selected: Option<String>,
    pub checks: Vec<CandidateCheck>,
}

#[derive(Debug, Clone)]
pub struct PreparedCommand {
    pub program: String,
    pub args: Vec<String>,
    /// Public (non-secret) environment overrides.
    pub public_env: Vec<(String, String)>,
    /// Secret environment overrides (resolved in memory, never logged or serialized).
    pub secret_env: Vec<(String, String)>,
}

impl PreparedCommand {
    /// Human-readable command preview with secrets redacted.
    pub fn display_preview(&self) -> String {
        let mut parts = Vec::new();
        for (k, v) in &self.public_env {
            parts.push(format!("{k}={}", shell_quote(v)));
        }
        for (k, _) in &self.secret_env {
            parts.push(format!("{k}=***"));
        }
        parts.push(shell_quote(&self.program));
        for arg in &self.args {
            parts.push(shell_quote(arg));
        }
        parts.join(" ")
    }
}

pub fn find_in_path(binary: &str) -> Option<PathBuf> {
    let p = Path::new(binary);
    if p.components().count() > 1 {
        return p.is_file().then(|| p.to_path_buf());
    }
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(binary);
        if candidate.is_file() {
            return Some(candidate);
        }
        #[cfg(windows)]
        {
            for ext in ["exe", "cmd", "bat"] {
                let with_ext = dir.join(format!("{binary}.{ext}"));
                if with_ext.is_file() {
                    return Some(with_ext);
                }
            }
        }
    }
    None
}

/// Evaluates all profiles in a route and picks the first available one.
/// Respects disabled flags, missing binaries/secrets, circuit-breaker cooldowns, and Lilt.app pool status.
pub fn select_next_profile(
    config: &Config,
    secrets: &SecretStore,
    state: &RuntimeState,
    route_name: &str,
    exclude: &BTreeSet<String>,
    check_binary: bool,
    lilt_pool: Option<&LiltAppPoolSummary>,
    now: DateTime<Utc>,
) -> Result<RouteDecision> {
    let Some(route) = config.routes.get(route_name) else {
        bail!("未找到路由规则「{route_name}」，可用 `lilt route list` 查看。");
    };

    let mut checks = Vec::new();
    let mut selected = None;

    for pid in &route.profiles {
        if exclude.contains(pid) {
            checks.push(CandidateCheck {
                profile_id: pid.clone(),
                agent: config
                    .profiles
                    .get(pid)
                    .map(|p| p.agent.clone())
                    .unwrap_or_default(),
                label: config
                    .profiles
                    .get(pid)
                    .map(|p| p.label.clone())
                    .unwrap_or_else(|| pid.clone()),
                available: false,
                reason: "已在排除列表中".to_string(),
                cooldown_until: None,
            });
            continue;
        }

        let Some(profile) = config.profiles.get(pid) else {
            checks.push(CandidateCheck {
                profile_id: pid.clone(),
                agent: String::new(),
                label: pid.clone(),
                available: false,
                reason: "配置中不存在该账号档位".to_string(),
                cooldown_until: None,
            });
            continue;
        };

        let check = evaluate_profile(pid, profile, config, secrets, state, check_binary, lilt_pool, now);
        if selected.is_none() && check.available {
            selected = Some(pid.clone());
        }
        checks.push(check);
    }

    Ok(RouteDecision {
        route_name: route_name.to_string(),
        selected,
        checks,
    })
}

pub fn evaluate_profile(
    pid: &str,
    profile: &Profile,
    config: &Config,
    secrets: &SecretStore,
    state: &RuntimeState,
    check_binary: bool,
    lilt_pool: Option<&LiltAppPoolSummary>,
    now: DateTime<Utc>,
) -> CandidateCheck {
    let fail = |reason: String, cooldown_until: Option<DateTime<Utc>>| CandidateCheck {
        profile_id: pid.to_string(),
        agent: profile.agent.clone(),
        label: profile.label.clone(),
        available: false,
        reason,
        cooldown_until,
    };

    if !profile.enabled {
        return fail("已停用".to_string(), None);
    }

    let Some(adapter) = config.agents.get(&profile.agent) else {
        return fail(format!("未找到 Agent 适配器「{}」", profile.agent), None);
    };

    if !adapter.enabled {
        return fail(format!("Agent 适配器「{}」已停用", profile.agent), None);
    }

    if check_binary && find_in_path(&adapter.command).is_none() {
        return fail(format!("PATH 中找不到可执行文件 `{}`", adapter.command), None);
    }

    if let Some(secret_ref) = &profile.secret_ref {
        if secrets.resolve(secret_ref).is_none() {
            return fail(format!("密钥引用「{}」未配置或为空", secret_ref), None);
        }
    }

    if let Some(cd) = state.active_cooldown(pid, now) {
        let secs = (cd.until - now).num_seconds().max(0);
        return fail(
            format!("熔断冷却中（剩余 {} 秒：{}）", secs, cd.reason),
            Some(cd.until),
        );
    }

    if profile.kind == ProfileKind::LiltApp {
        let owned;
        let summary = match lilt_pool {
            Some(s) => s,
            None => {
                owned = lilt_bridge::claude_pool_summary();
                &owned
            }
        };
        if summary.all_exhausted() {
            return fail(summary.note.clone(), None);
        }
    }

    CandidateCheck {
        profile_id: pid.to_string(),
        agent: profile.agent.clone(),
        label: profile.label.clone(),
        available: true,
        reason: "可用".to_string(),
        cooldown_until: None,
    }
}

/// Builds the exact command and environment to launch an Agent CLI directly (no proxy/gateway).
pub fn prepare_command(
    profile: &Profile,
    adapter: &AgentAdapter,
    secrets: &SecretStore,
    dir: &Path,
    prompt: &str,
    prompt_file: Option<&Path>,
    interactive: bool,
) -> Result<PreparedCommand> {
    let template = if interactive && !adapter.interactive_args.is_empty() {
        &adapter.interactive_args
    } else if !adapter.exec_args.is_empty() {
        &adapter.exec_args
    } else {
        &adapter.interactive_args
    };

    let dir_str = dir.to_string_lossy().to_string();
    let prompt_file_str = prompt_file
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    let model_str = profile.model.clone().unwrap_or_default();
    let effort_str = profile.effort.clone().unwrap_or_default();

    let mut args = Vec::new();
    let mut used_model_placeholder = false;
    let mut used_effort_placeholder = false;

    for raw in template {
        if raw.contains("{model}") {
            used_model_placeholder = true;
            if model_str.is_empty() {
                continue;
            }
        }
        if raw.contains("{effort}") {
            used_effort_placeholder = true;
            if effort_str.is_empty() {
                continue;
            }
        }
        let replaced = raw
            .replace("{dir}", &dir_str)
            .replace("{prompt}", prompt)
            .replace("{prompt_file}", &prompt_file_str)
            .replace("{model}", &model_str)
            .replace("{effort}", &effort_str);
        args.push(replaced);
    }

    // Inject standard --model / --effort flags ahead of positional prompt when template omitted them.
    let mut prefix = Vec::new();
    if !used_model_placeholder {
        if let Some(model) = &profile.model {
            if !model.is_empty() && matches!(profile.agent.as_str(), "claude" | "omy" | "codex" | "api") {
                prefix.push("--model".to_string());
                prefix.push(model.clone());
            }
        }
    }
    if !used_effort_placeholder {
        if let Some(effort) = &profile.effort {
            if !effort.is_empty() && matches!(profile.agent.as_str(), "omy" | "claude") {
                prefix.push("--effort".to_string());
                prefix.push(effort.clone());
            }
        }
    }
    if !prefix.is_empty() {
        // For `codex exec ...`, keep `exec` as argv[0] and put options right after it.
        if profile.agent == "codex" && args.first().map(|s| s.as_str()) == Some("exec") {
            let mut merged = vec!["exec".to_string()];
            merged.extend(prefix);
            merged.extend(args.into_iter().skip(1));
            args = merged;
        } else {
            prefix.extend(args);
            args = prefix;
        }
    }

    let mut public_env = Vec::new();
    for (k, v) in &adapter.env {
        public_env.push((k.clone(), v.clone()));
    }
    for (k, v) in &profile.env {
        public_env.push((k.clone(), v.clone()));
    }
    if let Some(base_url) = &profile.base_url {
        let key = profile.base_url_env.clone().unwrap_or_else(|| {
            match profile.agent.as_str() {
                "codex" => "OPENAI_BASE_URL".to_string(),
                _ => "ANTHROPIC_BASE_URL".to_string(),
            }
        });
        public_env.push((key, base_url.clone()));
    }

    let mut secret_env = Vec::new();
    if let (Some(env_name), Some(secret_ref)) = (&profile.secret_env, &profile.secret_ref) {
        let Some(val) = secrets.resolve(secret_ref) else {
            bail!(
                "账号档位「{}」需要的密钥引用「{}」未找到或为空。",
                profile.label,
                secret_ref
            );
        };
        secret_env.push((env_name.clone(), val));
    }

    Ok(PreparedCommand {
        program: adapter.command.clone(),
        args,
        public_env,
        secret_env,
    })
}

/// Scans text (stdout/stderr/transcript tail) against an adapter's quota/rate-limit regexes.
pub fn detect_quota_hit(text: &str, adapter: &AgentAdapter) -> Option<String> {
    let compiled: Vec<Regex> = adapter
        .quota_patterns
        .iter()
        .filter_map(|pat| Regex::new(pat).ok())
        .collect();
    for line in text.lines().rev() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        for re in &compiled {
            if re.is_match(trimmed) {
                return Some(trimmed.chars().take(180).collect());
            }
        }
    }
    None
}

pub fn shell_quote(s: &str) -> String {
    if s.is_empty() {
        return "''".to_string();
    }
    if s.chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '/' | ':' | '=' | '+'))
    {
        return s.to_string();
    }
    format!("'{}'", s.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Duration;

    #[test]
    fn route_skips_cooled_down_and_exhausted_lilt_pool() {
        let cfg = Config::default();
        let secrets = SecretStore::default();
        let mut state = RuntimeState::default();
        let now = Utc::now();

        let exhausted = LiltAppPoolSummary {
            connected: true,
            total_accounts: 2,
            active_label: Some("fixture-a".into()),
            active_has_room: Some(false),
            spares_with_room: 0,
            sessions_count: 0,
            note: "all exhausted".into(),
        };

        let decision = select_next_profile(
            &cfg,
            &secrets,
            &state,
            "default",
            &BTreeSet::new(),
            false,
            Some(&exhausted),
            now,
        )
        .unwrap();
        assert_eq!(decision.selected.as_deref(), Some("omy-gemini"));

        // Now cool down omy-gemini too -> falls through to codex-default.
        state.set_cooldown_until(
            "omy-gemini",
            now + Duration::minutes(15),
            "429".into(),
            now,
        );
        let decision2 = select_next_profile(
            &cfg,
            &secrets,
            &state,
            "default",
            &BTreeSet::new(),
            false,
            Some(&exhausted),
            now,
        )
        .unwrap();
        assert_eq!(decision2.selected.as_deref(), Some("codex-default"));
    }

    #[test]
    fn prepare_command_redacts_secrets_in_preview() {
        let cfg = Config::default();
        let mut secrets = SecretStore::default();
        secrets.set("fixture-key".into(), "fixture-secret-value-123".into());
        let mut profile = cfg.profiles["codex-default"].clone();
        profile.model = Some("gpt-5".into());
        profile.secret_env = Some("OPENAI_API_KEY".into());
        profile.secret_ref = Some("vault:fixture-key".into());
        let adapter = &cfg.agents["codex"];

        let prep = prepare_command(
            &profile,
            adapter,
            &secrets,
            Path::new("/tmp/demo"),
            "fix bug",
            None,
            false,
        )
        .unwrap();
        assert_eq!(prep.args[0], "exec");
        assert!(prep.args.contains(&"--model".to_string()));
        assert!(prep.args.contains(&"gpt-5".to_string()));
        let preview = prep.display_preview();
        assert!(preview.contains("OPENAI_API_KEY=***"));
        assert!(!preview.contains("fixture-secret-value-123"));
    }
}
