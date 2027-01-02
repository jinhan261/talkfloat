# 开发与验证

## 本机回归（1.0.6）

- `swift test --package-path native --scratch-path .build-talkfloat --arch arm64` 运行两个测试目标。关注 `MeetingLanguageTests.testMeetingFactContrastPairs` 的正误对照、`MeetingTranslatorTests` 的缓存与重译回退、`CaptionRevisionTests` 的时序和回声索引边界。翻译服务替身只验证流程。
- `python3 -B -m unittest discover -s scripts/tests` 覆盖带底噪的停顿、轻声发言、连续语音切分与音频时钟。长会性能需另外统计真实输入的时延、CPU 和内存。
- 检查深浅色、最小设置窗口、400 × 118 精简字幕、400 × 300 展开字幕、核对提示和术语编辑。离线样音测试与真实麦克风、蓝牙切换分别验收。
- 先运行 `python3 -B scripts/check-repository.py --worktree`，扫描当前源码和未忽略的新文件。默认命令仍检查 Git 索引。提交前分别检查并人工复核差异。
- Swift 测试同时覆盖核心和 App 两个目标。App 测试注入模拟采音与翻译服务，覆盖主线程阻塞、失败与停止交错、麦克风拒绝后重试、暂停并结束。测试不调用真实麦克风。
- 签名后运行 `dist/Build.noindex/TalkFloat.app/Contents/MacOS/TalkFloat --check-meeting-experience --offline-audio --dual-audio`。该参数在内置样音路径上阻塞界面线程，检查前八个包是否仍可发送。Nano 额外开启第二路再取消。检查首路三句定稿和退出状态。
- 仓库内的 `.github/workflows/test.yml` 配置了 Git 索引检查、Python 和 Swift 测试。需要推送后才能检验远端运行。签名和本地模型回放另在 Mac 上验证。

## 环境与构建

本机验证环境：Apple Silicon、macOS 27.0.1、Swift 6.4.2 / macOS 27 SDK。Swift Package 最低部署 macOS 26.4，Swift 5 language mode。运行需要已下载的系统语言模型。

```sh
swift test --package-path native --scratch-path .build-talkfloat
scripts/build-app.sh
```

构建脚本从 `native/Resources/AppIcon.png` 制作图标，输出 `dist/Build.noindex/TalkFloat.app` 和版本 ZIP，不依赖历史 HTML 原型目录。签名使用 `TALKFLOAT_SIGN_IDENTITY`，未设置时仅在本机恰有一个 Apple Development 证书时自动选择；兼容旧环境变量 `SAYLORI_SIGN_IDENTITY`；没有唯一可用证书会明确失败；开发者可以显式传入 `--ad-hoc` 做本机源码试用，绝不静默退回临时签名。证书私钥、钥匙串、签名 ZIP 不提交 Git。

需要签名安装才能稳定检验系统录音权限。更换签名身份可能触发重新授权；在同一开发机上应显式固定原身份。0.8.6 分发版已完成 Developer ID 签名，DMG 公证 Accepted、票据和 Gatekeeper 验证通过，作为私有预览 Release 提供下载。

### 从源码安装

需要完整 Xcode 与包含 macOS 26.4 Speech / Translation API 的 SDK。仓库已公开，可直接 clone。

```sh
git clone https://github.com/jinhan261/talkfloat.git
cd talkfloat
scripts/install-local.sh --ad-hoc
```

脚本编译并安装到 `~/Applications/TalkFloat.app`。临时签名仅供本机试用，重新构建可能要求再次授权，且脚本拒绝覆盖已有证书签名版。持有开发证书时用 `TALKFLOAT_SIGN_IDENTITY='你的证书 SHA-1' scripts/install-local.sh` 固定签名。不要关闭系统安全检查来替代签名。

### DMG 打包

已有 `dist/Build.noindex/TalkFloat.app` 后运行 `scripts/package-dmg.sh --development`，得到带 `-development.dmg` 后缀的开发预览及 SHA256 文件。内容仅有签名 App、Applications 链接及安装说明；不打包本机会议记录、模型、密钥、诊断文件。脚本核对签名和 arm64、拒绝覆盖已有产物、校验镜像并自动清理项目内临时打包目录，不重签或替换已安装 App。

