# 自主工作（Autopilot）

你不在的时候，让 Claude Code 按看板自己推进任务、写汇报——只在副本里做，碰到线上就停下来问你。

## 怎么用

1. 菜单栏图标或「显示」菜单 →「自主工作」→「打开任务板…」。
2. 写一个任务（标题、补充说明），选仓库文件夹，「加入看板」。
3. 勾上「开启自主工作」，选「剩余用量高于 N% 才开工」（10%–90%，默认 50%）。

开关和比例在菜单和任务板里都有，改了立刻生效。Dewdesk 退出时，自主工作也一起停。

也可以用命令行（比如在别的 Claude 会话里往看板加任务）：

```sh
S="$HOME/Library/Application Support/VirtualWorkplace/Autopilot"
python3 "$S/bin/dewdesk_autopilot.py" add --title "给导出加 CSV" --repo ~/code/app --detail "只动 Exporter"
python3 "$S/bin/dewdesk_autopilot.py" list
python3 "$S/bin/dewdesk_autopilot.py" config --enabled on --threshold 60
```

## 它怎么工作

- **看板**：`Autopilot/tasks.json`。任务状态：排队中 → 正在做 / 推进中 → 待验收；中途可能是待你确认、卡住了、失败、已暂停。
- **用量**：每次 Claude 调用都会带回订阅的 5 小时和 7 天窗口用量。「剩余用量」取两个窗口里更紧的那个。读数超过 30 分钟不算数，会先用一次极小的 Haiku 调用重新读；读不到（比如用的是 API key 而不是订阅登录）就不开工。运行途中剩余用量跌破比例，当轮立刻停下，恢复后从原会话接着做。
- **一轮一轮做**：每个任务在自己的会话里推进，每轮结束 Claude 自己判断：做完了（交给你验收）、还要继续、需要确认、或卡住。默认最多 6 轮（`config.json` 的 `max_rounds`），到上限先交给你看。
- **汇报**：`Autopilot/reports/<任务>.md`，每轮追加：做了什么、怎么验证的、风险和下一步，外加提交列表、改动统计、本轮花费。任务板上每行的「汇报」按钮直接打开。
- **门外访客**：任务需要你确认、做完待验收、卡住或失败时，门外会多一位高优先级访客（便签 id 以 `auto-` 开头）；处理完自动离开。`config.json` 里 `"visitors": false` 可关。

## 边界：只动副本，线上要问你

| 层 | 做了什么 |
| --- | --- |
| 副本 | 每个任务一个 `git worktree`，在 `Autopilot/worktrees/<任务>`，本地分支 `dewdesk-auto/<任务>`。你的工作目录、当前分支、未提交改动都不会被碰。 |
| 钩子 | 每轮都装一个 PreToolUse 钩子，逐条检查工具调用：改文件只许在副本和临时目录里；MCP 工具一律拒绝；可能触及线上或共享环境的命令一律拦下并排队。钩子自己出错时按拒绝处理。 |
| 权限 | `--permission-mode dontAsk` + 固定工具清单，不加载 MCP 服务器，不加载 skills / 斜杠命令。 |
| 约定 | 系统提示里写明以上规则，并要求需要线上操作时走确认，不要绕。 |

会被拦下并等你确认的：`git push`、改 git 远端、`gh` 的写操作（开/合 PR、发 release、评论等）、kubectl / helm / terraform / 各家云 CLI、发布包（npm / cargo / twine…）、`docker push`、ssh / scp / rsync、数据库客户端、公司内部平台和消息工具（lark-cli、bits、tce、tcc…）、`sudo` / `launchctl` / `osascript` 等系统级命令、向非本机地址发写请求的 curl / wget。

在任务板或菜单里「批准」后，**只放行那一条一字不差的命令**；「拒绝」则告诉它换办法或在汇报里说明。验收只是标记状态——合并、推送永远由你来做。

### 已知的局限

钩子检查的是命令文本，属于纵深防御，不是沙箱。一段写进副本的脚本如果自己去调部署接口，文本检查看不出来。所以：线上凭证不要放在这台机器上无保护可用的地方；高风险仓库的任务先看汇报再决定是否开启。

## 文件

都在 `~/Library/Application Support/VirtualWorkplace/Autopilot/`：

| 文件 | 谁写 | 内容 |
| --- | --- | --- |
| `config.json` | app / 命令行 | `enabled`、`min_remaining_percent`，可选 `max_rounds`、`model`、`round_timeout_minutes`、`claude_path`、`visitors` |
| `tasks.json` | 脚本 | 看板 |
| `usage.json` / `status.json` | 脚本 | 最近的用量读数；runner 在做什么 |
| `reports/` `logs/` `worktrees/` | 脚本 | 汇报、每轮原始输出、副本 |
| `bin/dewdesk_autopilot.py` | app | 实际运行的脚本副本 |

从看板移除任务不会删除副本和分支；确认不要了再自己 `git worktree remove` 和删分支。

## 验证

```sh
./scripts/test-autopilot.sh
```

覆盖：钩子对放行 / 排队 / 拒绝三类命令的判断（含 `bash -c`、`$(…)`、`xargs` 等包装），用量计算，以及用假的 `claude` 跑完整的一轮——副本创建、原仓库不变、汇报、续做、轮数上限、确认流程、中途关闭；再加 app 侧的读状态、菜单和任务板。
