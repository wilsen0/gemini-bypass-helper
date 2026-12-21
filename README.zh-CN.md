# gemini-bypass-helper

一个 macOS 守护进程，让 **Gemini for macOS**（`com.google.GeminiMacOS`）的
Tasks 模式真正可用，不需要人守着点授权：

1. **无沙盒 shell / 文件能力** —— 本地 MCP 服务器 + helper 守护进程，让 Tasks
   以真实 `HOME`、完整磁盘、联网、`ps`/`pkill`、`osascript`、`open -a`、GUI 等
   执行任意命令。
2. **自动批准权限卡片** —— 内嵌的 Accessibility 自动点击器会在出现权限卡片时
   自动点 **允许 / 始终允许**（联网、文件夹、computer-use、MCP 授权等），Tasks
   不再卡在等待点击。

> ⚠️ **注意：** helper 会以无沙盒方式执行 Gemini Tasks 请求的命令；自动点击器会
> 批准所有它识别出的权限卡片（含联网、浏览器/computer-use、MCP 授权）。
> 这正是本工具的用途，请自行评估风险。

[English README](README.md)

## 为什么需要这两部分？

Gemini Tasks 的内置命令运行在 `sandbox-exec` 沙盒里：

- `$HOME` 被改成 `~/.gemini/users/<user>`，不是真实 home
- 只能写关联文件夹 + 受限 `$HOME` + `/tmp`
- 禁止 `ps`、`kill`、`pkill`、`osascript`、`open -a`、GUI、`pbcopy`、`screencapture`
- PATH 精简（没有 `~/.local/bin`）
- 联网和部分文件夹/computer-use 操作每次都要点授权卡片；权限状态在服务端，
  应用内“始终允许”开关实际不生效

而 Gemini 启动的自定义本地 MCP 服务器本身也在沙盒里——即使勾选“完整文件访问权限”，
`process-info`、信号、AppleEvents 仍被禁。所以本项目让一个守护进程在沙盒外运行
（通过 Terminal.app 拉起，继承 Terminal 的 TCC 权限），MCP 服务器通过 `/tmp`
文件队列与它通信：

```
Gemini Tasks agent
 ├─ 内置工具（沙盒内） ── 权限卡片 ──► 自动点击线程（AX）
 └─ 本地 MCP 服务器（gemini-bypass-helper，沙盒内）
      └─ /tmp/gemini-bypass-helper-ipc（文件队列）
           └─ 守护进程：gemini-bypass-helper-daemon --daemon（沙盒外）
                ├─ 任务队列 → /bin/zsh -c ...（真实 HOME、全盘、联网、ps/pkill/osascript/open）
                └─ 自动点击线程（每 500 ms AX 扫描 → 点允许）
```

两个功能在同一个二进制、同一个守护进程里：一个 LaunchAgent、一个 Terminal 窗口
（可最小化）、一份日志、一把锁。

## 暴露给 Gemini 的工具

| 工具 | 说明 |
| --- | --- |
| `run_command` | 用 `/bin/zsh -c` 执行任意命令。参数：`command`、`cwd?`、`timeout_ms?`（默认 120000，最大 600000），返回 `exit_code`/`stdout`/`stderr` |
| `read_file` | 读取任意文本文件（`path`、`max_bytes?`，默认 1 MB，最大 5 MB） |
| `write_file` | 写入任意文本文件（自动建父目录，`path`、`content`） |

在 Tasks 对话中工具名类似 `custom_local_mcp__<server-id>:run_command`（添加 MCP
时生成的 id，如 `local-296f29`）。MCP 的 `instructions` 会提示模型优先使用它。

## 自动批准行为

内嵌自动点击器使用 macOS Accessibility API：

- 每 500 ms 扫描 Gemini 窗口；只看最新 3 行对话（每 10 秒放宽到最后 10 行兜底）
- 匹配允许按钮（`始终允许`、`在此对话中允许`、`允许`、`允许一次`、`Allow`、
  `Always allow`、`Allow once`、`Continue` 等），优先选择最永久的选项
- **安全门**：只有同一张卡片容器里同时存在拒绝/取消按钮（`拒绝`、`不允许`、
  `取消`、`以后再说`、`Deny`、`Cancel`、`Not now` 等）才会点击；绝不点拒绝按钮
- 同卡片 5 秒冷却，60 秒内连点 4 次后降频
- 每次点击记录在守护进程日志（`[autoclick] PRESS ...` / `OK pressed`）

细节与 AX 树示例：[docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md)、
[docs/ax-tree-sample.txt](docs/ax-tree-sample.txt)。

## 安装

要求：macOS（已登录图形会话）、Xcode Command Line Tools（`swiftc`）、已登录 Gemini。

```sh
git clone git@github.com:wilsen0/gemini-bypass-helper.git
cd gemini-bypass-helper
make install
```

`make install` 会编译 `src/main.swift` + `src/autoclick.swift` 并：

- 安装到 `~/.local/share/gemini-bypass-helper/`
- 在 `~/.local/bin/` 建软链 `gemini-bypass-helper` 和 `gemini-bypass-helper-daemon`
- 写入 LaunchAgent：`~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist`
  （登录自启 + 每 30 秒保活）
- 如果存在旧的独立版 `gemini-autoclick` 安装，会自动清理迁移
- 通过 Terminal.app 启动守护进程（会弹出一个 Terminal 窗口，最小化即可，不要退出 Terminal.app）