正式模式为 `scripts/package-dmg.sh --release`：需要源 App 已有 Developer ID Application 签名，并设置同类 `TALKFLOAT_SIGN_IDENTITY` 和已配置的 `TALKFLOAT_NOTARY_PROFILE`。它给 DMG 签名，提交公证，验证 Accepted 后绑定票据并检查 Gatekeeper，最后生成 SHA256。不会自动创建证书、索取密码或上传 GitHub Release。开发证书不能走正式模式；0.8.6 已实际走通正式分支：Apple Accepted、票据绑定/验证、DMG 与内含 App 的 Gatekeeper 检查均通过。详细顺序见发布文档。

可用 `TALKFLOAT_APP_PATH` 指向独立的签名 App 副本；脚本仍将 DMG 和校验文件输出到项目 `dist/`，不修改源 App。额外构建副本应放在 `.noindex` 目录内或保存为 ZIP，避免被应用搜索收录。

## 会议体验回归（2026-12-15，1.0.0）

以下命令针对已经构建的应用，在可用的 macOS 图形会话中运行。先退出日常实例，避免抢占快捷键。使用单独的临时目录和合成语句，不读取用户会议，不调用麦克风或系统收音。

```sh
dist/Build.noindex/TalkFloat.app/Contents/MacOS/TalkFloat --check-meeting-experience --offline-audio
dist/Build.noindex/TalkFloat.app/Contents/MacOS/TalkFloat --render-design "$(mktemp -d)"
```

`--offline-audio` 可以另加 `--stall-audio`。它让真实的本机引擎经历 3.5 秒停顿，检查同一会话能继续、时间轴不变、停顿后的句子仍有定稿译文。

`--meeting-test` 配合 `--source <Bundle ID>` 时只收指定应用的声音，其他应用的声音不会混入。该应用需要通过 `open` 启动，从终端直接运行时系统会把声音记在终端名下。另加 `--refine` 可在这次测试中打开整句翻译，不改用户的设置。

第一条检查暂停和结束、回看、共享保护、隐私与试播不落盘、普通会议写入和搜索、快捷键冲突。检查输出的快捷键注册数量，确认各可用引擎的 `complete final pairs` 为真。缺少资源时出现的 `SKIP` 应单独记录。音频从内置样本转换为 16 kHz PCM，按 80 毫秒送入。计时从本机引擎启动完成到首次可读译文事件，单位毫秒。Nano 就绪时还要看到 `PASS bilingual previews, finals and withdrawal`，覆盖两路预览、定稿过滤、草稿撤回与恢复。另有混说文本翻译检查。真实会议仍需单独验证。

第二条导出原生组件，检查深浅色、长句窄窗、选择菜单、快捷键及会议记录。安装后需用字幕预览实际切换精简和展开，核对历史区随窗口变化。跨端共享和分应用收听另做实机验收。

## 自动与实机验证

0.9.5 的 `scripts/run-native-test.py` 支持 `--engine local` 和 `--engine cohere-nano`。旧参数 `cohere` 兼容映射到 Nano。用 `python3 -B -m unittest discover -s scripts/tests` 验证两路音频共用一个 Nano 实例、分别使用英语或普通话提示、独立预览和定稿、缺少 Nano 时停止，以及会议评测工具。

单元测试覆盖两路字幕配对、暂停后历史、存档修订、疑似回声、门限、布局与发送策略。DSP 样本是合成信号；既有英语生命周期样音由 macOS `say` 生成。`native/Tests/Fixtures/meeting-eval-v1` 另提供固定的公开真人会议片段，供质量与延迟回归。

可选实机集成检查自动识别 `/Applications/TalkFloat.app` 或 `~/Applications/TalkFloat.app` 的唯一安装，也可用 `--app PATH` 明确指定。退出当前实例，先准备语言模型，然后执行：

```sh
python3 scripts/run-native-test.py docs/local-integration --engine local
python3 scripts/analyze-engine-test.py docs/local-integration
python3 scripts/check-meeting-archive.py docs/local-integration
```

使用一个全新的输出目录，防止上轮 marker/status 被复用。此测试自动播放合成英语，经真实系统采音和所选引擎验证暂停、恢复、隐藏字幕、窄窗、存档、停止与取消。默认关闭麦克风，显式加 `--with-microphone` 才收听现场。退出测试后恢复原音源、麦克风开关和字幕位置尺寸。

