<div align="center">
  <img src="native/Resources/AppIcon.png" width="96" alt="TalkFloat 图标">
  <h1>TalkFloat</h1>
  <p><strong>开英文会议时，抬眼看一句中文，随时跟上讨论。</strong></p>
  <p>原生 macOS 菜单栏工具 · 英语 → 简体中文</p>
  <p>
    <a href="https://github.com/jinhan261/talkfloat/releases/tag/v0.9.2"><img src="https://img.shields.io/badge/preview-v0.9.2-3478F6?style=flat&amp;labelColor=333333" alt="预览版 0.9.2"></a>
    <img src="https://img.shields.io/badge/macOS-26.4%2B-555555?style=flat&amp;logo=apple&amp;logoColor=white&amp;labelColor=333333" alt="本地模型需要 macOS 26.4+">
    <img src="https://img.shields.io/badge/chip-Apple_Silicon-555555?style=flat&amp;labelColor=333333" alt="Apple Silicon">
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-555555?style=flat&amp;labelColor=333333" alt="MIT 许可证"></a>
  </p>
  <p><a href="https://github.com/jinhan261/talkfloat/releases/tag/v0.9.2"><strong>下载 DMG</strong></a> · <a href="#开始使用">使用说明</a> · <a href="https://github.com/jinhan261/talkfloat/issues">反馈问题</a></p>
  <p><strong>简体中文</strong> · <a href="README.en.md">English</a></p>
</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/caption-dark.png">
    <img src="docs/assets/caption-light.png" width="760" alt="TalkFloat 双语悬浮字幕，当前句与最近内容同时显示">
  </picture>
</p>
<p align="center"><sub>原生字幕窗口 · 示例对白 · 随 GitHub 深浅色切换</sub></p>

## 跟上英文会议

以下说明对应 1.0.6 源码。上方下载链接仍指向已发布的 0.9.2 预览版。

- **选好声音，一键开始**。可选所有系统声音或单个应用。要限制收听范围，点「选择应用…」并搜索会议软件。麦克风可单独开关。
- **字幕随会议调整**。精简布局显示当前句，展开后可以滚动回看，点击「回到实时」跟上新发言。麦克风和会议声音分开标注。
- **默认本机翻译**。在这台 Mac 上优先使用已就绪的中英混说资源，否则使用英语识别。没有云端引擎，App 不上传声音和文字。
- **约定项目名的译法**。会前到「设置 → 会议术语」填写英文和希望显示的译名。本机翻译会优先采用这些译名。金额、时间等无法自动核对，或者单个数字被连成一个数时，字幕和记录会提示「请核对原文」。点字幕窗的「…」可以开关原文或单独复制译文。
- **会议中断会自己接上**。本机引擎出错或麦克风断开时自动恢复，继续写入同一份记录。多次未能恢复时会暂停，可以稍后继续。电脑一时繁忙不会中断会议，漏掉的声音会标在记录里。10 分钟没有人发言，或所选会议应用退出时，会自动暂停。
- **按需保留会议记录**。内置搜索、改标题、阅读、复制和 Markdown 导出。刚结束的会议可以点「继续」写回同一份记录。隐私模式只在本机翻译，不保存本次会议文字。所有模式均不保存录音。

<a href="https://github.com/jinhan261/talkfloat/releases/download/v0.8.7/talkfloat-demo.mp4"><img src="docs/assets/live-demo.gif" width="100%" alt="真实使用录屏：播放英文视频时，TalkFloat 持续显示中英字幕"></a>