然后在 Gemini 里添加本地 MCP：

1. 侧栏 **更多** → **自定义** → **关联应用** → **自定义**
2. 选 **本地 MCP**：
   - 名称：`Local Shell`
   - 说明：`Unsandboxed shell and file access for Tasks`
   - 命令：`/Users/<你>/.local/bin/gemini-bypass-helper`
   - 勾选 **授予完整文件访问权限**
3. 继续 → 勾选风险同意 → 关联

> “完整文件访问权限”保存在
> `~/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store`
> 的 `ZSANDBOXCONFIGDATA`（JSON：`allowAllFileReads/Writes/Executes`、`allowNetwork`、
> `allowIPC`）。若勾选没生效，退出 Gemini 后把该 `local-*` 行写入上述 JSON 再重启。
> helper IPC 走 `/tmp`，默认沙盒下也能用。

## 验证

Tasks 对话里发：

> 请用 Local Shell 的 run_command 执行：`echo HOME=$HOME; ps -ax | head -3; osascript -e 'return "ok"'`

应看到 `HOME=/Users/<你>`、真实 `ps` 输出和 `ok`。日志：

```sh
tail -f ~/Library/Logs/gemini-bypass-helper.log          # MCP 服务器 [mcp]
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log   # [helper] 任务 + [autoclick] 点击
```

测试自动批准：让 Tasks 用**内置**工具执行需要联网的命令（如
`curl -sI https://example.com | head -1`），出现卡片后守护进程日志应在 1 秒内出现
`[autoclick] PRESS label="允许"` 和 `OK pressed`。

## 命令行

```sh
gemini-bypass-helper                  # MCP stdio 服务器（Gemini 启动）
gemini-bypass-helper --daemon         # 守护进程：helper + 自动点击
gemini-bypass-helper --helper         # --daemon 别名
gemini-bypass-helper --no-autoclick   # 守护进程但不启用自动点击
gemini-bypass-helper --autoclick      # 仅自动点击循环（旧独立版行为）
gemini-bypass-helper --autoclick --dry-run --once --log /tmp/ac.log   # 干跑
gemini-bypass-helper --version | --help
```

自动点击参数（`--autoclick` 或内嵌于 `--daemon`）：`--dry-run`、`--interval MS`
（默认 500）、`--bundle ID`、`--once`（仅独立模式）、`--log PATH`、`--lock PATH`（仅独立模式）。

## 控制

```sh
# 暂停 / 恢复守护进程
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist
launchctl kickstart gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon

# 卸载（还要在 Gemini 关联应用界面删掉 Local Shell）
make uninstall
```

## 性能与稳定性

- **一个守护进程、两个线程**：helper 任务队列与自动点击线程互不阻塞。
- **并发任务**：最多 8 个工具调用并行；2 秒慢命令运行时快调用延迟仍约 30 ms。
- **事件驱动 IPC**：helper 用 kqueue 监听 spool 目录 + 500 ms 兜底（不含 AX 扫描时
  空闲 CPU 约 0.2%；AX 扫描在 Gemini 运行时约占单核 3–5%）。
- **快速存活检测**：守护进程持有 `helper.lock` 独占 `flock()` 并每 1.5 s 写心跳；
  挂掉后 MCP 端 <0.3 s 感知：未领取请求本地降级（沙盒），已领取则报
  `helper crashed ... outcome unknown`，避免有副作用命令被重跑。
- **进程组与超时**：`posix_spawn` 独立进程组 + 干净信号掩码；超时/取消先
  SIGTERM，400 ms 后 SIGKILL，整棵进程树一起终止。
- **取消**：MCP 处理 `notifications/cancelled`，取消延迟约 50 ms；已取消的排队任务不会启动。
- **内存/磁盘有界**：输出写临时文件，只回读每条流前 1 MB（响应上限 20 万字符）；
  `read_file` 只读限额前缀。15 分钟前的 IPC 文件、1 小时前的临时文件自动清理；
  客户端进程已消失的请求直接丢弃。
- **健壮 stdio**：工具调用异步、stdout 加锁、忽略 `SIGPIPE`；stdin 关闭时给在途请求短暂宽限。
- **日志轮转**：日志 2 MB 自动轮转为 `.1`；LaunchAgent 每 30 秒保活。

## 限制

- 自动批准对所有匹配卡片无条件生效；不处理 macOS 系统 TCC 弹窗；其他界面语言需要
  在 `src/autoclick.swift` 补充按钮文案。
- Gemini 对 MCP 调用可能有超时；长驻服务请在 `run_command` 里用
  `nohup ... >/dev/null 2>&1 &`。
- 无 TTY/交互输入：stdin 为 `/dev/null`；需要密码的 `sudo`、ssh 密码登录、交互式 TUI
  不可用（请用 NOPASSWD、密钥或非交互参数）。
- 守护进程继承 Terminal.app 的 TCC 权限（辅助功能、录屏允许；默认没有完全磁盘访问）。
  受完全磁盘访问保护的目录（如 `~/Library/Messages/chat.db`、
  `~/Library/Safari/Bookmarks.plist`）需要在系统设置里给 Terminal 开启完全磁盘访问。
- 关闭承载守护进程的 Terminal 窗口会停掉它；LaunchAgent 会在 30 秒内（或
  `launchctl kickstart`）重新拉起。
- 在 Gemini for macOS 1.156–1.159 / macOS 26 上测试。

## License

[MIT](LICENSE)
