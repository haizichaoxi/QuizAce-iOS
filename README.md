# 题库助手 iOS（网页版注入）

iOS 没有 Android 那样的无障碍服务，不能读别的 App、也不能自动点别的 App。所以这一版走「网页版注入」：内置 WKWebView 打开培训系统，注入脚本直接读页面 DOM 的题干/选项，匹配本地题库，在页面内浮动面板显示答案，可选自动点选。

**不需要 Mac**：用 GitHub Actions 的 `macos-15` runner 构建未签名 IPA，本地用 Sideloadly / AltStore 签名安装即可。（`macos-14` 已停止供应，请求它的任务会被 GitHub 直接取消，所以这里固定用 `macos-15`。）

## 功能

- 工具栏：`网址` / `题库` / `自动` / `刷新`，底部一行显示「题库 N 题 · 命中 xx% · 自动开关」。
- 页面右上角浮动面板：识别到的题干、选项、题库答案；命中项高亮；`识别` 手动重扫、`收起` 变小球、`暂停` 停止自动。
- 自动答题：点正确选项 → 点`确定/提交` → 点`下一题`，每步间隔 800ms，可被`暂停`打断。
- 题库匹配：题干归一化 + bigram 相似度，答非所问时宁可显示「未命中」也不乱点；同一题干对应多套选项时按屏幕选项集挑最吻合的一条。
- 题型：单选、多选（`A;B;C` / `ACD`）、判断（答案写作`对/错`、`是/否`、`正确/错误`、`√/×` 都能对应）。
- **字母与文本分行**（如 `A.` 与选项文字是两个 div）也能解析；选项行末尾粘连的「错题集/确定」等按钮文字会被剔除；`label[for]` 关联的 radio 能精确定位，不会点错选项。
- **点击间隔**：「设置」里可调 100–1000ms（默认 300ms）；页面变化用 MutationObserver 即时触发解析，自动流程另有 50ms 快 tick，实际每题约 0.6–1 秒。
- **做题套数**：工具栏「次数」可设 1–100 套（0 = 不限），做满自动停止；「显示」可切换 全部 / 只答案 / 不显示，最后一题没有「下一题」时会自动点「交卷」，报告页自动点「再做一套」进入下一套。
- **iframe**：脚本注入所有 frame。培训系统把题目放在 iframe 里时，子 frame 把题干/选项 `postMessage` 给顶层，顶层负责匹配与面板，点选指令再转发回子 frame。
- 防卡死：处理页面的 `alert/confirm/prompt`，避免系统弹一句提示就把答题流程挂住。
- 题库持久化：导入后存 `Application Support/bank.json`，每次页面加载自动推进页面脚本。

## 目录

```
QuizAce/AppDelegate.swift        启动
QuizAce/WebViewController.swift  WKWebView + 工具栏 + 题库导入 + 自动开关
QuizAce/InjectJS.swift           由 tools/embed_js.py 从 inject.js 生成，不要手改
QuizAce/inject.js                注入脚本：解析 DOM、题库匹配、答题面板、自动点选、iframe 中继
QuizAce/Info.plist               含 ATS 放宽（培训系统常是 http/自签证书）
tools/bank2json.py               xlsx / QACE1 .dat → bank.json
tools/embed_js.py                inject.js → InjectJS.swift（带反向校验）
tools/dom-shim.js                极简 DOM 仿真，供本地跑注入脚本
tools/selftest.js                inject.js 自测：99 项
tools/swift_sanity.js            Swift 源码括号/字符串结构自检（没有 Xcode 时的兜底）
tools/publish_github.ps1         无 git 也能发布：REST API 建仓/上传/触发/下载 IPA
data/sample-bank.json            内置示例题库（2623 题，可直接导入试跑）
project.yml                      XcodeGen 工程描述
.github/workflows/ios.yml        macOS 构建流水线
```

## 构建（GitHub Actions）