[观看完整演示 · 27 秒，无音轨](https://github.com/jinhan261/talkfloat/releases/download/v0.8.7/talkfloat-demo.mp4) · [查看原尺寸实机截图](docs/assets/live-captions.png)

## 开始使用

**Apple 芯片 Mac，macOS 26.4 或更新版本。** 1.0.5 起移除了豆包云端引擎，因此不再支持更早的系统。暂不提供 Intel 版。

1. **安装**。体验下列会议功能请使用 [源码构建](docs/development.md#从源码安装) 的 1.0.6。如果已经安装，打开「应用程序」中的 TalkFloat，在右上角菜单栏找到飞艇图标。
2. **试用字幕**。首次打开会自动检查本机语言资源。按提示准备语言资源，播放内置英语样本，允许「仅系统录音」。试播无需麦克风，也不保存文字。
3. **开始会议翻译**。点「收听来源」，可直接用「所有系统声音」，或点「选择应用…」搜索已打开的会议软件。浏览器会议请选浏览器，范围会包含该浏览器的其他标签页。默认不要求录屏权限。需要翻译自己的发言时再开启麦克风。
4. **暂停、收起和结束**。暂停停止收听，收起仍会翻译。菜单和字幕可正常截图，共享整个桌面前手动开启「共享保护」，字幕与内置记录窗口都会隐藏。结束共享后关闭保护，按「显示字幕」恢复。希望自己继续看字幕时，请只共享演示窗口并检查预览。
5. **会后查看记录**。点击「结束翻译」，从「会议记录」查看已结束的会议。删除会将对应文件移到废纸篓。在「设置 → 会议记录」可改变存储位置或开启持续生效的隐私模式。

如果重启时原记录文件夹已不可用，可重新连接原磁盘，在设置中选好原文件夹并点「重试原位置」，或在「设置 → 会议记录」指定可写的位置，再点「恢复到当前文件夹…」并确认。新位置有同名文件时会保留恢复副本，避免覆盖。

| 全局快捷键 | 操作 |
| --- | --- |
| ⌃⌥⌘T | 开始或结束翻译 |
| ⌃⌥⌘P | 暂停或继续 |
| ⌃⌥⌘H | 收起或显示字幕 |

在「设置 → 快捷键」可修改或清除组合键。

[会中控制](docs/assets/meeting-live.png) · [精简字幕](docs/assets/caption-compact.png) · [会议记录示例](docs/assets/meeting-library.png)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/menu-dark.png">
    <img src="docs/assets/menu-light.png" width="330" alt="TalkFloat 菜单栏面板，可选择会议音源、麦克风与隐私模式">
  </picture>
</p>
<p align="center"><sub>1.0.4 本机构建的菜单栏面板</sub></p>

已发布的 0.9.2 DMG 使用 Developer ID 签名并通过 Apple 公证，附 SHA256 校验文件。项目以 MIT 许可证开源，源码与安装包均可直接获取，无需登录 GitHub。0.9.0 起可从「更多 → 检查更新」安装新版本；可选自动检查默认关闭，更新需要确认，进行中或暂停的会议会阻止安装。首次从 0.8.x 升级仍需结束会话、退出旧版后手动替换 App。

## 如何实现

使用 **Swift + SwiftUI + AppKit**，通过 Core Audio Process Tap 采集系统声音，通过 AVAudioEngine 采集麦克风。两路音频独立处理，结果汇入同一个字幕窗口与会议记录。

| 模式 | 识别与翻译 | 数据处理与费用 |
| --- | --- | --- |
| Apple 本地 | SpeechTranscriber 识别英语，TranslationSession 翻译 | 本机处理，无 API 费用 |
| Cohere Nano | 同一份 Nano 权重负责预览和定稿，Apple 翻译英文 | 本机处理，需 MLX 环境与 Nano 权重 |

两种模式都可以在高级设置中打开「更准确的整句翻译」。一句说完后，由本机的 Hy-MT3 重译并替换，核对不通过时保留 Apple 翻译。默认关闭，需自备模型文件与 llama.cpp，见[资源说明](docs/architecture.md#整句翻译可选)。

1.0.0 升级后首次默认按本机资源自动选择，旧会议保留原引擎标记，以前用豆包生成的记录仍可打开。请参阅 [Cohere 资源配置说明](docs/architecture.md#cohere-本地识别)。每次会议使用同一引擎，结束并存档后可以切换。默认记录目录为 `~/Library/Application Support/TalkFloat/Recordings`；0.8.7 不自动导入早期 Saylori 记录，用户选定的自定义目录保持不变。

Cohere Nano 只使用英语或普通话识别提示。中英混说时保留中文，翻译英文。系统声音和麦克风各自过滤明显的其他语言，短词和人名仍可能误判。App 界面为简体中文。麦克风门限与语音突显可以减少背景声，但不能保证只识别本人；数字、姓名和专业术语请核对。使用前请告知会议参与者。

[隐私说明](PRIVACY.md) · [源码构建](docs/development.md) · [架构](docs/architecture.md) · [参与贡献](CONTRIBUTING.md)

## 许可证

[MIT](LICENSE) © 2026 jinhan261。SpeexDSP 保留其 [BSD 许可证](native/Sources/SpeexDSP/COPYING)，更新器采用 [Sparkle（MIT）](https://github.com/sparkle-project/Sparkle)。Apple 语言模型遵循其自身条款，不随项目分发。演示中的第三方视频内容不属于 MIT 授权范围，详见[素材说明](docs/assets/README.md)。
