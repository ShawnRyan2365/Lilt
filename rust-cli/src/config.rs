use crate::paths::{atomic_write_private, AppPaths};
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Config {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default)]
    pub defaults: DefaultsConfig,
    #[serde(default)]
    pub agents: BTreeMap<String, AgentAdapter>,
    #[serde(default)]
    pub profiles: BTreeMap<String, Profile>,
    #[serde(default)]
    pub routes: BTreeMap<String, Route>,
    #[serde(default)]
    pub project_routes: BTreeMap<String, String>,
}

fn default_version() -> u32 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DefaultsConfig {
    #[serde(default = "default_route_name")]
    pub route: String,
    #[serde(default = "default_handoff_mode")]
    pub handoff_mode: String,
    #[serde(default = "default_watch_interval")]
    pub watch_interval_secs: u64,
    #[serde(default)]
    pub notify_target: Option<String>,
}

fn default_route_name() -> String {
    "default".to_string()
}

fn default_handoff_mode() -> String {
    "auto".to_string()
}

fn default_watch_interval() -> u64 {
    60
}

impl Default for DefaultsConfig {
    fn default() -> Self {
        Self {
            route: default_route_name(),
            handoff_mode: default_handoff_mode(),
            watch_interval_secs: default_watch_interval(),
            notify_target: Some("coordinator".to_string()),
        }
    }
}

/// Pluggable adapter describing how to invoke an Agent CLI and detect its quota/rate-limit signals.
/// Users (or AI agents via Skill) can add new adapters in TOML for Grok, Kimi, OpenCode, or custom wrappers.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentAdapter {
    pub command: String,
    /// Arguments for interactive launch (placeholders: {dir}, {prompt}, {prompt_file}, {model}, {effort}).
    #[serde(default)]
    pub interactive_args: Vec<String>,
    /// Arguments for non-interactive / one-shot execution.
    #[serde(default)]
    pub exec_args: Vec<String>,
    /// Regex patterns that indicate quota exhaustion or rate-limiting in transcripts or output.
    #[serde(default)]
    pub quota_patterns: Vec<String>,
    /// Optional transcript parser: `claude_jsonl`, `codex_jsonl`, or `none`.
    #[serde(default = "default_transcript_source")]
    pub transcript_source: String,
    /// Default circuit-breaker cooldown (seconds) when no reset timestamp is available.
    #[serde(default = "default_cooldown_secs")]
    pub cooldown_secs: u64,
    /// Non-secret static environment variables injected when invoking this adapter.
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_transcript_source() -> String {
    "none".to_string()
}