1. 新建一个 GitHub 仓库（public 或 private 均可），把本目录推上去：
   ```bash
   git init && git add . && git commit -m init
   git remote add origin git@github.com:<你>/<仓库>.git
   git push -u origin main
   ```
2. 仓库 → Actions → 运行 `build-ios`（push 会自动触发，也可手动 workflow_dispatch）。
3. 跑完后在该次运行底部下载 **QuizAce-unsigned-ipa** 工件，解压得 `QuizAce-unsigned.ipa`。

CI 会先跑 `node --check`、注入脚本自测和 Swift 结构自检，再 `xcodegen` + `xcodebuild`，失败会停在编译前的检查上。

> macOS runner 免费额度：public 仓库不限；private 仓库每月 2000 分钟（macOS 按 10 倍计）。一次构建约 2–4 分钟。

### 本机没有 git 时的一键发布

`tools/publish_github.ps1` 全程走 GitHub REST API：建仓库 → 上传全部文件 → 等 push 触发（没有就 `workflow_dispatch`）→ 轮询 → 下载 artifact 并解出 IPA。

```powershell
# classic PAT，勾选 repo + workflow；token 写进文件避免出现在命令历史里
powershell -NoProfile -ExecutionPolicy Bypass -File tools/publish_github.ps1 -TokenFile "$HOME\.qza_github_token"
# 私有仓库 / 自定义名字
powershell -NoProfile -ExecutionPolicy Bypass -File tools/publish_github.ps1 -TokenFile "$HOME\.qza_github_token" -Private -Repo QuizAce-iOS
```

产物：`QuizAce-unsigned.ipa`（放在脚本上一层目录），失败会把 Actions 日志存成 `QuizAce-actions-logs.zip`。

## 安装（未签名 IPA）

- **Sideloadly**（Windows/Mac）：连手机，拖入 IPA，填 Apple ID，自动签名安装；免费账号 7 天有效，到期重签。
- **AltStore / SideStore**：同理，可自动续签。
- **TrollStore**（仅部分系统版本）：可直接装未签名 IPA。

## 使用

1. 首次打开点底部「网址」，填培训系统网页地址（例如 `https://cmts...`），登录后进入答题页。
2. 点「题库」导入 `bank.json` 或安卓版导出的 `.dat`（QACE1 直接支持）。
   - 用 xlsx 转换：`python3 tools/bank2json.py 题库.xlsx -o bank.json`
   - 想先试跑可直接导入 `data/sample-bank.json`。
3. 页面右上角出现面板，显示识别到的题干、选项和题库答案；「自动:开」后会点正确选项，并依次点「确定/下一题」。
4. 面板「识别」可手动重扫；「收起」变小球。底部状态行会同步显示命中的百分比。

## 题库格式

```json
[
  {"s": "车门系统中门控器所需电压？", "a": "A", "o": ["110V DC", "220V DC", "380V AC", "24V DC"]},
  {"s": "以下哪些空调模式可以在HMI/DDU上设置？", "a": "A;B;C", "o": ["通风", "制冷", "制暖", "加湿"]},
  {"s": "上车作业之前需要确认客车两端挂好防护牌。", "a": "A", "o": ["是", "否"]}
]
```

- `s` 题干（题号、标点、空格会被归一化，可以带「3、」「（1）」之类的编号）
- `a` 答案：选项字母（多选可写 `A;B;C` 或 `ABC`），或判断题的 `对/错`、`是/否`、`正确/错误`、`√/×`
- `o` 选项文本数组；判断题写两项即可
- `.dat` 为 QACE1 文本格式：每行 `Q<TAB>题干<TAB>答案<TAB>选项...`

## 本地自测

不需要 Xcode：

```bash
node --check QuizAce/inject.js     # 语法
node tools/selftest.js             # 99 项：匹配、解析、面板、自动点选、iframe 中继、.dat、异常输入、性能
node tools/swift_sanity.js         # Swift 括号/字符串结构
python3 tools/embed_js.py          # 改完 inject.js 后必须重新生成 InjectJS.swift
```

