Pod::Spec.new do |s|
  s.name             = 'rb_voice'
  s.version          = '1.0.0'
  s.summary          = 'On-device MeanVC2 voice changer for Zego custom audio capture'
  s.description      = 'MeanVC2 流式端侧变声（ONNX Runtime）→ Zego 采集回调 / PCM 回吐'
  s.homepage         = 'https://github.com/black9119/ios_voice_controller'
  s.license          = { :type => 'MIT' }
  s.author           = { 'black9119' => 'dev@local' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*.{h,m,c,mm}'
  s.public_header_files = 'Classes/**/*.h'
  s.ios.deployment_target = '12.0'
  s.dependency 'Flutter'
  # ONNX Runtime 直接随插件内置：官方 pod 源 download.onnxruntime.ai 已失效，改为自带设备切片
  s.vendored_frameworks = 'Frameworks/onnxruntime.xcframework'
  s.frameworks       = 'AVFoundation', 'AudioToolbox', 'CoreAudio', 'Accelerate', 'CoreML', 'CoreFoundation', 'CoreGraphics', 'Network'
  s.libraries        = 'c++'
  s.requires_arc     = true
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17' }
end