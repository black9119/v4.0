//
//  RbAudioDevice.m
//  web1.0 / RbSfu
//

#import "RbAudioDevice.h"
#import "RbPcmRingBuffer.h"
#import <mach/mach_time.h>

static const double kSampleRate = 48000.0;
static const NSUInteger kBlockFrames = 480;      // 10ms @48k，与 inputIOBufferDuration 对齐
static const NSUInteger kMaxFrames = 8192;       // playout 单次最多要多少帧（留余量）
static const NSUInteger kMaxCatchUpBlocks = 3;   // 单次定时器最多补几块，防止追帧卡顿

@implementation RbAudioDevice {
  __weak id<RTCAudioDeviceDelegate> _delegate;

  RbPcmRingBuffer *_ring;
  dispatch_queue_t _recQueue;
  dispatch_source_t _recTimer;

  AVAudioEngine *_engine;
  AVAudioSourceNode *_sourceNode;

  // deliverRecordedData 用的 int16 单声道缓冲
  AudioBufferList *_recAbl;
  int16_t *_recBuf;
  double _sampleTime;

  // getPlayoutData 用的临时缓冲（ADM 给 int16，source node 要 float）
  AudioBufferList *_outAbl;
  int16_t *_outBuf;

  BOOL _inited;
  BOOL _playoutInited;
  BOOL _recordInited;
  BOOL _playing;
  BOOL _recording;

  uint64_t _pushedSamples;
  uint64_t _playoutCalls;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _ring = [[RbPcmRingBuffer alloc] initWithCapacity:(NSUInteger)(kSampleRate * 2)];
    _recQueue = dispatch_queue_create("rb.sfu.audio.record", DISPATCH_QUEUE_SERIAL);
    _upstreamEnabled = YES;

    _recBuf = (int16_t *)calloc(kBlockFrames, sizeof(int16_t));
    _recAbl = [self allocAblWithFrames:kBlockFrames mono:YES];

    _outBuf = (int16_t *)calloc(kMaxFrames, sizeof(int16_t));
    _outAbl = [self allocAblWithFrames:kMaxFrames mono:YES];

    _sampleTime = 0;
  }
  return self;
}

- (void)dealloc {
  if (_recTimer) {
    dispatch_source_cancel(_recTimer);
    _recTimer = NULL;
  }
  free(_recBuf);
  free(_outBuf);
  free(_recAbl);
  free(_outAbl);
}

#pragma mark - 工具

/// 组装一个单 buffer 的 AudioBufferList（结构体内存必须是连续的）
- (AudioBufferList *)allocAblWithFrames:(NSUInteger)frames mono:(BOOL)mono {
  size_t size = offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer);
  AudioBufferList *abl = (AudioBufferList *)malloc(size);
  memset(abl, 0, size);
  abl->mNumberBuffers = 1;
  abl->mBuffers[0].mNumberChannels = mono ? 1 : 2;
  abl->mBuffers[0].mDataByteSize = (UInt32)(frames * sizeof(int16_t));
  abl->mBuffers[0].mData = calloc(frames, sizeof(int16_t));
  return abl;
}

- (void)ensureAudioSession {
  AVAudioSession *s = [AVAudioSession sharedInstance];
  NSError *err = nil;

  // rb_voice 自己也会配会话，这里只做「没配好时兜底」，不抢它的设置
  if (s.category != AVAudioSessionCategoryPlayAndRecord) {
    [s setCategory:AVAudioSessionCategoryPlayAndRecord
              mode:AVAudioSessionModeVoiceChat
           options:AVAudioSessionCategoryOptionAllowBluetooth | AVAudioSessionCategoryOptionDefaultToSpeaker
             error:&err];
    if (err) NSLog(@"[RbSfu] setCategory 失败: %@", err.localizedDescription);
  }
  if (s.sampleRate < 44000) {
    [s setPreferredSampleRate:kSampleRate error:&err];
  }
  if (!s.isActive) {
    err = nil;
    [s setActive:YES error:&err];
    if (err) NSLog(@"[RbSfu] setActive 失败: %@", err.localizedDescription);
  }
}

#pragma mark - 上行注入

- (void)pushRecordedPcm:(const int16_t *)samples count:(NSUInteger)count {
  if (!samples || count == 0) return;
  if (!_upstreamEnabled) return;
  [_ring write:samples count:count];
  _pushedSamples += count;
}

- (uint64_t)pushedSamples { return _pushedSamples; }
- (uint64_t)droppedSamples { return _ring.totalDropped; }
- (uint64_t)playoutCalls { return _playoutCalls; }

#pragma mark - 定时把缓冲喂给 ADM

- (void)startRecordPump {
  if (_recTimer) return;
  __weak typeof(self) weakSelf = self;
  _recTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _recQueue);
  // 10ms 一跳，允许 1ms 抖动
  dispatch_source_set_timer(_recTimer,
                            dispatch_time(DISPATCH_TIME_NOW, 0),
                            (uint64_t)(10 * NSEC_PER_MSEC),
                            (uint64_t)(1 * NSEC_PER_MSEC));
  dispatch_source_set_event_handler(_recTimer, ^{
    [weakSelf pumpOnce];
  });
  dispatch_resume(_recTimer);
}

- (void)stopRecordPump {
  if (!_recTimer) return;
  dispatch_source_cancel(_recTimer);
  _recTimer = NULL;
  [_ring reset];
}