`tools/dom-shim.js` 只用 Node 标准库模拟了注入脚本需要的那点 DOM API，测试场景包括：

- 原始题干、加噪题干（`3、对于列检, 不是车门作业检查项点的是?()`）都能命中；
- `A. 文本` 一行式和「标签/文本分成两个元素」两种选项布局；
- 单选框页面开启自动后只点正确答案，并依次点「确定」「下一题」，换题后重新走一遍；
- 多选题全部勾选；关闭自动不点选；
- 顶层壳页 + 子 frame 题目：顶层用子 frame 的解析结果，并把点选指令发回去；
- 同题干多套选项时按屏幕选项挑对版本；坏题库被拒绝。

## 关键实现说明

- **解析**：优先按 `innerText` 行文本找 A/B/C/D 选项行（支持 `A.` `A、` `A)` `（A）`，也支持「字母一行、文本一行」的布局），再从选项上方找最近的题型/题号标记切出题干；纯文本解析失败时，退回到 DOM 元素扫描。
- **匹配**：题干归一化（去题号、去标点、全半角统一）后先查精确索引，未命中再做 bigram Dice 相似度，阈值 `CONFIG.threshold = 0.72`；答案文本与屏幕选项同样用相似度对齐，所以选项顺序变了也能对。
- **点选**：优先点 `input[type=radio/checkbox]`；没有的话再派发 `pointerdown→mousedown→pointerup→mouseup→click` 事件序列，兼容 React/Vue。
- **iframe 协议**：`postMessage({tag:'__quizace_v2__', kind:'parsed'|'cmd'})`，子 frame 上报 `{stem, options}`，顶层回发 `{action:'click'|'button'}`；中间层会继续向上转发、向下派发，支持多层嵌套。
- **可调参数**：`inject.js` 顶部的 `CONFIG`（阈值、自动间隔、扫描间隔），或控制台执行 `QZA.setThreshold(0.8)` / `QZA.setGap(1200)`。

## 已验证（GitHub Actions 实跑）

- 运行环境 `macos-15` + Xcode 16（`DTSDKName=iphoneos18.5`），日志中出现 `通过 99 项`（注入脚本自测）与 `** BUILD SUCCEEDED **`。
- 产物 `QuizAce-unsigned.ipa` 约 64 KB：`Payload/QuizAce.app/QuizAce`（arm64，242 KB）+ `Info.plist`（`MinimumOSVersion 15.0`、`CFBundleIdentifier com.dsh.quizace.web`、`NSAllowsArbitraryLoads`），未签名，可直接交给 Sideloadly / AltStore。
- 可执行文件内可检索到 `__quizace_v2__`、`window.QZA`、`qza_bank_v1`，确认注入脚本已编进 IPA。

## 已知限制

- 只对**网页版**有效；如果培训系统只能在原生 App 里打开，这条路不成立。
- 页面解析是启发式的：不同系统 DOM 可能需要微调 `inject.js` 里的正则（`parseOptionText`、`TYPE_RE`）或 `CONFIG.threshold`；面板会显示实际识别结果，方便对照修改。
- 自动点选依赖页面元素可点击；若系统使用自绘 canvas、Shadow DOM 或强校验（如必须停留 N 秒、随机验证码），需要针对性适配。
- 未签名 IPA 必须用签名工具安装；不经过 App Store。
- Swift 部分在 Windows 上无法本机编译，由 Actions 的 macOS runner 编译；本仓库已用 `tools/swift_sanity.js` 做过结构兜底，若 CI 报编译错误看日志即可（通常是个别 API 的可用性）。

## 调试

- iOS 16.4+ 已打开 `webView.isInspectable`，可在 Mac/Windows 的 Safari 开发菜单里检查页面，直接看面板与 `QZA.stats()`。
- 面板状态行会显示「命中 xx%」「相似度不足(0.63)」「答案无法对应到屏幕选项」等原因，便于判断是题库缺题还是解析错位。

## 免责声明

仅供自有题库学习与效率工具用途；自动答题可能违反培训平台规则，请自行评估。
