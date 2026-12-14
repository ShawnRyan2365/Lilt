mod config;
mod handoff;
mod lilt_bridge;
mod mailbox;
mod paths;
mod router;
mod runner;
mod secrets;
mod state;
mod watch;

use anyhow::{bail, Context, Result};
use chrono::Utc;
use clap::{Parser, Subcommand};
use config::{AgentAdapter, Config, Profile, ProfileKind, Route};
use handoff::{
    create_handoff, find_latest_claude_transcript, list_packets, load_packet, update_status,
    CreateHandoffInput, HandoffStatus,
};
use mailbox::{check_mail, list_mail, reply_mail, send_mail, MailKind};
use paths::AppPaths;
use router::{find_in_path, select_next_profile};
use runner::{dispatch_handoff, run_with_auto_relay, LaunchMode};
use secrets::SecretStore;
use serde::Serialize;
use state::RuntimeState;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read;
use std::path::PathBuf;
use std::time::Duration;

const KNOWN_SUBCOMMANDS: &[&str] = &[
    "init", "status", "ls", "list", "profile", "agent", "route", "run", "handoff", "mail", "watch",
    "config", "app", "help", "-h", "--help", "-V", "--version",
];

#[derive(Parser)]
#[command(
    name = "lilt",
    version,
    about = "轻量化跨 Agent 额度接力、多账号/API 路由、交接与协作 CLI（兼容 macOS Lilt.app）"
)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// 初始化默认配置（内置 Claude / omy / Codex / 自定义 API 适配器与默认接力路由）
    Init {
        #[arg(long)]
        force: bool,
        #[arg(long)]
        json: bool,
    },
    /// 查看总览：Lilt.app 状态、多 Agent 档位与冷却、最近交接单与未读协作消息
    Status {
        #[arg(long)]
        json: bool,
    },
    /// 列出全部账号档位（macOS 下同时展示 Lilt.app Claude 池）
    #[command(alias = "list")]
    Ls {
        #[arg(long)]
        json: bool,
    },
    /// 管理多 Agent 账号订阅与 API 档位
    Profile {
        #[command(subcommand)]
        action: ProfileCmd,
    },
    /// 管理 Agent CLI 适配器（内置 claude/omy/codex/api，可扩展 grok/kimi 等）
    Agent {
        #[command(subcommand)]
        action: AgentCmd,
    },
    /// 管理跨 Agent 路由与降级接力顺序
    Route {
        #[command(subcommand)]
        action: RouteCmd,
    },
    /// 按路由启动 Agent；若中途撞额度则自动打包交接单并切换到下一个可用 Agent
    Run {
        #[arg(long)]
        route: Option<String>,
        #[arg(long)]
        profile: Option<String>,
        #[arg(long, default_value = "subprocess")]
        mode: String,
        #[arg(short = 'C', long)]
        dir: Option<PathBuf>,
        #[arg(long, default_value_t = 3)]
        max_hops: usize,
        #[arg(long)]
        json: bool,
        /// 任务提示词（多个词会自动拼成一句）
        #[arg(trailing_var_arg = true, required = true)]
        prompt: Vec<String>,
    },
    /// 参考 Orca Handoff：打包结构化交接单并交给另一个 Agent 接棒
    Handoff {
        #[command(subcommand)]
        action: HandoffCmd,
    },
    /// 参考 Orca Orchestration：本地零守护进程协作邮箱（send/check/reply/list）
    Mail {
        #[command(subcommand)]
        action: MailCmd,
    },
    /// 跨 Agent 接力哨兵（升级版 jieli：监听限额并自动触发交接）
    Watch {
        #[command(subcommand)]
        action: WatchCmd,
    },
    /// 查看配置与状态文件路径
    Config {
        #[arg(long)]
        json: bool,
    },
    /// 显式透传给旧版 macOS Lilt.app 命令行（如 `lilt app 001` / `lilt app end`）
    App {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
}

