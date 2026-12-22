# TalkFloat 固定会议评测 v1

2026-11-13 用户提出要求，2026-11-14 完成切片校准并冻结 v1。5 段公开会议音频，181.65 秒，30 个固定参考事实。复用 `--meeting-test`、`analyze-engine-test.py` 和 `check-meeting-archive.py`，不修改产品翻译链路。

来源沿用项目之前测试的 [2024-06-12 FOMC 发布会](https://www.federalreserve.gov/monetarypolicy/fomcpresconf20240612.htm)，对照[官方文字稿](https://www.federalreserve.gov/mediacenter/files/FOMCpresconf20240612.pdf)和官方英语字幕。时间均相对官方播放器。五段来自同一活动，不能代表五种会议、多人重叠、口音覆盖或长会稳定性。官方字幕比音频存在约 1–2 秒的偏移；首轮发现开头缺词和下一句尾部混入后，已结合 PCM 静音间隙校准边界，再重跑基线。原轮保留为校准记录，不参与比较。这里的边界是最终音频切点，不是逐词声学标注。

| 固定 ID | 原视频范围 | 时长 | 核对重点 |
|---|---|---:|---|
| 01-growth | 01:14.900–01:59.300 | 44.40s | GDP 3.4% → 1.3%、私人最终购买 2.8%、长句插入与比较关系 |
| 02-expectations | 03:51.800–04:21.700 | 29.90s | well anchored、证据来源、2.6%／2.3%／2.0% 的对应年份 |
| 03-policy-risks | 05:22.200–05:58.900 | 36.70s | 否定、持续向 2% 回落、过早与过晚放松政策的两种风险 |
| 04-steve | 08:08.800–08:48.300 | 39.50s | Steve Liesman／CNBC、2.8／2.75／2.6 与时点、条件追问 |
| 05-nick | 10:42.650–11:13.800 | 31.15s | Nick Timiraos／WSJ、Powell、15/19、一次或两次、九月降息条件 |

## 固定素材与版本

`corpus.json` 是唯一参考口径，含精确采样数、PCM SHA256、原文和逐项中文验收要求。`audio/` 保留本机固定 WAV，mono PCM16 / 16 kHz，无变速、合成或降噪。第三方音频不属于项目 MIT 授权，音频被 Git 忽略，不上传公共仓库。

音频已经在本机准备好。另一台机器可从公开来源重建：

```sh
python3 scripts/meeting_eval.py prepare
python3 scripts/meeting_eval.py validate
```

`prepare` 需要 curl、ffmpeg 和网络，先重建并验证全部五段，再保存。若源媒体或解码结果变动导致 PCM 不同，明确失败；不自动修改参考值或覆盖旧样本。已有相同格式的官方源 WAV 可通过 `prepare --source-wav PATH` 离线准备。保持 v1 不变；将来确需换素材或评分标准，复制成 v2，不能混比。

## 运行同一套标准

先正常结束并退出 TalkFloat；运行器发现已有实例会拒绝启动。关闭其他系统音频，维持相同输出设备和系统设置。默认关闭麦克风，不读取私人会议录音，不改变系统音量、代理或用户凭据。测试样本会出声，也会像既有集成测试一样产生正常 Markdown 记录；测试证据另外保留到指定目录。

```sh
python3 scripts/meeting_eval.py run docs/meeting-eval-runs/baseline-local \
  --app /Applications/TalkFloat.app --engine local --variant local-0.9.0-baseline
```

每次使用新的输出目录，不覆盖旧结果。按 manifest 顺序，每段启动独立测试实例；引擎就绪后静音等待 2 秒，再原速播放；播放结束等待 8 秒，再触发已有 harness 的 5 秒收尾。保存 App 二进制哈希、版本、系统版本、硬件型号、协议、变体名称及原始事件。`source_commit` 是运行时仓库的 checkout，不证明已安装二进制的构建来源；实际被测 App 以二进制哈希为准。结束只退出本次创建的实例。失败保留并中止本轮，重跑使用新目录，不挑成功片段拼成一次通过。

换模型、配置或提示词后：

```sh
python3 scripts/meeting_eval.py run docs/meeting-eval-runs/candidate-local \
  --app /path/to/candidate/TalkFloat.app --engine local --variant candidate-description
```

有外置配置／提示词文件时加 `--config PATH` 记录其 SHA256；只记录文件名和哈希，不复制可能含凭据的内容；此参数不会替 App 加载配置，须先让候选 App 实际采用该配置。目前 Apple 引擎没有通用聊天提示词入口，Apple 模型精确修订未公开；系统版本是必要的比较元数据。

豆包可以用同样脚本，但必须显式选择 `--engine doubao --accept-cloud-cost`；它会把这些公开音频发送到已配置的服务并产生用量。评测关闭本地快速预览，测纯云端结果；不能把结果解读为日常混合预览的首屏体验。本轮默认不调用豆包。

## 质量评分：先看事实，再看速度

运行完成自动生成 `review.json`，每个参考事实默认 `pending`。审阅者逐项对照固定原文与最终中文，填 `reviewer`、`reviewed_utc`、`verdict`、原文输出中的 `evidence` 和理由 `note`；reviewer 可为具名人类或明确标注的 Agent。数字／姓名的字面出现不能证明所属对象、时点、否定与条件正确。ASR 英文用于定位错误来源，评分对象为最终归档的中文。

- `correct`：整个参考事实正确；允许自然改写、可辨识的人名音译或保留英文名。
- `incorrect`：尝试表达该事实，但关键数字、人名、对象、关系、否定或条件出错。
- `omitted`：没有表达该参考事实；与“表达了错误事实”分开。
- `pending`：未审阅，不能产生完整正确率。

分开报告数字、人名、关键含义正确数，以及全部 30 个参考事实的正确率和遗漏率；跨类别事实在总数只算一次。额外无依据内容记入每段 `unsupported_additions`，每条填 `{"evidence": "真实译文片段", "note": "无依据的理由"}`，不掩盖在平均分中。错译、漏译、没匹配上的条目不能从分母删除。评分是参考事实覆盖与正确性，不是通用翻译准确率或流畅度总分。

运行前验证音频的固定哈希。`review.json` 绑定参考与原始证据哈希；改动参考、事件、存档或运行元数据后旧审阅失效。每个正确／错误结论需引用真实译文片段；引用不存在会失败。归档完整性、收尾释放资源及麦克风关闭单独验收。

```sh
python3 scripts/meeting_eval.py score docs/meeting-eval-runs/baseline-local
python3 scripts/meeting_eval.py score docs/meeting-eval-runs/candidate-local
python3 scripts/meeting_eval.py compare \
  docs/meeting-eval-runs/baseline-local docs/meeting-eval-runs/candidate-local \
  --output docs/meeting-eval-runs/comparison.json
```

## 延迟口径与解释

1. **首段中文**：固定 WAV 播放进程启动，到首条累计至少四个汉字的系统翻译事件。
2. **尾段定稿**：最后一条非空系统译文定稿事件，减去播放启动时刻与固定 PCM 时长之和；负值表示片段末尾静音结束前已定稿，不擅自截断为零。
3. 另标记是否到停止触发后才定稿；同一收尾协议才能比较。

这两个值是播放启动／模型日志代理指标：包含播放器启动及输出设备路径，未标定真实声学起点，也不测像素显示，更不代表首段译文正确。运行记录启动调用时间区间和时钟漂移；沿用旧 `engine-analysis.json` 作为辅助信息，不把模型自己划分的句子时间当作跨模型统一参照。

每段列原值；5 段全有结果才汇总中位和最大值，缺测用 null，不用零。五个样本不另给易误读的 P95。比较先看事实退步，再看延迟增减；不把漏掉难句带来的变快当作改善。单轮只建立基线，做性能结论建议同环境各跑至少三轮；不同系统／硬件会明确标记。比较同时列出逐事实的退步与改善，即使总分不变也不会把修好一处、弄坏另一处抵消隐藏。

## 工具回归

```sh
python3 -B -m unittest discover -s scripts/tests -p 'test_meeting_eval.py' -v
```

覆盖样本哈希、固定分母、未审阅、错误证据、参考篡改、存档失败、云端分段增量、固定播放时钟、漏测和比较约束。没有替换原有 Swift 单元测试或生命周期测试。
