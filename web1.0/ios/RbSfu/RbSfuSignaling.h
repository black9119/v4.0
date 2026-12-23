//
//  RbSfuSignaling.h
//  web1.0 / RbSfu
//
//  WebSocket 信令客户端。协议见 docs/02-signaling-protocol.md
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface RbSfuSignaling : NSObject

@property (nonatomic, copy, nullable) void (^onOpen)(void);
@property (nonatomic, copy, nullable) void (^onMessage)(NSDictionary *msg);
@property (nonatomic, copy, nullable) void (^onClosed)(NSInteger code, NSString *reason);

- (instancetype)initWithURL:(NSString *)url;

/// 建立连接（异步；连上后回调 onOpen）
- (void)connect;

/// 发一条 JSON
- (void)send:(NSDictionary *)dict;

/// 主动断开
- (void)close;

@property (nonatomic, readonly) BOOL isOpen;
@property (nonatomic, readonly) NSInteger lastRttMs;   // 最近一次 ping 往返

@end

NS_ASSUME_NONNULL_END