#[derive(Subcommand)]
enum ProfileCmd {
    List {
        #[arg(long)]
        json: bool,
    },
    Add {
        id: String,
        #[arg(long)]
        agent: String,
        #[arg(long, default_value = "subscription")]
        kind: String,
        #[arg(long)]
        label: Option<String>,
        #[arg(long)]
        model: Option<String>,
        #[arg(long)]
        effort: Option<String>,
        #[arg(long)]
        base_url: Option<String>,
        #[arg(long)]
        base_url_env: Option<String>,
        #[arg(long)]
        secret_env: Option<String>,
        /// 从现有环境变量动态读取密钥，例如 `OPENAI_API_KEY`（写入为 `env:VAR`，不落盘明文）
        #[arg(long)]
        secret_from_env: Option<String>,
        /// 从 stdin 读取密钥存入 0600 密库（避免出现在命令历史里）
        #[arg(long)]
        secret_stdin: bool,
        /// 额外非敏感环境变量，格式 KEY=VAL，可重复
        #[arg(long = "env")]
        envs: Vec<String>,
        #[arg(long, default_value_t = 50)]
        priority: i32,
        #[arg(long)]
        notes: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Remove {
        id: String,
        #[arg(long)]
        json: bool,
    },
    Enable {
        id: String,
        #[arg(long)]
        json: bool,
    },
    Disable {
        id: String,
        #[arg(long)]
        json: bool,
    },
    Cooldown {
        id: String,
        #[arg(long, default_value_t = 1800)]
        seconds: u64,
        #[arg(long, default_value = "手动标记限额冷却")]
        reason: String,
        #[arg(long)]
        json: bool,
    },
    ClearCooldown {
        id: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum AgentCmd {
    List {
        #[arg(long)]
        json: bool,
    },
    Doctor {
        #[arg(long)]
        json: bool,
    },
    Add {
        id: String,
        #[arg(long)]
        command: String,
        /// 交互模式参数模板，可重复，支持 {dir} {prompt} {prompt_file} {model} {effort}
        #[arg(long = "interactive-arg")]
        interactive_args: Vec<String>,
        /// 非交互子进程参数模板，可重复
        #[arg(long = "exec-arg")]
        exec_args: Vec<String>,
        /// 限额检测正则，可重复
        #[arg(long = "quota-pattern")]
        quota_patterns: Vec<String>,
        #[arg(long, default_value_t = 1800)]
        cooldown_secs: u64,
        #[arg(long)]
        json: bool,
    },
    Remove {
        id: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum RouteCmd {
    List {
        #[arg(long)]
        json: bool,
    },
    Set {
        name: String,
        #[arg(required = true)]
        profiles: Vec<String>,
        /// 可选：将该路由绑定到指定项目目录
        #[arg(long)]
        dir: Option<PathBuf>,
        #[arg(long)]
        description: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Remove {
        name: String,
        #[arg(long)]
        json: bool,
    },
    Next {
        #[arg(long)]
        route: Option<String>,
        #[arg(short = 'C', long)]
        dir: Option<PathBuf>,
        #[arg(long = "exclude")]
        excludes: Vec<String>,
        #[arg(long)]
        skip_binary_check: bool,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum HandoffCmd {
    /// 打包当前现场并交接给目标档位（传 `--to auto` 自动按路由选下一个可用 Agent）
    Create {
        #[arg(long, default_value = "auto")]
        to: String,
        #[arg(long)]
        from: Option<String>,
        #[arg(long)]
        route: Option<String>,
        #[arg(short = 'C', long)]
        dir: Option<PathBuf>,
        #[arg(long, default_value = "手动发起跨 Agent 交接")]
        reason: String,
        #[arg(long)]
        task: Option<String>,
        #[arg(long)]
        task_file: Option<PathBuf>,
        #[arg(long)]
        transcript: Option<PathBuf>,
        /// 启动方式：auto, tmux, subprocess, interactive, print
        #[arg(long, default_value = "print")]
        mode: String,
        #[arg(long)]
        detached: bool,
        #[arg(long)]
        json: bool,
    },
    List {
        #[arg(long, default_value_t = 20)]
        limit: usize,
        #[arg(long)]
        json: bool,
    },
    Show {
        id: String,
        #[arg(long)]
        brief: bool,
        #[arg(long)]
        json: bool,
    },
    Accept {
        id: String,
        #[arg(long)]
        json: bool,
    },
    Done {
        id: String,
        #[arg(long)]
        summary: String,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum MailCmd {
    Send {
        #[arg(long)]
        to: String,
        #[arg(long, default_value = "agent")]
        from: String,
        #[arg(long, default_value = "status")]
        kind: String,
        #[arg(long)]
        subject: String,
        #[arg(long)]
        body: Option<String>,
        #[arg(long)]
        body_file: Option<PathBuf>,
        #[arg(long)]
        handoff: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Check {
        #[arg(long)]
        to: Option<String>,
        #[arg(long)]
        peek: bool,
        #[arg(long)]
        json: bool,
    },
    List {
        #[arg(long)]
        to: Option<String>,
        #[arg(long)]
        unread: bool,
        #[arg(long, default_value_t = 30)]
        limit: usize,
        #[arg(long)]
        json: bool,
    },
    Reply {
        #[arg(long)]
        id: String,
        #[arg(long, default_value = "agent")]
        from: String,
        #[arg(long)]
        body: Option<String>,
        #[arg(long)]
        body_file: Option<PathBuf>,
        #[arg(long)]
        json: bool,
    },
}

#[derive(Subcommand)]
enum WatchCmd {
    /// 只读扫描最近撞限额的会话，不触发交接
    Scan {
        #[arg(short = 'C', long)]
        dir: Option<PathBuf>,
        #[arg(long)]
        json: bool,
    },
    /// 执行一轮哨兵巡检并按路由交接
    Tick {
        #[arg(long)]
        dry_run: bool,
        #[arg(long, default_value = "auto")]
        mode: String,
        #[arg(long)]
        force_cross_agent: bool,
        #[arg(short = 'C', long)]
        dir: Option<PathBuf>,
        #[arg(long)]
        notify_to: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// 前台常驻轮询（全平台通用，不依赖 launchd/systemd）
    Daemon {
        #[arg(long, default_value_t = 60)]
        interval: u64,
        #[arg(long, default_value = "auto")]
        mode: String,
        #[arg(long)]
        force_cross_agent: bool,
        #[arg(long)]
        notify_to: Option<String>,
    },
    /// 安装系统后台定时哨兵（macOS launchd / Linux systemd --user）
    Install {
        #[arg(long, default_value_t = 60)]
        interval: u64,
        #[arg(long, default_value = "auto")]
        mode: String,
        #[arg(long)]
        json: bool,
    },
    /// 卸载系统后台定时哨兵
    Uninstall {
        #[arg(long)]
        json: bool,
    },
}

fn should_passthrough_legacy(raw_args: &[String]) -> bool {
    let Some(first) = raw_args.first() else {
        // Bare `lilt`: on macOS with Lilt.app installed and in a TTY, keep legacy interactive picker if desired;
        // otherwise let clap show help.
        return false;
    };
    if KNOWN_SUBCOMMANDS.contains(&first.as_str()) {
        return false;
    }
    // Legacy macOS Lilt.app commands: `lilt 001`, `lilt 001 002 -c`, `lilt end`, `lilt bypass`, `lilt _names`, `lilt -n 001`.
    matches!(first.as_str(), "end" | "bypass" | "_names" | "-n" | "--dry-run")
        || !first.starts_with('-')
}

fn main() {
    let raw_args: Vec<String> = std::env::args().skip(1).collect();

    if should_passthrough_legacy(&raw_args) && lilt_bridge::find_lilt_app_binary().is_some() {
        match lilt_bridge::exec_legacy_lilt_app(&raw_args) {
            Ok(code) => std::process::exit(code),
            Err(err) => {
                eprintln!("lilt: {err}");
                std::process::exit(1);
            }
        }
    }

    let cli = Cli::parse();
    if let Err(err) = run_cli(cli) {
        eprintln!("lilt: {err:#}");
        std::process::exit(1);
    }
}

fn run_cli(cli: Cli) -> Result<()> {
    let paths = AppPaths::resolve()?;
    paths.ensure_dirs()?;

    match cli.command {
        Commands::App { args } => {
            let code = lilt_bridge::exec_legacy_lilt_app(&args)?;
            std::process::exit(code);
        }
        Commands::Init { force, json } => {
            let file = paths.config_file();
            let created = if !file.exists() || force {
                let cfg = Config::default();
                cfg.save(&paths)?;
                true
            } else {
                false
            };
            if json {
                print_json(&serde_json::json!({
                    "ok": true,
                    "created": created,
                    "config_file": file,
                    "state_dir": paths.state_dir,
                }))?;
            } else if created {
                println!("已初始化 Lilt 跨 Agent 配置：{}", file.display());
                println!("默认路由：claude-default → omy-gemini → codex-default");
                println!("提示：用 `lilt status` 查看状态，`lilt agent doctor` 检查本机已装 Agent CLI。");
            } else {
                println!("配置文件已存在：{}（加 --force 重置）", file.display());
            }
        }
        Commands::Config { json } => {
            if json {
                print_json(&serde_json::json!({
                    "config_file": paths.config_file(),
                    "secrets_file": paths.secrets_file(),
                    "state_dir": paths.state_dir,
                    "handoffs_dir": paths.handoffs_dir(),
                    "mailbox_dir": paths.mailbox_messages_dir(),
                    "lilt_app_socket": lilt_bridge::control_socket_path(),
                }))?;
            } else {
                println!("配置文件：{}", paths.config_file().display());
                println!("密库文件：{}（0600，绝不打印明文）", paths.secrets_file().display());
                println!("状态目录：{}", paths.state_dir.display());
                println!("交接目录：{}", paths.handoffs_dir().display());
                println!("本地邮箱：{}", paths.mailbox_messages_dir().display());
            }
        }
        Commands::Status { json } => cmd_status(&paths, json)?,
        Commands::Ls { json } => cmd_ls(&paths, json)?,
        Commands::Profile { action } => cmd_profile(&paths, action)?,
        Commands::Agent { action } => cmd_agent(&paths, action)?,
        Commands::Route { action } => cmd_route(&paths, action)?,
        Commands::Run {
            route,
            profile,
            mode,
            dir,
            max_hops,
            json,
            prompt,
        } => {
            let cfg = Config::load_or_default(&paths)?;
            let secrets = SecretStore::load(&paths)?;
            let mut state = RuntimeState::load(&paths)?;
            let workdir = dir.unwrap_or(std::env::current_dir()?);
            let route_name = cfg.resolve_route_name(route.as_deref(), Some(&workdir));
            let mode_parsed: LaunchMode = mode.parse()?;
            let prompt_text = prompt.join(" ");
            let summary = run_with_auto_relay(
                &paths,
                &cfg,
                &secrets,
                &mut state,
                &route_name,
                profile.as_deref(),
                &workdir,
                &prompt_text,
                mode_parsed,
                max_hops,
                !json,
            )?;
            if json {
                print_json(&summary)?;
            } else {
                println!("\n[lilt] {}", summary.message);
            }
            if !summary.succeeded {
                std::process::exit(1);
            }
        }
        Commands::Handoff { action } => cmd_handoff(&paths, action)?,
        Commands::Mail { action } => cmd_mail(&paths, action)?,
        Commands::Watch { action } => cmd_watch(&paths, action)?,
    }
    Ok(())
}

fn cmd_status(paths: &AppPaths, json: bool) -> Result<()> {
    let cfg = Config::load_or_default(paths)?;
    let secrets = SecretStore::load(paths)?;
    let mut state = RuntimeState::load(paths)?;
    let now = Utc::now();
    state.prune_expired(now);
    let lilt_pool = lilt_bridge::claude_pool_summary();
    let default_route = cfg.defaults.route.clone();
    let route_decision = select_next_profile(
        &cfg,
        &secrets,
        &state,
        &default_route,
        &BTreeSet::new(),
        true,
        Some(&lilt_pool),
        now,
    )
    .ok();
    let handoffs = list_packets(paths, 5)?;
    let unread_mail = list_mail(paths, None, true, 10)?;

    if json {
        print_json(&serde_json::json!({
            "lilt_app": lilt_pool,
            "default_route": default_route,
            "route_decision": route_decision,
            "profiles_count": cfg.profiles.len(),
            "agents_count": cfg.agents.len(),
            "recent_handoffs": handoffs,
            "unread_mail_count": unread_mail.len(),
            "unread_mail": unread_mail,
        }))?;
        return Ok(());
    }

    println!("=== Lilt 跨 Agent 接力状态 ===");
    if lilt_pool.connected {
        println!(
            "macOS Lilt.app：已连接（共 {} 个 Claude 账号，{} 个独立会话；{}）",
            lilt_pool.total_accounts, lilt_pool.sessions_count, lilt_pool.note
        );
    } else {
        println!("macOS Lilt.app：未连接（纯跨平台 CLI 模式）");
    }

    if let Some(dec) = route_decision {
        println!(
            "\n默认路由「{}」→ 当前首选：{}",
            dec.route_name,
            dec.selected.as_deref().unwrap_or("无可用候选")
        );
        for c in dec.checks {
            let mark = if c.available { "✓" } else { "✗" };
            println!(
                "  {mark} {:<16} [{:<6}] {} — {}",
                c.profile_id, c.agent, c.label, c.reason
            );
        }
    }

    if !handoffs.is_empty() {
        println!("\n最近交接单：");
        for h in handoffs {
            println!(
                "  • {} [{:?}] {} → {} ({})",
                h.id,
                h.status,
                h.from_profile.as_deref().unwrap_or("-"),
                h.to_profile,
                h.reason
            );
        }
    }
    println!("\n未读协作消息：{} 条（运行 `lilt mail list --unread` 查看）", unread_mail.len());
    Ok(())
}

fn cmd_ls(paths: &AppPaths, json: bool) -> Result<()> {
    let cfg = Config::load_or_default(paths)?;
    let secrets = SecretStore::load(paths)?;
    let state = RuntimeState::load(paths)?;
    let lilt_reply = lilt_bridge::query_lilt_app_list();
    let now = Utc::now();

    if json {
        let mut profiles_out = Vec::new();
        for (id, p) in &cfg.profiles {
            let cd = state.active_cooldown(id, now).cloned();
            let secret_ready = p
                .secret_ref
                .as_ref()
                .map(|r| secrets.resolve(r).is_some());
            profiles_out.push(serde_json::json!({
                "id": id,
                "agent": p.agent,
                "kind": p.kind,
                "label": p.label,
                "model": p.model,
                "enabled": p.enabled,
                "priority": p.priority,
                "has_secret_ref": p.secret_ref.is_some(),
                "secret_ready": secret_ready,
                "cooldown": cd,
            }));
        }
        print_json(&serde_json::json!({
            "lilt_app": lilt_reply,
            "profiles": profiles_out,
            "routes": cfg.routes,
        }))?;
        return Ok(());
    }

    if let Some(reply) = lilt_reply {
        if reply.ok {
            println!("--- macOS Lilt.app（Claude 订阅池）---");
            for (idx, a) in reply.accounts.unwrap_or_default().iter().enumerate() {
                let fh = a
                    .five_hour
                    .map(|v| format!("{:.0}%", v))
                    .unwrap_or_else(|| "—".into());
                let sd = if a.no_weekly_limit {
                    "不限".into()
                } else {
                    a.seven_day
                        .map(|v| format!("{:.0}%", v))
                        .unwrap_or_else(|| "—".into())
                };
                let tag = if a.active {
                    " ← 默认登录"
                } else if a.session_held {
                    " ← 独立会话"
                } else {
                    ""
                };
                println!("{:2}  {:<18} 5小时 {:>4}  7天 {:>4}{}", idx + 1, a.label, fh, sd, tag);
            }
            println!();
        }
    }

    println!("--- 跨 Agent 档位（`lilt profile` 管理）---");
    for (id, p) in &cfg.profiles {
        let cd_note = match state.active_cooldown(id, now) {
            Some(cd) => format!(" [冷却剩 {}s]", (cd.until - now).num_seconds().max(0)),
            None => String::new(),
        };
        let status = if p.enabled { "启用" } else { "停用" };
        println!(
            "  {:<18} agent={:<8} kind={:?}  [{}] {}{}",
            id, p.agent, p.kind, status, p.label, cd_note
        );
    }
    Ok(())
}

fn cmd_profile(paths: &AppPaths, action: ProfileCmd) -> Result<()> {
    let mut cfg = Config::load_or_default(paths)?;
    let mut secrets = SecretStore::load(paths)?;
    let mut state = RuntimeState::load(paths)?;

    match action {
        ProfileCmd::List { json } => cmd_ls(paths, json),
        ProfileCmd::Add {
            id,
            agent,
            kind,
            label,
            model,
            effort,
            base_url,
            base_url_env,
            secret_env,
            secret_from_env,
            secret_stdin,
            envs,
            priority,
            notes,
            json,
        } => {
            if !cfg.agents.contains_key(&agent) {
                bail!("未知 Agent「{agent}」；先运行 `lilt agent add {agent} --command <可执行文件>` 添加适配器。");
            }
            let parsed_kind = match kind.to_lowercase().as_str() {
                "subscription" | "sub" => ProfileKind::Subscription,
                "api" => ProfileKind::Api,
                "lilt_app" | "lilt" => ProfileKind::LiltApp,
                other => bail!("不支持的 kind「{other}」，可选：subscription, api, lilt_app"),
            };

            let secret_ref = if secret_stdin {
                let mut buf = String::new();
                std::io::stdin().read_to_string(&mut buf)?;
                let val = buf.trim().to_string();
                if val.is_empty() {
                    bail!("stdin 未读到有效密钥。");
                }
                let vault_key = format!("profile:{id}");
                secrets.set(vault_key.clone(), val);
                secrets.save(paths)?;
                Some(format!("vault:{vault_key}"))
            } else if let Some(var_name) = secret_from_env {
                Some(format!("env:{}", var_name.trim()))
            } else {
                None
            };

            let mut env_map = BTreeMap::new();
            for pair in envs {
                let Some((k, v)) = pair.split_once('=') else {
                    bail!("--env 参数格式应为 KEY=VAL，收到：{pair}");
                };
                env_map.insert(k.trim().to_string(), v.to_string());
            }

            let profile = Profile {
                agent: agent.clone(),
                kind: parsed_kind,
                label: label.unwrap_or_else(|| id.clone()),
                model,
                effort,
                base_url,
                base_url_env,
                secret_env,
                secret_ref,
                env: env_map,
                enabled: true,
                priority,
                notes,
            };
            cfg.profiles.insert(id.clone(), profile);
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "id": id, "agent": agent }))?;
            } else {
                println!("已保存账号档位「{id}」（Agent: {agent}）。记得按需加入路由：`lilt route set default ...`");
            }
            Ok(())
        }
        ProfileCmd::Remove { id, json } => {
            let removed = cfg.profiles.remove(&id).is_some();
            if !removed {
                bail!("未找到档位「{id}」。");
            }
            for route in cfg.routes.values_mut() {
                route.profiles.retain(|p| p != &id);
            }
            secrets.remove(&format!("profile:{id}"));
            let _ = secrets.save(paths);
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "removed": id }))?;
            } else {
                println!("已删除档位「{id}」并从路由中移除。");
            }
            Ok(())
        }
        ProfileCmd::Enable { id, json } => {
            let Some(p) = cfg.profiles.get_mut(&id) else {
                bail!("未找到档位「{id}」。");
            };
            p.enabled = true;
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "id": id, "enabled": true }))?;
            } else {
                println!("已启用档位「{id}」。");
            }
            Ok(())
        }
        ProfileCmd::Disable { id, json } => {
            let Some(p) = cfg.profiles.get_mut(&id) else {
                bail!("未找到档位「{id}」。");
            };
            p.enabled = false;
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "id": id, "enabled": false }))?;
            } else {
                println!("已停用档位「{id}」。");
            }
            Ok(())
        }
        ProfileCmd::Cooldown {
            id,
            seconds,
            reason,
            json,
        } => {
            if !cfg.profiles.contains_key(&id) {
                bail!("未找到档位「{id}」。");
            }
            let now = Utc::now();
            state.set_cooldown(&id, seconds, reason.clone(), now);
            state.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "id": id, "seconds": seconds, "reason": reason }))?;
            } else {
                println!("已将「{id}」置入熔断冷却 {seconds} 秒（{reason}）。");
            }
            Ok(())
        }
        ProfileCmd::ClearCooldown { id, json } => {
            let cleared = state.clear_cooldown(&id);
            state.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "id": id, "cleared": cleared }))?;
            } else if cleared {
                println!("已解除「{id}」的冷却状态。");
            } else {
                println!("「{id}」当前不在冷却中。");
            }
            Ok(())
        }
    }
}

