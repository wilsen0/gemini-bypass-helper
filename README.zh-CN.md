# gemini-bypass-helper

让 **Gemini macOS 桌面版** 的 Tasks 模式获得完整的、无沙盒的 shell 和文件访问能力（通过本地 MCP 服务器实现）。

[English README](README.md)

## 为什么需要它

Gemini Tasks 的 `client:run_command` 运行在 `sandbox-exec` 沙盒里：

- `$HOME` 被改成 `~/.gemini/users/<user>`，不是真实 home
- 只能访问关联文件夹 + 受限 `$HOME` + `/tmp`
- 禁止 `ps`、`kill`、`pkill`、`osascript`、`open -a`、GUI、`pbcopy`、`screencapture`
- PATH 精简（通常没有 `~/.local/bin`）
- 联网需要 `RequiresNetworkAccess` 审批

而 Gemini 启动的自定义本地 MCP 服务器本身也在沙盒里（即使勾选“完整文件访问权限”，`process-info` / `signal` / AppleEvents 仍被禁）。所以本项目用两个进程：

```
Gemini Tasks agent
  └─ MCP 服务器（gemini-bypass-helper，Gemini 启动，在沙盒内）
       └─ /tmp/gemini-bypass-helper-ipc（文件队列）
            └─ helper 守护进程（gemini-bypass-helper-daemon --helper，沙盒外）
                 └─ /bin/zsh -c <命令>（真实 HOME、全盘、联网、ps/pkill/osascript/open 都可）
```

helper 通过 Terminal.app 拉起（继承 Terminal 的 TCC 权限）；如果 helper 没在运行，MCP 服务器会退回本地执行（仍然沙盒化）。

## 暴露给 Gemini 的工具

| 工具 | 说明 |
| --- | --- |
| `run_command` | 用 `/bin/zsh -c` 执行任意命令。参数：`command`、`cwd?`、`timeout_ms?`（默认 120000，最大 600000），返回 `exit_code`/`stdout`/`stderr` |
| `read_file` | 读取任意文件（UTF-8），参数 `path`、`max_bytes?` |
| `write_file` | 写入任意文件（自动建父目录），参数 `path`、`content` |

Tasks 对话里模型看到的工具名类似 `custom_local_mcp__<server-id>:run_command`（添加时生成的 id，例如 `local-296f29`）。

## 安装

```sh
git clone <repo-url> gemini-bypass-helper
cd gemini-bypass-helper
make install
```

`make install` 会编译并：

- 安装到 `~/.local/share/gemini-bypass-helper/`，并在 `~/.local/bin/` 建软链
- 写入 LaunchAgent：`~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist`（登录自启 + 每 30 秒检查）
- 启动 helper（会弹出一个 Terminal 窗口，最小化即可；不要退出 Terminal.app）

然后在 Gemini 里添加本地 MCP：

1. 侧栏 **更多** → **自定义** → **关联应用** → **自定义**
2. 选 **本地 MCP**：
   - 名称：`Local Shell`
   - 说明：`Unsandboxed shell and file access for Tasks`
   - 命令：`/Users/<你>/.local/bin/gemini-bypass-helper`
   - 勾选 **授予完整文件访问权限**
3. 继续 → 勾选“我了解并接受…风险” → 关联

> 注意：“完整文件访问权限”保存在
> `~/Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store`
> 的 `ZSANDBOXCONFIGDATA`（JSON：`allowAllFileReads/Writes/Executes`、`allowNetwork`、`allowIPC`）。
> 若勾选没生效，退出 Gemini，把该 `local-*` 行写入上述 JSON 再重启即可。helper 走 `/tmp`，默认沙盒下也能用。

## 验证

在 Tasks 对话里发：

> 请调用 Local Shell MCP 的 run_command 执行：echo HOME=$HOME; ps -ax | head -3; osascript -e 'return "ok"'

应看到 `HOME=/Users/<你>`、真实 `ps` 输出和 `ok`。日志：

```sh
tail -f ~/Library/Logs/gemini-bypass-helper.log          # MCP 服务器
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log   # helper
```

## 控制

```sh
# 暂停 helper
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)

# 恢复 / 重启
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist
launchctl kickstart gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon

# 卸载（还要在 Gemini 关联应用界面里删掉 Local Shell）
make uninstall
```

## 性能与稳定性

- **并发执行**：helper 最多并行执行 8 个工具调用；慢命令不会阻塞其它调用（实测 2 秒命令运行期间，快调用延迟仍约 30 ms）。
- **事件驱动 IPC**：helper 用 kqueue 监听 spool 目录事件，配合 500 ms 兜底定时器，不再忙轮询；空闲 CPU 约 0.2%（原来约 1%）。
- **快速存活检测**：helper 生命周期内持有 `helper.lock` 的独占 `flock()`，并每 1.5 秒写心跳。helper 挂掉后 MCP 端 <0.3 秒内发现：请求还没被取走就本地降级；已被取走则明确返回 `helper crashed ... outcome unknown`，避免有副作用的命令被静默重跑。
- **单实例**：同一把锁防止重复 helper（多余实例重试 3 秒后退出）。
- **进程组与超时**：命令用 `posix_spawn` 在独立进程组中启动，并重置信号掩码。超时/取消先发 SIGTERM，400 ms 后 SIGKILL，整棵进程树一起清理，无孤儿进程。
- **取消**：MCP 处理 `notifications/cancelled`，helper 立即终止任务（实测取消延迟约 50 ms）；已取消的排队请求不会执行。
- **内存/磁盘有界**：命令输出写入临时文件，只回读每条流前 1 MB（响应最多 20 万字符）；`read_file` 只读限额前缀，不把大文件整个读入内存。15 分钟前的 IPC 文件、1 小时前的临时文件会自动清理；客户端进程已消失的请求直接丢弃。
- **健壮的 stdio**：工具调用异步处理、stdout 写入加锁、忽略 `SIGPIPE`；stdin 关闭时给在途请求短暂宽限期再取消。
- **日志轮转**：日志超过 2 MB 自动轮转为 `.1`；LaunchAgent 每 30 秒检查 helper。

## 限制

- Gemini 对 MCP 工具调用可能有超时；长驻服务请在 `run_command` 里用 `nohup ... >/dev/null 2>&1 &`
- `osascript` 控制其他 App 首次仍可能触发 macOS 自动化授权弹窗
- 关闭 helper 的 Terminal 窗口会杀掉 helper，LaunchAgent 会在 30 秒内（或 `launchctl kickstart`）重新拉起
- 在 Gemini for macOS 1.159 / macOS 26 上测试

## License

[MIT](LICENSE)
