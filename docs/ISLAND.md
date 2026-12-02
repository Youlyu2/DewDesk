# 刘海岛：在刘海上看会话、批准权限、回答提问

刘海岛是 Dewdesk 里接替 CodeIsland 的部分。屏幕顶部正中挂一条黑色胶囊（有刘海的 MacBook 上贴着刘海，外接屏上贴着菜单栏），Claude Code 和 Codex 的会话状态、权限请求和提问都在这里处理，不用切回终端或 Claude 窗口。

## 能做什么

- **收起时**：左边是小人和「工作中」的会话数，右边是等你处理的数量（橙色）；某个会话刚做完时，右边闪一下「✓ 会话名」。
- **鼠标移上去展开**：列出会话，需要你的排最前，然后是工作中、刚完成、待命。每行显示标题、项目、正在用的工具（如 `Bash npm test`）或最后一句回复、来源（Claude / Codex）和用时。
- **权限请求**：来了自动展开，卡片显示要执行的命令、要改的文件和改动（`-` / `+`）、要访问的网址等。按钮：
  - **允许**：只放行这一次。
  - **本会话总是允许**（Codex 上叫「总是允许」）：Claude Code 按它自己弹窗里「不再询问」的那条规则放行，只在这个会话里有效，不写进项目设置；没有建议规则时放行这个工具。Codex 运行中不接受新规则，所以由 Dewdesk 记住「这个会话里同一个工具、同一个命令开头」，之后的请求直接放行。
  - **拒绝**：告诉 Agent 你拒绝了，它会换别的办法。
  - **在 Claude 里处理**：关掉卡片，交回 Agent 自己的确认框。
  - 你也可以直接在 Claude / Codex 里点，先到先得；那边一处理，卡片自己消失。
- **AskUserQuestion 提问**：显示问题、选项和说明。只有一个单选问题时点选项就是回答；多个问题或多选时选好后点「提交」；「其他回答…」可以自己写。
- **点会话跳回去**：Claude 桌面版的会话直接打开那个对话；Codex 桌面版打开对应线程；iTerm2 和「终端」切到会话所在的标签页（第一次会请求「自动化」权限）；VS Code、Ghostty、Warp 等把应用切到前台。
- **提示音**：需要你时「Ping」，完成时「Glass」（你正看着那个会话所在的应用时不响），出错时「Basso」。房间里的人也会朝你挥一下手。
- **自动批准**：列表里的工具不弹卡片直接允许。第一次启动时沿用你在 CodeIsland 里设的列表；默认是计划和待办类工具（`EnterPlanMode`、`TodoWrite`、`Task*` 等）。
- 插件或脚本通过 SDK 启动的 Claude 会话（例如飞书待办监听的判断）不上岛，它们的权限请求也不拦。

脚本或快捷键可以发一条分布式通知打开刘海岛：名字 `local.virtualworkplace.island.open`，object 是状态目录（默认 `~/Library/Application Support/VirtualWorkplace`）。

样式参照 CodeIsland：顶部两侧有接入菜单栏的"肩"，会话卡片左侧一条状态色竖条，状态胶囊、等宽字体的项目名 / 分支 / 命令，右上角是用时和所在应用。吉祥物是 Dewdesk 自己的像素小人，卫衣颜色区分 Claude（赭橙）和 Codex（蓝紫）。

菜单栏图标和「显示」菜单里的「刘海岛」子菜单：接入状态、展开刘海岛、显示 / 隐藏、提示音、自动批准的工具、接入或移除 hooks、打开备份文件夹。隐藏刘海岛后，所有请求都交回 Agent 自己的确认框。

## 接入

「刘海岛 → 接入 Claude Code / Codex（替换 CodeIsland）…」会：

1. 把 `dewdesk-bridge` 复制到 `~/Library/Application Support/VirtualWorkplace/Island/bin/`（放在应用外面，重新构建或移动 Dewdesk 不会让 hooks 失效）。
2. 备份 `~/.claude/settings.json` 和 `~/.codex/hooks.json` 到 `Island/backups/`，然后在两边加上 Dewdesk 的 hooks。别的 hooks 和设置原样保留；Dewdesk 旧版的 `workplace-claude-hook.py` 会换成新的桥接程序。
3. 移除 CodeIsland 的 hooks，并退出 CodeIsland。两个岛都等审批，同一个请求就要点两次；CodeIsland 启动时会把自己的 hooks 写回去，所以也请把它从登录项里去掉。

命令行等价写法（不弹窗）：

```sh
~/Applications/Dewdesk.app/Contents/MacOS/VirtualWorkplace --island-install-hooks
~/Applications/Dewdesk.app/Contents/MacOS/VirtualWorkplace --island-remove-hooks
```

Codex 会提示有 hook 需要确认，在 Codex 里运行一次 `/hooks` 信任即可（Codex 记录的是 hook 命令的指纹，换了命令就要重新信任）。已经开着的会话从下一个 hook 事件开始出现在岛上。

## 工作方式

```
Claude Code / Codex ──hook──▶ dewdesk-bridge ──Unix socket──▶ Dewdesk（刘海岛）
                     ◀─stdout── （权限请求：等你点完再返回答案）
```

- socket 在 `~/Library/Application Support/VirtualWorkplace/Island/island.sock`，权限 0600，双方都检查对端是同一个用户。
- Dewdesk 没在运行、socket 不存在或不是自己的，桥接程序立刻退出、什么也不输出，Agent 照常弹自己的确认框。Dewdesk 退出时，所有在等的请求同样交回给 Agent。
- 只有权限请求（`PermissionRequest`）会等待，超时由 hook 配置的 86400 秒决定；其他事件 2 秒内返回。
- 桥接程序在事件上附带：来源、Agent 进程号和终端（tty）、`TERM_PROGRAM`、所在应用的 bundle id、iTerm 会话 id、tmux pane；工具输出（`tool_response`）在发送前删掉。

## 数据

- 只保存在内存里：会话标题、项目目录名、状态、工具名、命令或文件路径的摘要、最后一条提示词和最后一句回复（截断）。Dewdesk 退出后不留会话记录。
- 写到磁盘的只有 `Island/preferences.json`（开关和自动批准列表）、`Island/backups/`（改 hooks 前的完整配置副本，可能含你的私密设置，不要上传）和桥接程序本身。
- 不联网，不调用模型，不读取凭据；只有你点了按钮（或工具在自动批准列表里）才会替你允许、拒绝或回答。

## 还没有的

CodeIsland 的这些功能暂未搬过来：远程 SSH 主机上的会话、iPhone / Apple Watch / ESP32 伴侣、Claude 用量和套餐额度、推送通知（飞书 / Bark 等）、全局快捷键批准、Gemini / Cursor 等其他 CLI。

## 验证

```sh
./scripts/test-island.sh
```

覆盖会话状态机、各种回答的 JSON、hooks 配置的合并与移除、Claude 桌面会话的查找，以及真实 `dewdesk-bridge` 与真实 socket 之间的往返（等待、回答、Agent 自己处理后卡片消失、Dewdesk 未运行时立刻退出）；面板测试把审批卡片放到屏幕上，用窗口事件点「允许」。
