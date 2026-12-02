<p align="center">
  <img src="Resources/AppIcon/icon-source.png" alt="Dewdesk 像素图标" width="96">
</p>

<h1 align="center">Dewdesk</h1>

<p align="center"><strong>任务开工，小人上班。窗外晴雨，慢慢轮换。</strong></p>

<p align="center">
  让正在进行的工作，长成一间有生活气息的像素小屋。<br>
  Codex 与 Claude Code 会话亮起一块块屏幕，没交办的便签变成门外来客。<br>
  猫在地毯上打盹，你的分身坐下、站起，偶尔也去床上睡一会。
</p>

<p align="center">
  macOS 26 · Apple Silicon · Swift · MIT<br><br>
  <a href="#preview">看看小屋</a> ·
  <a href="#notes">写张便签</a> ·
  <a href="#start">从源码运行</a> ·
  <a href="#privacy">隐私与边界</a>
</p>

<a id="preview"></a>

![Dewdesk 动态演示：坐着打工、升降桌站姿与躺床摸鱼](docs/images/showcase.gif)

<p align="center"><sub>源码版本 0.11.0 原型 · 以下展示均使用模拟会话和示例便签。</sub></p>

> **新：自主工作。** 给它一块任务看板，剩余用量高于你设的比例时，Claude 会在 git worktree 副本里自己推进任务、每轮写汇报；推送、部署等任何触及线上的操作都会被拦下，等你在任务板里确认。菜单里有开关和用量比例。[说明与边界](docs/AUTOPILOT.md)

> **0.11.0：门外可以人山人海，飞书里的事自己走到门口。** 访客不再限八位，来得多了就在草地上挤成一片；便签文件支持外部写入并热加载。可选的[飞书待办监听](integrations/lark-todo-board/README.md)会把聊天里交给你的事变成访客，办完后让他们离开。菜单里新增「飞书待办监听」和「电脑休眠」，桌面背景的开关也会被记住。

> **0.10.1：两种 Coding Agent，一间工位。** Codex 与本机 Claude Code 可以同时上屏，各自显示工作、工具调用、等待确认和本轮结束。Claude 接入使用本地 hooks，无需模型密钥，也不会替你执行或批准任务。[接入说明](docs/CLAUDE_CODE.md)

> **0.9.3 更新：**修复 Codex 实时同步长时间运行时的内存持续增长。旧版用户请更新并重启应用。[修复与内存复验说明](docs/MEMORY.md)

## 坐下敲键盘，站起来换换节奏，累了去睡觉

小屋里的分身有自己的工作节奏。坐着或站着时，双手交替敲键，右手偶尔移去动一动鼠标；任务告一段落，就离开桌子，到床上躺平，头顶冒出 Zzzzz。

<table>
  <tr>
    <td width="33%"><img src="docs/images/sitting.png" alt="坐着打工的像素分身"></td>
    <td width="33%"><img src="docs/images/standing.png" alt="站着打工的像素分身与升降桌"></td>
    <td width="33%"><img src="docs/images/sleeping.png" alt="躺在床上睡觉的像素分身"></td>
  </tr>
  <tr>
    <td align="center"><strong>坐着打工</strong><br>双手敲起来，屏幕亮起来。</td>
    <td align="center"><strong>站着打工</strong><br>桌面升高，换个姿势继续。</td>
    <td align="center"><strong>躺床摸鱼</strong><br>把工位留给猫，先睡一会。</td>
  </tr>
</table>

你可以随时切换姿势，也可以让任务状态驱动分身。工作久了，它会起身在房间里溜达一圈，沿上下左右转弯，再回到工位。想让小屋热闹一点，就点一下喝咖啡、伸懒腰、挥手或逗猫；橘白猫也会醒来、甩尾、走几步，再找地方趴下。

## 把人物交给 Agent，动作由它自己安排

切换到「Agent 接管」，本地 Agent 就能直接设置肩、肘、腕、髋、膝和头身角度，组合眉眼嘴参数，并规划未来数秒的任意关键帧。像素小人可以转身、弯腿、抬手、改变表情；任务屏幕、待办和天气继续独立更新。

![连续关节与表情参数的采样效果，非预设动作列表](docs/images/agent-joints.png)

这些是任意数值的采样效果。控制接口接受连续参数，保留「自动演出」供随时切回。当前0.10.0原型通过本地CLI连接能在Mac上执行命令的Agent；应用内部的模型API调用与后台模型循环尚未接入。[本地控制说明与示例](docs/AGENT_CONTROL.md)

```sh
python3 scripts/workplace-agent.py mode agent
python3 scripts/workplace-agent.py pose '{"facing":"front","joints":{"leftShoulder":-73.5,"rightElbow":42.25},"face":{"mouth":0.8}}' --duration 2
python3 scripts/workplace-agent.py mode automatic
```

庭院绘制还移除了空遮罩和重复裁切。离屏CPU耗时的改善与真实GPU占用分别验证，[详见性能说明](docs/PERFORMANCE.md)。此分支已完成构建与隔离检查，实际应用接管和系统屏保同步尚待现场验收。

