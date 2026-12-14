use anyhow::{bail, Context, Result};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

/// Cross-platform directories for Lilt CLI config, secrets, and runtime state.
/// Set `LILT_HOME` to isolate all files (used by tests and sandboxed setups).
#[derive(Debug, Clone)]
pub struct AppPaths {
    pub config_dir: PathBuf,
    pub state_dir: PathBuf,
}

impl AppPaths {
    pub fn resolve() -> Result<Self> {
        if let Ok(home) = std::env::var("LILT_HOME") {
            let trimmed = home.trim();
            if !trimmed.is_empty() {
                let root = PathBuf::from(trimmed);
                return Ok(Self {
                    config_dir: root.join("config"),
                    state_dir: root.join("state"),
                });
            }
        }

        #[cfg(unix)]
        let (config_dir, state_dir) = {
            let home = dirs::home_dir().context("unable to determine home directory")?;
            let cfg_base = std::env::var_os("XDG_CONFIG_HOME")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".config"));
            let state_base = std::env::var_os("XDG_STATE_HOME")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".local/state"));
            (cfg_base.join("lilt"), state_base.join("lilt"))
        };

        #[cfg(not(unix))]
        let (config_dir, state_dir) = {
            let cfg_base = dirs::config_dir()
                .or_else(|| dirs::home_dir().map(|h| h.join(".config")))
                .context("unable to determine config directory")?;
            let state_base = dirs::data_local_dir()
                .or_else(|| dirs::home_dir().map(|h| h.join(".local/state")))
                .context("unable to determine state directory")?;
            (cfg_base.join("lilt"), state_base.join("lilt"))
        };

        Ok(Self {
            config_dir,
            state_dir,
        })
    }

    pub fn config_file(&self) -> PathBuf {
        self.config_dir.join("config.toml")
    }

    pub fn secrets_file(&self) -> PathBuf {
        self.config_dir.join("secrets.json")
    }

    pub fn runtime_state_file(&self) -> PathBuf {
        self.state_dir.join("runtime.json")
    }

    pub fn handoffs_dir(&self) -> PathBuf {
        self.state_dir.join("handoffs")
    }

    pub fn mailbox_messages_dir(&self) -> PathBuf {
        self.state_dir.join("mailbox").join("messages")
    }

    pub fn watch_state_file(&self) -> PathBuf {
        self.state_dir.join("watch.json")
    }

    pub fn watch_log_file(&self) -> PathBuf {
        self.state_dir.join("watch.log")
    }

    pub fn ensure_dirs(&self) -> Result<()> {
        ensure_private_dir(&self.config_dir)?;
        ensure_private_dir(&self.state_dir)?;
        ensure_private_dir(&self.handoffs_dir())?;
        ensure_private_dir(&self.mailbox_messages_dir())?;
        Ok(())
    }
}

/// Creates a directory with mode 0700 on Unix and refuses symlinks.
pub fn ensure_private_dir(path: &Path) -> Result<()> {
    if let Ok(meta) = fs::symlink_metadata(path) {
        if meta.file_type().is_symlink() {
            bail!("refusing to use symlinked directory: {}", path.display());
        }
    }
    fs::create_dir_all(path)
        .with_context(|| format!("failed to create directory {}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))
            .with_context(|| format!("failed to chmod 0700 {}", path.display()))?;
    }
    Ok(())
}

/// Atomically writes `data` to `path` with mode 0600 on Unix, refusing to write through symlinks.
pub fn atomic_write_private(path: &Path, data: &[u8]) -> Result<()> {
    let parent = path
        .parent()
        .context("target path has no parent directory")?;
    ensure_private_dir(parent)?;

    if let Ok(meta) = fs::symlink_metadata(path) {
        if meta.file_type().is_symlink() {
            bail!("refusing to overwrite symlink: {}", path.display());
        }
    }

    let tmp_name = format!(
        ".{}.{}.tmp",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("lilt"),
        uuid::Uuid::new_v4()
    );
    let tmp_path = parent.join(tmp_name);

    let mut file = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&tmp_path)
        }
        #[cfg(not(unix))]
        {
            fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp_path)
        }
    }
    .with_context(|| format!("failed to create temp file {}", tmp_path.display()))?;

    let write_res = file.write_all(data).and_then(|_| file.sync_all());
    drop(file);
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err).with_context(|| format!("failed to write {}", tmp_path.display()));
    }

    if let Err(err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err).with_context(|| {
            format!("failed to replace {} atomically", path.display())
        });
    }
    Ok(())
}