/// 每 10ms 取一块交给 ADM；积压时最多补 3 块，再多就丢旧数据控制延迟
- (void)pumpOnce {
  id<RTCAudioDeviceDelegate> d = _delegate;
  if (!d || !_recording) return;

  for (NSUInteger i = 0; i < kMaxCatchUpBlocks; i++) {
    if (_ring.available < kBlockFrames) break;

    // 积压超过 200ms 说明已经跟不上，直接跳掉，别越拖越久
    if (_ring.available > (NSUInteger)(kSampleRate * 0.2)) {
      [_ring skip:_ring.available - kBlockFrames];
    }

    if (![_ring readInto:_recBuf frames:kBlockFrames]) break;
    memcpy(_recAbl->mBuffers[0].mData, _recBuf, kBlockFrames * sizeof(int16_t));
    _recAbl->mBuffers[0].mDataByteSize = (UInt32)(kBlockFrames * sizeof(int16_t));

    AudioTimeStamp ts;
    memset(&ts, 0, sizeof(ts));
    ts.mSampleTime = _sampleTime;
    ts.mHostTime = mach_absolute_time();
    ts.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    _sampleTime += kBlockFrames;

    AudioUnitRenderActionFlags flags = 0;
    d.deliverRecordedData(&flags, &ts, 0, (UInt32)kBlockFrames, _recAbl, NULL, nil);
  }
}

#pragma mark - RTCAudioDevice 属性

- (double)deviceInputSampleRate { return kSampleRate; }
- (NSTimeInterval)inputIOBufferDuration { return (NSTimeInterval)kBlockFrames / kSampleRate; }
- (NSInteger)inputNumberOfChannels { return 1; }
- (NSTimeInterval)inputLatency { return 0.01; }

- (double)deviceOutputSampleRate { return kSampleRate; }
- (NSTimeInterval)outputIOBufferDuration { return (NSTimeInterval)kBlockFrames / kSampleRate; }
- (NSInteger)outputNumberOfChannels { return 1; }
- (NSTimeInterval)outputLatency { return 0.01; }

- (BOOL)isInitialized { return _inited; }
- (BOOL)isPlayoutInitialized { return _playoutInited; }
- (BOOL)isRecordingInitialized { return _recordInited; }
- (BOOL)isPlaying { return _playing; }
- (BOOL)isRecording { return _recording; }

#pragma mark - RTCAudioDevice 生命周期

- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate {
  if (_inited) return YES;
  _delegate = delegate;
  [self ensureAudioSession];
  [self initializePlayout];
  _inited = YES;
  NSLog(@"[RbSfu] audioDevice 初始化完成 inRate=%.0f ioBuffer=%.3fs",
        self.deviceInputSampleRate, self.inputIOBufferDuration);
  return YES;
}

- (BOOL)terminateDevice {
  [self stopPlayout];
  [self stopRecording];
  _delegate = nil;
  _inited = NO;
  return YES;
}

- (BOOL)initializePlayout {
  if (_playoutInited) return YES;

  _engine = [[AVAudioEngine alloc] init];

  // source node 用 float32：mainMixer 按 float 处理最稳，int16→float 在块内做
  AVAudioFormat *fmt = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                       sampleRate:kSampleRate
                                                         channels:1
                                                      interleaved:NO];
  __weak typeof(self) weakSelf = self;
  _sourceNode = [[AVAudioSourceNode alloc] initWithFormat:fmt
                                             renderBlock:^OSStatus(AudioUnitRenderActionFlags *actionFlags,
                                                                   const AudioTimeStamp *timestamp,
                                                                   AVAudioFrameCount frameCount,
                                                                   AudioBufferList *outputData) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return noErr;

    float *dst = (float *)outputData->mBuffers[0].mData;
    UInt32 frames = (UInt32)MIN((NSUInteger)frameCount, kMaxFrames);

    id<RTCAudioDeviceDelegate> d = self->_delegate;
    if (!d) {
      memset(dst, 0, frames * sizeof(float));
      return noErr;
    }

    // 让 WebRTC 把远端 PCM 填进 int16 临时缓冲
    self->_outAbl->mBuffers[0].mData = self->_outBuf;
    self->_outAbl->mBuffers[0].mDataByteSize = frames * sizeof(int16_t);
    AudioUnitRenderActionFlags flags = 0;
    OSStatus st = d.getPlayoutData(&flags, timestamp, 0, frames, self->_outAbl);

    self->_playoutCalls++;

    const int16_t *src = (const int16_t *)self->_outAbl->mBuffers[0].mData;
    if (!src) {
      memset(dst, 0, frames * sizeof(float));
      return noErr;
    }
    for (UInt32 i = 0; i < frames; i++) {
      dst[i] = (float)src[i] / 32768.0f;
    }

    if (self.onPlayoutPcm) self.onPlayoutPcm(src, frames);
    return st;
  }];

  [_engine attachNode:_sourceNode];
  [_engine connect:_sourceNode to:_engine.mainMixerNode format:fmt];
  [_engine prepare];

  _playoutInited = YES;
  return YES;
}

- (BOOL)startPlayout {
  if (!_playoutInited && ![self initializePlayout]) return NO;
  if (_playing) return YES;

  NSError *err = nil;
  if (![_engine startAndReturnError:&err]) {
    NSLog(@"[RbSfu] playout 启动失败: %@", err.localizedDescription);
    return NO;
  }
  _playing = YES;
  NSLog(@"[RbSfu] playout 已启动");
  return YES;
}

- (BOOL)stopPlayout {
  if (_engine && _playing) {
    [_engine pause];
  }
  _playing = NO;
  return YES;
}

- (BOOL)initializeRecording {
  if (_recordInited) return YES;
  _recordInited = YES;
  return YES;
}

- (BOOL)startRecording {
  if (!_recordInited) [self initializeRecording];
  _recording = YES;
  _sampleTime = 0;
  [self startRecordPump];
  NSLog(@"[RbSfu] 上行已开启（等待 rb_voice PCM）");
  return YES;
}

- (BOOL)stopRecording {
  _recording = NO;
  [self stopRecordPump];
  return YES;
}

@end
