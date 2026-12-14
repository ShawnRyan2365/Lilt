use crate::paths::{atomic_write_private, AppPaths};
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;

/// Isolated secret store (`secrets.json`, mode 0600).
/// Secrets are never written into `config.toml`, handoff packets, mailbox files, or CLI JSON output.
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct SecretStore {
    #[serde(default)]
    entries: BTreeMap<String, String>,
}

impl SecretStore {
    pub fn load(paths: &AppPaths) -> Result<Self> {
        let file = paths.secrets_file();
        if !file.exists() {
            return Ok(Self::default());
        }
        let meta = fs::symlink_metadata(&file)
            .with_context(|| format!("cannot stat {}", file.display()))?;
        if meta.file_type().is_symlink() {
            bail!("refusing to read symlinked secret store: {}", file.display());
        }
        let raw = fs::read_to_string(&file)
            .with_context(|| format!("failed to read {}", file.display()))?;
        let store: SecretStore =
            serde_json::from_str(&raw).context("failed to parse secrets.json")?;
        Ok(store)
    }

    pub fn save(&self, paths: &AppPaths) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(self)?;
        atomic_write_private(&paths.secrets_file(), &bytes)
    }

    pub fn set(&mut self, key: String, value: String) {
        self.entries.insert(key, value);
    }

    pub fn remove(&mut self, key: &str) -> bool {
        self.entries.remove(key).is_some()
    }

    /// Resolves a secret reference:
    /// - `env:VAR_NAME` reads from the current process environment.
    /// - `vault:<key>` or `<key>` reads from `secrets.json`.
    pub fn resolve(&self, secret_ref: &str) -> Option<String> {
        if let Some(var) = secret_ref.strip_prefix("env:") {
            return std::env::var(var).ok().filter(|v| !v.is_empty());
        }
        let key = secret_ref.strip_prefix("vault:").unwrap_or(secret_ref);
        self.entries.get(key).cloned().filter(|v| !v.is_empty())
    }
}
