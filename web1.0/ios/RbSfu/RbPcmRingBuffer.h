//
//  RbPcmRingBuffer.h
//  web1.0 / RbSfu
//
//  rb_voice 吐出的是不定长 PCM 块（常见 1024 帧 ≈ 21ms），
//  WebRTC ADM 要的是固定 10ms 块（480 帧）。这个环形缓冲负责削峰填谷。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface RbPcmRingBuffer : NSObject

/// capacity 单位是样本数（int16 个数），建议 48000 * 2（2 秒）
- (instancetype)initWithCapacity:(NSUInteger)capacity;

/// 当前可读样本数
@property (nonatomic, readonly) NSUInteger available;

/// 累计写入 / 因溢出丢弃的样本数（排查抖动用）
@property (nonatomic, readonly) uint64_t totalWritten;
@property (nonatomic, readonly) uint64_t totalDropped;

/// 写入；缓冲满时丢弃最旧的数据，保证延迟不随时间膨胀
- (void)write:(const int16_t *)samples count:(NSUInteger)count;

/// 取恰好 frameCount 个样本；不够返回 NO 且不消费
- (BOOL)readInto:(int16_t *)dst frames:(NSUInteger)frameCount;

/// 丢弃最旧的 count 个样本（追延迟用）
- (void)skip:(NSUInteger)count;

- (void)reset;

@end

NS_ASSUME_NONNULL_END