fn cmd_agent(paths: &AppPaths, action: AgentCmd) -> Result<()> {
    let mut cfg = Config::load_or_default(paths)?;
    match action {
        AgentCmd::List { json } => {
            if json {
                print_json(&cfg.agents)?;
            } else {
                for (id, a) in &cfg.agents {
                    let installed = find_in_path(&a.command).is_some();
                    println!(
                        "  {:<12} cmd={:<12} installed={} cooldown={}s patterns={}",
                        id,
                        a.command,
                        if installed { "yes" } else { "no" },
                        a.cooldown_secs,
                        a.quota_patterns.len()
                    );
                }
            }
            Ok(())
        }
        AgentCmd::Doctor { json } => {
            let mut rows = Vec::new();
            for (id, a) in &cfg.agents {
                let path = find_in_path(&a.command);
                rows.push(serde_json::json!({
                    "id": id,
                    "command": a.command,
                    "installed": path.is_some(),
                    "resolved_path": path,
                    "enabled": a.enabled,
                }));
            }
            let tmux_path = find_in_path("tmux");
            let lilt_app = lilt_bridge::find_lilt_app_binary();
            if json {
                print_json(&serde_json::json!({
                    "agents": rows,
                    "tmux": tmux_path,
                    "macos_lilt_app": lilt_app,
                }))?;
            } else {
                println!("=== 本机 Agent CLI 体检 ===");
                for r in &rows {
                    let ok = r["installed"].as_bool().unwrap_or(false);
                    println!(
                        "  {} {:<12} {}",
                        if ok { "✓" } else { "✗" },
                        r["id"].as_str().unwrap_or(""),
                        r["resolved_path"].as_str().unwrap_or("未找到")
                    );
                }
                println!(
                    "  {} {:<12} {}",
                    if tmux_path.is_some() { "✓" } else { "·" },
                    "tmux",
                    tmux_path
                        .as_ref()
                        .map(|p| p.display().to_string())
                        .unwrap_or_else(|| "未安装（将自动回退到子进程交接）".into())
                );
                println!(
                    "  {} {:<12} {}",
                    if lilt_app.is_some() { "✓" } else { "·" },
                    "Lilt.app",
                    lilt_app
                        .as_ref()
                        .map(|p| p.display().to_string())
                        .unwrap_or_else(|| "未安装（纯跨平台 CLI 模式）".into())
                );
            }
            Ok(())
        }
        AgentCmd::Add {
            id,
            command,
            interactive_args,
            exec_args,
            quota_patterns,
            cooldown_secs,
            json,
        } => {
            let inter = if interactive_args.is_empty() {
                vec!["{prompt}".to_string()]
            } else {
                interactive_args
            };
            let exec = if exec_args.is_empty() {
                inter.clone()
            } else {
                exec_args
            };
            let patterns = if quota_patterns.is_empty() {
                vec![
                    r"(?i)rate limit".to_string(),
                    r"(?i)quota exceeded".to_string(),
                    r"429".to_string(),
                ]
            } else {
                quota_patterns
            };
            cfg.agents.insert(
                id.clone(),
                AgentAdapter {
                    command: command.clone(),
                    interactive_args: inter,
                    exec_args: exec,
                    quota_patterns: patterns,
                    transcript_source: "none".to_string(),
                    cooldown_secs,
                    env: BTreeMap::new(),
                    enabled: true,
                },
            );
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "id": id, "command": command }))?;
            } else {
                println!("已添加 Agent 适配器「{id}」（命令：`{command}`）。");
            }
            Ok(())
        }
        AgentCmd::Remove { id, json } => {
            if cfg.agents.remove(&id).is_none() {
                bail!("未找到 Agent 适配器「{id}」。");
            }
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "removed": id }))?;
            } else {
                println!("已移除 Agent 适配器「{id}」。");
            }
            Ok(())
        }
    }
}

