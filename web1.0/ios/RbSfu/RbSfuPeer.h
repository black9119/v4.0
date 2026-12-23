//
//  RbSfuPeer.h
//  web1.0 / RbSfu
//
//  一条 1:1 音频 PeerConnection。SDP 协商完全交给 libwebrtc，
//  我们只负责把 offer/answer/candidate 原文透传给信令层。
//

#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

@class RbAudioDevice;

NS_ASSUME_NONNULL_BEGIN

@interface RbSfuPeer : NSObject <RTCPeerConnectionDelegate>

/// audioDevice 传自定义音频设备，音频 IO 由它接管
- (instancetype)initWithAudioDevice:(RbAudioDevice *)device
                         iceServers:(NSArray<NSString *> *)urls;

@property (nonatomic, copy, nullable) void (^onLocalSdp)(NSString *sdp, BOOL isOffer);
@property (nonatomic, copy, nullable) void (^onLocalCandidate)(NSDictionary *c);
@property (nonatomic, copy, nullable) void (^onConnectionState)(NSString *state);

/// 主叫：建 transceiver → createOffer → setLocalDescription
- (void)makeOffer;

/// 收到远端 SDP：offer 会自动回 answer
- (void)handleRemoteSdp:(NSString *)sdp isOffer:(BOOL)isOffer;

/// 远端 ICE 候选（JSON 里带 candidate / sdpMid / sdpMLineIndex）
- (void)addRemoteCandidate:(NSDictionary *)json;

- (void)setMuted:(BOOL)muted;

/// 网络切换后重新收集候选
- (void)restartIce;

- (void)close;

@end

NS_ASSUME_NONNULL_END