## 一段 Agent 会话，点亮一块实体屏幕

会话多起来，屏幕就从桌面向上展开。**工作中、等待确认、出错、完成**，用文字、图标和颜色一起表达；等待你处理的事情，留在看得见的位置。

桌面常驻三块基础屏，同时最多呈现六个会话。空着的屏幕显示概览和待处理信息，忙碌的屏幕显示当前会话、工具与可用的最近进展。没有提供的进度不会被编成一个百分比。

**Codex 与 Claude Code 可以并肩工作。** 「实时任务」同时合并两种来源，每条注明工具与主机；其中一种断开，另一种仍可继续同步。完成一轮后屏幕保留，关闭会话才回收，不把空着的显示器编成任务。

![两种来源并排显示：Claude Code 等待确认，Codex 正在工作；使用隔离示例任务](docs/images/claude-code.png)

Codex 延续本机与桌面已经连接的开发机会话；Claude Code 通过官方本地 command hooks 接入这台 Mac。显示当前阶段、工具名和可用的时间，不读取完整 Claude 对话，也不编造进度。执行、权限确认和补充信息都在原工具里完成。

在「显示 → 接入 Claude Code…」开启，原有 hooks 与权限保留，修改前备份；「移除 Claude Code 接入…」只撤掉本项目的入口。已有会话从下一次新事件开始出现，不扫描历史来补造正在运行的任务；远程 Claude 暂不在此版范围。[完整接入与状态规则](docs/CLAUDE_CODE.md)。没有两种工具时，模拟演示仍能独立体验小屋。

<a id="notes"></a>

## 把「等会儿再做」写下来，门外就多一位来客

一条便签，一位访客，人数没有上限。来客有八种发型、衣服和体型的造型，在小路与草地上走走停停，头顶的气泡装着任务摘要和已经等候的时间。来的人多了，就在草地上挤成一片：大家按优先级、讨论热度和等候时间排队，排在最前的八位举着便签，其余的头顶挂一块排队号码牌。

![门外待办：不同造型的访客、任务气泡和等待时间](docs/images/visitors.png)

要开始做时，复制任务原文，粘贴到 Codex 或 Claude Code；也可以「复制并打开 Codex」，再由你选择会话发送。**标记「已交办」，访客才会离开。** 重启应用后，已保存的便签和原始等待时间仍在；本次运行中，也能撤销最近一次交办。

<p align="center"><strong>⌃⌥⌘N</strong> 呼出输入框　→　写下想法　→　<strong>⌘↩</strong> 添加访客</p>

普通回车换行，Esc 收起并保留本次运行中的草稿。应用留在菜单栏时，全局快捷键也能从其他应用呼出；应用内还保留 ⌘2 入口。

## 飞书里的事，自己走到门口

装上可选的[飞书待办监听](integrations/lark-todo-board/README.md)后，别人在飞书里交给你的事、你答应别人的事，会自己变成门外的访客；聊天里看到你办完了，访客就离开。这些访客的便签右上角有一块蓝色角标，待办面板里多一个「打开飞书」按钮，直接回到原消息。

监听在后台运行，只读取飞书、不发消息；判断由你登录的 Claude 完成，会消耗额度。菜单里的「飞书待办监听」可以暂停、切换判断模型、看当天用量、设每日上限。手写的便签它不会动。

## 事情慢慢做，窗外照样有晴天

天气独立随机轮换，不用再让拖得久的项目陪着连日阴雨。每 45 分钟进入一个天气时段，晴天占多数；相邻时段也可能延续同一种天气。

<p align="center"><strong>晴天 65%</strong> · 多云 18% · 雨 10% · 雪 5% · 偶尔雷雨 2%</p>

![偶尔的雷雨，或手动选择的雨天：像素庭院、云雨和局部闪电](docs/images/storm.png)

房间窗户、户外、待办预览和系统屏保共享同一片天空，重启后也不会各自变天。想留住某个天气，可以在「屏幕场景」切到「手动固定」。便签仍记着等候时间，天气不再催你赶工。雷雨中的闪电只在远景局部短暂出现，室内仍留着暖灯，任务屏幕保持清晰。

## 主屏是工位，另一块屏幕可以留给窗外

给每块显示器选一个镜头：房间，或山谷庭院。它们共用同一份任务、天气与昼夜，房间的窗户也跟着窗外一起变化。

**桌面背景和系统屏保，各自保存一套布局。** 日常使用时可以让每块屏幕都保留工位信息；进入屏保后，再把一侧留给来客和风景。只有一块屏幕也能用，待办面板始终带着一扇户外预览。

同一个场景可以住进应用窗口、图标下方的动态桌面背景，以及真正的 macOS 系统屏保。关闭控制窗口后，应用留在菜单栏继续同步；完全退出时，分身进入离线休息。

![双屏场景示例：左边庭院与访客，右边房间与任务屏幕](docs/images/dual-screen.png)

<a id="start"></a>

## 把小屋搬进你的 Mac

