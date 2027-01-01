<div align="center">

<img src="docs/images/logo.png" width="128" alt="Token Notch logo">

# Token Notch

**macOS 刘海处的灵动岛，实时看到本机 AI 编码 agent 烧了多少 token。**

[![Release](https://img.shields.io/github/v/release/matrevi/token-notch?color=FF9F0A&label=release)](https://github.com/matrevi/token-notch/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/matrevi/token-notch/total?color=5B79FF)](https://github.com/matrevi/token-notch/releases)
[![macOS](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](#安装)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](Package.swift)
[![License: MIT](https://img.shields.io/github/license/matrevi/token-notch?color=A78BFA)](LICENSE)

[![Claude Code](https://img.shields.io/badge/Claude_Code-D97757?logo=claude&logoColor=white)](#数据)
[![Codex](https://img.shields.io/badge/Codex-E5E5EA?logo=openai&logoColor=black)](#数据)
[![Antigravity](https://img.shields.io/badge/Antigravity_(Gemini)-A78BFA?logo=googlegemini&logoColor=white)](#数据)
[![Grok](https://img.shields.io/badge/Grok-8E8E93?logo=x&logoColor=white)](#数据)
[![DeepSeek Harness](https://img.shields.io/badge/DeepSeek_Harness-5B79FF)](#数据)
[![Pi](https://img.shields.io/badge/Pi-4CC38A)](#数据)

**[网站与在线演示](https://matrevi.com/token-notch/)** · [English](README.md) · 简体中文

<img src="docs/images/demo-zh.gif" width="880" alt="Token Notch 演示">

<sub>演示用的是虚构数据（`TOKEN_NOTCH_DEMO=1`），不来自任何真实机器。</sub>

</div>

## 安装

从 [最新 release](https://github.com/matrevi/token-notch/releases/latest) 下载 **TokenNotch-<版本>.dmg**，打开后把 **TokenNotch** 拖进「应用程序」，然后跑一次这行——应用只做了 ad-hoc 签名、没有公证，不跑 macOS 会拦下首次打开：

```bash
xattr -dr com.apple.quarantine "/Applications/TokenNotch.app"
```

第一次打开时右键 →「打开」也一样。开机自启是手动开的：右键刘海 →「开机自启」（系统设置 › 通用 › 登录项与扩展 里也能关）；右键面板还能重新统计、打开 `~/.tokens`、切换中英文、退出。每个 release 也附了同样的 `.zip` 和命令行工具 `tokens`；需要 macOS 14+、通用二进制，DeepSeek Harness 的日志要本机有 `zstd`（`brew install zstd`）。

## 数据

自己的库，放在 `~/.tokens/tokens.db`（SQLite）。不依赖、也不读写 cc-switch，只把它的统计口径当参考。

| 来源 | 位置 | 说明 |
|---|---|---|
| Claude Code | `~/.claude/projects/**/*.jsonl` | assistant 行的 `message.usage`；同一响应多行，按 `message.id + requestId` 去重 |
| Codex | `~/.codex/sessions/**/*.jsonl`、`~/.codex/archived_sessions`，以及其他 `$CODEX_HOME` 下的同名目录；结束后被 Codex 压缩成 `.jsonl.zst` 的会话也读（需要 `zstd`） | 编排器会给每个 codex 进程单独设 `CODEX_HOME`：每 10 秒从运行中的 codex 进程读一次，连同布局相同的相邻目录（`<父>/*/<同名>`，已退出的 agent）一起导入。`token_count` 的累计用量取差值；`input` 含缓存命中，入库前拆成新输入 + 缓存读 |
| Antigravity（Gemini） | `~/.gemini/antigravity{,-cli}/brain/<会话>/.system_generated/logs/transcript_full.jsonl`，以及 Orca 给每个 agy 单独建的数据目录 | `PLANNER_RESPONSE` 且 `DONE` 的步骤带精确计数。模型和生成耗时从同根目录 `conversations/<会话>.db` 原生库读（protobuf，只取需要的字段；Orchestrator 别名换成实际模型），其次取会话里的 `Model Selection`，都没有记 unknown；项目目录与子代理来自 `conversation_summaries.db` |
| Grok | `~/.grok/{sessions,archived_sessions}/<编码目录>/<会话>/updates.jsonl` | 每轮 `turn_completed` 的独立用量，按 `modelUsage` 拆模型；`inputTokens` 含缓存命中；`apiDurationMs` 当生成耗时 |
| DeepSeek Harness | `~/.dsh/sessions/*/*/session.v4.jsonl.zstd`（或 `$DSH_HOME`） | `assistant/message` 的用量（三项互不重叠）。文件是追加的 zstd 帧：自己读帧头找完整帧，只把新增帧交给本机 `zstd` 解压（没有 `zstd` 则跳过） |
| Pi | `~/.pi/agent/sessions/<编码目录>/<时间>_<会话>.jsonl`（或 `$PI_CODING_AGENT_DIR`），以及 Linger 内置的那份 | 每条 assistant 消息的 `usage`（`input` 不含缓存命中）；`durationMs` 是真实耗时，直接当生成耗时；有 `responseId` 时按它去重。编辑行数暂不统计 |

格式参考了 cc-switch（MIT）的对应解析，并在本机日志上核对过。

- **日志目录可以是软链接**（例如搬到外置硬盘）：游标按原路径记，每 10 秒重新解析一次链接，搬走或晚插硬盘都不用重启，也不会从头重读；硬盘没插时已导入的数据照常显示。
- **回填历史**：首次启动全量导入安装前的所有日志（本机五个来源约 20 秒，其中 DeepSeek Harness 解压后约 930MB）；每导完一类 agent 就先刷新一次界面。库版本升级（v2 加编辑、v3 加生图、v4 换编辑行数算法）时会清空游标重读全部日志，用量按键去重不会重复计数。v5 加的按天汇总表直接从已有记录建，不重读日志；v6 只重读 Codex 日志，重算生成耗时。
- **实时更新**：FSEvents 监听日志目录；它只在文件创建和关闭时上报，而 Codex 整个会话都开着日志不关，所以另外每 2 秒看一次近 30 分钟写过的日志大小。每个文件记字节游标只读新增的完整行；文件被改写时按指纹检测并重读，事件按键去重，重读不会重复计数。每分钟兜底扫一遍。
- **常驻开销**：界面上的数字从一张按天汇总的小表（天 × agent × 模型 × 项目）算，事件表有改动的那几天才重算；各时间范围的统计只在有新数据时重算，两秒一次的刷新只更新实时部分；同一个文件连续的变动攒 0.5 秒一起导入。13 万条事件的库上，一次完整统计约 9 毫秒，空闲时进程 CPU 在 0.2% 以下。`tokens --bench` 可以量本机的数字。
- **编辑行数**：每处改动记 max(新增, 删除) 行——+1−1 记 1，+7−5 与 +5−7 都记 7；一次调用里多处改动（MultiEdit、补丁的多个 hunk）逐处取 max 再相加。按行做 diff，每段连续增删算一处。
  - **覆盖已有文件**对上一版做 diff，只算改动的行。Claude Code 和 DeepSeek Harness 的工具结果里带原文件或 diff，直接用；Antigravity 的日志没有，解析器记着会话里每个文件最后一次已知的内容（写过的、完整读过的、编辑之后的，只存行哈希）拿来比，从没见过的文件按新建算。
  - **不计入**：`/tmp`、`/private/tmp`、`/var/folders` 下的文件，各 agent 自己的目录（`~/.claude`、`~/.codex`、`~/.gemini`、`~/.dsh`、`~/.grok`，里面是计划、记忆、草稿）；锁文件、`*.min.js`、`*.min.css`、`*.map`，以及 `node_modules`、`.build`、`__pycache__`、`.venv`、`Pods`、`DerivedData` 下的文件。
  - 文档（`.md` 等）和代码一样计入。
  - 来源：Claude 的 Edit / MultiEdit / Write、Codex 的 apply_patch 补丁（新版包在 exec 的 JS 里）、Antigravity 的 edit_file / write_file、DeepSeek Harness 的 edit / write。Claude 和 DSH 要等工具结果没报错才算（被拒绝、匹配失败的不算）。Grok 本机没有编辑工具样本，暂不统计。
- **生图调用**：本机生图走 `img`（Codex 的 image-relay）或 `imagegen`（Claude Code 技能）命令，统计 agent 在 shell 工具里调用 `img|imagegen generate|edit` 的次数，`--help` / `--dry-run` 不算；记模型（`--model` 或 `*_MODEL=`，默认 gpt-image-2.5-sunburst）和张数（`--n`）。内置 image_gen 工具出现时也计数。
- **模型别名**：入库时统一，例如 `deepseek-flash` 记为 `deepseek-v4.1-flash`。
- **口径**：总量 = 新输入 + 缓存读 + 缓存写 + 输出；缓存命中 = 缓存读 ÷（新输入 + 缓存读 + 缓存写）。日期按本地时区。
- **tok/s**：响应的输出 token ÷（响应写入日志时刻 − 上一次用户输入 / 上一次响应时刻）。Claude 的一条响应在日志里按内容块拆成多行，耗时算到最后一块为止。Codex 算到 `token_usage_record`（响应收完）为止，不含工具执行时间；没有这种记录的旧日志仍会包含。这是估算：日志里没有真正的生成耗时。实时速度取最近 90 秒。
- **费用**：按模型计价，默认价格取自 cc-switch（MIT）的预置价格表；`~/.tokens/pricing.json` 可覆盖或补充：

  ```json
  {"some-model": {"input": 2, "output": 10, "cacheRead": 0.1, "cacheWrite": 2.5}}
  ```

## 构建与运行

```bash
./scripts/install.sh            # 编译、装进「应用程序」、打开应用、开启开机自启
./scripts/install.sh --no-login # 只装，不动登录项；--uninstall 连登录项一起清掉
./scripts/build-app.sh          # 只生成 dist/TokenNotch.app 和 dist/tokens
VERSION=0.3.8 ./scripts/release.sh  # 打 .dmg / .zip / SHA256SUMS，发版用
dist/tokens                     # 命令行：导入并打印各时间范围的统计（对账用）
swift test                      # TokenCore 单元测试

登录项记的是 .app 的路径，所以先把应用放到位再开自启。查状态：`/Applications/TokenNotch.app/Contents/MacOS/TokenNotch --login-item status`（`on` / `off` 可以脚本化开关）。
```

调试开关：
- `TOKEN_NOTCH_FORCE=expanded:overview:all`：固定在某个状态 / 页面 / 时间范围。
- `TOKEN_NOTCH_RENDER=<目录>`：首次扫描完成后把各状态离屏渲染成 PNG（中英文各一套）然后退出。
- `TOKEN_NOTCH_LANG=en`：临时用英文界面。
- `TOKEN_NOTCH_DEMO=1`：用生成的演示数据运行（虚构项目名和用量），不读本机日志；`./scripts/make-demo.sh` 用它重新生成演示 GIF、截图和 MP4（需要 ffmpeg）。
- 悬停诊断：`TOKEN_NOTCH_DEBUG=hover`，或 `defaults write dev.token-notch.app debugHover -bool YES` 后重开应用；判定变化写到 `~/.tokens/hover.log`（来源 global / local / poll、坐标、热区、是否顶到屏幕上沿）。

悬停判定：鼠标位置来自全局 / 本地鼠标移动监听，外加轮询兜底（鼠标在刘海附近 60Hz，其余 6Hz），鼠标停住不动或事件被别的窗口吃掉也能判定。热区上沿不设限——鼠标顶到屏幕最上沿时 `y` 正好等于屏幕 `maxY`，`CGRect.contains` 不含上边界，以前“往上一甩”会偶尔判成不在热区。

全屏避让：两种情况下窗口整个撤下、不响应悬停，退出后自动放回来——前台应用盖满刘海这块屏幕（连菜单栏那一条也盖住），或前台是全屏的游戏（应用类别为游戏、声明支持 Game Mode，或由 Steam 安装）。全屏时仍显示菜单栏的编辑器、终端不受影响。判断依据是窗口列表：切换应用或空间时立刻查，另外每秒查一次，一次约 0.2 毫秒，不需要屏幕录制权限。按着鼠标时不展开，面板也从不拿键盘焦点。原因：SDL / MonoGame 一类的游戏靠 `mouseEntered` / `mouseExited` 决定要不要更新按键，面板在游戏上方展开的那一刻，按着的键会一直算按着。

## 目录

```
Sources/TokenCore/      数据层：SQLite 封装、日志解析（Parsers / AgentParsers）、编辑行数、生图调用、
                        zstd 帧、protobuf 读取、增量导入、统计、计价、FSEvents 监听
Sources/TokenNotch/     刘海界面：窗口与热区、刘海形状、两翼、展开面板三页、L10n 文案表
Sources/TokensCLI/      tokens 命令行
Tests/TokenCoreTests/   解析、增量导入、编辑行数、生图、迁移、计价、格式化的测试
scripts/build-app.sh    打包 .app（ad-hoc 签名）
scripts/install.sh      装进「应用程序」并开启开机自启
scripts/release.sh      打 DMG / zip / 校验和（发版用）
```

## 路线图

- [x] 悬停展开偶尔失效（热区上沿、轮询兜底）；展开 / 收回动画分开调
- [x] 代码编辑行数取代「缓存写入」格子
- [x] 中英文切换
- [x] 更多 agent：Antigravity（Gemini）、Grok、DeepSeek Harness、Pi
- [x] 生图调用次数（img / imagegen）
- [x] 演示站；编辑行数按 diff 计、排除临时文件
- [x] 常驻开销：按天汇总表、有新数据才重算、合并文件事件
- [ ] 生图费用（按模型和尺寸计价）
- [ ] Grok 和 Pi 的编辑行数（等有编辑工具的日志样本）
- [x] 开机自启（`SMAppService`）
- [x] 全屏应用时自动隐藏

## 致谢与许可

- 日志格式和默认价格参照了 [cc-switch](https://github.com/farion1231/cc-switch)（MIT）。
- 受 [boring.notch](https://github.com/TheBoredTeam/boring.notch) 等刘海应用启发，没有复制它的代码（GPL-3.0）。

[MIT](LICENSE)
