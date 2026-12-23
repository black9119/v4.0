//
//  RbSfuSignaling.m
//  web1.0 / RbSfu
//

#import "RbSfuSignaling.h"

@interface RbSfuSignaling ()
@property (nonatomic, copy) NSString *url;
@end

@implementation RbSfuSignaling {
  NSURLSession *_session;
  NSURLSessionWebSocketTask *_task;
  NSTimer *_pingTimer;
  BOOL _open;
  BOOL _closedByUser;
  NSInteger _rttMs;
}

- (instancetype)initWithURL:(NSString *)url {
  self = [super init];
  if (self) {
    _url = [url copy];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 15;
    _session = [NSURLSession sessionWithConfiguration:cfg];
    _rttMs = -1;
  }
  return self;
}

- (BOOL)isOpen { return _open; }
- (NSInteger)lastRttMs { return _rttMs; }

- (void)connect {
  NSURL *u = [NSURL URLWithString:_url];
  if (!u) {
    NSLog(@"[RbSfu] 信令地址非法: %@", _url);
    if (self.onClosed) self.onClosed(-1, @"bad url");
    return;
  }
  _closedByUser = NO;
  _task = [_session webSocketTaskWithURL:u];
  __weak typeof(self) weakSelf = self;
  [_task resume];

  // NSURLSessionWebSocketTask 没有 onOpen 回调，用一次 ping 探测连通性最省事
  [_task sendPingWithPongReceiveHandler:^(NSError *_Nullable error) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return;
    if (error) {
      NSLog(@"[RbSfu] 信令连接失败: %@", error.localizedDescription);
      if (self.onClosed) self.onClosed(-1, error.localizedDescription ?: @"connect failed");
      return;
    }
    self->_open = YES;
    NSLog(@"[RbSfu] 信令已连接 %@", self.url);
    if (self.onOpen) self.onOpen();
    [self startPing];
    [self receiveLoop];
  }];
}

- (void)receiveLoop {
  if (!_task) return;
  __weak typeof(self) weakSelf = self;
  [_task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *_Nullable message, NSError *_Nullable error) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self) return;

    if (error) {
      if (!self->_closedByUser && self.onClosed) {
        self.onClosed(self->_task.closeCode, error.localizedDescription ?: @"recv error");
      }
      self->_open = NO;
      return;
    }

    if (message) {
      NSData *data = nil;
      if (message.type == NSURLSessionWebSocketMessageTypeString) {
        data = [message.string dataUsingEncoding:NSUTF8StringEncoding];
      } else {
        data = message.data;
      }
      if (data.length) {
        NSError *jsonErr = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
        if ([obj isKindOfClass:[NSDictionary class]]) {
          if (self.onMessage) self.onMessage((NSDictionary *)obj);
        } else if (jsonErr) {
          NSLog(@"[RbSfu] 信令 JSON 解析失败: %@", jsonErr.localizedDescription);
        }
      }
    }
    // 继续收下一条
    [self receiveLoop];
  }];
}

- (void)startPing {
  [_pingTimer invalidate];
  __weak typeof(self) weakSelf = self;
  _pingTimer = [NSTimer scheduledTimerWithTimeInterval:10
                                               repeats:YES
                                                 block:^(NSTimer *_Nonnull t) {
    __strong typeof(weakSelf) self = weakSelf;
    if (!self || !self->_open) return;
    NSTimeInterval t0 = [NSDate date].timeIntervalSince1970 * 1000;
    [self->_task sendPingWithPongReceiveHandler:^(NSError *_Nullable error) {
      if (error) return;
      self->_rttMs = (NSInteger)([NSDate date].timeIntervalSince1970 * 1000 - t0);
    }];
  }];
}

- (void)send:(NSDictionary *)dict {
  if (!_task || !_open) return;
  NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
  if (!data) return;
  NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  [_task sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:str]
   completionHandler:^(NSError *_Nullable error) {
     if (error) NSLog(@"[RbSfu] 信令发送失败: %@", error.localizedDescription);
   }];
}

- (void)close {
  _closedByUser = YES;
  [_pingTimer invalidate];
  _pingTimer = nil;
  [_task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
  _task = nil;
  _open = NO;
}

- (void)dealloc {
  [_pingTimer invalidate];
  [_task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
}

@end
