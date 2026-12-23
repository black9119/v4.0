//
//  RbSfuPeer.m
//  web1.0 / RbSfu
//

#import "RbSfuPeer.h"
#import "RbAudioDevice.h"

@implementation RbSfuPeer {
  RTCPeerConnectionFactory *_factory;
  RTCPeerConnection *_pc;
  RTCAudioTrack *_audioTrack;
  BOOL _transceiverAdded;
  BOOL _hasRemoteDescription;
}

- (instancetype)initWithAudioDevice:(RbAudioDevice *)device
                         iceServers:(NSArray<NSString *> *)urls {
  self = [super init];
  if (self) {
    // 关键：把自定义音频设备挂进工厂，WebRTC 不再自己开麦/开扬声器
    _factory = [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil
                                                        decoderFactory:nil
                                                           audioDevice:device];

    RTCConfiguration *cfg = [[RTCConfiguration alloc] init];
    cfg.bundlePolicy = RTCBundlePolicyMaxBundle;
    cfg.rtcpMuxPolicy = RTCRtcpMuxPolicyRequire;
    cfg.continualGatheringPolicy = RTCContinualGatheringPolicyGatherContinually;
    NSMutableArray<RTCIceServer *> *servers = [NSMutableArray array];
    NSArray<NSString *> *useUrls = urls.count ? urls : @[ @"stun:stun.l.google.com:19302" ];
    [servers addObject:[[RTCIceServer alloc] initWithURLStrings:useUrls]];
    cfg.iceServers = servers;

    RTCMediaConstraints *constraints =
        [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];

    _pc = [_factory peerConnectionWithConfiguration:cfg constraints:constraints delegate:self];

    // 走工厂默认音频源 = 我们注入的自定义 ADM
    _audioTrack = [_factory audioTrackWithTrackId:@"rb_audio0"];
    _audioTrack.isEnabled = YES;

    NSLog(@"[RbSfu] PeerConnection 就绪 iceServers=%@", useUrls);
  }
  return self;
}

#pragma mark - 协商

- (void)ensureTransceiver {
  if (_transceiverAdded) return;
  RTCRtpTransceiverInit *init = [[RTCRtpTransceiverInit alloc] init];
  init.direction = RTCRtpTransceiverDirectionSendRecv;
  init.streamIds = @[ @"rb_stream" ];
  [_pc addTransceiverWithTrack:_audioTrack init:init];
  _transceiverAdded = YES;
}

