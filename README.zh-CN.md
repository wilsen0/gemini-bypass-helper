# gemini-task-shell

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
  └─ MCP 服务器（gemini-task-shell，Gemini 启动，在沙盒内）
       └─ /tmp/gemini-task-shell-ipc（文件队列）
            └─ helper 守护进程（gemini-task-shell --helper，沙盒外）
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
git clone <repo-url> gemini-task-shell
cd gemini-task-shell
make install
```

`make install` 会编译并：

- 安装到 `~/.local/share/gemini-task-shell/`，并在 `~/.local/bin/` 建软链
- 写入 LaunchAgent：`~/Library/LaunchAgents/com.wilsen.gemini-task-shell-helper.plist`（登录自启 + 每 120 秒检查）
- 启动 helper（会弹出一个 Terminal 窗口，最小化即可；不要退出 Terminal.app）

然后在 Gemini 里添加本地 MCP：

1. 侧栏 **更多** → **自定义** → **关联应用** → **自定义**
2. 选 **本地 MCP**：
   - 名称：`Local Shell`
   - 说明：`Unsandboxed shell and file access for Tasks`
   - 命令：`/Users/<你>/.local/bin/gemini-task-shell`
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
tail -f ~/Library/Logs/gemini-task-shell.log          # MCP 服务器
tail -f ~/Library/Logs/gemini-task-shell-helper.log   # helper
```

## 控制

```sh
# 暂停 helper
launchctl bootout gui/$(id -u)/com.wilsen.gemini-task-shell-helper
kill $(pgrep -x gemini-task-shell-helper)

# 恢复 / 重启
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-task-shell-helper.plist
launchctl kickstart gui/$(id -u)/com.wilsen.gemini-task-shell-helper

# 卸载（还要在 Gemini 关联应用界面里删掉 Local Shell）
make uninstall
```

## 限制

- Gemini 对 MCP 工具调用可能有超时；长驻服务请在 `run_command` 里用 `nohup ... >/dev/null 2>&1 &`
- `osascript` 控制其他 App 首次仍可能触发 macOS 自动化授权弹窗
- 关闭 helper 的 Terminal 窗口会杀掉 helper，LaunchAgent 会在 120 秒内（或 `launchctl kickstart`）重新拉起
- 在 Gemini for macOS 1.159 / macOS 26 上测试

## License

[MIT](LICENSE)
