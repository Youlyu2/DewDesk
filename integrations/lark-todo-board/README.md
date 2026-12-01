# 飞书 → Dewdesk 待办监听

一个可选的伴生服务：用你的飞书用户身份定期查看新消息，把「别人交给你的事」和「你答应别人的事」变成 Dewdesk 的门外访客，事情办完后让访客离开。Dewdesk 本体不依赖它；装了之后，菜单里的「飞书待办监听」可以暂停、切换判断模型、设每日上限。

## 它由什么组成

| 部分 | 作用 |
|---|---|
| `scripts/lark_todo_board.py` | 轮询飞书、维护收件箱、读写 `pending-notes.json`、管理 launchd 服务。只做确定性的事，不判断 |
| `judge-prompt.md` | 判断规则。服务在收件箱非空时启动一次无界面的 Claude Code，按这份规则增删访客 |
| `SKILL.md` | Claude Code skill，让你在会话里用自然语言查看状态、暂停、换模型 |
| `install.sh` | 把以上文件部署到 `~/.claude/skills/lark-todo-board/` 并启动服务 |

访客按「优先级 → 讨论热度 → 等待时间」排队：优先级由判断员按规则定（你也可以在 App 里改），讨论热度是待办所在会话近 24 小时的消息数，由脚本统计。细节见 `SKILL.md` 的「排队顺序」。

## 安装

需要 `python3`、已登录用户身份的 `lark-cli`（至少有 `search:message`、`im:message:readonly`），以及已登录的 `claude` 命令行。

```sh
./integrations/lark-todo-board/install.sh
```

卸载服务：

```sh
python3 ~/.claude/skills/lark-todo-board/scripts/lark_todo_board.py service uninstall
```

## 数据和安全

- 只读取飞书：搜索消息、读会话上下文、读文档评论。它不会发消息、回复或标已读。
- 判断员在沙箱里运行：只有 Bash 一个工具，只允许调用本脚本的 `board`、`inbox`、`context` 三类命令，其他一律拒绝；不加载你的 Claude Code 用户设置、hooks、插件和 MCP。
- 只会增删 id 以 `lark-` 开头的访客，手写便签不会被改动。
- 候选消息的摘要、访客来源、操作记录和判断小结以**明文**保存在 `~/Library/Application Support/VirtualWorkplace/LarkTodo/`。候选消息的内容会作为提示词发送给你登录的 Claude 账号。
- 每次判断会消耗你的 Claude 额度；菜单里可以看当天次数和折算花费，并设置每日上限。

App 与服务之间只有两个文件的约定：服务写 `LarkTodo/status.json`，App 写 `LarkTodo/config.json`（`enabled`、`model`、`daily_budget_usd`）。
