use crate::paths::{atomic_write_private, AppPaths};
use anyhow::{Context, Result};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;

/// Circuit-breaker cooldown record for a profile that hit a rate limit or quota wall.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CooldownRecord {
    pub until: DateTime<Utc>,
    pub reason: String,
    pub hit_at: DateTime<Utc>,
}

/// Recent relay or handoff audit record (never stores secrets or raw credentials).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayEvent {
    pub at: DateTime<Utc>,
    pub kind: String,
    pub from_profile: Option<String>,
    pub to_profile: String,
    pub handoff_id: Option<String>,
    pub reason: String,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct RuntimeState {
    #[serde(default)]
    pub cooldowns: BTreeMap<String, CooldownRecord>,
    #[serde(default)]
    pub events: Vec<RelayEvent>,
}

impl RuntimeState {
    pub fn load(paths: &AppPaths) -> Result<Self> {
        let file = paths.runtime_state_file();
        if !file.exists() {
            return Ok(Self::default());
        }
        let raw = fs::read_to_string(&file)
            .with_context(|| format!("failed to read {}", file.display()))?;
        let state: RuntimeState =
            serde_json::from_str(&raw).context("failed to parse runtime.json")?;
        Ok(state)
    }

    pub fn save(&self, paths: &AppPaths) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(self)?;
        atomic_write_private(&paths.runtime_state_file(), &bytes)
    }

    pub fn active_cooldown(&self, profile_id: &str, now: DateTime<Utc>) -> Option<&CooldownRecord> {
        self.cooldowns
            .get(profile_id)
            .filter(|rec| rec.until > now)
    }

    pub fn set_cooldown(
        &mut self,
        profile_id: &str,
        seconds: u64,
        reason: String,
        now: DateTime<Utc>,
    ) {
        let until = now + Duration::seconds(seconds as i64);
        self.cooldowns.insert(
            profile_id.to_string(),
            CooldownRecord {
                until,
                reason,
                hit_at: now,
            },
        );
    }

    #[cfg(test)]
    pub fn set_cooldown_until(
        &mut self,
        profile_id: &str,
        until: DateTime<Utc>,
        reason: String,
        now: DateTime<Utc>,
    ) {
        self.cooldowns.insert(
            profile_id.to_string(),
            CooldownRecord {
                until,
                reason,
                hit_at: now,
            },
        );
    }

    pub fn clear_cooldown(&mut self, profile_id: &str) -> bool {
        self.cooldowns.remove(profile_id).is_some()
    }

    pub fn prune_expired(&mut self, now: DateTime<Utc>) {
        self.cooldowns.retain(|_, rec| rec.until > now);
    }

    pub fn record_event(&mut self, event: RelayEvent) {
        self.events.push(event);
        if self.events.len() > 200 {
            let drain = self.events.len() - 200;
            self.events.drain(0..drain);
        }
    }
}
