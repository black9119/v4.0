//
//  RbPcmRingBuffer.m
//  web1.0 / RbSfu
//

#import "RbPcmRingBuffer.h"

@implementation RbPcmRingBuffer {
  int16_t *_buf;
  NSUInteger _cap;
  NSUInteger _read;      // 读位置
  NSUInteger _count;     // 已有样本数
  uint64_t _totalWritten;
  uint64_t _totalDropped;
  NSLock *_lock;
}

- (instancetype)initWithCapacity:(NSUInteger)capacity {
  self = [super init];
  if (self) {
    _cap = MAX(capacity, 1024);
    _buf = (int16_t *)calloc(_cap, sizeof(int16_t));
    _read = 0;
    _count = 0;
    _lock = [[NSLock alloc] init];
  }
  return self;
}

- (void)dealloc {
  free(_buf);
}

- (NSUInteger)available {
  [_lock lock];
  NSUInteger n = _count;
  [_lock unlock];
  return n;
}

- (uint64_t)totalWritten { return _totalWritten; }
- (uint64_t)totalDropped { return _totalDropped; }

- (void)write:(const int16_t *)samples count:(NSUInteger)count {
  if (!samples || count == 0) return;
  [_lock lock];

  _totalWritten += count;

  // 超出容量：先把最旧的挤掉
  if (count >= _cap) {
    // 一次写入就超过整个缓冲，只保留最后 _cap 个
    _totalDropped += (count - _cap);
    memcpy(_buf, samples + (count - _cap), _cap * sizeof(int16_t));
    _read = 0;
    _count = _cap;
    [_lock unlock];
    return;
  }

  NSUInteger overflow = (_count + count > _cap) ? (_count + count - _cap) : 0;
  if (overflow > 0) {
    _totalDropped += overflow;
    _read = (_read + overflow) % _cap;
    _count -= overflow;
  }

  NSUInteger writePos = (_read + _count) % _cap;
  NSUInteger first = MIN(count, _cap - writePos);
  memcpy(_buf + writePos, samples, first * sizeof(int16_t));
  if (count > first) {
    memcpy(_buf, samples + first, (count - first) * sizeof(int16_t));
  }
  _count += count;

  [_lock unlock];
}

- (BOOL)readInto:(int16_t *)dst frames:(NSUInteger)frameCount {
  if (!dst || frameCount == 0) return NO;
  [_lock lock];
  if (_count < frameCount) {
    [_lock unlock];
    return NO;
  }
  NSUInteger first = MIN(frameCount, _cap - _read);
  memcpy(dst, _buf + _read, first * sizeof(int16_t));
  if (frameCount > first) {
    memcpy(dst + first, _buf, (frameCount - first) * sizeof(int16_t));
  }
  _read = (_read + frameCount) % _cap;
  _count -= frameCount;
  [_lock unlock];
  return YES;
}

- (void)skip:(NSUInteger)count {
  [_lock lock];
  NSUInteger n = MIN(count, _count);
  _read = (_read + n) % _cap;
  _count -= n;
  _totalDropped += n;
  [_lock unlock];
}

- (void)reset {
  [_lock lock];
  _read = 0;
  _count = 0;
  [_lock unlock];
}

@end