fn cmd_route(paths: &AppPaths, action: RouteCmd) -> Result<()> {
    let mut cfg = Config::load_or_default(paths)?;
    let secrets = SecretStore::load(paths)?;
    let state = RuntimeState::load(paths)?;

    match action {
        RouteCmd::List { json } => {
            if json {
                print_json(&serde_json::json!({
                    "default_route": cfg.defaults.route,
                    "routes": cfg.routes,
                    "project_routes": cfg.project_routes,
                }))?;
            } else {
                println!("默认路由：{}", cfg.defaults.route);
                for (name, r) in &cfg.routes {
                    println!("  {:<14} {}", name, r.profiles.join(" → "));
                }
                if !cfg.project_routes.is_empty() {
                    println!("\n项目目录绑定：");
                    for (dir, rname) in &cfg.project_routes {
                        println!("  {}  ⇒  {}", dir, rname);
                    }
                }
            }
            Ok(())
        }
        RouteCmd::Set {
            name,
            profiles,
            dir,
            description,
            json,
        } => {
            for pid in &profiles {
                if !cfg.profiles.contains_key(pid) {
                    bail!("路由中引用的档位「{pid}」不存在；先用 `lilt profile add` 添加。");
                }
            }
            cfg.routes.insert(
                name.clone(),
                Route {
                    profiles: profiles.clone(),
                    description,
                },
            );
            if let Some(d) = dir {
                let canon = fs::canonicalize(&d).unwrap_or(d);
                cfg.project_routes
                    .insert(canon.to_string_lossy().to_string(), name.clone());
            }
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "route": name, "profiles": profiles }))?;
            } else {
                println!("已更新路由「{name}」：{}", profiles.join(" → "));
            }
            Ok(())
        }
        RouteCmd::Remove { name, json } => {
            if cfg.routes.remove(&name).is_none() {
                bail!("未找到路由「{name}」。");
            }
            cfg.project_routes.retain(|_, v| v != &name);
            cfg.save(paths)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "removed": name }))?;
            } else {
                println!("已删除路由「{name}」。");
            }
            Ok(())
        }
        RouteCmd::Next {
            route,
            dir,
            excludes,
            skip_binary_check,
            json,
        } => {
            let workdir = dir.or_else(|| std::env::current_dir().ok());
            let rname = cfg.resolve_route_name(route.as_deref(), workdir.as_deref());
            let ex: BTreeSet<String> = excludes.into_iter().collect();
            let decision = select_next_profile(
                &cfg,
                &secrets,
                &state,
                &rname,
                &ex,
                !skip_binary_check,
                None,
                Utc::now(),
            )?;
            if json {
                print_json(&decision)?;
            } else {
                println!(
                    "路由「{}」推荐档位：{}",
                    decision.route_name,
                    decision.selected.as_deref().unwrap_or("无可用候选")
                );
                for c in decision.checks {
                    println!(
                        "  {} {:<16} [{}] {}",
                        if c.available { "✓" } else { "✗" },
                        c.profile_id,
                        c.agent,
                        c.reason
                    );
                }
            }
            Ok(())
        }
    }
}

