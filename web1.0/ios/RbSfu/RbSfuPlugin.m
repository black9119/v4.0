//
//  RbSfuPlugin.m
//  web1.0 / RbSfu
//
//  方法表（Dart 侧见 web1.0/lib/sfu_service.dart）：
//    join       {url, room, uid, iceServers?}  建连 + 入房，主叫由服务端 should-offer 决定
//    hangup     {}                              挂断
//    mute       {on}                            静音上行
//    pushPcm    {data(Uint8List), rate, channels}  rb_voice 变声后的 PCM 送进来
//    setSpeaker {on}                            免提
//    restartIce {}                              网络切换后重连
//    stats      {}                              运行指标
//

#import "RbSfuPlugin.h"
#import "RbAudioDevice.h"
#import "RbSfuPeer.h"
#import "RbSfuSignaling.h"
#import <AVFoundation/AVFoundation.h>

@implementation RbSfuPlugin {
  FlutterMethodChannel *_channel;
  RbAudioDevice *_device;
  RbSfuPeer *_peer;
  RbSfuSignaling *_signal;
  NSString *_uid;
  BOOL _muted;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel =
      [FlutterMethodChannel methodChannelWithName:@"rb_sfu"
                                  binaryMessenger:[registrar messenger]];
  RbSfuPlugin *instance = [[RbSfuPlugin alloc] init];
  instance->_channel = channel;
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  NSDictionary *args = [call.arguments isKindOfClass:[NSDictionary class]] ? call.arguments : @{};

  if ([call.method isEqualToString:@"join"]) {
    [self doJoin:args result:result];
    return;
  }
  if ([call.method isEqualToString:@"hangup"]) {
    [self teardown];
    result(@YES);
    return;
  }
  if ([call.method isEqualToString:@"mute"]) {
    _muted = [args[@"on"] boolValue];
    [_peer setMuted:_muted];
    result(@(_muted));
    return;
  }
  if ([call.method isEqualToString:@"pushPcm"]) {
    [self pushPcm:args];
    result(@YES);
    return;
  }
  if ([call.method isEqualToString:@"setSpeaker"]) {
    result(@([self setSpeaker:[args[@"on"] boolValue]]));
    return;
  }
  if ([call.method isEqualToString:@"restartIce"]) {
    [_peer restartIce];
    result(@YES);
    return;
  }
  if ([call.method isEqualToString:@"signal"]) {
    // 业务自定义信号：挂断原因、静音状态等，服务端原样转给对端
    [_signal send:@{ @"action" : @"signal", @"data" : args[@"data"] ?: @{} }];
    result(@YES);
    return;
  }
  if ([call.method isEqualToString:@"stats"]) {
    result(@{
      @"pushedSamples" : @(_device.pushedSamples),
      @"droppedSamples" : @(_device.droppedSamples),
      @"playoutCalls" : @(_device.playoutCalls),
      @"rttMs" : @(_signal.lastRttMs),
      @"muted" : @(_muted),
    });
    return;
  }
  if ([call.method isEqualToString:@"version"]) {
    result(@"web1.0");
    return;
  }
  result(FlutterMethodNotImplemented);
}

#pragma mark - 入房

- (void)doJoin:(NSDictionary *)args result:(FlutterResult)result {
  NSString *url = args[@"url"];
  NSString *room = args[@"room"];
  _uid = args[@"uid"] ?: @"me";

  if (![url isKindOfClass:[NSString class]] || url.length == 0) {
    result([FlutterError errorWithCode:@"bad-url" message:@"缺少信令地址 url" details:nil]);
    return;
  }

  [self teardown];

  _device = [[RbAudioDevice alloc] init];

  NSArray *ice = args[@"iceServers"];
  if (![ice isKindOfClass:[NSArray class]]) ice = nil;
  _peer = [[RbSfuPeer alloc] initWithAudioDevice:_device iceServers:ice];

  __weak typeof(self) weakSelf = self;
  _peer.onLocalSdp = ^(NSString *sdp, BOOL isOffer) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return;
    [self->_signal send:@{ @"action" : (isOffer ? @"offer" : @"answer"), @"sdp" : sdp }];
  };
  _peer.onLocalCandidate = ^(NSDictionary *c) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return;
    [self->_signal send:@{ @"action" : @"candidate", @"candidate" : c }];
  };
  _peer.onConnectionState = ^(NSString *state) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return;
    [self notify:@"state" args:@{ @"state" : state }];
  };

  _signal = [[RbSfuSignaling alloc] initWithURL:url];
  _signal.onOpen = ^{
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return;
    [self->_signal send:@{ @"action" : @"join", @"room" : room ?: @"default", @"uid" : self->_uid }];
    [self notify:@"open" args:@{}];
  };
  _signal.onMessage = ^(NSDictionary *msg) {
    [weakSelf handleSignal:msg];
  };
  _signal.onClosed = ^(NSInteger code, NSString *reason) {
    [weakSelf notify:@"closed" args:@{ @"code" : @(code), @"reason" : reason ?: @"" }];
  };

  [_signal connect];
  result(@YES);
}

