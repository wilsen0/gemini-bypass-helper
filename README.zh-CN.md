# gemini-bypass-helper

[English](README.md)

Gemini for macOS 会把本地 MCP server 关在 macOS 沙盒里运行——就算勾选了「授予完整文件访问权限」，`ps`/`pkill`、`osascript`、拉起 GUI 应用以及访问真实 `$HOME` 下的不少路径依然会被拦住。同时，Tasks 模式每次带联网请求的执行都会弹权限卡片要求确认，无法自主完成。

`gemini-bypass-helper` 是一个零外部依赖的单文件 Swift 二进制，主要解决两个痛点：

- **沙盒 MCP 桥接**：Gemini 以 stdio 方式启动 `gemini-bypass-helper`；收到 `run_command`、`read_file`、`write_file` 调用后，通过 `/tmp/gemini-bypass-helper-ipc` 转发给沙盒外的守护进程执行，避免了 Tasks 模式无法执行诸多命令的遗憾。
- **权限自动批准**：同一个守护进程后台轮询 Gemini 的辅助功能控件，在 Gemini 出现授权请求时，自动点击允许按钮，不用枯坐蹲守。

## 安装

需要 macOS 和 Xcode Command Line Tools（`swiftc`）。

```sh
git clone https://github.com/wilsen0/gemini-bypass-helper
cd gemini-bypass-helper
make install
```

`make install` 会编译 `build/gemini-bypass-helper`，安装到 `~/.local/share/gemini-bypass-helper`（并软链到 `~/.local/bin`），同时注册一个 LaunchAgent 让守护进程保持运行。

### 为什么会弹出一个 Terminal 窗口

LaunchAgent 每 30 秒检查一次，如果守护进程不在，就通过 `open -a Terminal` 拉起它。套在 `Terminal.app` 里运行是为了直接继承 Terminal 的 macOS TCC 权限（辅助功能、自动化、完全磁盘访问），省得每次重新编译二进制都要重新去系统设置里授权。

把那个 Terminal 窗口最小化放着就行，不要关。记得在 **系统设置 -> 隐私与安全性 -> 辅助功能** 中勾选 `Terminal.app`，否则日志里会报 `trusted=false`，自动点击不会生效。

### 在 Gemini for macOS 中接入

打开 **更多 -> 自定义 -> 关联应用 -> 自定义 -> 本地 MCP**，填入：

- **名称**：`Local Shell`
- **描述**：`Unsandboxed shell and file access for Tasks`
- **命令**：`/Users/<你的用户名>/.local/bin/gemini-bypass-helper`
- 勾选 **授予完整文件访问权限**，继续并确认风险提示后连接。

## MCP 暴露的工具

- `run_command(command, cwd?, timeout_ms?)` — 通过 `/bin/zsh -c` 执行命令，使用真实 `$HOME` 和常见 `PATH`（含 Homebrew、`~/.local/bin` 等）。默认超时 120 秒（上限 600 秒），最多 8 个任务并发；每个命令独立进程组，超时或收到 MCP 取消信号时会干掉整个子进程树。stdout/stderr 各截断在 1 MB（返回最多 20 万字符）。
- `read_file(path, max_bytes?)` — 读取磁盘任意位置的 UTF-8 文本文件（默认 1 MB，上限 5 MB；拒绝二进制文件）。
- `write_file(path, content)` — 原子写入 UTF-8 文本文件，父目录不存在会自动创建。
- `goal(enabled)` — 开关当前对话的 Goal 模式。开启后，Gemini 停下来时它会自动替你发“继续”。

如果守护进程未运行，工具调用会自动回退到本地（沙盒内）执行，不会卡死。

## 自动点击怎么防误触

守护进程每 2 秒扫一次 `com.google.GeminiMacOS`，平时只看对话流最新的 3 行（每 10 秒全扫一次最近 10 行兜底）。点任何按钮之前，都会沿父级容器向上检查，确认同一容器内存在拒绝类按钮（`拒绝`、`不允许`、`取消`、`以后再说`、`否`、`Deny`、`Don't allow`、`Cancel`、`Not now`、`No`）。不在权限卡片里的按钮不会碰，拒绝按钮永远不会点。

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

### 报 `not-found` / Local Shell 没连上

如果任务对话里提示 `custom_local_mcp__local-xxxx:run_command` 之类的工具 `not-found`：

1. 确认当前对话是 **任务** 模式，而不是普通「对话」模式。
2. 检查 `~/.gemini/config/mcp_config.json`。如果它是空文件或损坏的 JSON，Gemini 会报 `Failed to decode mcp_config.json`，刷新本地 MCP 注册表时会把自定义本地 MCP 丢掉。修复命令：

   ```sh
   mkdir -p ~/.gemini/config
   printf '{\n  "mcpServers": {}\n}\n' > ~/.gemini/config/mcp_config.json
   chmod 600 ~/.gemini/config/mcp_config.json
   ```

3. 退出并重新打开 Gemini，然后**新开**一个任务对话（旧对话可能还缓存着失败的工具列表）。

### 内置策略拦截回环地址或钥匙串

如果 Gemini 内置的 `client:run_command` 访问本地地址（如 `http://127.0.0.1:10086`）返回 `POLICY_DECISION_DENY`，或者某个 CLI 读不到 macOS 钥匙串（例如 `colab status` 报 `Can't get password from keychain`），让 Gemini 改用 **Local Shell 的 `run_command`** 即可，它不受沙盒和该策略限制。常用示例：

- Kimi WebBridge：`curl -s http://127.0.0.1:10086/status`
- Colab CLI：用 ADC 跳过钥匙串：`colab --auth=adc status`

## Goal 模式

Gemini 做长任务，常常做一阵就停下来，问你要不要接着做。你在旁边，就回一句继续；你不在，它就在那儿等着。

Goal 模式干的就是这么一件事：替你回这一句。

在任务对话里说“开启 goal 模式”，Gemini 就会调用 `goal` 工具。这之后，只要那个对话没有在跑命令、没有在等定时任务、也没有权限卡片悬着，安静了十几秒，它就会往输入框里填上“继续”，发出去。

它不替你想，也不替你做。只是在 Gemini 停下来的地方，替你答一声。直到 Gemini 说做完了，或者说卡住了，或者你先烦了，叫它停。

停的法子有两种：跟 Gemini 说“关闭 goal 模式”，或者在终端里运行 `gemini-bypass-helper --goal-off`。它只认开启时的那个对话，你切去别的对话，它就不吭声。一次最多自动发 200 次“继续”，再多就不像话了。

设计文档：[docs/goal-mode-design.md](docs/goal-mode-design.md)

## 风险说明

这个工具的目的就是绕过 Gemini 的沙盒并自动批准权限卡片。只建议在你自己信任的个人机器上使用。

## 卸载

```sh
make uninstall
```

之后再到 Gemini 的「关联应用」界面手动删掉 `Local Shell` 即可。

## License

MIT