fn cmd_handoff(paths: &AppPaths, action: HandoffCmd) -> Result<()> {
    let cfg = Config::load_or_default(paths)?;
    let secrets = SecretStore::load(paths)?;
    let state = RuntimeState::load(paths)?;

    match action {
        HandoffCmd::Create {
            to,
            from,
            route,
            dir,
            reason,
            task,
            task_file,
            transcript,
            mode,
            detached,
            json,
        } => {
            let workdir = dir.unwrap_or(std::env::current_dir()?);
            let mode_parsed: LaunchMode = mode.parse()?;
            let target_id = if to == "auto" {
                let rname = cfg.resolve_route_name(route.as_deref(), Some(&workdir));
                let mut ex = BTreeSet::new();
                if let Some(ref f) = from {
                    ex.insert(f.clone());
                }
                let dec = select_next_profile(
                    &cfg,
                    &secrets,
                    &state,
                    &rname,
                    &ex,
                    mode_parsed != LaunchMode::Print,
                    None,
                    Utc::now(),
                )?;
                dec.selected
                    .with_context(|| format!("路由「{rname}」没有可用目标 Agent"))?
            } else {
                if !cfg.profiles.contains_key(&to) {
                    bail!("找不到目标档位「{to}」，请先用 `lilt profile list` 查看。");
                }
                to
            };

            let target_profile = &cfg.profiles[&target_id];
            let task_text = if let Some(tf) = task_file {
                Some(fs::read_to_string(&tf).with_context(|| format!("读取 {} 失败", tf.display()))?)
            } else {
                task
            };
            let transcript_resolved = transcript.or_else(|| find_latest_claude_transcript(&workdir));
            let from_agent = from
                .as_ref()
                .and_then(|fid| cfg.profiles.get(fid))
                .map(|p| p.agent.clone());

            let packet = create_handoff(
                paths,
                CreateHandoffInput {
                    from_profile: from,
                    from_agent,
                    to_profile: target_id.clone(),
                    to_agent: target_profile.agent.clone(),
                    workdir: &workdir,
                    reason,
                    task_summary: task_text,
                    extra_context: None,
                    transcript_path: transcript_resolved.as_deref(),
                    notify_target: cfg.defaults.notify_target.clone(),
                },
            )?;

            let outcome = dispatch_handoff(paths, &cfg, &secrets, &packet, mode_parsed, detached)?;
            if json {
                print_json(&serde_json::json!({
                    "packet": packet,
                    "dispatch": outcome,
                }))?;
            } else {
                println!("已创建交接单：{}", packet.id);
                println!("交接目标：{} ({})", target_profile.label, target_profile.agent);
                println!("交接文件：{}", packet.brief_path);
                println!("执行结果：{} [{}]", outcome.detail, outcome.mode_used);
                println!("启动命令：{}", outcome.command_preview);
            }
            Ok(())
        }
        HandoffCmd::List { limit, json } => {
            let packets = list_packets(paths, limit)?;
            if json {
                print_json(&packets)?;
            } else if packets.is_empty() {
                println!("暂无交接单记录。");
            } else {
                for p in packets {
                    println!(
                        "  {} [{:?}] {} → {} | {} | {}",
                        p.id,
                        p.status,
                        p.from_profile.as_deref().unwrap_or("-"),
                        p.to_profile,
                        p.workdir,
                        p.reason
                    );
                }
            }
            Ok(())
        }
        HandoffCmd::Show { id, brief, json } => {
            let p = load_packet(paths, &id)?;
            if json {
                let brief_content = fs::read_to_string(&p.brief_path).ok();
                print_json(&serde_json::json!({
                    "packet": p,
                    "brief": brief_content,
                }))?;
            } else if brief {
                let text = fs::read_to_string(&p.brief_path)?;
                print!("{text}");
            } else {
                println!("交接单：{}（状态：{:?}）", p.id, p.status);
                println!("链路：{} → {} ({})", p.from_profile.as_deref().unwrap_or("-"), p.to_profile, p.to_agent);
                println!("目录：{}", p.workdir);
                println!("原因：{}", p.reason);
                println!("文件：{}", p.brief_path);
                if let Some(s) = &p.summary {
                    println!("结果摘要：{s}");
                }
                if let Some(l) = &p.launch_info {
                    println!("启动信息：{l}");
                }
            }
            Ok(())
        }
        HandoffCmd::Accept { id, json } => {
            let p = update_status(paths, &id, HandoffStatus::Accepted, None, None)?;
            if json {
                print_json(&p)?;
            } else {
                println!("交接单 {} 已标记为 Accepted（已接手）。", p.id);
            }
            Ok(())
        }
        HandoffCmd::Done { id, summary, json } => {
            let p = update_status(paths, &id, HandoffStatus::Completed, Some(summary), None)?;
            if json {
                print_json(&p)?;
            } else {
                println!("交接单 {} 已完成，并已向 coordinator 邮箱发送完工回报。", p.id);
            }
            Ok(())
        }
    }
}

