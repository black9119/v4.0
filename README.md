# ios_voice_controller 4.0.2

iOS 仿系统电话（Flutter · iOS 18+ 端侧变声）。

## 目录

- `lib/`：界面与业务逻辑（拨号页、A 端通话页、B 端控制台、通话记录、隐藏设置等）
- `plugins/rb_voice/`：端侧音频插件（AVAudioEngine 采集 + WSOLA 调音 + LLVC 流式变声 + 降噪）
- `assets/audio/`：铃声、忙音、空号提示音
- `assets/llvc/`：包内 LLVC 音色模型（16k int8 ONNX，共 17 个）
- `ios/`：Xcode 工程与 Podfile（首次 `pod install` 自动下载 ONNX Runtime 静态框架）
- `.github/workflows/build-ios.yml`：GitHub Actions 手动构建无签名 IPA

## 构建

在 GitHub Actions 里手动触发 `Manual Build Unsigned IPA iOS12`（workflow_dispatch），产物为 `Runner-unsigned-ipa-ios12`。