`--chrome` 只切换采音目标，不自动播放浏览器；使用该模式需自行安排测试页和两个播放结束 marker。诊断输出包含字幕文字，只保存在本机，不上传仓库。启动参数中的 `--self-test`、`--meeting-test` 与 `--ui-review` 用于测试，普通启动不会主动采音。

## 提交检查与清理

```sh
git add native scripts README.md .gitignore docs/architecture.md docs/development.md docs/code-review.md
python3 scripts/check-repository.py
git diff --cached --check
git diff --cached --stat
```

上传前还需人工审阅新增文本。扫描器检查 Git index 的范围、常见凭据格式、绝对用户路径；不能检测所有无前缀 Token。禁止提交真实文字记录、测试日志、截图、个人配置和密钥。历史原型及本机产品决策资料保留在开发机。

完成开发、构建与测试后，核实本项目 `.build-talkfloat`、`native/.build` 以及有项目归属证据的 DerivedData/临时打包目录，再清理旧缓存。保留源代码、签名 App、版本 ZIP/DMG、当前 dSYM、已安装 App 和 App 数据。禁止笼统清空全部 DerivedData。

## 引擎对照

`--meeting-test OUTPUT --engine local|cohere-nano --with-microphone` 等待 OUTPUT/start，再开始真实采音；OUTPUT/finish 结束并存档。默认 Chrome，`--system-test` 改为所有系统声音。测试结束恢复原音源、模式和麦克风偏好。

`analyze-engine-test.py OUTPUT` 分引擎、分音源计算模型时间轴至文字可用的耗时，不能当作人工标注声学延迟或屏幕显示延迟。两个引擎断句不同，汇总不能直接当成相同句子的速度差；应补充同文匹配样本。`check-meeting-archive.py OUTPUT [REFERENCE]` 对账定稿事件与测试目录的 `archive.plist` 快照、用户 Markdown（兼容历史 JSON 测试输出），参考文稿用于定位差异，不生成未经验证的准确率。

## 固定会议评测（v1，2026-11-14）

[固定素材、评分规则与复跑指南](../native/Tests/Fixtures/meeting-eval-v1/README.md)是模型／配置变更的质量对照入口。五段公开 FOMC 音频共 181.65 秒，30 个固定参考事实；覆盖数字、人名、否定／条件、漏译与统一播放时钟下的延迟。五段来自同一活动，不代表五种独立会议。

```sh
python3 -B scripts/meeting_eval.py validate
python3 -B scripts/meeting_eval.py run docs/meeting-eval-runs/candidate-unique \
  --app /Applications/TalkFloat.app --engine local --variant candidate-description
# 填写自动生成的 review.json：具名审阅者、逐项结论、真实译文证据与理由。
python3 -B scripts/meeting_eval.py score docs/meeting-eval-runs/candidate-unique
python3 -B scripts/meeting_eval.py compare \
  docs/meeting-eval-runs/2026-11-14-local-v1 docs/meeting-eval-runs/candidate-unique \
  --output docs/meeting-eval-runs/comparison.json
python3 -B -m unittest discover -s scripts/tests -p 'test_meeting_eval.py' -v
```

首次换机器先运行 `prepare` 重建并校验 PCM。音频、原始诊断和分数均只存本机，Git 只收录工具、参考口径与说明。比较保留全部事实分母，逐项列出退步／改善；未审阅或归档失败不能通过比较。延迟是播放进程启动至模型事件的代理值，不宣称声学或屏幕延迟；速度决策需同环境多轮。现有 Apple 引擎没有通用提示词入口，`--config PATH` 仅记录外置配置哈希，须先让被测 App 实际采用配置。

本机首份正式基线为 `docs/meeting-eval-runs/2026-11-14-local-v1/`；此前 `2026-11-13-local-v1` 仅是音频切点校准记录，不能参与比较。更改 v1 音频或参考会被校验拒绝，新增覆盖范围另开 v2。

## TalkFloat 改名兼容

0.8.0 对外名称、可执行文件、App/ZIP 和错误提示均为 TalkFloat。为了沿用已有授权、偏好和记录，Bundle ID `app.saylori.mac`、钥匙串 service `app.saylori.credentials`和内部通知名保持稳定；源码的 SayloriCore 模块名同样保留。SPM 主可执行目标改为 TalkFloat，源文件目录通过 path 显式指定。后续若改这些持久化标识，必须先实施并验证迁移。