fn cmd_mail(paths: &AppPaths, action: MailCmd) -> Result<()> {
    match action {
        MailCmd::Send {
            to,
            from,
            kind,
            subject,
            body,
            body_file,
            handoff,
            json,
        } => {
            let text = read_body(body, body_file)?;
            let parsed_kind: MailKind = kind.parse()?;
            let msg = send_mail(paths, parsed_kind, from, to, subject, text, handoff, None)?;
            if json {
                print_json(&msg)?;
            } else {
                println!("已发送协作消息 {} → {}", msg.id, msg.to);
            }
            Ok(())
        }
        MailCmd::Check { to, peek, json } => {
            let msgs = check_mail(paths, to.as_deref(), peek)?;
            if json {
                print_json(&msgs)?;
            } else if msgs.is_empty() {
                println!("没有未读协作消息。");
            } else {
                for m in msgs {
                    println!(
                        "[{}] {:?} {} → {} | {}\n{}\n",
                        m.id, m.kind, m.from, m.to, m.subject, m.body
                    );
                }
            }
            Ok(())
        }
        MailCmd::List {
            to,
            unread,
            limit,
            json,
        } => {
            let msgs = list_mail(paths, to.as_deref(), unread, limit)?;
            if json {
                print_json(&msgs)?;
            } else if msgs.is_empty() {
                println!("邮箱为空。");
            } else {
                for m in msgs {
                    let flag = if m.read_at.is_some() { "已读" } else { "未读" };
                    println!(
                        "  {} [{}] {:?} {} → {} | {}",
                        m.id, flag, m.kind, m.from, m.to, m.subject
                    );
                }
            }
            Ok(())
        }
        MailCmd::Reply {
            id,
            from,
            body,
            body_file,
            json,
        } => {
            let text = read_body(body, body_file)?;
            let msg = reply_mail(paths, &id, from, text)?;
            if json {
                print_json(&msg)?;
            } else {
                println!("已回复 {}（新消息 {} → {}）", id, msg.id, msg.to);
            }
            Ok(())
        }
    }
}

