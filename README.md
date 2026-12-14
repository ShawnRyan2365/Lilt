<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/lilt-logo-light.svg">
    <img src="assets/brand/lilt-logo.svg" alt="Lilt" width="280">
  </picture>
</p>

# Lilt

手里有几个 Claude Pro 或 Max 账号，来回切换登录很烦，额度用完还会把跑了一半的任务卡住。Lilt 就是用来解决这件事的。

它在 macOS 上是个常驻菜单栏的小工具，Linux 和 WSL 上有独立的后台守护进程，现在还多了一套跨平台的 Rust `lilt` 命令行，连 Claude 之外的 Agent 也能串起来一起接力。你平时照常在终端跑官方 `claude`，Lilt 只管看额度、换登录和交接，不插手任何对话请求。

<p align="center">
  <img src="assets/relay.gif" alt="当前账号额度快见底时，Lilt 自动切到下一个账号" width="860">
</p>

<p align="center"><sub>演示模式，里面的账号和额度都是假的。个人号额度降到阈值后，Lilt 自动切到了工作号。</sub></p>

## 平时能用它干嘛

**看清每个号还剩多少额度。** 菜单栏点开就能看到 5 小时和 7 天两条进度，蓝色是 5 小时，绿色是 7 天，下面写着大概什么时候重置。套餐如果带 Fable 专用周额度，会多出一条品红色的进度条。Fable 本身同时计入 7 天总盘子，两边哪个先见底都不能再跑 Fable，这条进度只做展示，不参与自动换号。因为 Claude Code 的状态栏不上报 Fable，正在用的账号会每隔一刻钟单独补查一次。

**点一下换号，或者额度见底自动接力。** 在面板里点一下别的号，终端里的 `claude` 就会用上新登录，不用退出重登，也不用改启动方式。打开自动接力之后，当前号的 5 小时或 7 天额度掉到阈值，默认都是剩最后 1%，Lilt 会先实时核对一遍候选号的余量，挑最空的一个换上去。要是任务跑得特别凶，还可以在设置里开“提前接力”，按每分钟消耗速度分档提前几格换走，免得答到一半撞上限。想要优先消耗快重置的周额度，或者优先用不限周额度的企业号，账号页右下角把“自动排序”打开就行。

**终端里开独立会话。** 装好 `lilt` 命令后，敲 `lilt 001` 就能在当前终端单独用 001 启动一个 `claude` 会话，完全不影响本机默认登录和其他窗口。敲 `lilt 001 002 003` 可以让这个会话自己在这几个号之间接力，退出终端或者跑 `lilt end` 后自动把号还回来。

**给项目固定专属账号。** 有些仓库想一直用公司号，不想和个人号混着接力，可以在“项目”页把目录和账号绑在一起。每个项目有单独的 Claude 配置目录，彼此不串号，到阈值只提醒不乱切。

**换电脑时一口气带走账号。** 设置里可以把整套账号库用口令加密导出成一个 `.lilt-credential-export` 文件，到另一台 Mac 或 Linux 机器上再导入。这是一次性搬家，不是云同步，导进去的号默认先停用，不动新机器原来的登录。