- (void)makeOffer {
  [self ensureTransceiver];
  RTCMediaConstraints *c =
      [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
  __weak typeof(self) weakSelf = self;
  [_pc offerForConstraints:c
         completionHandler:^(RTCSessionDescription *_Nullable sdp, NSError *_Nullable error) {
           __strong typeof(weakSelf) self = weakSelf;
           if (!self) return;
           if (error || !sdp) {
             NSLog(@"[RbSfu] createOffer 失败: %@", error.localizedDescription);
             return;
           }
           [self->_pc setLocalDescription:sdp
                        completionHandler:^(NSError *_Nullable err) {
                          if (err) {
                            NSLog(@"[RbSfu] setLocalDescription 失败: %@", err.localizedDescription);
                            return;
                          }
                          NSLog(@"[RbSfu] offer 已生成，长度=%lu", (unsigned long)sdp.sdp.length);
                          if (self.onLocalSdp) self.onLocalSdp(sdp.sdp, YES);
                        }];
         }];
}

- (void)handleRemoteSdp:(NSString *)sdp isOffer:(BOOL)isOffer {
  RTCSessionDescription *remote =
      [[RTCSessionDescription alloc] initWithType:(isOffer ? RTCSdpTypeOffer : RTCSdpTypeAnswer)
                                              sdp:sdp];
  __weak typeof(self) weakSelf = self;
  [_pc setRemoteDescription:remote
          completionHandler:^(NSError *_Nullable error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (error) {
              NSLog(@"[RbSfu] setRemoteDescription(%@) 失败: %@",
                    isOffer ? @"offer" : @"answer", error.localizedDescription);
              return;
            }
            self->_hasRemoteDescription = YES;
            NSLog(@"[RbSfu] 远端 %@ 已应用", isOffer ? @"offer" : @"answer");
            if (isOffer) [self makeAnswer];
          }];
}

- (void)makeAnswer {
  [self ensureTransceiver];
  RTCMediaConstraints *c =
      [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
  __weak typeof(self) weakSelf = self;
  [_pc answerForConstraints:c
          completionHandler:^(RTCSessionDescription *_Nullable sdp, NSError *_Nullable error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (error || !sdp) {
              NSLog(@"[RbSfu] createAnswer 失败: %@", error.localizedDescription);
              return;
            }
            [self->_pc setLocalDescription:sdp
                         completionHandler:^(NSError *_Nullable err) {
                           if (err) {
                             NSLog(@"[RbSfu] setLocalDescription(answer) 失败: %@",
                                   err.localizedDescription);
                             return;
                           }
                           NSLog(@"[RbSfu] answer 已生成，长度=%lu", (unsigned long)sdp.sdp.length);
                           if (self.onLocalSdp) self.onLocalSdp(sdp.sdp, NO);
                         }];
          }];
}

#pragma mark - ICE

- (void)addRemoteCandidate:(NSDictionary *)json {
  NSString *cand = json[@"candidate"];
  if (![cand isKindOfClass:[NSString class]] || cand.length == 0) return;

  NSString *mid = json[@"sdpMid"];
  if (![mid isKindOfClass:[NSString class]]) mid = @"0";
  NSNumber *idx = json[@"sdpMLineIndex"];
  int32_t line = [idx isKindOfClass:[NSNumber class]] ? idx.intValue : 0;

  RTCIceCandidate *c = [[RTCIceCandidate alloc] initWithSdp:cand sdpMid:mid sdpMLineIndex:line];
  __weak typeof(self) weakSelf = self;
  [_pc addIceCandidate:c
     completionHandler:^(NSError *_Nullable error) {
       __strong typeof(weakSelf) self = weakSelf;
       if (error && self) {
         NSLog(@"[RbSfu] addIceCandidate 失败: %@", error.localizedDescription);
       }
     }];
}

- (void)restartIce {
  if (!_pc) return;
  [_pc restartIce];
  NSLog(@"[RbSfu] 已触发 ICE restart");
}

- (void)setMuted:(BOOL)muted {
  _audioTrack.isEnabled = !muted;
  NSLog(@"[RbSfu] 上行%@", muted ? @"已静音" : @"已恢复");
}

- (void)close {
  if (_pc) {
    [_pc close];
    _pc = nil;
  }
  _hasRemoteDescription = NO;
  _transceiverAdded = NO;
}

#pragma mark - RTCPeerConnectionDelegate

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didChangeConnectionState:(RTCPeerConnectionState)newState {
  NSString *s = @"unknown";
  switch (newState) {
    case RTCPeerConnectionStateNew: s = @"new"; break;
    case RTCPeerConnectionStateConnecting: s = @"connecting"; break;
    case RTCPeerConnectionStateConnected: s = @"connected"; break;
    case RTCPeerConnectionStateDisconnected: s = @"disconnected"; break;
    case RTCPeerConnectionStateFailed: s = @"failed"; break;
    case RTCPeerConnectionStateClosed: s = @"closed"; break;
  }
  NSLog(@"[RbSfu] 连接状态 = %@", s);
  if (self.onConnectionState) self.onConnectionState(s);
}

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didGenerateIceCandidate:(RTCIceCandidate *)candidate {
  NSDictionary *d = @{
    @"candidate" : candidate.sdp ?: @"",
    @"sdpMid" : candidate.sdpMid ?: @"0",
    @"sdpMLineIndex" : @(candidate.sdpMLineIndex),
  };
  if (self.onLocalCandidate) self.onLocalCandidate(d);
}

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didChangeIceGatheringState:(RTCIceGatheringState)newState {
  if (newState == RTCIceGatheringStateComplete) {
    NSLog(@"[RbSfu] ICE 收集完成");
  }
}

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didChangeIceConnectionState:(RTCIceConnectionState)newState {
  NSLog(@"[RbSfu] ICE 状态 = %ld", (long)newState);
}

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didOpenDataChannel:(RTCDataChannel *)dataChannel {
}

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didAddReceiver:(RTCRtpReceiver *)rtpReceiver
           streams:(NSArray<RTCMediaStream *> *)mediaStreams {
}

- (void)peerConnection:(RTCPeerConnection *)peerConnection
    didStartReceivingOnTransceiver:(RTCRtpTransceiver *)transceiver {
  NSLog(@"[RbSfu] 开始接收远端音频，mid=%@", transceiver.mid ?: @"-");
}

@end
