# ios_voice_controller 4.0.13

iOS 仿系统电话（Flutter · iOS 18+ 端侧变声）。

## 4.0.13+62
- 修复 4.0.12 真机日志里延迟线仍被顶到 240ms 的问题：`popInlineOutput` 原来要求每次回调都满足 `_zCount >= _zDelay + n`，预缓冲永远不能被消耗，推理稍一停顿就连续报 9 次断流、80ms 内把延迟线从 60 顶到 240ms。改为「预缓冲阶段攒够 `_zDelay+n` 才出声，出声后 `_zCount >= n` 即可从垫子里取」，真实欠载才计一次断流并重新预缓冲，避免重复计数。
- MeanVC2 延迟线基准 60ms → 40ms；若真断流，自适应 +20ms 一档并在新水位重新预缓冲。


## 4.0.12+61
- 修复真机通话卡顿/延迟：`dit_120ms.onnx` 的 13 个 DQ+Gemm 改写成 DQ+Transpose+MatMul+Add，让 ORT 融合为 MatMulNBits，避免每步推理都把 int8 权重还原成 fp32（单步 24.8ms → 5.0ms）。
- DiT KV 滑动窗口 1024 帧（约 10.2s）收紧到 256 帧（约 2.56s），长通话不再随缓存增长越跑越慢。
- 推理队列 `rb_voice.work` 提升到 `QOS_CLASS_USER_INTERACTIVE`，让 MeanVC2 固定跑在性能核，避免被调度到能效核后单块耗时超过 20ms 预算。

## 4.0.11+60
- A 端小屏自适应：拨号盘键盘/拨出键/输入区按屏宽比例缩放并优先压缩留白区，375×667、320×568 不再顶出屏幕；最近通话/通讯录/收藏/语音留言按 414×770 设计画布等比缩到屏内；底栏材质高度改读真实底部安全区。
- B 端小屏自适应：控制页按 414×818 原生安全区画布等比缩到屏内，小屏上接听/挂断键不再被裁切。
- B 端接听加固：点击接听后立即切到通话中并开始计时；全流程异常捕获并提示、恢复振铃可重试；accept 信令补登录房间并最多重发 3 次；重复来电覆盖旧来电、收尾中到来的新来电排队响铃；空闲时点接听提示「当前没有来电」。
- 新增 `test/layout_check_test.dart`：414×896 / 375×667 / 320×568 三种屏宽的 A 端布局黄金测试。

## 目录

- `lib/`：界面与业务逻辑（拨号页、A 端通话页、B 端控制台、通话记录、隐藏设置等）
- `plugins/rb_voice/`：端侧音频插件（Zego 采集回调 inline + MeanVC2 120ms 流式变声，ONNX Runtime 原生 C++ 引擎）
- `assets/audio/`：来电铃声、A 端等待接听回铃音（`ringback.wav`，BigSoundBank #1614 CC0 440Hz 回铃音裁剪为 1.5s 响 + 3.5s 停的 5s 循环）、忙音、空号提示音、A 端拨打 10086/10010 的本地客服语音（`hotline_10086.wav` / `hotline_10010.wav`）
- `assets/phone/phone.dat`：离线手机号归属地库（7 位号段二分查询，B 端展示 A 端所拨号码归属地）
- `assets/meanvc2/`：包内 MeanVC2 模型（content_160ms / dit_120ms / vocoder 三份 int8 ONNX）与 20 个明星音色说话人向量（于谦、郭德纲、林志玲、张召忠、赵忠祥、赵本山、赵丽颖、胡歌、古月、岳云鹏、王垠、陈震、张艺谋、梁静茹、王心凌、海霞、何炅、撒贝宁、周涛、董卿）
- `ios/`：Xcode 工程与 Podfile（首次 `pod install` 自动下载 ONNX Runtime 静态框架）
- `.github/workflows/build-ios.yml`：GitHub Actions 手动构建无签名 IPA

## 构建

在 GitHub Actions 里手动触发 `Manual Build Unsigned IPA iOS12`（workflow_dispatch），产物为 `Runner-unsigned-ipa-ios12`。