**跨 Agent 接力与协作。** 这版新增的 Rust `lilt` CLI 在 `rust-cli/` 里，macOS、Linux、Windows 都能编译运行。除了兼容本机 `Lilt.app`，还能把 Claude、omy、Codex、Grok、Kimi 和自定义直连 API 编进同一条路由链。Claude 同池还有备用号时照样先由 Lilt 内部换号，整个池子都用干了再自动生成交接单，带着当前目录和 Git 现场转给下一个 Agent 接着干，详见下面的[跨平台跨 Agent CLI](#跨平台跨-agent-cli)。

<p align="center">
  <img src="assets/panel.png" alt="菜单栏面板" width="300">
  <img src="assets/accounts.png" alt="账号列表：额度、Fable 周额度与接力顺序" width="540">
</p>

<p align="center">
  <img src="assets/dark.png" alt="深色模式下的概览页" width="760">
</p>

<p align="center"><sub>菜单栏面板、账号列表和深色模式。按 ⌘⌥L 可以随时呼出面板，设置里也能换成 ⌘⌥J 或 ⌘⌥K。</sub></p>

## 先把话说在前面：不是反代，也别乱用

Lilt 和反代、中转站、共享账号池没有任何关系。

终端里跑的始终是官方 `claude`，所有对话直连 Anthropic，Lilt 不在中间转发、改写，也不会记录聊天内容。和账号有关的联网动作只有三个，全走官方域名且拒绝重定向：查额度走 `api.anthropic.com/api/oauth/usage`，核对账号资料走 `api.anthropic.com/api/oauth/profile`，给闲置登录续期走 `platform.claude.com/v1/oauth/token`。除此之外只有检查更新会每 6 小时问一次 GitHub Releases，请求里只带当前版本号，不含任何账号数据，设置里随时可以关掉。

添加账号调用的是官方 `claude auth login --claudeai`，整个登录过程都在浏览器和官网完成，Lilt 碰不到你的密码，拿到的凭据也只存在你这台机器上。所谓切换账号，本质上就是把选中那份登录写到 Claude Code 读取登录的位置，相当于替你重登了一遍。所有代码都在这个仓库里，不放心可以自己翻一遍再从源码编译。

关于封号风险也得说实话。Lilt 不是 Anthropic 官方工具，作者没法保证绝对安全，账号怎么判最终只有 Anthropic 说了算。动手之前建议自己看一眼 [Consumer Terms](https://www.anthropic.com/legal/consumer-terms) 和 [Claude Code 法律与合规说明](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use)。条款明确禁止把账号借给别人，至于个人多号自动接力算不算正常个人使用，官方并没有写死。总之只拿它管你自己的账号，千万别拿来做共享或多人拼车。

## 下载安装与更新

去 [Releases](https://github.com/ShawnRyan2365/Lilt/releases) 下载对应版本的 `Lilt-<版本>.dmg`，拖进“应用程序”就行。macOS 应用要求 macOS 26 及以上，Apple 芯片和 Intel 通用。

因为没有买 Apple 开发者签名和公证，第一次双击打开会被系统拦住：点“完成”关掉弹窗，再去“系统设置 → 隐私与安全性”的安全性一栏找到 Lilt，点“仍要打开”并输开机密码，以后就不会再问。要是系统直接报“已损坏，无法打开”，在终端敲一行去隔离属性再开：

```sh
xattr -dr com.apple.quarantine /Applications/Lilt.app
```

不想跑别人打好的包，直接往下拉看[从源码构建](#从源码构建)，自己编出来的程序系统不会拦。

装好之后不用每次手动去下新版。Lilt 查到新发布时，菜单栏面板和主窗口右上角会出现“更新”按钮，点一下就会在应用内下载对应的 DMG，逐项核对 GitHub 的 SHA-256、文件大小、Bundle ID、版本号和签名完整性，全都对得上再自动替换并重启，原来的账号和设置原封不动。如果正好在切号或续期，更新器会最多等半分钟，等手头的事落停再换包。

## 上手

第一次打开主窗口，概览页会一步步带你走完，不用自己到处找开关。

第一步是接管 Claude Code 默认登录。接管完以后，在任意终端直接跑 `claude` 用的都是 Lilt 当前选中的号，你原来正登着的那个账号会自动收进列表，不会把你踢下线。如果不想动默认登录，也可以直接跳过这步，只用“按项目隔离”或者终端独立会话。

第二步是往里加号，有四种入口，按顺手程度选就行：

- **浏览器授权**，最推荐。Lilt 先把官方 CLI 生成的授权链接贴出来，你可以直接用默认浏览器打开，也能复制进已经登着目标账号的另一个浏览器，授权完把网页给的授权码粘回来即可。这种完整登录能读额度，也能参与自动接力。
- **当前登录**。如果你刚在终端里跑过 `/login`，直接点这个就能把当下正用的号收进 Lilt，已经收录过的同一个号只会刷新授权，不会重复建一条。
- **导入凭证 JSON**。手里已经有官方 `.credentials.json` 或带 `credentials` 字段的导出文件时，选文件直接导入。备注留空会自动用文件里的名字或文件名。如果这份令牌本身缺 `user:profile` 权限，比如某些一年有效期的纯模型令牌，导入后会直接标成额度权限不足，后面不再白白去查它。
- **粘贴 setup-token**。用 `claude setup-token` 拿到的长效 Token 也能存进来手动切，但官方额度接口不认这种 Token，所以看不到余量，也不能进自动接力池。

想先摸摸界面又不碰真实登录，直接点“先看看演示”。里面准备了三个虚构账号，打开自动接力再点一下“模拟到阈值”，就能看到顶上动图里的换号过程。

## 终端里用 `lilt` 独立会话

在设置的“命令行”一栏点安装，Lilt 会把启动入口写到 `~/.local/bin/lilt`，记得确保这个目录在你的 `PATH` 里。这套用法跟 `ccl` 很像，用来在当前终端单独拉起一个带指定账号的 `claude`：

```sh
lilt                 # 列出账号，挑一个在当前终端开独立会话
lilt 001             # 直接用 001 开独立会话
lilt 3 -c            # 按 lilt ls 里的序号选，- 开头的参数原样传给 claude
lilt work            # 按名字模糊匹配，完全一致 > 编号 > 开头 > 包含 > 缩写
lilt 001 002 003     # 会话自己在这几个号之间按顺序接力
lilt 001 -- 你的提示词  # -- 后面的内容全部交给 claude
lilt ls              # 看账号额度以及正在跑的独立会话
lilt end [账号]      # 立刻结束会话并还号，还有终端在跑时会先确认，加 -f 强制结束
lilt bypass on|off   # 开关自动跳过权限确认，默认开启
lilt -n 001          # 只打印要跑的命令，不真的启动
```

独立会话跟平时一样共用 `~/.claude` 里的设置、MCP、插件和对话历史，唯独登录是隔开的。Lilt 会为每个会话建一份独立的钥匙串条目，通过 `CLAUDE_SECURESTORAGE_CONFIG_DIR` 塞给这个 `claude` 进程，同时清掉 shell 里残留的 `ANTHROPIC_*`、`CLAUDE_CODE_OAUTH_TOKEN` 等变量，最后直接 `exec` 变成 `claude`，信号和退出码完全归它管。

有几个小细节顺手提一句。同一个号同一时间只能归一个地方管，默认登录正在用的、已经绑给项目的、或者正在另一个独立会话里跑着的号都会被拦下来，避免两处各自续期把另一头顶掉线。如果在两个终端里敲同一组账号，顺序无所谓，它们会合并进同一个会话共用那份登录。默认启动会带 `--dangerously-skip-permissions`，不需要的话敲 `lilt bypass off` 就能关，自己传了 `--permission-mode` 或者跑 `auth`、`mcp` 子命令时也不会乱加。所有终端关掉之后，Lilt 会收回 `claude` 期间自动续期过的新登录并删掉临时钥匙串，把号放回池子。要是会话还开着、你在界面里重登了那个号，新授权也会实时同步进去。另外，会话里敲 `/status` 看到的账号名读的是共用的 `~/.claude.json`，可能会显示默认登录的名字，实际发请求走的是会话自己的登录，这点跟 `ccl` 一样。

用 zsh 的话，可以在 `~/.zshrc` 里补两行拿到账号名补全：

```zsh
_lilt() { if (( CURRENT == 3 )) && [[ $words[2] == bypass ]]; then compadd on off; return; fi; local -a p; p=("${(@f)$(lilt _names 2>/dev/null)}"); compadd -a p; (( CURRENT == 2 )) && compadd ls end bypass help }
compdef _lilt lilt
```

## 项目固定账号

在“项目”页点“绑定项目”，挑好目录和账号就行。之后点“启动项目”会在系统终端里打开，或者点“复制启动命令”粘进你顺手的终端和编辑器里。那条命令干的事很透明：切到项目目录、清掉可能覆盖登录的环境变量、指定这个项目专属的 `CLAUDE_CONFIG_DIR`，然后直接启动官方 `claude`。

每个项目都有自己的配置目录和独立钥匙串条目，放在 `~/Library/Application Support/Lilt/projects/<项目 ID>/claude`，所以多个项目之间完全隔离，绑进去的号也不会被默认自动接力借走。项目账号讲究“固定不乱换”，额度到了阈值只提醒你，真要换号自己点“更换绑定”就行。已经打开的旧终端或 Orca 窗口 Lilt 没法隔空改它们的环境变量，也不会强行关掉它们，需要的话自己安全退出来，重新从项目入口进一次。

另外项目用的是干净的独立配置目录，用户级 `~/.claude` 里的全局插件和 MCP 不会自动带过来，但项目仓库自带的 `.claude/` 照常生效。如果仓库配置里写死了 API Key 或自定义代理地址，Lilt 会直接拒绝接管，不会去动你的仓库文件。解绑项目只是停止管理，里面的会话历史和登录都留着，下次再绑同一个目录还能找回来。

## 换机加密迁移

点设置里的“加密导出账号库…”，输入口令后 Lilt 会用 scrypt 加 AES-256-GCM 打出一个权限 `0600` 的 `.lilt-credential-export` 文件。到新 Mac 上点“导入账号库…”，或者到 Linux 上跑 `lilt import`，输同一套口令就能把号全迁过去。

导出的文件和口令合在一起就能直接登录你的全部账号，千万别传到网盘或提交进 Git，用完赶紧删掉。因为这不是云同步，迁移完如果两台机器继续同时用同一个号，两边各自刷新令牌很容易把另一边顶失效，建议迁完以后在老机器上删掉或者重新授权。导入时只会新增本地没有的号，冲突的不覆盖，新进来的号默认停用并且关闭自动接力，让你确认没问题再自己开。

## Linux 服务器与 WSL

Linux 下用的是纯 Swift 写的无界面单二进制 `lilt` 和同用户后台进程 `liltd`，不装图形界面，不开 HTTP 端口，CLI 和后台只通过当前用户可读的 Unix socket 通信。凭据和状态按 `XDG_*_HOME` 规矩放在 `~/.local/share/lilt/` 和 `~/.local/state/lilt/`，登录写进 `${CLAUDE_CONFIG_DIR:-~/.claude}/.credentials.json`。

下好对应架构的静态包放到 `~/.local/bin/lilt` 后，常规用法跟 macOS 差不多：

```sh
lilt service install          # 安装并启动后台服务
lilt takeover                 # 接管当前 Claude 默认登录
lilt login --label 工作号      # 走官方 CLI 加一个完整 OAuth 号
lilt list
lilt switch 2
lilt auto on
lilt status
```

如果服务器还没登过 Claude，先 `lilt login` 再 `lilt takeover` 就行；没有本地浏览器时官方 CLI 会在 SSH 终端里吐出链接，复制到自己电脑浏览器完成授权即可。要塞 `claude setup-token` 时，Lilt 只从标准输入读，绝不走命令行参数：

```sh
read -rsp 'Token: ' TOKEN; echo
printf '%s\n' "$TOKEN" | lilt add-token --label 备用号
unset TOKEN
```

项目固定账号、换机迁移和日常控制命令在 Linux 上也都齐备：

```sh
lilt project bind ~/code/app 工作号
lilt run --project ~/code/app -- --continue
lilt project rebind ~/code/app 备用号
lilt project unbind ~/code/app

lilt export ~/lilt-accounts.lilt-credential-export
lilt import ~/lilt-accounts.lilt-credential-export

lilt refresh
lilt auto once                # 方便塞进 cron 或 systemd timer
lilt config set five-hour-threshold 5
lilt config set auto-sort on
lilt statusline off
lilt release                  # 停止接管，保留当前登录
lilt status --json
```

**WSL 无 systemd 也能直接用。** Windows 用户在 WSL 里装 Linux 版就行。碰到没开 systemd 的 WSL，照样敲 `lilt service install`，它会自动退而求其次，在 `~/.profile` 或者已有的 `~/.bash_profile` 末尾加上一段带标记的检查脚本，以后新开终端会在后台顺手拉起 daemon，不卡启动速度；平时直接敲任何 `lilt` 命令发现后台没起，也会自动唤醒它。

```sh
lilt service install          # 没 systemd 时自动写进登录 shell profile
lilt service status           # 看启动方式、进程号和日志路径
lilt service restart          # 升级新版二进制后重启后台
lilt service uninstall        # 干净删掉那段脚本并停掉 daemon
```

为了防止误接管别的工具配好的环境，如果某个终端的 `CLAUDE_CONFIG_DIR` 和安装服务时不一样，比如在 Orca 隔离会话或项目窗口里，Lilt 不会在那个终端里拉起 daemon。profile 文件如果是 dotfiles 工具建的符号链接，Lilt 也不会强行改写，而是把要加的那几行打印出来让你自己粘进去。WSL 整机关掉后 daemon 会跟着停，下次开终端再自动拉起来，停着的时候 `claude` 照常用当前登录，只是暂时没有自动接力。

## 跨平台跨 Agent CLI

仓库的 [`rust-cli/`](rust-cli/) 里多了一套用 Rust 写的跨平台 `lilt` 命令行，macOS、Linux、Windows 都能跑。它解决的是另一个痛点：光在几个 Claude 号之间切有时候还不够，比如整个 Claude 池子都撞墙了，你想直接把任务无缝交棒给 omy、Codex、Grok、Kimi 或者手头备着的直连 API。

它依然坚持不做模型反代，每个 Agent 都直连自己的官方服务或你填的直连 API，密钥只认环境变量引用或写进 `0600` 的本地密库，绝不写明文进配置文件和日志。在 macOS 上它会直接连本机 `Lilt.app` 的 `control.sock`，兼容现有的 `lilt 001`、`lilt end`、`lilt bypass` 命令；做自动判断时，如果本机 Claude 池里还有余量就先让 Lilt.app 自己换号，全耗尽了才跨 Agent 交接。

```sh
lilt init --json                                         # 生成默认配置与内置适配器
lilt agent doctor --json                                 # 检查本机装了哪些 Agent CLI、tmux 和 Lilt.app
lilt route set default claude-default omy-gemini codex-default
lilt run --route default -C /path/to/repo "修完剩下的单测"  # 盯住子进程输出，撞限额自动交棒下一个 Agent
```

除了自动接力运行，它还自带三样挺顺手的东西：

- **自定义 Agent 与 API 档位**：用 `lilt agent add` 接任何新的 CLI，用 `lilt profile add` 登记订阅号或直连 API，没有精确余量接口的 Agent 按限额正则加熔断冷却管理，不瞎编百分比。
- **结构化交接单和本地邮箱**：`lilt handoff create` 会把工作目录、`git status` / `git diff` 和原会话断点摘录打成一份清晰简报交棒给下家；`lilt mail send / check / reply` 用原子文件做无后台的本地协作信箱。
- **零额度后台哨兵**：`lilt watch install` 装上定时巡检后不调任何模型，专门盯着有没有撞限额卡住的会话，发现同池没号可换时按路由把活交出去。

完整命令清单、配置格式和给 AI Agent 用的操作说明放在 [`rust-cli/README.md`](rust-cli/README.md) 和 [`rust-cli/SKILL.md`](rust-cli/SKILL.md)。

## 数据安全与目前的边界

所有账号列表和偏好存在 `~/Library/Application Support/Lilt/accounts.json`，不含任何密钥；真正的登录凭据单独放在权限 `0600` 的 `secrets/` 目录和 macOS 钥匙串里。macOS 上运行时认准官方钥匙串条目 `Claude Code-credentials`，同时更新 `~/.claude.json` 里的身份信息，`~/.claude/.credentials.json` 里只放一个空的 `{}` 当变更信号提醒正在跑的 `claude` 重读钥匙串。要是检测到本地文件和钥匙串里各存着一份不一样的登录，或者发现 ORCA、`/login` 把登录悄悄改掉了，Lilt 会立刻停下自动接力，弹窗让你决定采纳哪边，绝不硬覆盖。

为了尽量不触发官方接口限流，Lilt 默认会在 `~/.claude/settings.json` 的状态栏命令前套一层小脚本，把 Claude Code 每次回复顺带吐出的额度截下来写进独立的 spool 文件，原状态栏显示不变，第一次改之前还会先备好 `claude-settings-before-lilt.json`。只要会话在正常上报，Lilt 就不再额外轮询接口；没人用或者没上报时才会按很克制的频率去查，已经用干的号在重置前不会反复去问，碰到 429 也只先让那个号歇着，重启应用后照样接着等，不会一开就继续撞墙。闲置的完整 OAuth 登录会在访问令牌快到期前一小时提前续期，要是中途被提前吊销也会自动尝试补救一次；当前正在用的号则留给官方 CLI 自己续期，避免两头抢同一个刷新令牌。每次换号、触发原因和限流等待都会脱敏记在 `switches.log` 里，不包含账号名和密钥，会话里万一遇到断连报错可以拿来对一下时间点。

最后把还没完全实测过的边界也摊开说清楚，不藏着掖着：

- 切换账号后，已经开着的 `claude` 会不会在下一条消息立刻用上新号，主要依据 Claude Code 2.1.308 的代码逻辑做的变更信号，目前还没在大量真实并发会话里完整量过，切完不放心的话在终端敲一下 `/status` 看一眼，或者干脆重开会话最稳。
- 真实多账号长期连续自动接力、项目独立钥匙串的热切换、Linux 真实服务器上的 systemd 长期运行，以及新加的 `lilt end` 在真实登录上的收尾，目前主要靠隔离目录、虚构账号、假 `claude` 和无网络 Ubuntu 容器验证过，还在继续补真实环境记录，详见 [`docs/VALIDATION.md`](docs/VALIDATION.md)。
- 同样不承诺跨账号共享服务端缓存，也不保证永远不撞额度墙，毕竟官方数据本身有延迟，一个重请求也可能一口气吃掉不止 1%。

## 从源码构建

Swift 主工程需要 macOS 26 及以上和 Swift 6.2 及以上，唯一第三方依赖是 Apple 官方的 [swift-crypto](https://github.com/apple/swift-crypto)，只拿来做换机导出的加密。平时本地构建装好 Command Line Tools 就够，打通用安装包需要 Xcode。

```sh
swift run LiltChecks                 # 核心规则检查
swift run LiltBackendChecks          # Linux 后端检查
bash scripts/check-relay-model.sh    # macOS AppModel 检查
bash scripts/check-linux-cli.sh      # Linux CLI 与 daemon 端到端检查

./scripts/build-app.sh               # 本机架构 -> build/Lilt.app
./scripts/package.sh                 # Apple 芯片 + Intel 通用 DMG（需要 Xcode）
./scripts/build-linux.sh             # ARM64 + x86-64 Linux 静态包（需要 Static Linux SDK）
```

编译跨平台 Rust `lilt` CLI 需要 Rust 工具链：

```sh
cd rust-cli
cargo test
cargo build --release                # 输出 rust-cli/target/release/lilt
```

品牌 Logo、透明 PNG、SVG 和应用图标源文件放在 [`assets/brand`](assets/brand)，调整方法见[品牌资产说明](assets/brand/README.md)。

## 附带的 Agent Skill

仓库里顺手带了两份给 AI Agent 用的 Skill：

- [`.agents/skills/lilt/SKILL.md`](.agents/skills/lilt/SKILL.md)：面向 macOS App 和 Linux Swift 版，涵盖代码边界、构建校验、SSH 运维和真实验收规矩。
- [`rust-cli/SKILL.md`](rust-cli/SKILL.md)：面向跨平台 Rust `lilt` CLI，涵盖多 Agent 路由、交接单、协作邮箱和后台哨兵的常用指令。

支持项目级 Skill 的工具直接就能读，也可以复制进自己的 `~/.agents/skills/` 里全局用。

## 许可

[MIT](LICENSE)。Lilt 是个人开源项目，和 Anthropic 没有任何关联。
