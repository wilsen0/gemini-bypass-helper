# gemini-bypass-helper 中文说明

一句话：**让 Mac 版 Gemini 的任务模式能跑真正的命令，还能自动帮你点“允许”。**

它把两个功能合在一个小工具里：

1. **跑真正的命令**：Gemini 任务模式原本在沙盒里啥都干不了（改过的 `HOME`、不能联网、不能 `ps`/`pkill`、不能用 `open -a`/`osascript` 等）。装了这个之后，它就能用真实的终端环境。
2. **自动点“允许”**：Gemini 每次弹权限确认卡片，它会自动点“允许 / 始终允许”。

> ⚠️ **注意**：它会用你的账号权限执行 Gemini 请求的命令，还会自动批准所有权限卡片（联网、文件夹、浏览器操作、MCP 授权等）。这就是它的用处，但风险请自己评估。

## 需要什么

- 一台已登录图形界面的 Mac
- Xcode 命令行工具：终端运行 `xcode-select --install`（装过就不用）
- 已安装并登录 Gemini 桌面版

## 安装（两步）

### 1. 装到电脑上

```sh
git clone git@github.com:wilsen0/gemini-bypass-helper.git
cd gemini-bypass-helper
make install
```

它会自动：编译程序 → 安装到 `~/.local/share/gemini-bypass-helper/` → 设置开机自启 → 在 Terminal 里启动守护进程（**窗口最小化就行，不要退出 Terminal**）。

如果以前装过单独的 `gemini-autoclick`，会自动停掉并清理干净。

### 2. 在 Gemini 里关联这个工具

1. Gemini 侧栏：**更多 → 自定义 → 关联应用 → 自定义**
2. 选 **本地 MCP**
3. 填：
   - 名称：`Local Shell`
   - 命令：`/Users/你的用户名/.local/bin/gemini-bypass-helper`
   - 勾选 **授予完整文件访问权限**
4. 继续 → 勾选“我了解并接受风险” → 关联

## 怎么用

在 Gemini 的**任务**对话里，正常提要求就行。想指定用它，可以说：

> 请用 Local Shell 的 run_command 执行：`echo $HOME; ps -ax | head -3`

Gemini 自己弹出权限卡片时（例如内置命令要联网），1 秒内会自动点“允许”，不用你管。

## 检查它是不是在工作

日志文件：`~/Library/Logs/gemini-bypass-helper-daemon.log`

```sh
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log
```

- `[helper] job ...`：帮你跑了命令
- `[autoclick] PRESS ...` / `OK pressed`：自动点了“允许”

## 暂停 / 恢复 / 卸载

```sh
# 暂停
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)

# 恢复
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist

# 卸载（还要去 Gemini 的关联应用里删掉 Local Shell）
make uninstall
```

## 能做 / 不能做

**能做：**

- 任意 shell 命令，真实的 `HOME` 和完整 `PATH`
- 读写普通文件（不再受 Gemini 沙盒限制）
- 联网、`ps`/`pkill`、`osascript`、`open -a`、截图
- 后台常驻程序（`nohup ... &`）
- 自动批准权限卡片（中文/英文界面）

**不能做：**

- **需要键盘输入的命令**：没有交互终端，`sudo` 输密码、ssh 密码登录、vim 等都不行
- **受 macOS 保护的文件**：比如“信息”的 `~/Library/Messages/chat.db`、Safari 书签。需要给 Terminal 开“完全磁盘访问权限”才能读
- macOS 系统自己的权限弹窗（辅助功能、录屏等）不会自动点
- 其他语言界面的按钮要在 `src/autoclick.swift` 里补文案

## 小提示

- Terminal 窗口可以最小化，**别退出 Terminal**；守护进程挂了 30 秒内会自动重启。
- 想看命令行参数：`gemini-bypass-helper --help`；想知道原理：[docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md)。

## License

[MIT](LICENSE)