fn cmd_watch(paths: &AppPaths, action: WatchCmd) -> Result<()> {
    let cfg = Config::load_or_default(paths)?;
    let secrets = SecretStore::load(paths)?;
    let mut state = RuntimeState::load(paths)?;

    match action {
        WatchCmd::Scan { dir, json } => {
            let ws = watch::WatchState::load(paths)?;
            let hits = watch::scan_quota_hits(&cfg, &ws, dir.as_deref())?;
            if json {
                print_json(&hits)?;
            } else if hits.is_empty() {
                println!("未发现最近撞限额停住的会话。");
            } else {
                println!("发现 {} 个撞限额会话：", hits.len());
                for h in hits {
                    let tag = if h.already_handled { "已交接" } else { "待处理" };
                    println!("  • [{}] {} | {} | {}", tag, h.agent, h.workdir, h.notice);
                }
            }
            Ok(())
        }
        WatchCmd::Tick {
            dry_run,
            mode,
            force_cross_agent,
            dir,
            notify_to,
            json,
        } => {
            let parsed_mode: LaunchMode = mode.parse()?;
            let res = watch::run_tick(
                paths,
                &cfg,
                &secrets,
                &mut state,
                parsed_mode,
                dry_run,
                force_cross_agent,
                dir.as_deref(),
                notify_to,
            )?;
            if json {
                print_json(&res)?;
            } else if res.is_empty() {
                println!("本轮无待交接的限额中断会话。");
            } else {
                for r in res {
                    println!("  • [{}] {} — {}", r.action, r.workdir, r.detail);
                }
            }
            Ok(())
        }
        WatchCmd::Daemon {
            interval,
            mode,
            force_cross_agent,
            notify_to,
        } => {
            let parsed_mode: LaunchMode = mode.parse()?;
            let sleep_secs = interval.max(15);
            eprintln!("lilt watch daemon 已启动（每 {sleep_secs} 秒巡检一次，按 Ctrl+C 停止）…");
            loop {
                let cfg_now = Config::load_or_default(paths)?;
                let sec_now = SecretStore::load(paths)?;
                let mut st_now = RuntimeState::load(paths)?;
                if let Ok(res) = watch::run_tick(
                    paths,
                    &cfg_now,
                    &sec_now,
                    &mut st_now,
                    parsed_mode.clone(),
                    false,
                    force_cross_agent,
                    None,
                    notify_to.clone(),
                ) {
                    for r in res {
                        if r.action == "handed_off" || r.action == "no_candidate" {
                            eprintln!("[watch] {} {} — {}", r.action, r.workdir, r.detail);
                        }
                    }
                }
                std::thread::sleep(Duration::from_secs(sleep_secs));
            }
        }
        WatchCmd::Install {
            interval,
            mode,
            json,
        } => {
            let msg = watch::install_service(interval, &mode)?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "message": msg }))?;
            } else {
                println!("{msg}");
            }
            Ok(())
        }
        WatchCmd::Uninstall { json } => {
            let msg = watch::uninstall_service()?;
            if json {
                print_json(&serde_json::json!({ "ok": true, "message": msg }))?;
            } else {
                println!("{msg}");
            }
            Ok(())
        }
    }
}

fn read_body(body: Option<String>, body_file: Option<PathBuf>) -> Result<String> {
    if let Some(file) = body_file {
        return fs::read_to_string(&file).with_context(|| format!("读取 {} 失败", file.display()));
    }
    if let Some(b) = body {
        return Ok(b);
    }
    bail!("必须提供 --body 或 --body-file。");
}

fn print_json<T: Serialize>(value: &T) -> Result<()> {
    println!("{}", serde_json::to_string_pretty(value)?);
    Ok(())
}