当前提供**源码**，面向 **Apple Silicon、macOS 26**。准备好 Apple Command Line Tools，即可在本机构建；不需要额外第三方依赖、完整 Xcode 或付费 Apple 开发者账号。

<details>
<summary><strong>从源码构建并打开应用</strong></summary>

```sh
git clone https://github.com/Youlyu2/virtual-workplace.git
cd virtual-workplace
./scripts/build.sh
open build/Dewdesk.app
```

尚未安装命令行工具时，先运行 `xcode-select --install`，按系统提示完成安装。

构建脚本生成本机自用的 ad-hoc 签名应用与屏保，从源码构建自用无需 Apple 公证。若另行分发预编译安装包，应另外处理签名、公证及下载后的首次启动验证。

</details>

<details>
<summary><strong>安装桌面应用和系统屏保</strong></summary>

先完成构建，再执行：

```sh
./scripts/install.sh
open "$HOME/Applications/Dewdesk.app"
```

也可以打开构建出的 App，点击「安装屏保」。在系统设置的「墙纸 → 屏幕保护程序 → 其他」中选择 **VirtualWorkplace**，必要时展开「显示全部」。

每块显示器的背景在应用「屏幕场景」中配置。更新后若仍显示旧画面，系统可能保留了旧屏保宿主；安装文件更新不等于运行版本已刷新，详见[屏保诊断说明](docs/SCREENSAVER.md)。设置里的小缩略图固定显示房间，访客显示在户外场景。

</details>

<details>
<summary><strong>运行检查与卸载</strong></summary>

```sh
./scripts/test.sh
./scripts/test-claude-hooks.sh
./scripts/test-claude-live.sh
./scripts/test-claude-replies.sh
./scripts/test-reply-queue-panel.sh
./scripts/test-project-sync.sh
./scripts/test-project-board.sh
./scripts/test-side-panel.sh
./scripts/test-workbench.sh
./scripts/test-app-interaction.sh
./scripts/diagnose-reply-flow.sh
./scripts/test-claude-integration.sh
./scripts/test-pending-notes.sh
./scripts/test-pending-notes-panel.sh
./scripts/test-pending-visitor-sprites.sh
./scripts/test-pending-weather.sh
./scripts/test-quick-note-hotkey.sh
./scripts/diagnose-saver.sh --headless-roundtrip
```

屏保独立宿主检查使用隔离测试状态，不修改个人待办；它不能替代真实系统锁屏和多显示器测试。已验证范围与未覆盖边界见[验证说明](docs/VALIDATION.md)。

```sh
./scripts/uninstall.sh
```

如已接入 Claude Code，先在应用菜单移除接入，或执行 `python3 scripts/workplace-claude.py uninstall`，再卸载应用。卸载保留 `~/Library/Application Support/VirtualWorkplace/` 中的待办、配置和备份。

</details>

<a id="privacy"></a>

## 关于你的数据，以及这个原型的边界

数据在本机处理，没有账号系统、照片上传或云同步。应用不读取 Codex 或 Claude Code 登录凭据，不执行任务；只有你在刘海岛卡片上点了按钮（或工具在自动批准列表里）才会代你回答审批和提问；全局快捷键只注册指定组合键，不记录通用键盘输入。

**会话标题、可见进展和便签会显示在桌面与屏保里。** 本机数据与共享快照是明文文件，使用时请按所处环境决定展示什么。读取范围与数据路径见[隐私说明](docs/PRIVACY.md)。

Codex 实时接入目前是**实验性的桌面内部 IPC 兼容层**，不是官方稳定 hook，桌面更新后可能需要适配。远端会话沿用 Codex 桌面已有连接；独立 CLI 会话和任意云端作业不在当前范围。详细原理见[Codex 接入说明](docs/CODEX.md)。

Claude hooks 只持久化简短标题、状态、工具名与时间；标题可能来自指令首行，因此仍可能带有任务内容。完整对话、工具参数与输出、思考正文和表单答案不写入记录。安装器保留其他工具设置，不解除 hooks 禁用策略；屏保只读共享快照，不运行 hooks 或模型。[Claude Code 数据范围](docs/CLAUDE_CODE.md)。

当前是早期原型，尚不覆盖 Intel Mac、较早的 macOS，以及所有显示器和长期锁屏/睡眠唤醒组合。系统启用减少动态效果时，小屋也会安静下来。更多操作见[功能说明](docs/FEATURES.md)。

README 展示媒体由生产渲染器和固定的示例任务生成；可运行 `./scripts/render-showcase.sh` 重新生成，不会读取个人会话、便签或屏幕配置。

## 一起添一点生活气

欢迎带着复现步骤提问题，或为动作、场景、适配和测试贡献修改。问题截图请使用模拟数据，避免带上个人会话和便签。[贡献说明](CONTRIBUTING.md) · [版本管理](docs/VERSION_CONTROL.md)

软件代码采用 [MIT License](LICENSE)，像素素材、图标和设计图的来源及条件见[素材许可说明](ASSET_LICENSE.md)。这是一个使用原创生成素材的独立项目；各资源目录保留了 imagegen 生成提示词。
