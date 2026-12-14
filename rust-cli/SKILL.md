---
name: lilt-cli
description: 跨平台 Rust `lilt` CLI 配套技能：管理多种 Agent（Claude、omy/Gemini、Codex、Grok、Kimi、自定义 API/CLI）的账号订阅与 API 档位、自定义路由接力顺序、类 Orca 跨 Agent 结构化交接（handoff）、本地协作邮箱（mail）以及零额度消耗的后台接力哨兵（watch）。当用户要求添加/切换不同 Agent 账号或 API、设置跨 Agent 额度接力路由、把当前未完任务交接给另一个 Agent（如 Claude 额度用完换 omy/Codex 接棒）、收发协作消息、或在无 macOS GUI 的系统上配置 lilt 时使用。不做模型反代或网关转发。
---

# Lilt CLI（跨 Agent 接力、路由、交接与协作）

`lilt` 是一个轻量化、跨平台（macOS / Linux / Windows）的 Rust 单二进制 CLI。各官方 Agent CLI 始终直连各自官方服务或用户指定的直连 API，不做模型反代或流量转发。在 macOS 上同时自动兼容现有 `Lilt.app`（`control.sock` 额度读取与 `lilt 001`/`end`/`bypass` 独立会话命令）。

## 安全红线

- **绝不把明文 API Key / Token 写进 `config.toml`、交接单、邮箱、日志或回复内容。**
- 添加需要密钥的 API 档位时，只允许用 `--secret-from-env <环境变量名>` 或通过管道 `--secret-stdin` 写入 `0600` 密库 `secrets.json`。
- 不修改或伪造 `Lilt.app` 钥匙串；Claude 同池换号交给 Lilt，同池全耗尽后再跨 Agent 交接。
- 没有精确剩余百分比接口的 Agent/API，按“限额信号 + 熔断冷却时长”判定可用性，不虚标百分比。

## 常用工作流（所有命令均支持 `--json`）

### 1. 初始化与体检

```sh
lilt init --json              # 初始化默认配置（内置 claude / omy / codex / api 适配器与默认路由）
lilt agent doctor --json      # 检查本机已安装的 Agent CLI、tmux 与 macOS Lilt.app
lilt status --json            # 总览：Lilt.app 状态、当前路由首选、最近交接单、未读邮箱
lilt ls --json                # 列出全部档位与冷却状态（macOS 下同时列出 Lilt.app 账号）
```

### 2. 添加新 Agent 适配器与账号 / API 档位

添加新 Agent CLI（例如 `grok`、`kimi`、`opencode`）：

```sh
lilt agent add grok \
  --command grok \
  --interactive-arg "{prompt}" \
  --exec-arg "{prompt}" \
  --quota-pattern "(?i)rate limit" \
  --quota-pattern "(?i)quota exceeded" \
  --cooldown-secs 1800 \
  --json
```

添加订阅档位或自定义直连 API 档位：

```sh
# 订阅登录型（例如已登录的 grok / omy / codex）
lilt profile add grok-pro --agent grok --kind subscription --label "Grok 订阅" --priority 40 --json

# 直连 API 型（密钥通过环境变量引用，不落盘）
lilt profile add api-backup \
  --agent api \
  --kind api \
  --label "备用直连 API" \
  --model "claude-sonnet-4-5" \
  --base-url "https://api.example.invalid" \
  --secret-env "ANTHROPIC_API_KEY" \
  --secret-from-env "MY_BACKUP_API_KEY" \
  --json

# 若要把密钥存入本地 0600 密库（不要放在命令行参数里）
printf '%s' "$MY_BACKUP_API_KEY" | lilt profile add api-vault \
  --agent api --kind api --secret-env "ANTHROPIC_API_KEY" --secret-stdin --json
```

手动标记/解除限额冷却：

```sh
lilt profile cooldown claude-default --seconds 1800 --reason "5小时额度耗尽" --json
lilt profile clear-cooldown claude-default --json
```

### 3. 设置跨 Agent 路由规则

```sh
# 设置默认跨 Agent 接力顺序
lilt route set default claude-default omy-gemini codex-default --json

# 为某个项目目录单独绑定路由
lilt route set coding codex-default omy-gemini claude-default --dir /path/to/repo --json

# 查询当前应该派谁干活
lilt route next --dir . --json
```

### 4. 自动接力运行（脱离 Orca，纯 CLI）

`lilt run` 会监控子进程输出：一旦当前 Agent 命中限额正则，自动将其置入熔断冷却、生成带 Git 现场与输出摘要的交接单，并无缝切换给路由链上的下一个 Agent 接着干：

```sh
lilt run --route default -C /path/to/repo "修完剩余单测并跑通验证"
```

### 5. 类 Orca 结构化交接与本地协作邮箱

把当前工作区的未完任务打包成结构化交接单（含工作目录、Git status/diff、原会话断点摘录）并交给另一个 Agent：

```sh
# 自动按路由选下一个可用 Agent，先用 print 预览，或用 tmux / subprocess 直接启动
lilt handoff create --to auto --from claude-default -C /path/to/repo \
  --reason "Claude 5小时额度用完" \
  --task "继续完成支付回调单测，已通过前 3 个用例" \
  --mode auto --json

# 接棒方登记接手与完工
lilt handoff accept <handoff_id> --json
lilt handoff done <handoff_id> --summary "已补完剩余 2 个用例并全部通过" --json
```

跨 Agent 本地协作邮箱（无需常驻进程，每个消息独立原子文件）：

```sh
lilt mail send --to omy-gemini --from claude-default --kind handoff \
  --subject "请接手收尾" --body "交接单见 ho_xxxx" --handoff ho_xxxx --json
lilt mail check --to omy-gemini --json        # 拉取未读并标为已读（加 --peek 只看不标）
lilt mail reply --id msg_xxxx --from omy-gemini --body "已接手处理" --json
```

### 6. 升级版 `jieli` 跨 Agent 接力哨兵

哨兵不调用 AI，零额度消耗。默认在 macOS 上若 `Lilt.app` 同池仍有 Claude 备用号会先等 Lilt 内部接力；同池全耗尽（或非 macOS / 加 `--force-cross-agent`）时自动按路由交接给下一个 Agent：

```sh
lilt watch scan --json                        # 只读扫描最近撞限额的会话
lilt watch tick --dry-run --json              # 演练一轮，看会交接给谁
lilt watch tick --mode auto --json            # 执行一轮真交接
lilt watch install --interval 60 --mode auto  # 安装后台定时任务（launchd / systemd --user）
lilt watch daemon --interval 60 --mode auto   # 任意系统（含 Windows）前台常驻运行
lilt watch uninstall
```

## 给 AI Agent 的操作规范

1. 修改配置前先跑 `lilt status --json` 与 `lilt route list --json` 摸清现状。
2. 替用户执行 `handoff create` 或 `watch tick` 前，若用户没明确要求立刻拉起进程，先用 `--mode print` 或 `--dry-run` 确认目标与命令预览。
3. 收到交接单接棒时，先读 `brief.md`、运行 `lilt handoff accept <id>`，先核对 `git status` 再接着干，绝不重做已完成部分，完工后跑 `lilt handoff done <id> --summary "..."`。