2026-11-03 按用户要求将 GitHub 仓库从 `jinhan261/saylori` 改为 `jinhan261/talkfloat`，README 和当前 Git remote 同步。此为同一仓库改名，历史和 private 状态保留；不改变上述 App 持久化身份，也不移动开发者现有工作目录。

## 品牌图标

0.9.6 采用「字幕飞艇」。`native/Resources/AppIcon.png` 是选定的 1024 × 1024 彩色原稿，打包脚本从它生成各尺寸的 `AppIcon.icns`。运行组装好的 App 的 `--render-brand-icon <输出.png>`，即可导出包内最高分辨率的图标来核对打包结果。`BrandArtwork.swift` 单独绘制菜单栏、首次设置和面板标题共用的单色飞艇，眼睛和两行字幕以镂空呈现，随系统外观反色。翻译中的蓝点由独立视图绘制。`--render-design <目录>` 可查看浅色和深色下的待机、翻译中样例。

0.8.2 增加 `scripts/install-local.sh [--ad-hoc]`，安装到用户 Applications 并保留旧安装备份；正在运行时拒绝替换。安装命令见本文。仓库公开前额外执行 `python3 scripts/check-repository.py --history`，检查所有可达历史中的文本与文件范围。


## 构建与本机安装清理（0.8.5）

展开的构建 App 存入 `dist/Build.noindex/`，版本 ZIP/DMG 仍位于 `dist/`。构建先在项目临时目录组装全新 Bundle，签名验证后才替换构建输出，避免旧资源混入。安装脚本将旧版压缩为 ZIP 并验证归档，替换失败时恢复原安装；不再产生会被启动器收录的 `.app.backup` 目录。正常退出或失败时清理自己的临时安装目录。

不要同时保留 `~/Applications/TalkFloat.app` 与 `/Applications/TalkFloat.app`。DMG 用户保留自己选择的一个安装位置即可；源码安装脚本默认使用前者。移动或卸载 App 不应删除钥匙串、偏好及会议记录。


## 纯音频采集验证（0.8.6）

仅授予 TalkFloat“仅系统录音”，撤销其录屏授权后测试。若系统仍显示开关开启但日志报告签名 requirement 不匹配，按 macOS 正常设置流程刷新对应 App 的旧音频授权；不要重置所有应用或修改 TCC 数据库。麦克风是独立权限，不能用其权限替代系统音频权限。

Chrome 测试先确认标签页实际有声：自动化工具可能将测试标签页静音，页面进度条走完不等于向系统输出了音频。正向播放 Chrome 样音；反向使用其他播放器播放另一份样音，并确认 Chrome-only 记录不含该句。测试输出与真实会议记录仍只留本机。

0.8.7 默认存储改为 `~/Library/Application Support/TalkFloat/Recordings`，Recovery 同样位于 TalkFloat 下；不自动恢复旧 Saylori 目录。用户选定的自定义目录不变。

## 首次设置与更新验证（1.0.0）

日常菜单与独立设置/首次设置使用同一 SessionModel。首次试播不保存文字，不开启麦克风。静音不是权限拒绝；先播放有声内容，再核对真实采音帧与字幕。

SwiftPM 固定 Sparkle 2.10.1，提交 Package.resolved。构建脚本嵌入完整 Framework，按叶子到外层签名各 helper/XPC。Developer ID 版本启用 Hardened Runtime 与时间戳；本机 ad-hoc 构建仅供开发，不作为正式发布。

发布更新必须使用 App 的 SUPublicEDKey 对应私钥签名最终安装包。私钥保留钥匙串，不存仓库或日志；公证完成和票据绑定后再生成 Ed25519 签名，之后不能修改包内容。用 scripts/make-appcast.py 生成固定版本下载地址的 feed，上传 Release 附件并验证公开可下载后再提交 feed。提交后运行 `python3 scripts/check-update-feed.py`，README 提供的版本与更新源不一致时会报错。完整步骤见 distribution.md。

验收覆盖：首次设置退出/取消、权限拒绝与静音说明、模型准备取消、样音三句中英定稿且无试播存档、设置键盘操作、选择菜单展开样式、字幕最小尺寸；更新需验证有效签名升级、被修改安装包拒绝、会话中/暂停/存档失败/目录面板打开时不可安装，以及升级后偏好和记录保留。干净 Mac、模型首次下载、旧系统和耳机热插拔没有实测时须如实标记。