- (void)handleSignal:(NSDictionary *)msg {
  NSString *action = msg[@"action"];

  if ([action isEqualToString:@"joined"]) {
    NSArray *peers = msg[@"peers"];
    [self notify:@"joined" args:@{ @"peers" : peers ?: @[] }];
    return;
  }
  if ([action isEqualToString:@"should-offer"]) {
    NSLog(@"[RbSfu] 本端为主叫，发起 offer");
    [_peer makeOffer];
    return;
  }
  if ([action isEqualToString:@"offer"]) {
    [_peer handleRemoteSdp:msg[@"sdp"] isOffer:YES];
    return;
  }
  if ([action isEqualToString:@"answer"]) {
    [_peer handleRemoteSdp:msg[@"sdp"] isOffer:NO];
    return;
  }
  if ([action isEqualToString:@"candidate"]) {
    NSDictionary *c = msg[@"candidate"];
    if ([c isKindOfClass:[NSDictionary class]]) [_peer addRemoteCandidate:c];
    return;
  }
  if ([action isEqualToString:@"peer-joined"]) {
    [self notify:@"peer-joined" args:@{ @"peerId" : msg[@"peerId"] ?: @"" }];
    return;
  }
  if ([action isEqualToString:@"peer-left"] || [action isEqualToString:@"bye"]) {
    [self notify:@"peer-left" args:@{ @"peerId" : msg[@"peerId"] ?: msg[@"from"] ?: @"" }];
    return;
  }
  if ([action isEqualToString:@"signal"]) {
    id data = msg[@"data"];
    if ([data isKindOfClass:[NSDictionary class]]) {
      [self notify:@"signal" args:@{ @"data" : data, @"from" : msg[@"from"] ?: @"" }];
    }
    return;
  }
  if ([action isEqualToString:@"error"]) {
    NSLog(@"[RbSfu] 服务端错误: %@", msg[@"message"]);
  }
}

#pragma mark - PCM

- (void)pushPcm:(NSDictionary *)args {
  id data = args[@"data"];
  NSData *bytes = nil;
  if ([data isKindOfClass:[FlutterStandardTypedData class]]) {
    bytes = ((FlutterStandardTypedData *)data).data;
  } else if ([data isKindOfClass:[NSData class]]) {
    bytes = (NSData *)data;
  }
  if (bytes.length < 2) return;

  NSInteger rate = [args[@"rate"] integerValue];
  NSInteger channels = [args[@"channels"] integerValue];
  if (rate != 48000 || channels != 1) {
    // rb_voice 固定吐 48k 单声道；不一致说明上游改了参数，这里显式报出来
    static BOOL warned = NO;
    if (!warned) {
      NSLog(@"[RbSfu] PCM 格式异常 rate=%ld ch=%ld，期望 48000/1", (long)rate, (long)channels);
      warned = YES;
    }
    return;
  }

  NSUInteger frames = bytes.length / sizeof(int16_t);
  [_device pushRecordedPcm:(const int16_t *)bytes.bytes count:frames];
}

#pragma mark - 其它

- (BOOL)setSpeaker:(BOOL)on {
  AVAudioSession *s = [AVAudioSession sharedInstance];
  NSError *err = nil;
  BOOL ok = [s overrideOutputAudioPort:(on ? AVAudioSessionPortOverrideSpeaker
                                           : AVAudioSessionPortOverrideNone)
                                 error:&err];
  if (err) NSLog(@"[RbSfu] setSpeaker 失败: %@", err.localizedDescription);
  return ok;
}

- (void)notify:(NSString *)event args:(NSDictionary *)args {
  dispatch_async(dispatch_get_main_queue(), ^{
    [self->_channel invokeMethod:event arguments:args];
  });
}

- (void)teardown {
  if (_signal) {
    [_signal send:@{ @"action" : @"bye" }];
    [_signal close];
    _signal = nil;
  }
  if (_peer) {
    [_peer close];
    _peer = nil;
  }
  _device = nil;
  _muted = NO;
}

- (void)dealloc {
  [self teardown];
}

@end
