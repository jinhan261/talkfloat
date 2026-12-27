<div align="center">
  <img src="native/Resources/AppIcon.png" width="96" alt="TalkFloat icon">
  <h1>TalkFloat</h1>
  <p><strong>Listen in English. Follow in Chinese.</strong></p>
  <p>Live captions above your apps. Native to the macOS menu bar.</p>
  <p>
    <a href="https://github.com/jinhan261/talkfloat/releases/tag/v0.9.2"><img src="https://img.shields.io/badge/preview-v0.9.2-3478F6?style=flat&amp;labelColor=333333" alt="Preview 0.9.2"></a>
    <img src="https://img.shields.io/badge/macOS-26.4%2B-555555?style=flat&amp;logo=apple&amp;logoColor=white&amp;labelColor=333333" alt="Local models require macOS 26.4+">
    <img src="https://img.shields.io/badge/chip-Apple_Silicon-555555?style=flat&amp;labelColor=333333" alt="Apple Silicon">
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-555555?style=flat&amp;labelColor=333333" alt="MIT license"></a>
  </p>
  <p><a href="https://github.com/jinhan261/talkfloat/releases/tag/v0.9.2"><strong>Download DMG</strong></a> · <a href="#get-started">Get started</a> · <a href="https://github.com/jinhan261/talkfloat/issues">Report an issue</a></p>
  <p><a href="README.md">简体中文</a> · <strong>English</strong></p>
</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/caption-dark.png">
    <img src="docs/assets/caption-light.png" width="760" alt="TalkFloat floating bilingual captions with the current sentence and recent context">
  </picture>
</p>
<p align="center"><sub>Native caption window · Sample dialogue · Adapts to GitHub's light and dark themes</sub></p>

## Follow an English meeting

The features below describe the 1.0.6 source tree. The public download above still points to the 0.9.2 preview.

- **Pick a meeting app** or all system audio. Select “选择应用…” to search running apps. Toggle your microphone separately.
- **Keep the meeting going.** Local engine errors and microphone dropouts recover into the same transcript. If recovery keeps failing, the meeting pauses so you can continue it later. A busy Mac no longer ends the meeting, and any audio it missed is marked in the transcript. TalkFloat pauses after 10 minutes without speech, or when the selected meeting app quits.
- **Follow live captions** in a compact strip or expand to scroll through earlier turns. Return to live captions with one click.
- **Translate on this Mac** by default. Automatic mode uses the installed mixed-language resources when available and English recognition otherwise. There is no cloud engine, and the app does not upload audio or text.
- **Set preferred translations** for project names and acronyms before a meeting in Settings → 会议术语. The glossary applies to on-device translation. The caption menu lets you toggle the source or copy either language. “请核对原文” flags numbers or times the app could not verify against the source, including single digits that were joined into one number.
- **Review completed meetings** with search, copy, export and Move to Trash. Privacy mode disables text storage and runs locally. TalkFloat does not save audio.

<a href="https://github.com/jinhan261/talkfloat/releases/download/v0.8.7/talkfloat-demo.mp4"><img src="docs/assets/live-demo.gif" width="100%" alt="Actual screen recording: TalkFloat produces bilingual captions alongside an English video"></a>

