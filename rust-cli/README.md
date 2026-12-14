# Lilt Rust CLI

跨平台的 Rust 单二进制 `lilt`，macOS、Linux、Windows 都能直接编译运行。

如果你不只用 Claude，平时还会轮着开 omy、Codex、Grok、Kimi 或者备用的直连 API，这个命令行可以把它们编成一条接力路由。它和 Lilt 主应用一样不做模型反代，每个 Agent 始终直连自己的官方服务或你配的直连 API，密钥只走环境变量或本地 `0600` 密库，绝不写明文进配置、交接单和日志。

在 macOS 上它会自动连本机 `Lilt.app` 的 `control.sock`，兼容原有的 `lilt 001`、`lilt end`、`lilt bypass` 等独立会话命令；同池 Claude 还有备用号时先交给 `Lilt.app` 内部切号，整个池子都用干了再跨 Agent 交接。

## 编译与测试

```sh
cargo test
cargo build --release
# 产物在 target/release/lilt，可以复制到 ~/.local/bin/lilt
```

## 常用工作流

所有子命令都支持 `--json`，方便给脚本或 AI Agent 调用。

```sh
# 1. 初始化默认配置并检查本机环境
lilt init --json
lilt agent doctor --json
lilt status --json

# 2. 编一条跨 Agent 接力路由，也可以按目录单独绑定
lilt route set default claude-default omy-gemini codex-default --json
lilt route set coding codex-default omy-gemini claude-default --dir /path/to/repo --json

# 3. 接力跑任务：盯住子进程输出，撞限额自动置入冷却并交棒下一个 Agent
lilt run --route default -C /path/to/repo "把剩下的单测修通"

# 4. 手动建一份带 Git 现场和断点摘录的结构化交接单
lilt handoff create --to auto --from claude-default -C /path/to/repo \
  --reason "Claude 5 小时额度耗尽" \
  --task "继续补完支付回调单测" \
  --mode print --json

# 5. 无后台本地协作邮箱
lilt mail send --to omy-gemini --from claude-default --kind handoff \
  --subject "请接手收尾" --body "交接单见 ho_xxxx" --handoff ho_xxxx --json
lilt mail check --to omy-gemini --json

# 6. 零额度消耗的后台接力哨兵
lilt watch scan --json
lilt watch tick --dry-run --json
lilt watch install --interval 60 --mode auto
```

需要新增其他 Agent CLI 或直连 API 档位时，看同目录的 [`SKILL.md`](SKILL.md) 里有完整示例和参数说明。
