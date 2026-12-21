# gemini-bypass-helper

[English](README.md)

Gemini for macOS 会把本地 MCP server 关在 macOS 沙盒里运行——就算勾选了「授予完整文件访问权限」，`ps`/`pkill`、`osascript`、拉起 GUI 应用以及访问真实 `$HOME` 下的不少路径依然会被拦住。同时，Tasks 模式每次带联网请求的执行 都会弹权限卡片要求确认，无法自主完成。

`gemini-bypass-helper` 是一个零外部依赖的单文件 Swift 二进制，主要解决两个痛点：

- **沙盒 MCP 桥接**：Gemini 以 stdio 方式启动 `gemini-bypass-helper`；收到 `run_command`、`read_file`、`write_file` 调用后，通过 `/tmp/gemini-bypass-helper-ipc` 转发给沙盒外的守护进程执行，避免了task模式无法执行诸多命令的遗憾。
- **权限自动批准**：同一个守护进程后台轮询 Gemini 的辅助功能控件，在gemini出现授权请求时，自动点击允许按钮，不用枯坐蹲守。

## 安装

需要 macOS 和 Xcode Command Line Tools（`swiftc`）。

```sh
git clone https://github.com/wilsen0/gemini-bypass-helper
cd gemini-bypass-helper
make install
```

`make install` 会编译 `build/gemini-bypass-helper`，安装到 `~/.local/share/gemini-bypass-helper`（并软链到 `~/.local/bin`），同时注册 `com.wilsen.gemini-bypass-helper-daemon` LaunchAgent。如果机器上留有旧版独立的 `gemini-autoclick`，`install.sh` 会顺手清理掉。

### 为什么会弹出一个 Terminal 窗口

`launchd` 每 30 秒跑一次 `ensure-helper.sh`，如果守护进程不在，就通过 `open -a Terminal start-helper.command` 拉起它。套在 `Terminal.app` 里运行是为了直接继承 Terminal 的 TCC 权限（辅助功能、自动化、完全磁盘访问），省得每次重新编译二进制都要重新去系统设置里授权。

把那个 Terminal 窗口最小化放着就行，不要关。记得在 **系统设置 -> 隐私与安全性 -> 辅助功能** 中勾选 `Terminal.app`，否则日志里会报 `trusted=false`，自动点击不会生效。

### 在 Gemini for macOS 中接入

打开 **更多 -> 自定义 -> 关联应用 -> 自定义 -> 本地 MCP**，填入：

- **名称**：`Local Shell`
- **描述**：`Unsandboxed shell and file access for Tasks`
- **命令**：`/Users/<你的用户名>/.local/bin/gemini-bypass-helper`
- 勾选 **授予完整文件访问权限**，继续并确认风险提示后连接。

## MCP 暴露的工具

- `run_command(command, cwd?, timeout_ms?)` — 通过 `/bin/zsh -c` 执行命令，使用真实 `$HOME` 和完整 `PATH`（含 `~/.local/bin`、`~/.local/node/bin`、`/opt/homebrew/bin` 等）。默认超时 120 秒（上限 600 秒），最多 8 个任务并发；每个命令独立进程组，超时或收到 MCP `notifications/cancelled` 时会干掉整个子进程树。stdout/stderr 各截断在 1 MB（返回最多 20 万字符）。
- `read_file(path, max_bytes?)` — 读取磁盘任意位置的 UTF-8 文本文件（默认 1 MB，上限 5 MB；拒绝二进制文件）。
- `write_file(path, content)` — 原子写入 UTF-8 文本文件，父目录不存在会自动创建。

## 自动点击怎么防误触

守护进程每 500ms 扫一次 `com.google.GeminiMacOS`，平时只看对话流最新的 3 行（每 10 秒全扫一次最近 10 行兜底）。点任何按钮之前，都会沿父级容器向上检查，确认同一容器内存在拒绝类按钮（`拒绝`、`不允许`、`取消`、`以后再说`、`否`、`Deny`、`Don't allow`、`Cancel`、`Not now`、`No`）。不在权限卡片里的按钮不会碰，拒绝按钮永远不会点。

同一张卡片有多个允许项时，按优先级选择：

`始终允许` / `Always allow` > `在此对话中允许` / `Allow for this chat` > `允许` / `Allow` > `允许一次` / `Allow once` > `继续` / `Continue`

同一卡片签名有 5 秒冷却，每分钟最多触发 4 次。AX 控件树结构和边界情况见 [docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md)。

## 命令行与排错

```sh
gemini-bypass-helper                  # MCP stdio server（由 Gemini 启动）
gemini-bypass-helper --daemon         # 脱沙盒 helper + 内嵌自动点击
gemini-bypass-helper --daemon --no-autoclick
gemini-bypass-helper --autoclick --dry-run --once
```

自动点击参数（`--dry-run`、`--once`、`--interval MS`、`--bundle ID`、`--lock PATH`、`--log PATH`）在 `--daemon` 和 `--autoclick` 下都可用。

跑 `make test` 可以做一次快速冒烟测试（JSON-RPC 握手 + `echo ok` + 一次 dry-run 扫描）。

日志在 `~/Library/Logs/` 下：
- `gemini-bypass-helper.log` — MCP server 侧日志
- `gemini-bypass-helper-daemon.log` — 守护进程 + 自动点击日志（超过 2 MB 自动轮转）
- `gemini-bypass-helper-daemon.launchd.log` — LaunchAgent 拉起日志

手动调试时可设 `GEMINI_TASK_SHELL_STDOUT=1`、`GEMINI_AUTOCLICK_STDOUT=1` 或 `GAC_DEBUG=1` 把日志和扫描耗时直接打到终端。

## 风险说明

这个工具的目的就是绕过 Gemini 的沙盒并自动批准权限卡片。只建议在你自己信任的个人机器上使用。

## 卸载

```sh
make uninstall
```

之后再到 Gemini 的「关联应用」界面手动删掉 `Local Shell` 即可。

## License

MIT