fn default_cooldown_secs() -> u64 {
    1800
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProfileKind {
    /// Subscription / OAuth CLI login managed by the official CLI.
    Subscription,
    /// Direct API profile (Base URL + API key injected via env, never proxied).
    Api,
    /// Delegates Claude quota checking & account pool to macOS Lilt.app when available.
    LiltApp,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Profile {
    pub agent: String,
    pub kind: ProfileKind,
    pub label: String,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub base_url: Option<String>,
    #[serde(default)]
    pub base_url_env: Option<String>,
    /// Environment variable name to receive the resolved secret (e.g. `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`).
    #[serde(default)]
    pub secret_env: Option<String>,
    /// Reference into `secrets.json` (`vault:<key>`) or process env (`env:<VAR>`). Never stores raw secrets.
    #[serde(default)]
    pub secret_ref: Option<String>,
    /// Non-secret environment variables applied only for this profile.
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub priority: i32,
    #[serde(default)]
    pub notes: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Route {
    pub profiles: Vec<String>,
    #[serde(default)]
    pub description: Option<String>,
}

impl Default for Config {
    fn default() -> Self {
        let mut agents = BTreeMap::new();

        // Built-in Phase 1 adapters: Claude, omy (Antigravity/Gemini), Codex, and generic custom API/CLI.
        agents.insert(
            "claude".to_string(),
            AgentAdapter {
                command: "claude".to_string(),
                interactive_args: vec!["{prompt}".to_string()],
                exec_args: vec!["-p".to_string(), "{prompt}".to_string()],
                quota_patterns: vec![
                    r"You[’']ve hit your .+ limit".to_string(),
                    r"Usage limit reached".to_string(),
                    r"Automatic continue (?:stopped|cancelled|did not run|was turned off)".to_string(),
                    r"rate_limit_error".to_string(),
                ],
                transcript_source: "claude_jsonl".to_string(),
                cooldown_secs: 1800,
                env: BTreeMap::new(),
                enabled: true,
            },
        );

        agents.insert(
            "omy".to_string(),
            AgentAdapter {
                command: "omy".to_string(),
                interactive_args: vec!["-C".to_string(), "{dir}".to_string(), "{prompt}".to_string()],
                exec_args: vec!["-C".to_string(), "{dir}".to_string(), "{prompt}".to_string()],
                quota_patterns: vec![
                    r"(?i)quota exceeded".to_string(),
                    r"(?i)rate limit".to_string(),
                    r"(?i)resource_exhausted".to_string(),
                    r"429 Too Many Requests".to_string(),
                ],
                transcript_source: "none".to_string(),
                cooldown_secs: 900,
                env: BTreeMap::new(),
                enabled: true,
            },
        );

        agents.insert(
            "codex".to_string(),
            AgentAdapter {
                command: "codex".to_string(),
                interactive_args: vec!["-C".to_string(), "{dir}".to_string(), "{prompt}".to_string()],
                exec_args: vec![
                    "exec".to_string(),
                    "-C".to_string(),
                    "{dir}".to_string(),
                    "{prompt}".to_string(),
                ],
                quota_patterns: vec![
                    r"(?i)usage limit".to_string(),
                    r"(?i)rate limit".to_string(),
                    r"(?i)insufficient_quota".to_string(),
                    r"429".to_string(),
                ],
                transcript_source: "none".to_string(),
                cooldown_secs: 1800,
                env: BTreeMap::new(),
                enabled: true,
            },
        );

        agents.insert(
            "api".to_string(),
            AgentAdapter {
                command: "claude".to_string(),
                interactive_args: vec!["{prompt}".to_string()],
                exec_args: vec!["-p".to_string(), "{prompt}".to_string()],
                quota_patterns: vec![
                    r"(?i)insufficient_quota".to_string(),
                    r"(?i)rate_limit".to_string(),
                    r"429".to_string(),
                ],
                transcript_source: "none".to_string(),
                cooldown_secs: 600,
                env: BTreeMap::new(),
                enabled: true,
            },
        );

        let mut profiles = BTreeMap::new();
        profiles.insert(
            "claude-default".to_string(),
            Profile {
                agent: "claude".to_string(),
                kind: if cfg!(target_os = "macos") {
                    ProfileKind::LiltApp
                } else {
                    ProfileKind::Subscription
                },
                label: "Claude 默认池".to_string(),
                model: None,
                effort: None,
                base_url: None,
                base_url_env: None,
                secret_env: None,
                secret_ref: None,
                env: BTreeMap::new(),
                enabled: true,
                priority: 10,
                notes: Some("优先用本机 Claude 订阅；macOS 下自动读取 Lilt.app 额度".to_string()),
            },
        );
        profiles.insert(
            "omy-gemini".to_string(),
            Profile {
                agent: "omy".to_string(),
                kind: ProfileKind::Subscription,
                label: "omy (Gemini / Antigravity)".to_string(),
                model: None,
                effort: None,
                base_url: None,
                base_url_env: None,
                secret_env: None,
                secret_ref: None,
                env: BTreeMap::new(),
                enabled: true,
                priority: 20,
                notes: Some("Claude 额度耗尽时优先接棒".to_string()),
            },
        );
        profiles.insert(
            "codex-default".to_string(),
            Profile {
                agent: "codex".to_string(),
                kind: ProfileKind::Subscription,
                label: "Codex 默认".to_string(),
                model: None,
                effort: None,
                base_url: None,
                base_url_env: None,
                secret_env: None,
                secret_ref: None,
                env: BTreeMap::new(),
                enabled: true,
                priority: 30,
                notes: Some("第二顺位备用 Agent".to_string()),
            },
        );

        let mut routes = BTreeMap::new();
        routes.insert(
            "default".to_string(),
            Route {
                profiles: vec![
                    "claude-default".to_string(),
                    "omy-gemini".to_string(),
                    "codex-default".to_string(),
                ],
                description: Some("默认跨 Agent 接力链：Claude → omy(Gemini) → Codex".to_string()),
            },
        );

        Self {
            version: default_version(),
            defaults: DefaultsConfig::default(),
            agents,
            profiles,
            routes,
            project_routes: BTreeMap::new(),
        }
    }
}

impl Config {
    pub fn load_or_default(paths: &AppPaths) -> Result<Self> {
        let file = paths.config_file();
        if !file.exists() {
            return Ok(Self::default());
        }
        let raw = fs::read_to_string(&file)
            .with_context(|| format!("failed to read {}", file.display()))?;
        let cfg: Config = toml::from_str(&raw)
            .with_context(|| format!("failed to parse {}", file.display()))?;
        Ok(cfg)
    }

    pub fn save(&self, paths: &AppPaths) -> Result<()> {
        let text = toml::to_string_pretty(self).context("failed to serialize config.toml")?;
        atomic_write_private(&paths.config_file(), text.as_bytes())
    }

    /// Resolves which route name applies for a working directory (longest matching project prefix first).
    pub fn resolve_route_name(&self, explicit: Option<&str>, dir: Option<&Path>) -> String {
        if let Some(name) = explicit {
            return name.to_string();
        }
        if let Some(dir_path) = dir {
            let norm = fs::canonicalize(dir_path)
                .unwrap_or_else(|_| dir_path.to_path_buf())
                .to_string_lossy()
                .to_string();
            let mut best: Option<(usize, &String)> = None;
            for (prefix, route_name) in &self.project_routes {
                let p = prefix.trim_end_matches('/');
                if norm == p || norm.starts_with(&format!("{p}/")) {
                    if best.map(|(len, _)| p.len() > len).unwrap_or(true) {
                        best = Some((p.len(), route_name));
                    }
                }
            }
            if let Some((_, route_name)) = best {
                return route_name.clone();
            }
        }
        self.defaults.route.clone()
    }
}