[Watch the full demo · 27 seconds, no audio track](https://github.com/jinhan261/talkfloat/releases/download/v0.8.7/talkfloat-demo.mp4) · [Full-resolution screenshot](docs/assets/live-captions.png)

## Get started

**Apple Silicon Mac with macOS 26.4 or later.** Version 1.0.5 removes the Doubao cloud engine, so earlier systems are no longer supported. An Intel build is not available.

1. **Install.** For the meeting controls below, [build version 1.0.6 from source](docs/development.md#从源码安装). Open TalkFloat from Applications and look for the airship in the menu bar.
2. **Try the sample.** TalkFloat checks local language resources. Follow the prompts to prepare any missing packages. Sample captions are discarded. Only system audio permission is needed for the sample.
3. **Start a meeting.** Choose a meeting app or all system audio and click “开始会议翻译”. Selecting a browser includes its other tabs. Turn on the microphone only if needed.
4. **Manage captions.** Hiding captions keeps translation running. Pausing stops capture. Visible captions can appear in screenshots. Enable sharing protection manually before sharing the entire desktop to hide captions and the built-in records window. Turn it off and show captions to resume reading.
5. **End and review.** Click “结束翻译” and open “会议记录”. Change the archive folder or enable persistent privacy mode before the meeting.

If the original folder is unavailable after a restart, reconnect the disk, reselect the original folder and choose “重试原位置”. To use a new location, select a writable folder in “设置 → 会议记录”, then choose “恢复到当前文件夹…” and confirm. TalkFloat keeps the recovery copy if a file with the same name already exists in the new folder.

Customize the global shortcuts under “快捷键”. Defaults are ⌃⌥⌘T to start or end, ⌃⌥⌘P to pause or resume, and ⌃⌥⌘H to hide or show captions.

[Meeting controls](docs/assets/meeting-live.png) · [Compact captions](docs/assets/caption-compact.png) · [Sample records](docs/assets/meeting-library.png)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/menu-dark.png">
    <img src="docs/assets/menu-light.png" width="330" alt="TalkFloat menu with the caption airship icon and controls for meeting audio, microphone and privacy">
  </picture>
</p>
<p align="center"><sub>Menu bar panel from the local 1.0.4 build</sub></p>

The DMG is Developer ID signed and Apple notarized, with a SHA256 checksum. TalkFloat is open source under the MIT license. Source code and installers are publicly available; no GitHub sign-in is required. Starting with 0.9.0, use More → Check for Updates. Optional automatic checks are off by default; installation requires confirmation and is blocked during active or paused meetings. Upgrading from 0.8.x still requires finishing the session, quitting the app and replacing it manually.

## How it works

Built with **Swift, SwiftUI and AppKit**. Core Audio Process Tap captures system audio; AVAudioEngine captures the microphone. Each channel is processed independently, with results combined in the caption window and meeting record.

| Mode | Recognition and translation | Processing |
| --- | --- | --- |
| Apple | English SpeechTranscriber and Apple Translation | On this Mac |
| Cohere Nano | One Nano instance handles previews and final recognition, with Apple Translation for English | On this Mac with the MLX runtime and Nano checkpoint |

Either mode can turn on more accurate sentence translation in the advanced settings. After a sentence ends, Hy-MT3 translates it again on this Mac and replaces the caption. Apple's version stays if the check fails. This is off by default and needs your own copy of the model and llama.cpp. See [the setup notes](docs/architecture.md#整句翻译可选).

Version 1.0.0 defaults to automatic on-device selection on upgrade. Existing records retain their original engine, and records made with Doubao still open. See [Cohere setup](docs/architecture.md#cohere-本地识别). End and save the meeting before switching engines. Records default to `~/Library/Application Support/TalkFloat/Recordings`. Version 0.8.7 does not automatically import earlier Saylori records; custom folders remain unchanged.

TalkFloat uses only English and Mandarin language hints with Cohere Nano. When speakers mix both languages, it keeps the Chinese text and translates the English parts locally. Each audio channel filters likely third-language captions. Short phrases and names can still be misclassified. The app displays Simplified Chinese. The microphone gate and Voice Isolation can reduce background noise, but cannot guarantee speaker identity. Check names, numbers and technical terms, and inform meeting participants before use.

[Privacy](PRIVACY.md) · [Build from source](docs/development.md) · [Architecture](docs/architecture.md) · [Contributing](CONTRIBUTING.md) — these detailed guides are currently in Chinese.

## License

[MIT](LICENSE) © 2026 jinhan261. SpeexDSP retains its [BSD license](native/Sources/SpeexDSP/COPYING); updates use [Sparkle (MIT)](https://github.com/sparkle-project/Sparkle). Apple language models follow their own terms and are not distributed with this project. Third-party video content shown in the demo is not covered by the MIT license; see [asset notes](docs/assets/README.md).
