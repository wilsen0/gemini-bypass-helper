# gemini-bypass-helper

让 Gemini 桌面版（Mac）的**任务模式**真正好用：**能跑真正的命令，也不用再手点授权弹窗。**

[中文说明](README.zh-CN.md)

它只做两件事：

1. **跑真正的命令**：Gemini 任务模式可以直接用真实的终端环境——真实的用户目录、整块硬盘、联网、`ps`/`pkill`、`open -a`、`osascript`、截图等。
2. **自动点“允许”**：Gemini 弹出权限确认卡片时，自动帮你点“允许 / 始终允许”。

> ⚠️ **提醒**：它会用你的账号权限执行 Gemini 请求的命令，也会自动批准所有权限卡片（联网、文件夹、浏览器操作、MCP 授权等）。这正是它的用途，但请自己承担风险。

## 需要什么

- 一台已登录图形界面的 Mac
- Xcode 命令行工具：终端里运行 `xcode-select --install`（如果已装过就跳过）
- 已安装并登录 Gemini 桌面版

## 安装（两步）

### 1. 装到电脑上

```sh
git clone git@github.com:wilsen0/gemini-bypass-helper.git
cd gemini-bypass-helper
make install
```

这条命令会：编译程序、安装到 `~/.local/share/gemini-bypass-helper/`、设置开机自启、并通过终端（Terminal）启动守护进程（会弹出一个终端窗口，**最小化就行，别退出 Terminal**）。

如果以前装过单独的 `gemini-autoclick`，会自动帮你停掉并清理。

### 2. 在 Gemini 里添加 MCP

1. 打开 Gemini 侧栏：**更多 → 自定义 → 关联应用 → 自定义**
2. 选 **本地 MCP**
3. 填：
   - 名称：`Local Shell`
   - 命令：`/Users/你的用户名/.local/bin/gemini-bypass-helper`
   - 勾选 **授予完整文件访问权限**
4. 继续 → 勾选“我了解并接受风险” → 关联

## 怎么用

在 Gemini 的**任务**对话里正常提要求就行。想让它一定走这个工具，可以说：

> 请用 Local Shell 的 run_command 执行：`echo $HOME; ps -ax | head -3`

Gemini 自己弹权限卡片时（比如内置命令要联网），会在一秒内被自动点“允许”，不用管它。

## 看它有没有在工作

日志在 `~/Library/Logs/gemini-bypass-helper-daemon.log`：

```sh
tail -f ~/Library/Logs/gemini-bypass-helper-daemon.log
```

- `[helper] job ...` = 帮你跑了命令
- `[autoclick] PRESS ...` / `OK pressed` = 自动点了“允许”

## 暂停 / 恢复 / 卸载

```sh
# 暂停
launchctl bootout gui/$(id -u)/com.wilsen.gemini-bypass-helper-daemon
kill $(pgrep -x gemini-bypass-helper-daemon)

# 恢复
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.wilsen.gemini-bypass-helper-daemon.plist

# 卸载（还要在 Gemini 的关联应用里删掉 Local Shell）
make uninstall
```

## 能做 / 不能做

**能做：**

- 任意 shell 命令，真实的 `HOME` 和完整 `PATH`
- 读写普通文件（不受 Gemini 沙盒限制）
- 联网、`ps`/`pkill`、`osascript`、`open -a`、截图
- 后台常驻程序（用 `nohup ... &` 启动）
- 自动批准权限卡片（中文/English 界面）

**不能做：**

- **需要键盘输入的命令**：没有交互终端，`sudo` 要密码、ssh 密码登录、vim 等都不行
- **受 macOS 保护的文件**：如“信息”的 `~/Library/Messages/chat.db`、Safari 书签等。要给 Terminal 开启“完全磁盘访问权限”才能读
- macOS 系统自己的权限弹窗（辅助功能、录屏等）不会被自动点
- 新语言界面的按钮需要额外加文案（在 `src/autoclick.swift` 里改）

## 小提示

- 那个终端窗口可以最小化，**不要退出 Terminal**；守护进程挂了会在 30 秒内自动重启。
- 想看更多细节（原理、命令行参数、自动点击规则），运行 `gemini-bypass-helper --help`，或看 [docs/autoclick-how-it-works.md](docs/autoclick-how-it-works.md)。

## License

[MIT](LICENSE)
