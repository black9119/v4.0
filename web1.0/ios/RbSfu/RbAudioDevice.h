//
//  RbAudioDevice.h
//  web1.0 / RbSfu
//
//  接管 WebRTC 的整条音频 IO：
//    上行 = rb_voice 变声后的 PCM（Dart pushPcm 送进来）→ deliverRecordedData
//    下行 = getPlayoutData → AVAudioSourceNode 播放
//
//  为什么必须这么做：4.0 里变声是挂在 Zego 采集回调上的（inline 模式）。
//  WebRTC 没有等价的回调，如果让它自带 ADM 开麦，就会出现两套 AVAudioEngine
//  抢同一个 AVAudioSession —— 也就是 4.0 早期「一起引擎就听不到对方」那个坑。
//  用自定义 audioDevice 后，整机仍然只有 rb_voice 一套采集引擎。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN

@interface RbAudioDevice : NSObject <RTCAudioDevice>

/// 上行：rb_voice 送来的 16bit 单声道 48k PCM（frameCount 可任意，内部按 10ms 重切）
- (void)pushRecordedPcm:(const int16_t *)samples count:(NSUInteger)count;

/// 下行 PCM 旁路回调（二期做「远端也变声」时接这里）
@property (nonatomic, copy, nullable) void (^onPlayoutPcm)(const int16_t *samples, NSUInteger count);

/// 运行统计，给 Flutter 侧做延迟/丢帧排查
@property (nonatomic, readonly) uint64_t pushedSamples;
@property (nonatomic, readonly) uint64_t droppedSamples;
@property (nonatomic, readonly) uint64_t playoutCalls;

/// 运行时打开/关闭上行（静音时省掉重采样开销）
@property (nonatomic, assign) BOOL upstreamEnabled;

@end

NS_ASSUME_NONNULL_END
