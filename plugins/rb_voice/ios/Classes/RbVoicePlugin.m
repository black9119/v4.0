#import "RbVoicePlugin.h"

#import "RbMeanvc2.h"
#import "rb_wsola.h"
#import "rb_ns.h"

#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <Flutter/Flutter.h>
#import <mach/mach.h>
#import <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <math.h>
#include <unistd.h>
#include <pthread.h>

// v20：变声不再自建 AVAudioEngine，改成挂到 Zego 自己的采集处理回调上。
// 这里刻意不 import Zego 头文件、也不加 pod 依赖：
//   rb_voice 一旦声明依赖 zego_express_engine，CocoaPods 会直接报
//   "Pods-Runner has transitive dependencies that include statically linked binaries"。
// 而我们用到的全是 Objective-C 消息（取 sharedEngine、设 handler、开关采集处理），
// 运行时用 objc_msgSend 调就够，编译期不需要任何 Zego 符号。
#import <objc/message.h>
#import <objc/runtime.h>

#define RB_FRAME_OUT 960 // 20ms @48k，Zego 自定义采集的标准帧长
#define RB_WORK_CHUNK 960
/// MeanVC2 流式引擎自带约 230ms 算法缓冲，延迟线再垫一档抹平推理抖动（见 RB_MEANVC2_BASE_DELAY）。
/// v4.0.46：基准从 60ms 抬到 120ms。XR 真机日志里（voice.log 09:17 那通）60ms 垫子
/// 26 秒断流 110 次（约 4 次/秒），延迟被一档一档顶到 80ms 仍在断 —— 说明抖动峰值
/// 已经超过 80ms，60ms 的垫子必然周期性抽干。120ms 能把常态抖动整段吃掉，
/// 代价是单向多 60ms，换"听得清"。
/// v4.0.48：抬到 150ms，并且改成"生产端节流"而不是"超了就丢样"（见 drainEngine 的
/// RB_PACE_* 逻辑与 popInlineOutput 的事故兜底）。
/// v4.0.51：抬到 180ms，并且继续用"生产端节流"而不是"超了就丢样"。
/// XR 日志（13:37 那通）实测：150ms 基准下环余量在 0~200ms 之间反复打穿，
/// 一打穿就是一批断流；垫子再厚 30ms 能把常态抖动整段吃掉。
/// 代价是单向 +30ms，比每秒二十次咔咔划算。
#define RB_MEANVC2_MAX_DELAY 17280
/// v4.0.26：预缓冲基准 40ms → 60ms。
/// v4.0.46：60ms → 120ms（5760 样本 @48k）。真机数据显示 A12 上推理抖动峰值远超 60ms，
/// 60ms 垫子会周期性抽干，每抽干一次就是 20ms 空洞 + 淡入，一秒钟四次，听感就是
/// "杂音多、听不清"。宁可直接垫厚，不要让它在通话里反复自己加。
/// v4.0.48：120ms → 150ms（7200 样本 @48k）。XR 日志（10:21 那通，18.2 秒）实测：
/// 单块 p99=28ms、最大 53ms、首块 208~221ms，120ms 垫子在抖动峰值上仍会被抽干，
/// 18 秒里欠载 369 次（20 次/秒）。150ms = 最坏单块 53ms + 一帧 20ms + 余量。
// v4.0.59：DiT 块长 120ms → 200ms（kChunk 20 帧），引擎现在是"每 200ms 吐一批
// 音频"。延迟线必须比一批更长，否则每批之间必然欠载：基准 180ms → 260ms
// （200ms 一批 + 60ms 抖动余量，抖动余量和 v4.0.48 那一档一致）。
// 代价是端到端延迟 +80ms（引擎算法缓冲 230ms + 延迟线 260ms ≈ 490ms）。
#define RB_MEANVC2_BASE_DELAY 12480
/// v4.0.48：生产端节流。环水位一旦达到延迟线就停手，等 Zego 采集回调来取，
/// 而不是"算多快跑多快、超出就丢样"。旧做法每秒丢 158ms 音频，那才是咔咔的根。
#define RB_EMERGENCY_BACKLOG 19200

// ---------------- 落盘日志（闪退后还能捞回来） ----------------
// 真机闪退时 syslog 常常来不及抓，所以同时写一份到沙盒
// Documents/rvc/voice.log，事后用 AFC 直接拉文件。

static NSString *rb_log_file_path(void) {
  static NSString *path = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = dirs.firstObject;
    if (docs.length == 0) return;
    NSString *dir = [docs stringByAppendingPathComponent:@"rvc"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    path = [dir stringByAppendingPathComponent:@"voice.log"];
  });
  return path;
}

// v4.0.44：日志落盘原来每行都 fopen/fclose + 新建 NSDateFormatter。
// 这两件事都落在 Zego 的采集线程上（首帧、断流、每 3 秒健康行），
// 一次 fopen 就是几毫秒到几十毫秒的 I/O —— 直接表现为推理被拖慢、开始丢帧。
// 改成：格式化器缓存、文件句柄常开、写保护用一把静态锁（仍然同步写，
// 闪退前最后几行不会丢）。
static void rb_flog(NSString *fmt, ...) {
  va_list args;
  va_start(args, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
  va_end(args);

  NSLog(@"[RbLog] %@", msg);

  static NSDateFormatter *df = nil;
  static dispatch_once_t onceDf;
  dispatch_once(&onceDf, ^{
    df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
  });
  NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                                              [df stringFromDate:[NSDate date]], msg];
  NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
  if (data.length == 0) return;
  static FILE *fp = NULL;
  static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&mu);
  if (!fp) {
    NSString *path = rb_log_file_path();
    if (path.length > 0) fp = fopen(path.fileSystemRepresentation, "a");
  }
  if (fp) {
    fwrite(data.bytes, 1, data.length, fp);
    fflush(fp);
  }
  pthread_mutex_unlock(&mu);
}

static void rb_uncaught_handler(NSException *e) {
  rb_flog(@"!!! 未捕获异常 name=%@ reason=%@", e.name, e.reason);
  rb_flog(@"!!! 堆栈 %@", e.callStackSymbols);
}

/// 当前进程的物理内存占用（MB）。iPhone XR 这类 3GB 机型的进程上限约 1.4GB。
static double rb_footprint_mb(void) {
  struct task_vm_info vm;
  mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS)
    return (double)vm.phys_footprint / 1048576.0;
  return 0.0;
}

/// 打内存占用，用来判断是不是被系统 jetsam 杀掉（iPhone XR 只有 3GB）
static void rb_log_footprint(NSString *tag) {
  rb_flog(@"内存%@ footprint=%.0fMB（iPhone XR 可用上限约 1.4GB）", tag, rb_footprint_mb());
}

@interface RbVoicePlugin () <CXCallObserverDelegate>
- (void)handleFloats:(const float *)src frames:(int)frames;
- (BOOL)startEngineWithSessionSetup:(BOOL)doSessionSetup;
- (void)teardownEngineKeepModel;
- (BOOL)startInlineEngine;
/// v4.0.45：返回 1=本通已生效 2=声纹已写入（音频恢复后立即生效） 0=失败（原因见 err）
- (int)liveSwitchVoice:(NSString *)voice error:(NSString **)errOut;
/// v4.0.45：换声后把"多出来的延迟"收回基准，让旧声尾巴尽快过去（只收不加，不丢基准内音频）
- (void)trimDelayForVoiceSwitch;
- (void)pushInlineOutput:(const float *)src count:(int)n;
- (void)pushInlinePassthrough:(const float *)src count:(int)n;
- (int)popInlineOutput:(int16_t *)dst count:(int)n;
- (void)prox_setWant:(BOOL)on;
- (void)prox_applyState:(BOOL)near;
- (void)prox_blank:(BOOL)near;
@end

static int rb_perm_int(void) {
  AVAudioSessionRecordPermission p = [AVAudioSession sharedInstance].recordPermission;
  // 注意：这几个枚举值本身就是四字符码（'grnt'/'deny'/'undt'），
  // 直接 (int) 打到日志里就是 1735552628 这种"垃圾值"，看不出是已授权。
  if (p == AVAudioSessionRecordPermissionGranted) return 2;
  if (p == AVAudioSessionRecordPermissionDenied) return 1;
  return 0;
}

@implementation RbVoicePlugin {
  FlutterMethodChannel *_channel;
  AVAudioEngine *_engine;
  rb_wsola *_shifter;
  BOOL _running;
  BOOL _loggedFirstBuf;
  double _pitch;
  int16_t *_in16;
  int16_t *_out16;
  float *_nsBuf;        // 降噪后的浮点帧，WSOLA / MeanVC2 共用
  rb_ns *_ns;           // 降噪上下文：升调会把底噪一起抬起来，必须先在源头压掉
  int _nsOn;
  int _nsLevel;
  int _cap;
  int _sampleRate;

  // ---- MeanVC2 端侧变声（音色 id 以 mv_ 开头时走这条，120ms 流式块）----
  rb_meanvc2 *_mv2;
  BOOL _mv2Ready;
  /// 预灌完成标记：没攒够缓冲前只喂不吃，避免一上来就断
  BOOL _mv2Primed;
  /// 上次打性能日志时的块数，每 128 块（约 3.3 秒）打一次
  int _mv2LoggedBlocks;
  /// 运行期增益覆盖（0=用模型自带的：16k 1.30 / 24k 1.10）
  float _mv2Gain;
  /// 采集电平累计（每 3 秒结算一次）
  double _inSumSq;
  int _inN;
  /// MeanVC2 输出电平累计（跟着 3.3 秒那行一起结算）
  double _outSumSq;
  int _outN;
  /// MeanVC2 输入电平归一增益（慢速，约 2 秒时间常数）
  double _agcGain;
  /// 是否启用系统 VPIO（AEC）。关掉就等于放弃回声消除，但能换回正常播放。
  BOOL _vpioWanted;

  // ---- 耳返：把处理完(变声后)的 PCM 直接在本机播出来 ----
  AVAudioPlayerNode *_selfPlayer;   // 自己的变声结果（只有开耳返时才挂）
  AVAudioPlayer *_probePlayer;      // 自检音：独立播放器，不依赖采集引擎
  AVAudioFormat *_playFmt;
  BOOL _sidetoneOn;
  float _sidetoneVolume;
  int _sidPending;                 // 已排进播放器还没播完的帧数，用来兜住积压
  dispatch_source_t _sessionWatch;  // 会话看门狗：别人把会话切走就抢回来
  int _engineRestartFails;          // 引擎连续拉不起来次数（超过就整体重建）
  NSTimeInterval _lastRepairAt;     // 上次抢回会话的时间（做指数退避）
  int _sessionFixCount;
  NSString *_voice;
  // ---- v4.0.56：B 端近距离熄屏（原生电话同款：贴脸黑屏、抬手亮屏）----
  BOOL _proxWant;              // Dart 侧期望状态：只有通话态为 YES
  BOOL _proxObservers;         // 通知是否已挂
  UIView *_proxCover;          // 兜底黑幕：系统没接管熄屏时用它盖住并压亮度
  CGFloat _proxSavedBrightness;
  BOOL _proxDimmed;
  NSString *_modelsDir;
  dispatch_queue_t _workQueue;
  dispatch_queue_t _engineQueue;
  dispatch_queue_t _pcmQueue;      // PCM 回传专用队列：绝不走主线程，UI 一卡音频就积压
  float *_pend;
  int _pendN;
  int _pendCap;
  BOOL _busy;
  int _pendDropped;
  int _flushCount;                   // 短句补尾次数
  CFTimeInterval _lastInTime;      // 最后一次收到麦克风数据的时刻
  double _workMsTotal;   // 累计推理耗时，用于算 RTF
  int _workBlocks;
  // ---- 诊断：v2.3 起每 3 秒打一行，明天真机直接看 voice.log 定位 ----
  double _wsolaMsTotal;
  int _wsolaBlocks;
  double _wsolaMaxMs;

  // ---- v20 inline 模式：不建 AVAudioEngine，直接在 Zego 采集回调里换数据 ----
  BOOL _inline;          // YES = 变声挂在 Zego 采集回调上，本机不开第二套音频 IO
  float *_zRing;         // 变声结果的环形缓冲（48k 单声道 float）
  int _zCap;             // 环容量（样本）
  int _zRead;
  int _zCount;
  int _zDelay;           // 目标延迟样本数：靠它把"生产慢一拍"吃掉，保证不断音
  int _zUnderrun;        // 欠载插入的静音样本数
  float *_zIn;           // 回调里的输入临时缓冲（float）
  int16_t *_zOut;        // 回调里的输出临时缓冲
  float *_zIn48;         // 对齐到 48k 后的输入（回调采样率不是 48k 时用）
  int16_t *_zOut48;      // 处理完的 48k 结果，再折算回回调采样率
  double _zResPhase;     // 非整数倍换算的相位
  double _zOutGain;      // 变声输出电平归一目标增益（块级）
  double _zOutGainSm;    // 逐样本平滑后的实际增益（防止增益台阶变成"电流声"）
  // v32：输入能量门控。真机日志（B 端 iPhone XR / v21）证明：采集电平 -58 dBFS
  // （几乎静音）时 MeanVC2 输出仍有 -43 dBFS，再叠上 3.5 倍归一增益，推给 Zego 的
  // 能量被记成"上行声浪 43.7" —— 对方听到的就是变声器自己在喘气/沙沙电流。
  double _zInRmsSm;      // 输入原始 RMS（乘输入增益之前）的平滑值
  double _zGateSm;       // 逐样本平滑后的门值 0~1
  double _zLastGateLog;  // 上次打门控日志的时刻（秒）
  float _zPrevTail;      // 上一次输出的最后一个样本，用于 underrun 淡出/淡入
  BOOL _zWasUnderrun;    // 上一块是不是断流（用来做淡入）
  int _zUnderrunEvents;  // 断流次数（不是样本数），用来自适应加延迟
  int _zUnderrunSeen;    // 上一次已处理到的断流次数（原来是 static，会跨通话串味）
  int _zDelayBase;       // 本路由下的目标延迟（自适应加长前的基准），降回来用
  int _zTrimPending;     // 延迟线回落后待从环形缓冲头部真实丢掉的样本数（否则只是改了变量，实际延迟不降）
  int _zOverflowDrops;   // 推理恢复后输出快于实时，环形缓冲积压超过延迟线目标而被丢掉的样本数（诊断）
  // v4.0.48：咔咔根治。真机日志（XR 10:21 那通）里断流 20 次/秒、溢丢 158ms/秒，
  // 两者都是"用丢样/补零来压延迟"的直接产物。新增节流计数与可变淡入长度。
  int _zFadeLen;         // 下一次接缝的淡入样本数（288=6ms 常态 / 96=2ms 微洞 / 480=10ms 事故）
  int _zMicroGaps;       // 环里只差几个样本的小洞数（不记事件、只做 2ms 微淡化）
  int _zPaceSleeps;      // 生产端为等消费而主动让出 CPU 的次数（节流生效证据）
  // v4.0.51：丢弃改成"低能量优先 + 升余弦交叉淡化"。真机上队列见底时每秒要丢
  // 24.6% 的输入，旧做法在队头整块砍 + 6ms 硬淡入，接缝是波形相位跳变 → 咔咔。
  // 现在改为在待推理队列里挑最安静的一整段丢，接缝做 15ms 重叠相加交叉淡化。
  int _zSpliceCross;     // 做过交叉淡化的接缝数（诊断）
  int _zSpliceDropped;   // 因队列超限被丢掉的样本数（丢掉的那些，已过交叉淡化）
  int _zSpliceHard;      // 没条件做 15ms 淡化、只能硬砍的接缝数（诊断，应远小于 _zSpliceCross）
  double _zRtfSm;        // 平滑后的单块 RTF（引擎耗时 / 音频时长），>1 表示跑不动
  double _zSecLastAt;    // 上次打印分段耗时的时刻（秒）
  // v4.0.52：咔咔根治第二轮。真机数据（4.0.51）：语音活跃段 RTF 1.12~1.28、断流 8.5 次/秒，
  // 每次断流都是"洞 + 6ms 硬淡入 + 增益 1.6 倍"三连击；而静音期不推理，所以咔咔永远
  // 和"开口说话"同时出现。下面四个变量分别对付接缝、增益、降载与遥测。
  int _zSeamFade;          // 断流恢复的等功率交叉长度（1920=40ms；原来 288=6ms 线性）
  double _zLastUnderrunWall; // 最近一次真断流的时刻（秒），2 秒内把输出增益压回 1.0
  int _zDitSteps;          // 当前 DiT 采样步数（3=常态 / 2=降载档）
  double _zLowRtfSince;    // v4.0.55 起 DiT 固定 2 步，此变量已不再使用（保留仅作兼容）
  // v4.0.53：热降频对策。真机 10 分钟通话（XR/A12）15:38:57 起 thermalState
  // nominal→fair，单块 13ms→20ms（dit 34.8ms / voc 53.1ms），RTF 0.55→1.05，
  // 延迟顶格 280ms、断流 182 次。软件层唯一的办法是把稳态算力压到热预算以下：
  // 一级降 vocoder 上下文 24/12→16/8，二级再降到 12/6，同时锁 DiT 2 步。
  int _zVocCtx;            // 当前 vocoder 左侧历史帧（24/16/12）
  int _zVocRight;          // 当前 vocoder 右侧前瞻帧（12/8/6）
  int _zThermalTier;       // 0=nominal 1=fair 2=serious/critical（只在变化时打日志）
  double _zNominalSince;   // 热状态回到 nominal 的起始时刻，用于滞回恢复
  // v4.0.54：热档切换改「安全点生效」。4.0.53 真机日志（XR 08:35:54）实测：在音频
  // 流动中直接改 vocoder 窗口，0.13 秒后引擎报 mel underflow → 就地自愈重置 →
  // 十秒内断流从 7 飙到 62（占全通 92 次的 61%）。现在把目标档位挂起，等静音或
  // 段边界再切；切完的前 8 块冻结 RTF 平滑，避免自愈后的慢块触发级联降载。
  int _zVocPendingCtx;     // 挂起的目标历史帧（0=无挂起）
  int _zVocPendingRight;   // 挂起的目标前瞻帧
  double _zVocPendingSince;// 挂起起点（秒），超时兜底用
  int _zRtfHoldBlocks;     // >0 时冻结 RTF 平滑的剩余块数
  double _zVocFreezeUntil; // v4.0.57：档位棘轮冻结期（秒），期内不再改 voc 上下文
  // v4.0.54：输出速率微调（时钟跟随）。真机日志里环水位长期只有 0~50ms（延迟线目标
  // 180ms），任何一次推理抖动都把环抽干 → 断流；而水位一旦被打空就再也回不来
  // （生产端只按实时速率供料）。这里按水位对取数速率做连续微调（±0.6%，听不出移调），
  // 让水位自己回到延迟线附近，而不是靠补零或丢样。
  double _zReadFrac;       // 环形缓冲读指针的小数部分
  double _zRateTrim;       // 每秒多取(+) / 少取(-) 的样本比例
  double _zRateTrimInteg;  // 水位误差的慢积分（消掉稳态误差：采集时钟天生偏慢 0.5%）
  int _zRateTrimInserts;   // 因水位偏低而"少取"（等效补样）累计的样本数（诊断）
  int _zRateTrimDrops;     // 因水位偏高而"多取"（等效削样）累计的样本数（诊断）
  int _zProcCalls;         // 3 秒窗口内 process 调用次数（遥测）
  long _zProcSamples;      // 3 秒窗口内 process 处理的样本数（遥测）
  long _zCallBlocks;       // 本通累计推理块数（用于"跑满 6 秒才允许降载"）
  // v4.0.48：入口速率观测。真机日志里回调 113~116 次/秒 × 480 帧 = 54~55.6k 样本/秒，
  // 比 48k 高 13~16%，和每秒被丢掉的 158ms 几乎一致——很可能是两条时钟不一致造成的
  // "无谓丢样"。这条计数只做观测，够判定后才敢上入口重采样。
  long long _zInSamples;   // 本通累计收到的采集样本数
  double _zLastUnderrunAt; // 最近一次真断流的时刻（秒），15 秒无断流就回落
  double _zLastRaiseAt;    // v4.0.46：最近一次"加长延迟线"的时刻（秒），加长限速 1 秒一档
  // v4.0.43：content 位置表只有 (1,5000,256)，跑到 3.3 分钟必然切空 →
  // /Add_10 形状错 → 整通退原声。到点前找一处静音收段重置，把通话续下去。
  int _zSegmentResets;     // 本通收段次数
  int _zSkipSilentChunks;  // 静音期跳过推理的块数（省 CPU，避免热降频）
  int _zSilentRun;         // 连续静音块数（到阈值才开始跳推理）
  BOOL _zNeedSegmentReset; // 已到位置表上限，等推理线程在 _engLock 内收段
  double _zLastSegLogAt;   // 上次打收段/跳推理日志的时刻
  int _mv2HealCount;       // 推理失败后就地重置引擎的次数（>3 才放弃本通）
  BOOL _zSkipActive;       // 正处在"静音跳过推理"状态（用于进入时打一次淡入）
  // v4.0.45：通话中切音色必须"可判定、可回滚、可查证"
  NSString *_lastVoiceSwitchErr; // 最近一次热切失败原因（回给 Dart 显示）
  double _spkCheckAt;      // 换声后要复查"新声纹是否真的在出声"的时刻（0=不需要）
  NSString *_spkCheckVoice;// 这次复查针对的目标音色
  int _spkCheckGen;        // 换声时记下的 spk 代际

  // v4.0.40/5.0.2：长通话遥测（每 3 秒一行，排查"越打越差"是热降频还是积压）
  double _teleLastAt;    // 上次遥测日志时刻
  double _teleCallStart; // 本通变声引擎开始时刻
  double _teleMsSum;     // 本遥测周期内推理耗时累计(ms)
  int _teleBlocks;       // 本遥测周期内推理块数
  NSRecursiveLock *_engLock; // 只锁"引擎生命周期"，推理期间不堵 Zego 采集回调
  // v4.0.61：第三方通话（运营商来电 / 其他 VoIP）检测。我们不是 CallKit 通话，
  // 系统遇到真实来电只会把会话中断，不会通知对端，所以这里自己观察并推给 Dart 收尾。
  CXCallObserver *_callObserver;
  BOOL _carrierCallAnswered;
  BOOL _lastInterruptBegan;
  int _interruptCount;
  BOOL _zRouteObserverOn;
  int _zCallbacks;       // 回调次数，用于首帧/异常日志
  int _zLastSampleRate;  // 上次回调的采样率，变了就报一次
  int _zLastChannel;     // 上次回调的声道数
  BOOL _zLoggedFirstOut;
  BOOL _zPrimed;         // 延迟线已预缓冲完成；NO 时先攒够 _zDelay 再出声
  /// 回调采样率/声道变化时置位，由推理线程在下一块前复位引擎重采样与输出环，
  /// 避免在实时音频线程里抢 _engLock 被一次 100ms+ 的推理卡住。
  BOOL _zNeedEngineReset;
  /// 本通是否已经记录过 MeanVC2 运行期失效并降级原声直通，避免刷日志。
  BOOL _zLoggedMv2Fallback;
  /// 免提（扬声器）状态。会话看门狗纠正 category 时 setCategory 会隐式清掉
  /// output override（iOS 行为），纠正后按此状态重新切回扬声器，避免免提失效。
  BOOL _speakerOn;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel =
      [FlutterMethodChannel methodChannelWithName:@"rb_voice"
                                  binaryMessenger:[registrar messenger]];
  RbVoicePlugin *instance = [[RbVoicePlugin alloc] init];
  instance->_channel = channel;
  instance->_pitch = 8.0;
  instance->_voice = @"";
  instance->_nsOn = 1;      // 默认开降噪
  instance->_nsLevel = 1;
  instance->_engLock = [[NSRecursiveLock alloc] init];
  // 推理必须跑在性能核：默认 QoS 的串行队列在 A12 上会被调度到能效核，
  // 真机日志里单块 24~35ms、峰值 330ms，RTF 直接 1.3~1.7。
  dispatch_queue_attr_t workAttr = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  instance->_workQueue = dispatch_queue_create("rb_voice.work", workAttr);
  instance->_engineQueue = dispatch_queue_create("rb_voice.engine", DISPATCH_QUEUE_SERIAL);
  instance->_pcmQueue = dispatch_queue_create("rb_voice.pcm", DISPATCH_QUEUE_SERIAL);
  NSSetUncaughtExceptionHandler(&rb_uncaught_handler);
  // 路由监听：蓝牙/有线耳机插拔会换时钟域和采样率，必须知道，
  // 否则旧缓冲的数据和新路的数据拼在一起，接缝处必爆音。
  [[NSNotificationCenter defaultCenter] addObserver:instance
                                           selector:@selector(rb_onRouteChange:)
                                               name:AVAudioSessionRouteChangeNotification
                                             object:nil];
  instance->_zRouteObserverOn = YES;
  // 第三方通话检测：CXCallObserver（公开框架，无需 CallKit 权限）+ 会话中断通知
  instance->_callObserver = [[CXCallObserver alloc] init];
  [instance->_callObserver setDelegate:instance queue:dispatch_get_main_queue()];
  [[NSNotificationCenter defaultCenter] addObserver:instance
                                           selector:@selector(rb_onSessionInterrupt:)
                                               name:AVAudioSessionInterruptionNotification
                                             object:nil];
  rb_flog(@"=== 插件注册 pid=%d ===", (int)getpid());
  rb_log_footprint(@"启动");
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"log"]) {
    rb_flog(@"[Dart] %@", [call.arguments description]);
    result(nil);
  } else if ([call.method isEqualToString:@"logSession"]) {
    AVAudioSession *ses = [AVAudioSession sharedInstance];
    AVAudioSessionRouteDescription *rd = [ses currentRoute];
    NSMutableString *outs = [NSMutableString string];
    for (AVAudioSessionPortDescription *p in rd.outputs) {
      [outs appendFormat:@"%@(%@) ", p.portType, p.portName];
    }
    rb_flog(@"%@ 音频会话 category=%@ mode=%@ 采样率=%.0f 输出音量=%.2f 路由=[%@]",
            [call.arguments description] ?: @"",
            ses.category, ses.mode, ses.sampleRate, ses.outputVolume, outs);
    result(nil);
  } else if ([call.method isEqualToString:@"logFootprint"]) {
    rb_log_footprint([call.arguments description] ?: @"手动");
    result(nil);
  } else if ([call.method isEqualToString:@"enable"]) {
    rb_flog(@"enable 调用 参数=%@", call.arguments);
    NSNumber *pitch = nil;
    NSString *voice = nil;
    NSNumber *wantInline = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
      voice = ((NSDictionary *)call.arguments)[@"voice"];
      wantInline = ((NSDictionary *)call.arguments)[@"inline"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    if ([voice isKindOfClass:[NSString class]]) _voice = [voice copy];
    if (!rb_meanvc2_platform_supported()) {
      rb_flog(@"enable：本机不支持端侧变声，不启采集引擎，直接返回 0（Dart 侧走 Zego 自带麦）");
      result(@(0));
      return;
    }
    BOOL inlineMode = wantInline ? wantInline.boolValue : NO;
    // 起引擎绝不能占着主线程：VPIO 的 setVoiceProcessingEnabled 内部会走
    // AVFCapture 的全局设备注册锁，和 Zego 的音频/设备枚举撞上会主线程死锁，
    // 表现就是接听瞬间被系统 watchdog 杀掉（闪退）
    dispatch_async(_engineQueue, ^{
      BOOL ok = inlineMode ? [self startInlineEngine] : [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
    });
  } else if ([call.method isEqualToString:@"setPitch"]) {
    NSNumber *pitch = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    dispatch_async(_engineQueue, ^{
      if (self->_shifter) {
        rb_wsola_set_pitch(self->_shifter, (float)self->_pitch);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else if ([call.method isEqualToString:@"setVoice"]) {
    NSString *voice = @"";
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![voice isKindOfClass:[NSString class]]) voice = @"";
    // 通话中切音色：只换 1KB 声纹，不重建 103MB ONNX 会话。
    // v4.0.45：判定条件从 "inline && running" 放宽到 "模型会话还在"。
    // 原来只要引擎因为断流/自愈/静音跳过暂时不在跑，这次点击就静默失败，
    // 界面却已经把标签改成了新音色 —— 用户看到的就是"点了没变"。
    // 现在：会话在就写声纹（返回 2 = 已写入，音频恢复即生效）；会话不在就带上原因返回 0。
    if (_mv2 && rb_meanvc2_is_ready(_mv2)) {
      if (voice.length == 0 || ![voice hasPrefix:@"mv_"]) {
        NSString *why = @"只支持 MeanVC2 音色之间热切（切回原声要下一通生效）";
        rb_flog(@"通话中切音色拒绝：%@（收到 %@）", why,
                voice.length ? voice : @"原声");
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{@"code" : @(0), @"voice" : voice ?: @"", @"err" : why});
        });
        return;
      }
      // 只等当前一个推理块（约 20~30ms）跑完，在推理线程的锁边界替换 spk，
      // 不碰原生采集线程，也不销毁模型。
      dispatch_async(_workQueue, ^{
        NSString *why = nil;
        int code = [self liveSwitchVoice:voice error:&why];
        dispatch_async(dispatch_get_main_queue(), ^{
          result(@{
            @"code" : @(code),
            @"voice" : voice ?: @"",
            @"err" : why ?: @""
          });
        });
      });
      return;
    }
    // 非通话中切音色要编译/装载模型，放后台队列，别卡主线程
    dispatch_async(_workQueue, ^{
      [self switchVoice:voice];
      int code = self->_mv2Ready ? 1 : 0;
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@{
          @"code" : @(code),
          @"voice" : voice ?: @"",
          @"err" : code ? @"" : @"模型装载失败"
        });
      });
    });
  } else if ([call.method isEqualToString:@"meanvcAvailable"]) {
    result(@(rb_meanvc2_platform_supported() ? 1 : 0));
  } else if ([call.method isEqualToString:@"preload"]) {
    // 进页面/选音色时就把模型编译好，接听那一刻直接开采集出声，不再现编译
    NSString *voice = @"";
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![voice isKindOfClass:[NSString class]]) voice = @"";
    // 通话中绝不切模型：switchVoice 会销毁正在喂音频的上下文并重新装载 103MB，
    // 轻则当下换音色/断音，重则音频线程拿到半初始化状态。此处直接忽略，
    // 下一通 prewarm/enable 会按新的 Globals.voiceModel 装载。
    if (_inline && _running && ![(voice ?: @"") isEqualToString:(_voice ?: @"")]) {
      rb_flog(@"preload：通话中忽略切换音色 %@（当前 %@），下一通生效",
              voice.length ? voice : @"原声", _voice.length ? _voice : @"原声");
      result(@0);
      return;
    }
    dispatch_async(_workQueue, ^{
      [self switchVoice:voice];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(self->_mv2Ready ? @1 : @0);
      });
    });
  } else if ([call.method isEqualToString:@"setDenoise"]) {
    NSNumber *on = nil;
    NSNumber *level = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
      level = ((NSDictionary *)call.arguments)[@"level"];
    }
    if (on) _nsOn = on.intValue > 0 ? 1 : 0;
    if (level) {
      int lv = level.intValue;
      if (lv < 0) lv = 0;
      if (lv > 2) lv = 2;
      _nsLevel = lv;
    }
    dispatch_async(_engineQueue, ^{
      if (self->_ns) {
        rb_ns_set_enabled(self->_ns, self->_nsOn);
        rb_ns_set_level(self->_ns, self->_nsLevel);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else if ([call.method isEqualToString:@"setSpeaker"]) {
    // v40：免提按钮。Zego 的 setAudioRouteToSpeaker 在本 App 的原生会话
    // （PlayAndRecord/VoiceChat + 自己的 override）里会被覆盖，这里直接对
    // 共享 AVAudioSession 做 PortOverride，开=扬声器，关=回到听筒。
    BOOL on = NO;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      id v = ((NSDictionary *)call.arguments)[@"on"];
      if ([v isKindOfClass:[NSNumber class]]) on = [v boolValue];
    }
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *spErr = nil;
    // 修复免提卡顿：回铃音（audioplayers）会把共享会话设成 Playback，此时
    // overrideOutputAudioPort 会返回 -50（paramErr），免提切不动、路由反复抖动，
    // 通话就表现为卡顿/听不清。这里先幂等把 category 改成 PlayAndRecord/VoiceChat
    // （只 setCategory、不 setActive——iOS 12 会话归 Zego 管，setActive 会拆 Zego 输出单元）。
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
      NSError *catErr = nil;
      [session setCategory:AVAudioSessionCategoryPlayAndRecord
                     mode:AVAudioSessionModeVoiceChat
                  options:AVAudioSessionCategoryOptionAllowBluetooth
                    error:&catErr];
      if (catErr) rb_flog(@"免提前修正 category 失败: %@", catErr.localizedDescription);
    }
    AVAudioSessionPortOverride ov = on ? AVAudioSessionPortOverrideSpeaker
                                       : AVAudioSessionPortOverrideNone;
    [session overrideOutputAudioPort:ov error:&spErr];
    _speakerOn = on; // 记住免提状态，会话看门狗纠正 category 后据此恢复
    rb_flog(@"免提=%@ 路由=%@ %@", on ? @"开(扬声器)" : @"关(听筒)",
            [self routeDescription], spErr ? spErr.localizedDescription : @"");
    result(@(spErr == nil));
  } else if ([call.method isEqualToString:@"setGain"]) {
    // 真机上调音量用：不用重编，Dart 侧 RbVoice.setGain 直接生效。
    // 合法区间与 UI / Dart 持久化一致（0.6~2.4），超界忽略。
    NSNumber *g = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      g = ((NSDictionary *)call.arguments)[@"gain"];
    }
    if (g && g.floatValue >= 0.6f && g.floatValue <= 2.4f) {
      _mv2Gain = g.floatValue;
      [_engLock lock];
      if (_mv2) rb_meanvc2_set_gain(_mv2, _mv2Gain);
      [_engLock unlock];
      rb_flog(@"MeanVC2 增益设为 %.2f", _mv2Gain);
    }
    result(nil);
  } else if ([call.method isEqualToString:@"playProbe"]) {
    [self playProbe];
    result(nil);
  } else if ([call.method isEqualToString:@"reassertSession"]) {
    // 本机不跑自己的采集（iOS 12）时，会话完全归 Zego 管，这里不能插手：
    // 一 setActive 就把 Zego 的输出单元拆了。
    if (!rb_meanvc2_platform_supported()) {
      rb_flog(@"reassertSession 跳过：本机不是端侧变声平台，会话归 Zego 管");
      result(nil);
      return;
    }
    // 停铃声/第三方播放器刚把会话关掉时立刻抢回来，比等看门狗快一秒
    dispatch_async(_engineQueue, ^{
      [self applySessionCategory:YES];
      if (self->_engine && !self->_engine.isRunning) {
        NSError *e = nil;
        [self->_engine startAndReturnError:&e];
        if (self->_sidetoneOn && self->_selfPlayer) {
          @try { [self->_selfPlayer play]; } @catch (NSException *e) {}
        }
      }
      rb_flog(@"reassertSession：category=%@ 路由=%@ 采样率=%.0f",
              [AVAudioSession sharedInstance].category, [self routeDescription],
              [AVAudioSession sharedInstance].sampleRate);
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"setSidetone"]) {
    NSNumber *on = nil;
    NSNumber *vol = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
      vol = ((NSDictionary *)call.arguments)[@"volume"];
    }
    if (on) _sidetoneOn = on.boolValue;
    if ([vol isKindOfClass:[NSNumber class]]) {
      float v = vol.floatValue;
      if (v < 0) v = 0;
      if (v > 1.5f) v = 1.5f;
      _sidetoneVolume = v;
    }
    __weak RbVoicePlugin *weakSelf = self;
    dispatch_async(_engineQueue, ^{
      RbVoicePlugin *st = weakSelf;
      if (!st) { dispatch_async(dispatch_get_main_queue(), ^{ result(nil); }); return; }
      if (st->_sidetoneOn) {
        if (st->_engine && st->_running) {
          @synchronized(st) {
          if (!st->_selfPlayer && st->_playFmt) {
            st->_selfPlayer = [[AVAudioPlayerNode alloc] init];
            @try {
              [st->_engine attachNode:st->_selfPlayer];
              [st->_engine connect:st->_selfPlayer
                                to:st->_engine.mainMixerNode
                            format:st->_playFmt];
            } @catch (NSException *e) {
              rb_flog(@"耳返挂载失败：%@", e.reason);
              st->_selfPlayer = nil;
            }
          }
          if (st->_selfPlayer) {
            st->_selfPlayer.volume = st->_sidetoneVolume;
            @try {
              if (!st->_selfPlayer.isPlaying) [st->_selfPlayer play];
            } @catch (NSException *e) {
              rb_flog(@"耳返启动失败：%@", e.reason);
            }
          }
          }
        }
      } else if (st->_selfPlayer) {
        @synchronized(st) {
        // 关耳返就把 player 从引擎上摘掉，让引擎退回「只采集」，
        // 把设备的输出通道完整还给 Zego。
        @try { [st->_selfPlayer stop]; } @catch (NSException *e) {}
        @try { [st->_engine disconnectNodeOutput:st->_selfPlayer]; } @catch (NSException *e) {}
        @try { [st->_engine detachNode:st->_selfPlayer]; } @catch (NSException *e) {}
        st->_selfPlayer = nil;
        }
      }
      rb_flog(@"耳返 %@ 音量=%.2f 输出=%d（开着外放容易啸叫，戴耳机最稳）",
              st->_sidetoneOn ? @"开" : @"关", st->_sidetoneVolume,
              st->_selfPlayer ? 1 : 0);
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"prewarm"]) {
    // 进通话页先把麦克风引擎（含 VPIO）起好。
    // VPIO 初始化会走 AVFCapture 的全局设备锁，和 Zego 首次枚举设备撞上就是死锁；
    // 提前几秒起好，接听时只做轻量校正，彻底避开这条锁路径。
    // 预热时就要把当前预设的音调带进来：shifter 是按 _pitch 建的，
    // 这里不设就只能用默认 8.0，用户选了别的预设也听不出变化。
    NSNumber *prePitch = nil;
    NSNumber *preVpio = nil;
    NSNumber *preInline = nil;
    NSString *preVoice = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      prePitch = ((NSDictionary *)call.arguments)[@"pitch"];
      preVpio = ((NSDictionary *)call.arguments)[@"vpio"];
      preInline = ((NSDictionary *)call.arguments)[@"inline"];
      preVoice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![preVoice isKindOfClass:[NSString class]]) preVoice = nil;
    if ([prePitch isKindOfClass:[NSNumber class]]) _pitch = prePitch.doubleValue;
    if ([preVpio isKindOfClass:[NSNumber class]]) _vpioWanted = preVpio.boolValue;
    if (!rb_meanvc2_platform_supported()) {
      // 低版本（iOS 12）不再起我们自己的采集引擎。
      // 真机证据：A 端起引擎后，(1) 4800 帧踩爆 WSOLA 缓冲直接 SIGSEGV；
      // (2) 引擎是全双工，占住输出通道，Zego 的远端播放出不来，右侧声浪恒 0.0；
      // (3) checkSession 抢会话时把 AVFAudio 抛出 _engine->IsRunning()，SIGABRT。
      // 这个机型本来就不需要变声，交回 Zego 自带麦克风最稳。
      rb_flog(@"prewarm：本机系统 %@ 不支持端侧变声，本机不启采集引擎（走 Zego 自带麦克风，麦克风权限=%d，2=已允许）",
              [UIDevice currentDevice].systemVersion, rb_perm_int());
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); });
      return;
    }
    rb_flog(@"prewarm 音调=%.1f 半音 vpio=%d", _pitch, (int)_vpioWanted);
    if (preInline.boolValue) {
      // v20：inline 模式预热只装模型，绝不建 AVAudioEngine。
      // 一旦建了，本机就有第二套音频 IO，Zego 那边立刻收不到对方（v19 已实测）。
      _inline = YES;
      rb_flog(@"prewarm：inline 模式，只预装模型，不启 AVAudioEngine");
      // Dart 的 prewarm 总是带 voice 字段（可能为空串=原声）；只有旧调用方
      // 没传这个键时才沿用当前 _voice。
      NSString *target = preVoice ? [preVoice copy] : _voice;
      dispatch_async(_workQueue, ^{
        [self switchVoice:target];
        int ready = self->_mv2Ready ? 1 : 0;
        rb_flog(@"prewarm：inline 模型就绪=%d 音色=%@", ready,
                self->_voice.length ? self->_voice : @"-");
        dispatch_async(dispatch_get_main_queue(), ^{ result(@(48000)); });
      });
      return;
    }
    dispatch_async(_engineQueue, ^{
      BOOL ok = [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
    });
  } else if ([call.method isEqualToString:@"setProximity"]) {
    // v4.0.56：B 端通话态近距离熄屏。开=贴脸黑屏、抬手亮屏；关=立刻还原屏幕与亮度。
    NSNumber *on = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
    }
    [self prox_setWant:(on ? on.boolValue : NO)];
    result(nil);
  } else if ([call.method isEqualToString:@"audioInfo"]) {
    // 一次性把「能不能录、录出来是什么格式、走哪条路、输出多大」全抖出来。
    // 排查"对方听不到我"时，这几项能直接把人分成两类：没授权 / 授权了但采集坏了。
    AVAudioSession *as = [AVAudioSession sharedInstance];
    AVAudioFormat *inFmt = _engine ? [_engine.inputNode inputFormatForBus:0] : nil;
    result(@{
      @"perm" : @(rb_perm_int()),
      @"category" : as.category ?: @"",
      @"mode" : as.mode ?: @"",
      @"sessionRate" : @((int)as.sampleRate),
      @"route" : [self routeDescription] ?: @"",
      @"volume" : @(as.outputVolume),
      @"engineRunning" : @(_running && _engine.isRunning),
      @"engineRate" : @(inFmt ? (int)inFmt.sampleRate : 0),
      @"voiceReady" : @(_mv2Ready ? 1 : 0),
      @"sidetone" : @(_sidetoneOn ? 1 : 0),
    });
  } else if ([call.method isEqualToString:@"stop"]) {
    dispatch_async(_engineQueue, ^{
      [self stopEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else {
    result(FlutterMethodNotImplemented);
  }
}

// ---------------- v4.0.56：B 端近距离熄屏 ----------------
//
// 原生电话的行为是系统给的：打开 UIDevice.proximityMonitoringEnabled 后，
// 传感器检测到贴近就关背光，离开就自动亮屏，触摸在熄灭期间不生效。
// 但部分系统版本对第三方 App 的熄屏接管不稳定，所以再叠一层兜底：
// 拿到 proximityState==近 的通知后自己盖一块黑幕并把亮度压到 0，
// 离开时撤幕、还原原亮度。两层叠加的结果在 XR(iOS18) 与旧机上都一致。

static UIWindow *rb_prox_key_window(void) {
  UIApplication *app = [UIApplication sharedApplication];
  // iOS 13+ 走 scene，避免用已废弃的 app.windows（新系统上 keyWindow 可能返回 nil）
  if (@available(iOS 13.0, *)) {
    for (UIScene *sc in app.connectedScenes) {
      if (![sc isKindOfClass:[UIWindowScene class]]) continue;
      for (UIWindow *w in ((UIWindowScene *)sc).windows) {
        if (w.isKeyWindow && !w.hidden) return w;
      }
    }
  }
  for (UIWindow *w in app.windows) {
    if (w.isKeyWindow) return w;
  }
  return app.windows.firstObject;
}

- (void)prox_blank:(BOOL)near {
  if (near) {
    UIWindow *w = rb_prox_key_window();
    if (w) {
      if (!_proxCover) {
        _proxCover = [[UIView alloc] initWithFrame:CGRectZero];
        _proxCover.backgroundColor = [UIColor blackColor];
        // 吃掉触摸：熄屏期间不能误碰挂断/换音色，抬手亮屏后自动可操作
        _proxCover.userInteractionEnabled = YES;
      }
      _proxCover.frame = w.bounds;
      _proxCover.autoresizingMask =
          UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
      [w addSubview:_proxCover];
      [w bringSubviewToFront:_proxCover];
    }
    if (!_proxDimmed) {
      _proxSavedBrightness = [UIScreen mainScreen].brightness;
      _proxDimmed = YES;
    }
    [UIScreen mainScreen].brightness = 0.0;
  } else {
    if (_proxCover) {
      [_proxCover removeFromSuperview];
    }
    if (_proxDimmed) {
      [UIScreen mainScreen].brightness = _proxSavedBrightness;
      _proxDimmed = NO;
    }
  }
}

- (void)prox_applyState:(BOOL)near {
  if (!_proxWant) {
    [self prox_blank:NO];
    return;
  }
  [self prox_blank:near];
}

- (void)prox_proximityChanged:(NSNotification *)note {
  BOOL near = [UIDevice currentDevice].proximityState;
  rb_flog(@"B端近距离熄屏 传感器=%@", near ? @"近" : @"远");
  [self prox_applyState:near];
}

- (void)prox_appBackground:(NSNotification *)note {
  // 切后台/来电横幅：先把黑幕和亮度还回去，别让系统界面变暗
  [self prox_blank:NO];
}

- (void)prox_appForeground:(NSNotification *)note {
  [self prox_applyState:[UIDevice currentDevice].proximityState];
}

- (void)prox_setWant:(BOOL)on {
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self prox_setWant:on]; });
    return;
  }
  _proxWant = on;
  UIDevice *d = [UIDevice currentDevice];
  NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
  if (on) {
    if (!_proxObservers) {
      _proxObservers = YES;
      [nc addObserver:self selector:@selector(prox_proximityChanged:)
                 name:UIDeviceProximityStateDidChangeNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appBackground:)
                 name:UIApplicationDidEnterBackgroundNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appBackground:)
                 name:UIApplicationWillResignActiveNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appForeground:)
                 name:UIApplicationWillEnterForegroundNotification object:nil];
      [nc addObserver:self selector:@selector(prox_appForeground:)
                 name:UIApplicationDidBecomeActiveNotification object:nil];
      // 进程被杀前最后一刻也把亮度还回去，避免整机停在最暗
      [nc addObserver:self selector:@selector(prox_appBackground:)
                 name:UIApplicationWillTerminateNotification object:nil];
    }
    d.proximityMonitoringEnabled = YES;
    rb_flog(@"B端近距离熄屏 开（系统接管=%@）",
            d.isProximityMonitoringEnabled ? @"是" : @"否");
    [self prox_applyState:d.proximityState];
  } else {
    d.proximityMonitoringEnabled = NO;
    if (_proxObservers) {
      _proxObservers = NO;
      [nc removeObserver:self name:UIDeviceProximityStateDidChangeNotification object:nil];
      [nc removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
      [nc removeObserver:self name:UIApplicationWillResignActiveNotification object:nil];
      [nc removeObserver:self name:UIApplicationWillEnterForegroundNotification object:nil];
      [nc removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
      [nc removeObserver:self name:UIApplicationWillTerminateNotification object:nil];
    }
    [self prox_blank:NO];
    rb_flog(@"B端近距离熄屏 关（亮度已还原）");
  }
}

// ---------------- 模型目录与音色切换 ----------------

/// 通话中热切音色：只替换 256 维声纹并清空 DiT KV cache，不重建 ONNX 会话。
/// v4.0.45 返回码：1 = 本通已生效（引擎在跑）；2 = 声纹已写入，音频恢复即生效；
/// 0 = 失败，原因写进 errOut（Dart 侧据此回滚界面标签，不再"假成功"）。
- (int)liveSwitchVoice:(NSString *)voice error:(NSString **)errOut {
  NSString *v = voice ?: @"";
  if (errOut) *errOut = @"";
  @synchronized(self) {
    // 只要会话还在就能换声纹：不再要求 _inline && _running。
    // 原来引擎处于自愈/静音跳过/刚挂断的窗口时，点击被静默丢弃，
    // 界面标签却已改，用户看到的就是"切换无效"。
    if (!_mv2 || !rb_meanvc2_is_ready(_mv2)) {
      if (errOut) *errOut = @"本通没跑变声引擎（模型未装载），下一通生效";
      rb_flog(@"通话中热切音色失败：模型会话不在（当前 %@，目标 %@）",
              _voice.length ? _voice : @"原声", v.length ? v : @"原声");
      return 0;
    }
    if (![v hasPrefix:@"mv_"]) {
      if (errOut) *errOut = @"只支持 MeanVC2 音色之间热切";
      return 0;
    }
    if ([_voice isEqualToString:v]) {
      // 已经是这个音色：确认声纹真的在会话里（代际>0 说明写过），
      // 否则按"还没写过"再写一次，避免变量对了而声纹是旧的。
      if (rb_meanvc2_spk_gen(_mv2) > 0) {
        rb_flog(@"通话中切音色：目标 %@ 已经是当前音色，无需重复写入", v);
        return (_inline && _running) ? 1 : 2;
      }
    }
    NSString *dir = [self meanvc2ModelsDir];
    if (dir.length == 0) {
      if (errOut) *errOut = @"找不到模型目录";
      rb_flog(@"通话中热切音色失败：模型目录找不到");
      return 0;
    }
    NSString *oldVoice = [_voice copy] ?: @"";
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    // 锁序 self → _engLock；推理线程只持 _engLock，不持 self，不会死锁。
    // 推理线程采集回调不拿 _engLock，所以最多只等当前一个 20~30ms 推理块。
    [_engLock lock];
    int rc = rb_meanvc2_set_speaker(_mv2, dir.UTF8String, v.UTF8String);
    const char *err = _mv2 ? rb_meanvc2_last_error(_mv2) : "no model";
    int spkGen = rb_meanvc2_spk_gen(_mv2);
    int ditSince = rb_meanvc2_dit_since_spk(_mv2);
    float cs = rb_meanvc2_spk_checksum(_mv2);
    if (rc == 1) _voice = [v copy];
    [_engLock unlock];
    BOOL live = (_inline && _running);
    rb_flog(@"通话中热切音色 %@ → %@ 结果=%d 耗时=%.1fms 生效=%@ spk代=%d 已合成块=%d 指纹=%.3f err=%s",
            oldVoice.length ? oldVoice : @"-", v, rc,
            (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            live ? @"本通" : @"等音频恢复", spkGen, ditSince, cs,
            err && err[0] ? err : "-");
    if (rc != 1) {
      _lastVoiceSwitchErr = [(err && err[0]) ? [NSString stringWithUTF8String:err] : @"声纹写入失败" copy];
      if (errOut) *errOut = _lastVoiceSwitchErr;
      return 0;
    }
    _lastVoiceSwitchErr = nil;
    // 换声后 250ms 复查一次"新声纹是否真的合成出声音了"，日志里可自证。
    _spkCheckAt = CFAbsoluteTimeGetCurrent() + 0.25;
    _spkCheckVoice = [v copy];
    _spkCheckGen = spkGen;
    if (live) [self trimDelayForVoiceSwitch];
    return live ? 1 : 2;
  }
}

/// 换声后把"多出来的延迟"收回基准：自适应涨上去的延迟线里躺着几档旧音色的
/// 已合成音频，不收回去，用户会在点了切换后又听 200ms 旧声才变。
/// 只做"收延迟"（走既有 _zTrimPending 分档 + 淡入），不丢基准延迟内的音频。
- (void)trimDelayForVoiceSwitch {
  @synchronized(self) {
    int base = (_zDelayBase > 0 ? _zDelayBase : RB_MEANVC2_BASE_DELAY);
    if (_zDelay > base) {
      _zTrimPending += (_zDelay - base);
      _zDelay = base;
      rb_flog(@"换声：延迟线收回基准 %.0fms（旧音色尾巴尽快过去）", base / 48.0);
    }
  }
}

- (NSString *)modelsDir {
  if (_modelsDir) return _modelsDir;
  NSArray<NSString *> *paths =
      NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  NSString *docs = paths.firstObject ?: NSTemporaryDirectory();
  _modelsDir = [docs stringByAppendingPathComponent:@"rvc"];
  [[NSFileManager defaultManager] createDirectoryAtPath:_modelsDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return _modelsDir;
}

- (void)switchVoice:(NSString *)voice {
  NSString *v = voice ?: @"";
  @synchronized(self) {
    // 同一个音色已经装载成功就直接复用，避免接听时又编译一遍 103MB 模型
    BOOL same = [_voice isEqualToString:v];
    if (v.length > 0 && same && (_mv2Ready && _mv2)) return;
    // 通话运行中只允许"复用当前已就绪模型"，任何销毁/装载都会阻塞或打断音频
    if (_running && _inline) {
      rb_flog(@"switchVoice：通话中拒绝切换 %@ → %@，下一通生效",
              _voice.length ? _voice : @"原声", v.length ? v : @"原声");
      return;
    }
    // 关键修复：MeanVC2 的 content/dit/vocoder 三套 ONNX 是所有音色共享的，
    // 换音色只动 1KB 的 spk_<短名>.f32。模型已装载时直接 set_speaker 热换声纹
    // （<10ms），绝不销毁重载 103MB 模型 —— 旧逻辑每次切音色都 1.3 秒重载，
    // 就是「音色切换延迟」的根源。
    if (_mv2Ready && _mv2 && [v hasPrefix:@"mv_"]) {
      NSString *dir = [self meanvc2ModelsDir];
      if (dir.length > 0) {
        NSString *oldVoice = _voice.length ? _voice : @"原声";
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        // v4.0.44：set_speaker 会清 KV cache，必须和推理线程串行（头文件要求）。
        // 原来只持 @synchronized(self)，推理线程只持 _engLock，两者不互斥——
        // 理论上会在重建 KV 的同时被 process 读到半张表。
        [_engLock lock];
        int rc = rb_meanvc2_set_speaker(_mv2, dir.UTF8String, v.UTF8String);
        [_engLock unlock];
        if (rc == 1) {
          _voice = [v copy];
          _mv2Primed = NO;
          rb_flog(@"switchVoice：复用已装载模型热换声纹 %@ → %@ 耗时=%.1fms",
                  oldVoice, v, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
          return;
        }
        rb_flog(@"switchVoice：热换声纹失败 rc=%d，回退销毁重载", rc);
      }
    }
    // 先摘掉指针再销毁，音频线程/推理线程不会再摸到已释放的上下文
    rb_meanvc2 *oldMv2 = _mv2;
    [_engLock lock];
    _mv2 = NULL;
    _mv2Ready = NO;
    _mv2Primed = NO;
    if (oldMv2) rb_meanvc2_destroy(oldMv2);
    [_engLock unlock];
    _voice = [v copy];
    if (_voice.length == 0) return;
    _pendDropped = 0;
    _workMsTotal = 0;
    _workBlocks = 0;

    if (![_voice hasPrefix:@"mv_"]) {
      rb_flog(@"音色 %@ 不是 MeanVC2 音色（需要 mv_ 前缀），不装载模型", _voice);
      return;
    }
    if (!rb_meanvc2_platform_supported()) {
      rb_flog(@"本机系统 %@ 不支持 MeanVC2（需要 iOS 18+）", [UIDevice currentDevice].systemVersion);
      return;
    }
    NSString *dir = [self meanvc2ModelsDir];
    if (dir.length == 0) {
      rb_flog(@"MeanVC2 模型目录找不到（assets/meanvc2 或 Documents/rvc/meanvc2）");
      return;
    }
    rb_flog(@"开始装载 MeanVC2 音色 %@ ← %@", _voice, dir);
    CFAbsoluteTime _tLoad = CFAbsoluteTimeGetCurrent();
    _mv2 = rb_meanvc2_create(dir.UTF8String, _voice.UTF8String);
    // v4.0.53：引擎重建（换音色回退重载 / 冷启动）后，新引擎回到默认 3 步、24/12 上下文，
    // 而插件记的 _zDitSteps/_zVocCtx 可能已是降载档。这里在发布 _mv2Ready 之前把当前档位
    // 重新下发，避免"插件以为在 2 步、引擎实际在 3 步"这种静默不一致。
    if (_mv2) {
      rb_meanvc2_set_steps(_mv2, _zDitSteps);
      rb_meanvc2_set_voc_ctx(_mv2, _zVocCtx, _zVocRight);
    }
    _mv2Ready = (_mv2 && rb_meanvc2_is_ready(_mv2)) ? YES : NO;
    const char *err = _mv2 ? rb_meanvc2_last_error(_mv2) : "alloc failed";
    rb_flog(@"MeanVC2 装载耗时 %.0fms 结果=%d err=%s",
            (CFAbsoluteTimeGetCurrent() - _tLoad) * 1000.0, (int)_mv2Ready,
            err && err[0] ? err : "-");
    rb_flog(@"引擎线程 v4.0.51：content=1 dit=2 vocoder=2（单线程时 XR 单块 17~18ms，"
             "降频后翻到 24~26ms 就会欠载）");
    _mv2Primed = NO;
    _mv2LoggedBlocks = 0;
    // 通话前调过的增益要能续上
    if (_mv2 && _mv2Gain >= 0.1f) rb_meanvc2_set_gain(_mv2, _mv2Gain);
    rb_log_footprint([NSString stringWithFormat:@"装载MeanVC2 %@ 后", v]);
  }
}

/// MeanVC2 模型目录解析。目录内需要 content_160ms.onnx / dit_120ms.onnx / vocoder.onnx
/// 以及 spk_<音色短名>.f32。优先级：
///   1. 沙盒 Documents/rvc/meanvc2（放一套同名文件可热替换，不用重装）
///   2. 包内 Flutter 3.x 实际布局 Frameworks/App.framework/flutter_assets/assets/meanvc2
///   3. 旧布局 flutter_assets/assets/meanvc2 / FlutterViewController bundle
///   4. 全包递归兜底找 content_160ms.onnx
- (NSString *)meanvc2ModelsDir {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *sandbox = [[self modelsDir] stringByAppendingPathComponent:@"meanvc2"];
  if ([fm fileExistsAtPath:[sandbox stringByAppendingPathComponent:@"content_160ms.onnx"]])
    return sandbox;

  NSString *main = [NSBundle mainBundle].bundlePath;
  NSMutableArray<NSString *> *roots = [NSMutableArray array];
  [roots addObject:[main stringByAppendingPathComponent:@"Frameworks/App.framework/flutter_assets/assets/meanvc2"]];
  [roots addObject:[main stringByAppendingPathComponent:@"flutter_assets/assets/meanvc2"]];
  Class fvc = NSClassFromString(@"FlutterViewController");
  if (fvc) {
    NSString *fw = [NSBundle bundleForClass:fvc].bundlePath;
    if (fw.length) [roots addObject:[fw stringByAppendingPathComponent:@"flutter_assets/assets/meanvc2"]];
  }
  for (NSString *r in roots) {
    if ([fm fileExistsAtPath:[r stringByAppendingPathComponent:@"content_160ms.onnx"]]) {
      rb_flog(@"MeanVC2 模型命中 %@", r);
      return r;
    }
  }
  NSDirectoryEnumerator *en = [fm enumeratorAtPath:main];
  NSInteger guard = 0;
  for (NSString *rel in en) {
    if (++guard > 20000) break;
    if ([[rel lastPathComponent] isEqualToString:@"content_160ms.onnx"]) {
      NSString *dir = [[main stringByAppendingPathComponent:rel] stringByDeletingLastPathComponent];
      rb_flog(@"MeanVC2 模型递归命中 %@", dir);
      return dir;
    }
  }
  rb_flog(@"MeanVC2 模型目录全落空（沙盒/新布局/旧布局/递归）");
  return nil;
}

// ---------------- 引擎启停 ----------------

/// 只改音频会话，不创建/重建引擎。可反复调用，代价很低。
- (void)applySessionCategory:(BOOL)activate {
  NSError *err = nil;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  // v21：默认走听筒，不再要 DefaultToSpeaker。
  // 上一版双端都外放，各自的喇叭声音又被自己的麦克风收回去：
  // A 听到的是"自己的原声 + 自己变调后的回声"，叠在一起就是"变声极差"。
  // 听筒模式 + VoiceChat 模式本身带硬件 AEC，才是通话该有的形态。
  // 想外放的用户在通话界面点扬声器按钮即可（Zego setAudioRouteToSpeaker）。
  [session setCategory:AVAudioSessionCategoryPlayAndRecord
                   mode:AVAudioSessionModeVoiceChat
                options:AVAudioSessionCategoryOptionAllowBluetooth
                  error:&err];
  // 通话中这条路径必须「幂等且零副作用」：只改 category，别的一概不碰。
  // setPreferredSampleRate / setPreferredIOBufferDuration / overrideOutputAudioPort
  // 都会触发 IO 重配或路由切换，通话中调用一样会打断 Zego 的播放单元。
  if (!activate) {
    return;
  }
  [session setPreferredSampleRate:48000.0 error:nil];
  [session setPreferredIOBufferDuration:0.01 error:nil];
  [session setActive:YES error:&err];
  // 显式声明"不强制外放"：否则上一次通话切过的 Speaker 状态会被继承下来
  NSError *ovErr = nil;
  [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&ovErr];
  if (err) {
    rb_flog(@"音频会话设置告警: %@", err.localizedDescription);
  } else {
    rb_flog(@"音频会话已激活 category=PlayAndRecord mode=VoiceChat");
  }
}

// ---------------- 第三方通话（运营商来电 / 其他 VoIP）检测 ----------------

/// 统一出口：把通话事件推给 Dart（主队列，Dart 侧按 UI 线程处理）。
- (void)rb_emitCallEvent:(NSDictionary *)ev {
  FlutterMethodChannel *ch = _channel;
  if (!ch) return;
  NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:ev];
  m[@"at"] = @([[NSDate date] timeIntervalSince1970]);
  dispatch_async(dispatch_get_main_queue(), ^{
    [ch invokeMethod:@"callEvent" arguments:m];
  });
}

/// 会话中断：运营商来电、闹钟、Siri、其他 App 抢会话都会走到这里。
/// 通话中一旦 began，麦克风就已经被系统收走，我们这通事实上没法继续。
- (void)rb_onSessionInterrupt:(NSNotification *)note {
  NSDictionary *ui = note.userInfo;
  NSNumber *type = ui[AVAudioSessionInterruptionTypeKey];
  AVAudioSessionInterruptionType t = (AVAudioSessionInterruptionType)[type integerValue];
  BOOL began = (t == AVAudioSessionInterruptionTypeBegan);
  _lastInterruptBegan = began;
  if (began) {
    _interruptCount++;
    rb_flog(@"【第三方通话】音频会话被中断（第 %d 次）引擎=%d 运营商通话=%d 路由=[%@]",
            _interruptCount, (int)_running, (int)_carrierCallAnswered,
            [self routeDescription]);
  } else {
    NSNumber *opt = ui[AVAudioSessionInterruptionOptionKey];
    BOOL shouldResume =
        ((AVAudioSessionInterruptionOptions)[opt integerValue] &
         AVAudioSessionInterruptionOptionShouldResume) != 0;
    rb_flog(@"【第三方通话】音频会话中断结束 shouldResume=%d 引擎=%d", (int)shouldResume,
            (int)_running);
  }
  [self rb_emitCallEvent:@{
    @"kind" : began ? @"sessionInterrupted" : @"sessionResumed",
    @"interruptCount" : @(_interruptCount),
    @"engineRunning" : @(_running),
  }];
}

/// CXCallObserver：系统里所有真实（蜂窝）通话的状态，来电/接通/挂断各回调一次。
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
  if (call == nil) return;
  BOOL incoming = !call.isOutgoing;
  BOOL ended = call.hasEnded;
  BOOL answered = call.hasConnected && !ended;
  if (answered) _carrierCallAnswered = YES;
  NSString *kind = @"carrierEnded";
  if (!ended && incoming && !answered) {
    kind = @"carrierIncoming";
  } else if (answered) {
    kind = @"carrierAnswered";
  } else if (!ended && !incoming) {
    kind = @"carrierOutgoing";
  }
  if (ended) _carrierCallAnswered = NO;
  rb_flog(@"【第三方通话】运营商通话状态 %@ 来电=%d 接通=%d 结束=%d 引擎=%d",
          kind, (int)incoming, (int)answered, (int)ended, (int)_running);
  [self rb_emitCallEvent:@{
    @"kind" : kind,
    @"incoming" : @(incoming),
    @"answered" : @(answered),
    @"ended" : @(ended),
    @"engineRunning" : @(_running),
  }];
}

/// 路由变化（插拔耳机、连上蓝牙、拔掉线）：换设备等于换时钟域，
/// 旧缓冲里的数据已经不能用了，必须丢掉并对齐。
- (void)rb_onRouteChange:(NSNotification *)note {
  NSInteger reason = 0;
  id r = note.userInfo[AVAudioSessionRouteChangeReasonKey];
  if (r) reason = [r integerValue];
  NSString *route = [self routeDescription];
  AVAudioSession *ses = [AVAudioSession sharedInstance];
  BOOL bt = [route containsString:@"Bluetooth"];
  BOOL wired = [route containsString:@"Headset"] || [route containsString:@"Headphone"] ||
               [route containsString:@"LineOut"];
  rb_flog(@"路由变化 reason=%ld 新路由=[%@] 会话率=%.0f 蓝牙=%d 有线耳机=%d 引擎=%d",
          (long)reason, route, ses.sampleRate, (int)bt, (int)wired, (int)_running);
  // 只对"真的换了设备/换了 category"做清空。RouteConfigurationChange 这类
  // 高频通知如果也清，通话会出现周期性掉音。
  BOOL realChange = (reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable ||
                     reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable ||
                     reason == AVAudioSessionRouteChangeReasonCategoryChange);
  @synchronized(self) {
    if (_zRing && realChange) {
      _zRead = 0;
      _zCount = 0;
      _zPrevTail = 0.0f;
      _zWasUnderrun = YES;
      if (_mv2) {
        [_engLock lock];
        rb_meanvc2_reset_ring(_mv2);
        [_engLock unlock];
      }
    }
    // v33：蓝牙不再强拉 90ms。这里原来写死"至少要 90ms"，但没有任何真机数据支撑，
    // 而它跟 applyInlineDelayForRate 里的 4320 是两处独立的硬编码 —— 一处改了一处
    // 没改，就会出现"蓝牙进来先被抬到 90ms，再被路由重设回 90ms"的僵局。
    // 现在统一由基准 120ms 起步（v4.0.46），真抖再由断流自适应 +20ms 一档往上加。
    if (bt && _zDelay < RB_MEANVC2_BASE_DELAY) {
      _zDelay = RB_MEANVC2_BASE_DELAY;
    }
  }
  if (bt) {
    rb_flog(@"蓝牙通话耳机已接管：变声链路本身是 16k 模型，变声带宽不受影响；"
             "A 的声音会被降到 16k（像电话），端到端多 100~150ms，属正常");
  }
}

/// 会话采样率不是 48000 就重启一次会话换回来。
/// 采集链路（48k↔16k 重采样）是按 48k 写死的，跑在 44.1k 上
/// 音色会整体降 1.4 个半音，20ms 一帧也会变成 21.8ms。
/// 只在起引擎前调用（Zego 还没推流），不会打断正在进行的通话。
- (void)force48kIfNeeded {
  AVAudioSession *session = [AVAudioSession sharedInstance];
  double sr = session.sampleRate;
  if (sr > 47000.0 && sr < 49000.0) return;
  NSError *err = nil;
  rb_flog(@"会话采样率 %.0f 不是 48000，重启会话换回 48k", sr);
  [session setActive:NO
         withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
               error:&err];
  [session setPreferredSampleRate:48000.0 error:nil];
  [self applySessionCategory:YES];
  rb_flog(@"换频后会话采样率 %.0f", session.sampleRate);
}

- (NSString *)routeDescription {
  AVAudioSessionRouteDescription *rd = [AVAudioSession sharedInstance].currentRoute;
  NSMutableArray *outs = [NSMutableArray array];
  for (AVAudioSessionPortDescription *p in rd.outputs) {
    [outs addObject:[NSString stringWithFormat:@"%@(%@)", p.portType, p.portName]];
  }
  return [outs componentsJoinedByString:@","];
}

/// 会话看门狗。
/// 真机日志：接听时 audioplayers 停掉铃声后，它会把自己的音频会话关掉，
/// 整个 App 掉回默认的 SoloAmbient/扬声器/音量0.4——Zego 的播放和我们的
/// 耳返同时变成哑巴（拉流 Playing、首帧到了，就是没声）。
/// 所以每秒 Check 一次：category 只要不是 PlayAndRecord 就抢回来。
- (void)startSessionWatch {
  if (_sessionWatch) return;
  _sessionWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _engineQueue);
  if (!_sessionWatch) return;
  dispatch_source_set_timer(_sessionWatch,
                            dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                            1 * NSEC_PER_SEC,
                            200 * NSEC_PER_MSEC);
  __weak RbVoicePlugin *weakSelf = self;
  dispatch_source_set_event_handler(_sessionWatch, ^{
    [weakSelf checkSession];
  });
  dispatch_resume(_sessionWatch);
}

/// 只拆采集/播放引擎，保留已装载的 MeanVC2/RVC 模型（重建后 switchVoice 会直接复用）
- (void)teardownEngineKeepModel {
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (_selfPlayer) {
    @try {
      [_selfPlayer stop];
    } @catch (NSException *e) {
    }
    _selfPlayer = nil;
  }
  _sidPending = 0;
  _playFmt = nil;
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  // 这几块缓冲在 inline 模式下会被 Zego 音频线程里的回调直接读写，
  // 在这里 free 会和回调撞车（挂断瞬间偶发闪退的另一个来源），只复位容量。
  _cap = 0;
  _running = NO;
}

- (void)checkSession {
  if (!_running) return;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  BOOL ok = [session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord];
  if (!ok) {
    // 幂等修复：只 setCategory，不 setActive、不碰 IO 参数、不碰引擎。
    // 这样就算铃声/别的 App 每两秒把会话打下去一次，我们也能一直纠正回来，
    // 而不会像 v15 的 setActive 抢回那样把 Zego 的输出单元反复拆掉重建。
    // 日志做 3 秒节流，避免刷屏。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - _lastRepairAt >= 3.0) {
      _lastRepairAt = now;
      _sessionFixCount++;
      rb_flog(@"会话被外部改成 %@ mode=%@ 路由=%@ → 幂等改回 PlayAndRecord（第%d次，不动 IO）",
              session.category, session.mode, [self routeDescription], _sessionFixCount);
    }
    [self applySessionCategory:NO];
    // setCategory 会隐式清掉 output override（iOS 行为），免提开着就重新切回扬声器，
    // 否则用户点过免提后，看门狗一纠正 category 路由又掉回听筒。
    if (_speakerOn) {
      NSError *ovErr = nil;
      [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&ovErr];
      if (ovErr) rb_flog(@"看门狗恢复免提失败: %@", ovErr.localizedDescription);
    }
  } else if (_sessionFixCount > 0) {
    rb_flog(@"会话已恢复 PlayAndRecord（本轮纠正 %d 次）", _sessionFixCount);
    _sessionFixCount = 0;
  }
  // 引擎被停过：只尝试拉起，绝不重搭（重搭会重置 VPIO 和整条音频链路，
  // 通话中那一下等于把对方的声音再掐一遍 —— 真机 B 端 -10868 → 重搭的那一版
  // 右侧声浪整段 0.0）。
  if (_engine && !_engine.isRunning) {
    NSError *err = nil;
    _engineRestartFails++;
    @try {
      [_engine startAndReturnError:&err];
    } @catch (NSException *ex) {
      rb_flog(@"拉起引擎抛异常：%@", ex.reason);
      err = [NSError errorWithDomain:@"rb_voice" code:-1 userInfo:nil];
    }
    if (err) {
      rb_flog(@"引擎被停过（第%d次），拉起失败：%@（不重搭）", _engineRestartFails,
              err.localizedDescription);
    } else {
      rb_flog(@"引擎被停过（第%d次），已重新拉起", _engineRestartFails);
      _engineRestartFails = 0;
      if (_sidetoneOn && _selfPlayer) {
        @try { [_selfPlayer play]; } @catch (NSException *e) {}
      }
    }
  }
}

// ==================== v20：inline 模式（挂在 Zego 采集回调上） ====================
//
// 为什么不再自建 AVAudioEngine —— 三次真机数据指向同一件事：
//   v12  A 不起引擎          → A 的「右侧声浪」15.9/24.6，能收到对方；
//   v16  A、B 都起引擎        → 两边「右侧声浪」全程 0.0，全哑；
//   v19  B 接听 12 秒后起引擎 → B 的「右侧声浪」从 10.2 直接掉到 0.0 并再没回来。
// 结论：本机只要再开一套音频 IO，Zego 的播放管线就被拆掉。
//
// 现在的做法：Zego 自己采集（AEC/AGC/NS 照常），在它的
// onProcessCapturedAudioData 回调里把 PCM 换成变声后的数据，
// 整机只有 Zego 一套 IO，不存在抢。
//
// 回调在实时线程上，MeanVC2 一块要 22ms，不能在里面等，所以做一条延迟线：
// 回调只负责「塞进去 / 取出来」，推理在 _workQueue 上异步跑，_zDelay 抹平抖动。

// ---- 运行时拿 Zego 引擎（不 import 头文件、不链接符号）----
static id rb_zego_engine(void) {
  Class cls = NSClassFromString(@"ZegoExpressEngine");
  if (!cls) return nil;
  SEL sel = sel_registerName("sharedEngine");
  if (![cls respondsToSelector:sel]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
}

static id rb_zego_process_config(int sampleRate, int channel) {
  Class cls = NSClassFromString(@"ZegoCustomAudioProcessConfig");
  if (!cls) return nil;
  id obj = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("new"));
  if (!obj) return nil;
  @try {
    [obj setValue:@(sampleRate) forKey:@"sampleRate"];
    [obj setValue:@(channel) forKey:@"channel"];
    [obj setValue:@(0) forKey:@"samples"];
  } @catch (NSException *e) {
    rb_flog(@"inline：配置对象字段写不进去（%@），按默认值继续", e.reason);
  }
  return obj;
}

/// 把 self 挂成 Zego 的采集处理回调，并打开「采集前处理」
- (BOOL)rb_attachZegoInlineHandler {
  id engine = rb_zego_engine();
  if (!engine) {
    rb_flog(@"inline：拿不到 ZegoExpressEngine，挂不上回调");
    return NO;
  }
  SEL setH = sel_registerName("setCustomAudioProcessHandler:");
  if ([engine respondsToSelector:setH]) {
    ((void (*)(id, SEL, id))objc_msgSend)(engine, setH, self);
  }
  SEL en = sel_registerName("enableCustomAudioCaptureProcessing:config:");
  if (![engine respondsToSelector:en]) {
    rb_flog(@"inline：Zego 不支持 enableCustomAudioCaptureProcessing，挂不上回调");
    return NO;
  }
  id cfg = rb_zego_process_config(48000, 1);
  if (!cfg) {
    rb_flog(@"inline：拿不到 ZegoCustomAudioProcessConfig，挂不上回调");
    return NO;
  }
  @try {
    ((void (*)(id, SEL, BOOL, id))objc_msgSend)(engine, en, YES, cfg);
  } @catch (NSException *e) {
    rb_flog(@"inline：开采集处理抛异常 %@", e.reason);
    return NO;
  }
  return YES;
}

- (void)rb_detachZegoInlineHandler {
  id engine = rb_zego_engine();
  if (!engine) return;
  SEL en = sel_registerName("enableCustomAudioCaptureProcessing:config:");
  id cfg = rb_zego_process_config(48000, 1);
  if (cfg && [engine respondsToSelector:en]) {
    @try {
      ((void (*)(id, SEL, BOOL, id))objc_msgSend)(engine, en, NO, cfg);
    } @catch (NSException *e) {
      rb_flog(@"inline：关采集处理抛异常 %@", e.reason);
    }
  }
}

/// 当前输出是不是蓝牙（HFP/A2DP 都算）。蓝牙链路的抖动比有线大一个量级，
/// 而且 HFP 会把采样率压到 16k，延迟线要相应放宽。
- (BOOL)isBluetoothRoute {
  AVAudioSessionRouteDescription *rd = [AVAudioSession sharedInstance].currentRoute;
  NSArray<AVAudioSessionPortDescription *> *ports =
      [rd.outputs arrayByAddingObjectsFromArray:rd.inputs];
  for (AVAudioSessionPortDescription *p in ports) {
    if ([p.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [p.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [p.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
      return YES;
    }
  }
  return NO;
}

/// 按回调采样率/路由重设恒定延迟：
///   有线 48k  → 150ms（v4.0.48；实测 A12 单块 p99=28ms、最大 53ms、首块 208~221ms）
///   蓝牙 HFP  → 150ms（同样由基准起步，真抖再由断流自适应一档一档加）
/// v33：蓝牙那档从 90ms 降到 60ms。真机日志里蓝牙场景下并没有出现"必须垫 90ms
/// 才不断流"的证据，90ms 是拍脑袋给的；现在断流会自适应 +20ms 一档往上加，
/// 所以基准给低一档更合适——垫子不够它自己会长，垫多了没人替它收。
- (void)applyInlineDelayForRate:(int)sr bluetooth:(BOOL)bt {
  int delay = RB_MEANVC2_BASE_DELAY; // 150ms @48k（v4.0.48 起）；蓝牙同样靠自适应按需加长
  _zDelayBase = delay;
  @synchronized(self) {
    _zTrimPending = 0; // 换格式/路由时环形缓冲整体清空，未执行的回落一并作废
  }
  if (_zDelay != delay) {
    rb_flog(@"inline：延迟线 %d → %d 样本（%.0fms → %.0fms，蓝牙=%d）",
            _zDelay, delay, _zDelay / 48.0, delay / 48.0, bt ? 1 : 0);
    _zDelay = delay;
  }
}

- (BOOL)startInlineEngine {
  if (_running && _inline) {
    if (_shifter) rb_wsola_set_pitch(_shifter, (float)_pitch);
    rb_flog(@"inline：已在运行，复用 rate=%d 音调=%.1f（不重挂回调）", _sampleRate, _pitch);
    return YES;
  }
  if (_running) [self stopEngine];
  _inline = YES;
  _sampleRate = 48000; // inline 固定 48k；回调里若不一致会打日志并原样放过
  _sessionFixCount = 0;
  _engineRestartFails = 0;
  _lastRepairAt = 0;
  _loggedFirstBuf = NO;
  _zLoggedFirstOut = NO;
  _zPrimed = NO;
  _zCallbacks = 0;
  _zLastSampleRate = 0;
  _zLastChannel = 0;
  _zUnderrun = 0;
  _zNeedEngineReset = NO;
  _zLoggedMv2Fallback = NO;

  // 这些缓冲现在跨通话复用（stopEngine 不释放），所以只在第一次分配
  _cap = 4096;
  if (!_in16) _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_out16) _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_nsBuf) _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));
  if (!_zIn) _zIn = (float *)calloc(4096, sizeof(float));
  if (!_zOut) _zOut = (int16_t *)calloc(4096, sizeof(int16_t));
  if (!_zIn48) _zIn48 = (float *)calloc(16384, sizeof(float));
  if (!_zOut48) _zOut48 = (int16_t *)calloc(16384, sizeof(int16_t));
  _zResPhase = 0.0;
  _zOutGain = 1.0;
  _zOutGainSm = 1.0;
  _zInRmsSm = 0.0;
  _zGateSm = 1.0;
  _zLastGateLog = 0.0;
  _zPrevTail = 0.0f;
  _zWasUnderrun = NO;
  _zUnderrunEvents = 0;
  _zUnderrunSeen = 0;
  _agcGain = 1.0;
  _inSumSq = 0.0;
  _inN = 0;
  _outSumSq = 0.0;
  _outN = 0;
  _mv2LoggedBlocks = 0;
  _zCap = 48000; // 1 秒
  if (!_zRing) _zRing = (float *)calloc((size_t)_zCap, sizeof(float));
  _zRead = 0;
  _zCount = 0;
  // MeanVC2 120ms 预设内部按 120ms 块产出（约 160ms 一循环），
  // 外面再垫 40ms 预缓冲抹平抖动；真断流时自动 +20ms 一档并重新预缓冲。
  _zDelay = RB_MEANVC2_BASE_DELAY;
  _zDelayBase = RB_MEANVC2_BASE_DELAY;
  _zLastUnderrunAt = 0;
  _zLastRaiseAt = 0;
  _zTrimPending = 0;
  _zOverflowDrops = 0;
  _zFadeLen = 288;   // v4.0.48：默认 6ms 淡入
  _zMicroGaps = 0;
  _zPaceSleeps = 0;
  _zInSamples = 0;
  // v4.0.51：交叉淡化接缝 / 丢样 / 平滑 RTF / 分段耗时节奏，按通清零
  _zSpliceCross = 0;
  _zSpliceDropped = 0;
  _zSpliceHard = 0;
  _zRtfSm = 0.0;
  _zSecLastAt = 0;
  _zSeamFade = 1920;
  _zLastUnderrunWall = 0.0;
  // v4.0.55：DiT 常态降到 2 步（原来是 3 步，只在 RTF>0.85 或热档 ≥2 时才降）。
  // 离线实测（用户原声 8s、120ms 预设）：3 步 24.8s → 2 步 15.9s（-36% 算力），
  // 输出 log-mel 平均差 0.57dB、高频占比 -12%、底噪不变。用这点细节换热预算，
  // 换来 fair 下 RTF 从 1.05 压回 0.6 区间，从源头少触发降频与断流。
  _zDitSteps = 2;
  _zLowRtfSince = 0.0;
  _zVocCtx = 16; // v4.0.57：冷启动直接 16/8（24/12 实测不比它快，只会多切一次档）
  _zVocRight = 8;  // v4.0.57：与 16/8 起步档配套
  _zThermalTier = 0;
  _zNominalSince = 0.0;
  _zVocPendingCtx = 0;
  _zVocPendingRight = 0;
  _zVocPendingSince = 0.0;
  _zRtfHoldBlocks = 0;
  _zVocFreezeUntil = 0.0;
  _zReadFrac = 0.0;
  _zRateTrim = 0.0;
  _zRateTrimInteg = 0.0;
  _zRateTrimInserts = 0;
  _zRateTrimDrops = 0;
  _zProcCalls = 0;
  _zProcSamples = 0;
  _zCallBlocks = 0;
  // v4.0.43 新增：位置表收段/静音跳过/引擎自愈，按通清零
  _zSegmentResets = 0;
  _zSkipSilentChunks = 0;
  _zSilentRun = 0;
  _zNeedSegmentReset = NO;
  _zLastSegLogAt = 0;
  _mv2HealCount = 0;
  _zSkipActive = NO;
  _spkCheckAt = 0;          // v4.0.45：换声复查标记每通清零
  _spkCheckVoice = nil;
  _lastVoiceSwitchErr = nil;
  _teleLastAt = 0;
  _teleCallStart = CFAbsoluteTimeGetCurrent();
  _teleMsSum = 0;
  _teleBlocks = 0;
  if (!_in16 || !_out16 || !_nsBuf || !_zIn || !_zOut || !_zRing || !_zIn48 || !_zOut48) {
    rb_flog(@"inline：缓冲分配失败");
    _running = NO;
    return NO;
  }

  // 跨通话复用 WSOLA/降噪上下文，只 reset，不销毁重建：挂断瞬间 Zego 音频
  // 线程可能还在上一帧回调的尾巴上，销毁/重建会变成 use-after-free。
  if (_shifter) {
    rb_wsola_reset(_shifter);
    rb_wsola_set_pitch(_shifter, (float)_pitch);
  } else {
    _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
    if (!_shifter) {
      rb_flog(@"inline：WSOLA 创建失败");
      _running = NO;
      return NO;
    }
  }

  if (_ns) {
    rb_ns_reset(_ns);
  } else {
    _ns = rb_ns_create(_sampleRate);
  }
  if (_ns) {
    rb_ns_set_enabled(_ns, _nsOn ? 1 : 0);
    rb_ns_set_level(_ns, _nsLevel);
  }

  [self switchVoice:_voice];
  // 请求了明星音色但模型没装成功（文件缺失/损坏、未知音色、内存不足）时
  // 明确失败，别让 Dart 以为引擎已启动：否则既不会回退 Zego 系统麦，也没有提示。
  if (_voice.length > 0 && (!_mv2Ready || !_mv2)) {
    const char *err = _mv2 ? rb_meanvc2_last_error(_mv2) : "model unavailable";
    rb_flog(@"inline：MeanVC2 音色 %@ 装载失败（%s），拒绝启动并交回 Dart 回退原声",
            _voice, err && err[0] ? err : "-");
    _running = NO;
    return NO;
  }
  // 新一通从头开始：清掉上一通残留的积压样本与引擎流状态
  @synchronized(self) {
    _pendN = 0;
    _pendDropped = 0;
    _workMsTotal = 0;
    _workBlocks = 0;
  }
  [_engLock lock];
  if (_mv2) rb_meanvc2_reset(_mv2);
  [_engLock unlock];

  _running = YES;

  // 关键：会话看门狗原来只在 startEngine（AVAudioEngine 那条老链路）末尾启动，
  // 而 inline 模式根本不走 startEngine —— 等于现在 B 端唯一在用的这条链路
  // 全程没有"category 被改成 SoloAmbient 就抢回来"的保护。真机上接听时
  // audioplayers 停铃声把会话打回 SoloAmbient，就会出现"拉流 Playing、
  // 首帧已到、但一声不响"。这里把看门狗一起拉起来（函数内部幂等）。
  [self startSessionWatch];

  if (![self rb_attachZegoInlineHandler]) {
    rb_flog(@"inline：挂不上 Zego 采集回调（拿不到 ZegoExpressEngine / 配置对象）");
    _running = NO;
    return NO;
  }
  rb_flog(@"inline：已挂上 Zego 采集处理回调（48k 单声道，目标延迟 %.0fms）", _zDelay / 48.0);
  rb_log_footprint(@"inline 就绪");
  return YES;
}

// Zego 采集回调：进来的永远是 16bit PCM。这里把它换成变声后的数据。
// 注意：本回调在实时线程上，除了 memcpy 级别的活，别的都不要干。
- (void)onProcessCapturedAudioData:(unsigned char *)data
                        dataLength:(unsigned int)dataLength
                             param:(id)param
                         timestamp:(double)timestamp {
  if (!_inline || !_running || data == NULL || dataLength < 2) return;
  // 格式每帧都读：蓝牙耳机接通/断开、有线插拔都会在不重启通话的情况下
  // 把采样率从 48k 换成 16k（HFP），只读一次就会把 16k 的数据当 48k 解析，
  // 出来是倍速怪声。KVC 一次几十微秒，100Hz 调用完全吃得下。
  int sr = _zLastSampleRate;
  int ch = _zLastChannel;
  {
    int nsr = sr, nch = ch;
    // valueForKey 会把 int 装箱成 NSNumber（autorelease）。这个回调跑在 Zego 的
    // 音频线程上，那类线程不一定挂了 autorelease pool，每秒 100 次的小对象就会
    // 一直攒到通话结束——长通话里是几十 MB 的隐性增长。这里自带一个池。
    @autoreleasepool {
      @try {
        if (param) {
          id v = [param valueForKey:@"sampleRate"];
          if (v) nsr = [v intValue];
          id c = [param valueForKey:@"channel"];
          if (c) nch = [c intValue];
        }
      } @catch (NSException *e) {
      }
    }
    if (nch < 1) nch = 1;
    sr = nsr;
    ch = nch;
  }
  if (sr != _zLastSampleRate || ch != _zLastChannel) {
    BOOL first = (_zLastSampleRate == 0);
    _zLastSampleRate = sr;
    _zLastChannel = ch;
    _zResPhase = 0.0;
    @synchronized(self) {
      _zRead = 0;
      _zCount = 0;
      _zPrimed = NO;
      // 不在这里碰 _engLock：Zego 回调是实时线程，推理线程一持有 _engLock
      // 就是 100ms+，会把这次回调整个卡住。只立个标记，让推理线程在下一块
      // 之前复位重采样器和内部输出环（旧格式残留 ~80ms 数据不能放到新格式里）。
      _zNeedEngineReset = YES;
    }
    [self applyInlineDelayForRate:sr bluetooth:[self isBluetoothRoute]];
    if (first) {
      rb_flog(@"inline：Zego 回调 采样率=%d 声道=%d（之后按这个解析）", sr, ch);
    } else {
      rb_flog(@"inline：回调格式变化 采样率=%d 声道=%d（蓝牙/路由切换），已重置延迟线", sr, ch);
    }
  }
  int16_t *pcm = (int16_t *)data;
  int total = (int)(dataLength / sizeof(int16_t));
  int frames = (ch > 1) ? total / ch : total;
  if (frames <= 0) return;
  if (frames > 16384) return; // 一帧超过 340ms 不合理，直接放过，别越界

  if (_zCallbacks == 0) {
    rb_flog(@"inline：首帧 %d 帧（%.0fms）", frames, sr > 0 ? frames * 1000.0 / sr : 0.0);
  }
  _zCallbacks++;
  _zInSamples += frames;
  if (_zCallbacks % 300 == 0) {
    // 同上：格式化字符串也是 autorelease 对象，音频线程上一样要自带池
    @autoreleasepool {
      // v4.0.48：顺带报"真实输入速率"。回调 100 次/秒 × 480 帧 = 48000 才算对齐，
      // 高于 50000 就说明 Zego 给样本的速度快于 48k，环里多出来的只能靠丢样消化。
      double span = CFAbsoluteTimeGetCurrent() - _teleCallStart;
      double sps = span > 0.2 ? (double)_zInSamples / span : 0.0;
      rb_flog(@"inline 健康 回调=%d 次 采样率=%d 输入=%.0f样/秒(%+.1f%%) 断流=%d 次 微洞=%d 次 延迟=%.0fms 增益=%.2f",
              _zCallbacks, sr, sps, span > 0.2 ? (sps / 48000.0 - 1.0) * 100.0 : 0.0,
              _zUnderrunEvents, _zMicroGaps, _zDelay / 48.0, _zOutGainSm);
    }
  }
  // ---- 采样率对齐 ----
  // Zego 内部采集不保证 48k（可能按 16k 出回调），而整条变声链路是 48k。
  // 整数倍换算最省事也最准：16k 每个样本重复 3 次 → 48k，回程每 3 个取 1 个，
  // 等于原样还原，不会因为插值把语音磨糊。非整数倍（44100）走相位插值。
  const int kChunk = 960; // 20ms @48k
  const int cap48 = 16384;
  int n48 = 0;
  if (sr == 48000) {
    n48 = frames;
    if (n48 > cap48) return;
    for (int i = 0; i < n48; i++) _zIn48[i] = (float)pcm[i * ch] / 32768.0f;
  } else if (sr > 0 && 48000 % sr == 0) {
    int R = 48000 / sr;
    n48 = frames * R;
    if (n48 > cap48) return;
    for (int i = 0; i < frames; i++) {
      float v = (float)pcm[i * ch] / 32768.0f;
      for (int r = 0; r < R; r++) _zIn48[i * R + r] = v;
    }
  } else if (sr > 0) {
    // 非整数倍：相位累加 + 线性插值
    double step = (double)sr / 48000.0;
    n48 = (int)((frames - _zResPhase) / step) + 1;
    if (n48 <= 0 || n48 > cap48) return;
    for (int k = 0; k < n48; k++) {
      double pos = _zResPhase + k * step;
      int i0 = (int)pos;
      if (i0 >= frames) i0 = frames - 1; // pos 可能正好落在 frames 上，夹回来
      if (i0 < 0) i0 = 0;
      double fr = pos - i0;
      if (fr < 0) fr = 0;
      if (fr > 1) fr = 1;
      int i1 = i0 + 1 < frames ? i0 + 1 : frames - 1;
      float a = (float)pcm[i0 * ch] / 32768.0f;
      float b = (float)pcm[i1 * ch] / 32768.0f;
      _zIn48[k] = (float)(a + (b - a) * fr);
    }
    _zResPhase = _zResPhase + n48 * step - frames;
    if (_zResPhase < 0) _zResPhase = 0;
  } else {
    return;
  }

  // 自适应延迟：一旦发生断流（推理偶发慢于 26ms），把延迟线临时加长 20ms，
  // 最多加到 120ms。宁可略慢，也不要一块一块地断——断流是"电流声"的另一个来源。
  {
    double now = CFAbsoluteTimeGetCurrent();
    if (_zUnderrunEvents != _zUnderrunSeen) {
      _zUnderrunSeen = _zUnderrunEvents;
      _zLastUnderrunAt = now;
      // v4.0.46：加长限速，1 秒最多垫一档 20ms。
      // 旧逻辑一次欠载就垫 20ms，而真机上一秒欠载 4 次 → 4 秒内顶到 120ms、
      // 一分钟顶到 240ms 上限，之后就只能真丢样（日志里 溢丢 165120 样本）。
      // 现在基准已经是 120ms，欠载也只是补几个样本的小洞，没有理由还狂加。
      if (now - _zLastRaiseAt >= 1.0 && _zDelay < RB_MEANVC2_MAX_DELAY) {
        _zLastRaiseAt = now;
        @synchronized(self) {
          _zDelay += 960;
          _zTrimPending = 0; // 又要垫宽，作废还没执行的回落
        }
        rb_flog(@"inline：检测到断流(第%d次)，延迟线放宽到 %.0fms", _zUnderrunEvents,
                _zDelay / 48.0);
      }
    } else if (_zLoggedFirstOut && _zDelay >= _zDelayBase + 960 &&
               now - _zLastUnderrunAt > 15.0) {
      // 连续 15 秒没断流：说明抖动已经过去了，把多垫的延迟一档一档收回来，
      // 否则一次预热导致的加长会整通跟着走，用户感知就是"一直在拖"。
      // v33：门槛从 base+1920（要垫两级才收）改成 base+960（垫一级就收）。
      // 原来垫了一级 20ms 的，永远达不到 base+40ms 的回落线，这一趟电话就白多 20ms，
      // 而且断流只要零散来几次，延迟只会一路往上爬、从不回头 —— 这就是
      // "越打越慢"的根因。
      // v4.0.40/5.0.2：原来只改 _zDelay 变量，出声后取数逻辑只要"环里够 n 个"就拿，
      // 已垫高的 buffer 不会被排空，实际延迟并不会降。这里同时登记要真实丢掉的样本数，
      // 由 popInlineOutput 在安全时从环头丢弃并做淡入，延迟才真的回到基准 120ms。
      int pendingAfter = 0;
      @synchronized(self) {
        int minDelay = (_zDelayBase > 0 ? _zDelayBase : RB_MEANVC2_BASE_DELAY);
        int newDelay = _zDelay - 960;
        if (newDelay < minDelay) newDelay = minDelay;
        int diff = _zDelay - newDelay;
        _zDelay = newDelay;
        if (diff > 0) _zTrimPending += diff;
        pendingAfter = _zTrimPending;
      }
      _zLastUnderrunAt = now;
      rb_flog(@"inline：15 秒无断流，延迟线收回到 %.0fms（待丢弃 %d 样本）",
              _zDelay / 48.0, pendingAfter);
    }
  }

  // 处理：48k 分块喂进去，再从延迟线取出 48k 结果
  int produced = 0;
  for (int off = 0; off < n48; off += kChunk) {
    int take = n48 - off;
    if (take > kChunk) take = kChunk;
    [self handleFloats:_zIn48 + off frames:take];
    [self popInlineOutput:_zOut48 + off count:take];
    produced = off + take;
  }
  (void)produced;

  // 回程：48k → 回调采样率
  if (sr == 48000) {
    // 直接从 _zOut48 写回：原来先拷进 _zOut(4096)，Zego 一旦给>4096 帧就是堆越界写
    for (int i = 0; i < frames; i++) {
      int16_t v = _zOut48[i];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  } else if (48000 % sr == 0) {
    int R = 48000 / sr;
    for (int i = 0; i < frames; i++) {
      int16_t v = _zOut48[i * R];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  } else {
    // 非整数倍回程：同样按相位取最近点
    double step = (double)sr / 48000.0;
    int max48 = produced > 0 ? produced : 0;
    for (int i = 0; i < frames; i++) {
      int k = (int)(i / step);
      if (k >= max48) k = max48 > 0 ? max48 - 1 : 0;
      int16_t v = _zOut48[k];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  }
}

- (void)pushInlinePassthrough:(const float *)src count:(int)n {
  if (!_zRing || !src || n <= 0) return;
  if (n > _zCap) {
    src += (n - _zCap);
    n = _zCap;
  }
  @synchronized(self) {
    if (!_running) return;
    if (_zCount + n > _zCap) {
      int drop = _zCount + n - _zCap;
      if (drop > _zCount) drop = _zCount;
      _zRead = (_zRead + drop) % _zCap;
      _zCount -= drop;
      _zUnderrun += drop;
      _zWasUnderrun = YES;
    }
    int w = (_zRead + _zCount) % _zCap;
    for (int i = 0; i < n; i++) {
      _zRing[w] = src[i];
      w++;
      if (w >= _zCap) w = 0;
    }
    _zCount += n;
  }
}

- (void)pushInlineOutput:(const float *)src count:(int)n {
  if (!_zRing || !src || n <= 0) return;
  if (n > _zCap) {
    src += (n - _zCap);
    n = _zCap;
  }
  // 输出电平归一：MeanVC2 出来的电平天生偏低（真机实测 -33~-43 dBFS，
  // 比输入还低 10 dB 以上），直接推给 Zego，SDK 的 AGC 会一路追着往上拉，
  // 对方听到的就是"忽大忽小 + 发闷"。这里按块算 RMS，慢速往 -18 dBFS 靠。
  if (_zOutGain <= 0.0) _zOutGain = 1.0;
  double rms = 0.0;
  for (int i = 0; i < n; i++) rms += (double)src[i] * (double)src[i];
  rms = sqrt(rms / (double)n);
  // 只在真的有人声时往上调增益：静音块（低于 -50dBFS）不调，改为逐块往 1.0 回收，
// 否则会把 MeanVC2 的残余底噪一路放大，听起来就是持续的"沙沙电流声"（v32 修正）。
  if (rms > 0.005) {
    double want = 0.125 / rms; // 目标 RMS 0.125 ≈ -18 dBFS
    // v4.0.51：引擎跑不动（RTF>1.05）时把增益上限压到 1.6。真机日志里崩溃期
    // 增益被推到 2.2~2.7，模型残余底噪和拼接痕迹一起被放大，咔咔更明显。
    // v4.0.54：常态上限 3.5 → 2.2。XR 真机 11 分钟通里输出增益有 43% 的时间超过
    // 2 倍（最大 3.48），把 MeanVC2 的残余底噪一起抬起来，听感就是持续的"沙沙"；
    // 同时把"算作人声"的门从 -50dBFS 抬到 -46dBFS，弱语音块不再被 2~3 倍拉起来。
    double cap = (_zRtfSm > 1.05) ? 1.6 : 2.2;
    if (want > cap) want = cap;
    if (want < 0.6) want = 0.6;
    _zOutGain = _zOutGain * 0.8 + want * 0.2;
    if (_zOutGain > cap) _zOutGain = cap;
    if (_zOutGain < 0.6) _zOutGain = 0.6;
    // v4.0.52：刚断流过的 2 秒里，输出增益先压回 1.0。断流接缝 + 模型残余底噪一旦被
    // 1.6~3.5 倍放大，就是"咔"和"沙"同时来；先保干净，稳定 2 秒后再慢慢放开。
    if (_zLastUnderrunWall > 0.0 &&
        (CFAbsoluteTimeGetCurrent() - _zLastUnderrunWall) < 2.0) {
      // v4.0.59：原来是"一断流就把增益瞬间钳回 1.0"。XR 日志里增益常态顶到
      // 1.96（+5.8dB），断流 57 次就是 57 个 -5.8dB 的台阶——台阶本身就是"咔"。
      // 现在改成每块落 0.02（约 1 秒落到 1.0），声音平滑收回而不是突然变小。
      if (_zOutGain > 1.0) {
        _zOutGain -= 0.02;
        if (_zOutGain < 1.0) _zOutGain = 1.0;
      }
      if (_zOutGainSm > 1.0) _zOutGainSm += (1.0 - _zOutGainSm) * 0.004;
    }

    static int sGainLog = 0;
    if (++sGainLog % 512 == 0) {
      rb_flog(@"inline 输出归一 块RMS=%.1f dBFS 目标增益=%.2f（%.1f dB）",
              20.0 * log10(rms > 1e-7 ? rms : 1e-7), _zOutGain,
              20.0 * log10(_zOutGain));
    }
  } else {
    // v32：静音块不能"保持原增益"。上一句攒到 3.5 倍（+11dB）就永远挂着，
    // 模型的残余底噪被这 11dB 一直放大 —— 真机日志里采集 -58 dBFS、上行声浪
    // 却有 43.7，就是这么来的。这里每块回收 10%，向 1.0 靠。
    _zOutGain = _zOutGain * 0.9 + 1.0 * 0.1;
  }

  // v32：输入能量门。人没说话时直接把 MeanVC2 的输出压到 0：
  // MeanVC2 是 any-to-one 生成模型，静音喂进去也会"编"出一段似人声的东西，
  // 对方听到的就是变声器自己在喘气。
  // v4.0.3 fix：门作用在"引擎输出"上，而 MeanVC2 输入→输出有 ~210ms 算法
  // 延迟；原来 3.5ms 开 / 14ms 关是按 LLVC 低延迟设的，会在人闭嘴后 14ms
  // 就把 210ms 前还在路上的词尾整个切掉（吞字/句尾断崖）。改为开门快、关门
  // 慢（~52ms / ~174ms），配合输入 RMS 自身的 ~100ms 释放，尾音能完整通过。
  double gateTarget;
  // v4.0.20 fix：原 kSil=0.0022 / kOpen=0.0075 关门点偏高，话尾能量一落到
  // -42dBFS 就开始收，配合 RMS 只 ~100ms 的释放，每句话最后 100~200ms 被压掉，
  // 就是「话尾音量变小」。阈值整体下移 + 关门更慢，让尾音完整通过。
  const double kSil = 0.0012;  // ≈ -58 dBFS：确定没人在说话（更严格，不易误关）
  const double kOpen = 0.0050; // ≈ -46 dBFS：轻声说话也算（原 -42 偏高）
  if (_zInRmsSm <= kSil) {
    gateTarget = 0.0;
  } else if (_zInRmsSm >= kOpen) {
    gateTarget = 1.0;
  } else {
    gateTarget = (_zInRmsSm - kSil) / (kOpen - kSil);
  }
  if (_zGateSm < 0.0 || _zGateSm > 1.0) _zGateSm = gateTarget;

  @synchronized(self) {
    if (!_running) return;
    if (_zCount + n > _zCap) {
      int drop = _zCount + n - _zCap;
      if (drop > _zCount) drop = _zCount;
      _zRead = (_zRead + drop) % _zCap;
      _zCount -= drop;
      _zUnderrun += drop;
      // 丢掉最旧数据 = 接缝处一定爆音，让下次取数做一次淡入
      _zWasUnderrun = YES;
    }
    int w = (_zRead + _zCount) % _zCap;
    // 逐样本一阶平滑（时间常数约 25ms）。原来是"每个块直接换一个增益"，
    // 块长 100ms、增益能跳 5 倍，听感就是"滋啦滋啦"的电流声/抽气声。
    for (int i = 0; i < n; i++) {
      _zOutGainSm += (_zOutGain - _zOutGainSm) * 0.0008;
      // 开门 ~52ms（0.0004@48k）、关门 ~260ms（0.00008@48k）：
      // 与 MeanVC2 ~210ms 的流式延迟匹配，不削句尾，同时静音时不漏生成底噪。
      double coef = (gateTarget > _zGateSm) ? 0.0004 : 0.00008;
      _zGateSm += (gateTarget - _zGateSm) * coef;
      double g = _zOutGainSm * _zGateSm;
      double v = (double)src[i] * g;
      // v32：这里是硬限幅（|v|>0.98 直接拍平），真机日志里出现过"上行声浪 88.3"
      // —— 归一增益把峰顶推到接近满刻度，硬拍平的方波边沿听在 A 端就是持续的
      // 破音/电流。改成 0.7 起拐、0.98 封顶的三次软膝限幅，代价是每次乘法。
      double a = (v < 0) ? -v : v;
      if (a > 0.7) {
        double t = (a - 0.7) / 0.30;
        if (t > 1.0) t = 1.0;
        double comp = 0.7 + 0.28 * (1.5 * t - 0.5 * t * t * t);
        v = (v < 0) ? -comp : comp;
      }
      _zRing[w] = (float)v;
      if (++w == _zCap) w = 0;
    }
    _zCount += n;
  }
}

/// 恒延迟取数：缓冲不够 _zDelay 就先出静音，绝不把时间轴拉歪。
- (int)popInlineOutput:(int16_t *)dst count:(int)n {
  int got = 0;
  @synchronized(self) {
    // v4.0.13：只有「启动/断流后重新预缓冲」阶段要求攒够 _zDelay+n；
    // 一旦开始出声，只要环里还有 n 个样本就直接取，允许消耗垫子吸收抖动。
    // 旧逻辑每次都要求 _zCount >= _zDelay+n，缓冲永远降不到垫子以下，
    // 推理稍有停顿就连着报断流，延迟线 80ms 一跳，80ms 内被顶到 240ms。
    int need = _zPrimed ? n : (_zDelay + n);
    // v4.0.54：环水位跟随（时钟跟随）。4.0.53 真机日志里延迟线目标 180ms，而环实际
    // 只有 0~50ms，且一旦被打空就再也回不来（生产端只按实时速率供料 = 采集 47753 样/秒，
    // 消费端 1:1 取 48000/秒，每秒净丢 247 个样本），于是每见底一次就断一次。
    // 现在按水位误差连续微调取数速率（PI 控制）：
    //   水位低于目标 → 取数放慢，最多 -2%（等效补样，环涨回来）
    //   水位高于目标 → 取数加快，最多 +0.4%（把多出来的垫子削掉，延迟不往上爬）
    // 用带小数相位的线性插值实现（等同连续变速重采样），稳态只有 -0.5% 量级，
    // 听不出移调，也不会产生丢样接缝。
    if (_zPrimed && _zDelay > 0) {
      double err = (double)(_zDelay - _zCount) / (double)_zDelay; // >0：水位偏低
      // 比例 + 积分：只用比例会留下稳态误差（采集时钟天生比 48k 慢 0.5%，
      // 稳态时水位永远差 40% 回不到目标，4.0.53 实测就是常年 0~50ms）；
      // 积分项负责把这个 0.5% 学出来，让水位真正停在延迟线附近（模型仿真：86ms → 143ms）。
      // v4.0.57：下限 -2% → -4%。真机热态 RTF 会摸到 1.0，此时每秒净亏 0~5% 的样本，
      // -2% 的调速追不回来，环被抽干后只能靠"丢整帧"补，那才是听得到的咔。
      // 放宽到 -4% 让调速先消化掉缺口（约 68 音分，短时））。没敢放到 -6%：
      // -6% 等于降一个小二度，音色会明显下沉，宁可多丢一点点。
      _zRateTrimInteg += err * 0.00005;
      if (_zRateTrimInteg > 0.004) _zRateTrimInteg = 0.004;
      if (_zRateTrimInteg < -0.04) _zRateTrimInteg = -0.04;
      double trim = -(err * 0.012 + _zRateTrimInteg); // 水位低 → 取数放慢（step<1，环长回来）
      if (trim < -0.04) trim = -0.04;
      if (trim > 0.004) trim = 0.004;
      _zRateTrim += (trim - _zRateTrim) * 0.02; // 慢跟随，避免水位抖动变成音高抖动
      if (_zRateTrim > 0.004) _zRateTrim = 0.004;
      if (_zRateTrim < -0.04) _zRateTrim = -0.04;
    } else {
      _zRateTrim = 0.0;
      _zRateTrimInteg = 0.0;
      _zReadFrac = 0.0;
    }
    double step = 1.0 + _zRateTrim;
    double span = (double)n * step + _zReadFrac;
    int adv = (int)span;
    if (adv < 1) adv = 1;
    double nextFrac = span - (double)adv;
    if (nextFrac < 0.0) nextFrac = 0.0;
    if (_zPrimed) need = adv + 4; // 插值要看到下一个样本
    if (_zRing && _zCount >= need) {
      // 延迟线回落：v4.0.48 起不再靠"从环头丢样"完成——延迟线变短后，环水位就高于
      // 新目标，生产端节流会自动停手，消费端把多出来的垫子自然抽干，时间轴一根样本
      // 都不用丢。这里只把待丢弃计数清零，避免它攒着以后突然丢一刀。
      if (_zTrimPending > 0) _zTrimPending = 0;
      // v4.0.48：正常状态下环水位由生产端节流控制在「延迟线 ±10ms」，这里不该再有机会
      // 触发。只有真事故（积压超过延迟线 + 400ms：蓝牙切换、系统抢占让推理停了一拍、
      // 换音色重建等）才允许丢样兜底，并且接缝用 10ms 长淡入，而不是原来的 6ms。
      if (_zPrimed && _zCount >= _zDelay + RB_EMERGENCY_BACKLOG) {
        int drop = _zCount - (_zDelay + n);
        // 一次最多丢 200ms，分多次慢慢消化，别一口气砍掉一大段
        if (drop > 9600) drop = 9600;
        // 按整帧对齐：丢掉的必须是完整的 20ms 帧，接缝才落在帧边界上
        drop = (drop / 960) * 960;
        if (drop > 0) {
          _zRead = (_zRead + drop) % _zCap;
          _zCount -= drop;
          _zOverflowDrops += drop;
          _zWasUnderrun = YES;
          _zFadeLen = 480; // 10ms 长淡化，事故接缝也听不出"咔"
          _zLastUnderrunWall = CFAbsoluteTimeGetCurrent();
        }
      }
      // 分数相位线性插值取数：一次推进 adv 个真实样本、输出 n 个样本。
      // adv == n 时退化成原来的 1:1 直取（step=1 且小数相位为 0）。
      int r = _zRead;
      if (adv == n && _zReadFrac == 0.0) {
        for (int i = 0; i < n; i++) {
          float v = _zRing[r];
          if (++r == _zCap) r = 0;
          if (v > 0.999f) v = 0.999f;
          if (v < -0.999f) v = -0.999f;
          dst[i] = (int16_t)(v * 32767.0f);
        }
      } else {
        double pos = 0.0;
        double inc = (double)adv / (double)n;
        int base = r;
        for (int i = 0; i < n; i++) {
          int idx = (int)pos;
          double fr = pos - (double)idx;
          if (idx >= adv) idx = adv - 1;
          if (fr < 0.0) fr = 0.0;
          if (fr > 1.0) fr = 1.0;
          int i0 = base + idx;
          int i1 = i0 + 1;
          if (i0 >= _zCap) i0 -= _zCap;
          if (i1 >= _zCap) i1 -= _zCap;
          double a = (double)_zRing[i0];
          double b = (double)_zRing[i1];
          double v = a + (b - a) * fr;
          if (v > 0.999) v = 0.999;
          if (v < -0.999) v = -0.999;
          dst[i] = (int16_t)(v * 32767.0);
          pos += inc;
        }
        if (_zRateTrim < 0.0) {
          _zRateTrimInserts += (n - adv);
        } else if (adv > n) {
          _zRateTrimDrops += (adv - n);
        }
      }
      r = _zRead + adv;
      if (r >= _zCap) r -= _zCap;
      if (r >= _zCap) r -= _zCap;
      _zReadFrac = nextFrac;
      _zRead = r;
      _zCount -= adv;
      got = n;
      // 从断流里恢复：按 _zFadeLen 从上一个样本淡入（常态 6ms），避免波形硬接的"咔哒"。
      if (_zWasUnderrun) {
        _zWasUnderrun = NO;
        // v4.0.52：6ms 线性 → 40ms 升余弦（等功率）。线性在淡入中段斜率最大，
        // 听感就是"噗"的一声；升余弦从 0 起步、到 1 落地，能量连续，40ms 内
        // 完全贴进语音，断流接缝听不出来。
        if (_zSeamFade < 96) _zSeamFade = 1920; // 防御：未走过 reset 时不至于不分淡
        int fade = n < _zSeamFade ? n : _zSeamFade;
        for (int i = 0; i < fade; i++) {
          float x = (float)(i + 1) / (float)fade;
          float a = 0.5f - 0.5f * cosf((float)3.14159265358979f * x);
          float v = _zPrevTail * (1.0f - a) + (float)dst[i] * a;
          if (v > 0.999f) v = 0.999f;
          if (v < -0.999f) v = -0.999f;
          dst[i] = (int16_t)(v * 32767.0f);
        }
        _zFadeLen = 288; // 复位常态
      }
      _zPrevTail = (float)dst[n - 1] / 32767.0f;
      _zPrimed = YES;
      if (!_zLoggedFirstOut) {
        _zLoggedFirstOut = YES;
        rb_flog(@"inline：开始出变声后的声音（恒定延迟 %.0fms）", _zDelay / 48.0);
      }
    } else if (_zPrimed && _zRing) {
      // v4.0.46：出声期间"只欠一部分"不再整块清零重攒。
      // 旧行为：只要环里不够 n 个样本，就 _zPrimed=NO 并把整块按尾部衰减补零（20ms 全空），
      // 之后还要重新攒够 _zDelay+n 才肯出声 —— 一次欠载 = 40ms 以上的空洞 + 一次淡入，
      // 真机上一秒发生四次，这就是"杂音很多、根本听不清"的主因；而且每次重攒都会把
      // 环顶高，触发后面的"积压排空"丢样（日志里 溢丢 165120 样本就是这么来的）。
      // 新行为：环里有多少先播多少，缺的那几个样本用上一个样本线性淡出补上，
      // 时间轴不倒退、_zPrimed 保持 YES；下一块到货后走 6ms 淡入接回，接缝听不出来。
      int avail = _zCount;
      if (avail > n) avail = n; // 理论上不会发生（够 n 个已走上一条分支），防御一下别越界写 dst
      int r = _zRead;
      for (int i = 0; i < avail; i++) {
        float v = _zRing[r];
        if (++r == _zCap) r = 0;
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        dst[i] = (int16_t)(v * 32767.0f);
      }
      _zRead = r;
      _zCount = 0;
      _zReadFrac = 0.0; // v4.0.54：环被抽空，小数相位无意义，归零重来
      int rest = n - avail;
      if (rest < 0) rest = 0;
      float tail = (avail > 0) ? ((float)dst[avail - 1] / 32767.0f) : _zPrevTail;
      if (rest > 0) {
        if (avail == 0) {
          // v4.0.48：环里一个样本都没有 = 真欠载（推理停摆/系统抢占）。这算事件，
          // 并且会把延迟线自适应加长——这是"垫子确实不够"的信号，必须保留。
          for (int i = 0; i < rest; i++) {
            float a = 1.0f - (float)(i + 1) / (float)rest;
            dst[avail + i] = (int16_t)(tail * a * 32767.0f);
          }
          _zUnderrun += rest;
          _zUnderrunEvents++;
          _zFadeLen = 288;
          _zLastUnderrunWall = CFAbsoluteTimeGetCurrent();
        } else {
          // v4.0.48：只差几个样本的小洞，旧版也记一次"断流事件"并做 6ms 淡入，
          // 一秒二十次，听感就是一串小咔。改成毫秒级微淡化、不记断流事件。
          // v4.0.51：洞小于 4ms(192 样本) 用 2ms 微淡化就够；更大的洞配 6ms，
          // 而且淡入长度跟着洞走（原来是洞多大都用 2ms，大洞淡不干净，小洞又淡过头）。
          int f = (rest < 192) ? (rest < 96 ? rest : 96) : 288;
          if (f > rest) f = rest;
          for (int i = 0; i < f; i++) {
            float a = 1.0f - (float)(i + 1) / (float)f;
            dst[avail + i] = (int16_t)(tail * a * 32767.0f);
          }
          for (int i = f; i < rest; i++) dst[avail + i] = 0;
          _zMicroGaps++;
          _zFadeLen = f;
        }
        _zWasUnderrun = YES;
      }
      _zPrevTail = 0.0f;
      got = n;
    } else {
      _zUnderrun += n;
      // 起通话头几十毫秒还没攒够预缓冲（_zPrimed=NO），是设计内预热，不计断流事件。
      _zWasUnderrun = YES;
    }
  }
  if (got == 0) {
    // 断流：不直接塞零（零和上一块的尾部接不上，每断一次就是一声"啪"），
    // 改成从上一个样本线性衰减到 0。
    float tail = _zPrevTail;
    for (int i = 0; i < n; i++) {
      float a = 1.0f - (float)(i + 1) / (float)n;
      dst[i] = (int16_t)(tail * a * 32767.0f);
    }
    _zPrevTail = 0.0f;
  }
  return got;
}

- (BOOL)startEngine {
  return [self startEngineWithSessionSetup:YES];
}

- (BOOL)startEngineWithSessionSetup:(BOOL)doSessionSetup {
  if (_running && _engine) {
    // 预热已经起好引擎：这里只做音调同步，不能再 setActive —— Zego 此刻正在
    // 为自己那套 IO 激活会话，两边同时 setActive 会互相等，主线程被看门狗打死就是闪退。
    if (_shifter) {
      rb_wsola_set_pitch(_shifter, (float)_pitch);
    }
    rb_flog(@"引擎已在运行，复用 rate=%d，音调同步为 %.1f 半音（不重复激活会话）",
            _sampleRate, _pitch);
    return YES;
  }
  if (_running) return YES;

  _sessionFixCount = 0;
  _engineRestartFails = 0;
  _lastRepairAt = 0;
  rb_flog(@"startEngine 开始（麦克风权限=%d，0=未决 1=拒绝 2=允许）",
          rb_perm_int());
  rb_log_footprint(@"起引擎前");
  NSError *err = nil;
  if (doSessionSetup) {
    // 只有第一次起引擎（接听前）才动会话。通话中重启引擎一律不碰会话，
    // 否则 setActive/setCategory 会把 Zego 正在用的输出单元拆掉重建，
    // 表现就是对方的声音一声都没有。
    [self applySessionCategory:YES];
  }

  _engine = [[AVAudioEngine alloc] init];
  if (!_engine) return NO;

  AVAudioInputNode *input = [_engine inputNode];

  // 系统级 VPIO：自带 AEC/AGC/NS。
  // 切到 Zego 自定义采集后，Zego 的 3A 不再作用于此链路，必须在这里补上。
  if (@available(iOS 13.0, *)) {
    if (!_vpioWanted) {
      // VoiceProcessingIO 会独占 I/O 单元。真机 09:31 的日志：拉流 Playing、
      // 路由 Receiver、系统音量 1.00，却一声都听不到——Zego 自己的播放被 VPIO
      // 掐掉了。先关掉换回正常通话，回声后面单独治。
      rb_flog(@"VPIO 已按开关关闭：裸采集（AEC 交给 Zego 侧）");
    } else {
      NSError *vpErr = nil;
      rb_flog(@"开始启用 VPIO");
      if ([input setVoiceProcessingEnabled:YES error:&vpErr]) {
        // AGC 必须留开：关掉之后 VPIO 不再把话筒抬到可用电平，采集只剩底噪级，
        // 对面听着像"没声音"，这点电平进 MeanVC2 又会被硬放大成电音。
        if ([input respondsToSelector:@selector(setVoiceProcessingAGCEnabled:)]) {
          [input setVoiceProcessingAGCEnabled:YES];
          rb_flog(@"VPIO 已启用（AEC + 系统 AGC 开）");
        } else {
          rb_flog(@"VPIO 已启用（系统 AEC/AGC/NS 默认）");
        }
      } else if (vpErr) {
        rb_flog(@"VPIO 启用失败: %@", vpErr.localizedDescription);
      } else {
        rb_flog(@"VPIO 启用失败（无错误信息）");
      }
    }
  }

  AVAudioFormat *fmt = [input inputFormatForBus:0];
  if (!fmt || fmt.channelCount == 0 || fmt.sampleRate <= 0) {
    _engine = nil;
    return NO;
  }

  if (_shifter) {
    rb_wsola_destroy(_shifter);
  }
  _sampleRate = (int)fmt.sampleRate;

  // 采样率不是 48000 时不再重建引擎（重建会重置 VPIO 和整个音频链路，
  // 通话中那一下直接让对方的声音消失）。改成：这一通不加载 MeanVC2，
  // 用 WSOLA 顶着；WSOLA 本身是按实际采样率建的，不会走音。
  if (_sampleRate != 48000) {
    rb_flog(@"采集格式 %d Hz 不是 48000：这一通不加载 MeanVC2（避免走音），走 WSOLA", _sampleRate);
  }

  _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
  if (!_shifter) {
    _engine = nil;
    return NO;
  }

  [self switchVoice:_voice];

  // 降噪：放在 WSOLA / RVC 之前，先把底噪压掉，升调后就不会连底噪一起放大
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  _ns = rb_ns_create(_sampleRate);
  if (_ns) {
    rb_ns_set_enabled(_ns, _nsOn ? 1 : 0);
    rb_ns_set_level(_ns, _nsLevel);
  }

  _cap = 4096;
  if (!_in16) _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_out16) _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_nsBuf) _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));

  // 耳返通道：把变声后的 PCM 从本机扬声器/听筒放出来。
  // 单独挂一个 player node 进 mainMixer，和采集共用同一个 engine，
  // 不额外占用一套 I/O。
  if (!_playFmt) {
    _playFmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:fmt.sampleRate
                                                             channels:1];
  }
  if (!_playFmt) {
    _engine = nil;
    return NO;
  }
  // 起引擎时一律只建「纯采集」图，绝不挂 player。
  // 一旦挂上，AVAudioEngine 就从纯采集变成全双工，会和 Zego 的远端播放抢同一套
  // 音频 IO（v16 真机：客户端起引擎 → 右侧声浪恒 0.0，双方全哑）。
  // 耳返只在用户真的打开时由 setSidetone 动态 attach（见下）。
  // 注意：这里不看 _sidetoneOn —— 它可能是上一通遗留的 YES，照着建就又变全双工了。

  __weak RbVoicePlugin *weakSelf = self;
  [input installTapOnBus:0
               bufferSize:480
                   format:fmt
                    block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    @autoreleasepool {
      RbVoicePlugin *strong = weakSelf;
      if (!strong || !strong->_running) return;
      [strong handleBuffer:buffer];
    }
  }];

  [_engine prepare];
  _running = YES;
  [_engine startAndReturnError:&err];
  if (err) {
    rb_flog(@"引擎启动失败: %@", err.localizedDescription);
    [input removeTapOnBus:0];
    _engine = nil;
    _running = NO;
    if (_shifter) {
      rb_wsola_destroy(_shifter);
      _shifter = NULL;
    }
    return NO;
  }
  rb_flog(@"引擎启动完成 rate=%d 耳返=%@ 输出=%d（0=仅采集，不占输出通道）",
          _sampleRate, _sidetoneOn ? @"待打开" : @"关", _selfPlayer ? 1 : 0);
  [self startSessionWatch];
  rb_log_footprint(@"起引擎后");
  return YES;
}

// ---------------- MeanVC2 输入电平归一 ----------------

/// MeanVC2 是 any-to-one，训练语料电平是固定的，喂进去的电平偏了音色就崩：
/// 低电平会被模型硬放大成电音，高电平又被输出限幅压扁。系统 AGC 的落点
/// 各机型各家环境都不一样，这里在进模型前再拉一次，目标 -20 dBFS。
/// 慢速平滑（每块 5%，约 2 秒收敛），不会出抽吸感。
- (void)normalizeForMeanvc2:(const float *)in count:(int)n out:(float *)dst {
  double sq = 0.0;
  float pk = 0.0f;
  for (int i = 0; i < n; i++) {
    // v4.0.43：进模型前把 NaN/Inf/超幅值清掉。Zego 上一级偶发坏帧直接喂进
    // ORT，轻则一段静音，重则在 Add/MatMul 上抛错把整通打成原声。
    float v = in[i];
    if (!isfinite(v)) v = 0.0f;
    if (v > 4.0f) v = 4.0f;
    else if (v < -4.0f) v = -4.0f;
    sq += (double)v * (double)v;
    float av = fabsf(v);
    if (av > pk) pk = av;
  }
  double rms = (n > 0) ? sqrt(sq / (double)n) : 0.0;
  // v32：门控用的"人到底有没有在说话"，必须取乘输入增益之前的原始电平。
  // 取完输入增益后的值会被 _agcGain 抬到 -20dBFS，门就永远是开的。
  // 上升快（0.5）、下落慢（0.2）：句首不被削，句尾跟着收。
  // v4.0.20 fix：下落 0.2→0.12（释放时间 ~100ms→~160ms），话尾 RMS 多撑一段，
  // 配合 gate 关门放缓，每句话结尾不再被门提前压掉。
  if (rms > _zInRmsSm) {
    _zInRmsSm += (rms - _zInRmsSm) * 0.5;
  } else {
    _zInRmsSm += (rms - _zInRmsSm) * 0.12;
  }
  // 只在"确实有人在说话"时调整：v4.0.46 门槛从 -46dBFS 降到 -54dBFS。
  // 真机日志里用户正常说话的 1 秒 RMS 是 -46 ~ -55dBFS，原来的 -46 门槛意味着
  // 大部分说话块根本不参与归一，模型拿到的就是 -50dBFS 的弱信号 —— MeanVC2 在
  // 这个电平上工作会明显发闷、气声重、可懂度掉。门槛降到 -54，让正常说话都能被抬。
  if (rms > 0.0020) {
    // v4.0.52：目标电平保持 -20 dBFS 不动（v4.0.46 已证明模型在弱电平下发闷），
    // 改成"按本块峰值收增益"：真机日志里 6 倍增益把峰值顶到满刻度，硬拍平成方波，
    // 模型再放大就是"滋啦"。下面按峰值把增益压到 0.88 以内，平均电平不受影响。
    double target = 0.10; // -20 dBFS
    double g = target / rms;
    if (g < 0.5) g = 0.5;
    // v4.0.46：上限 3 倍(+9.5dB) → 6 倍(+15.6dB)。
    // 3 倍是"怕把底噪抬起来"设的，但代价是 -50dBFS 的说话只抬到 -40，模型欠电平工作，
    // 出来的是糊的、靠输出侧 2.6 倍再放大 —— 那才是"杂音多"的听感。
    // 门槛已按 -54dBFS 把关（低于它是停顿/底噪，不参与），抬到 6 倍是安全的。
    if (g > 6.0) g = 6.0;
    if (_agcGain < 0.01) _agcGain = g;
    _agcGain += (g - _agcGain) * 0.12;
  }
  float gg = (_agcGain > 0.01) ? (float)_agcGain : 1.0f;
  // v4.0.52：峰值保护。只压"会顶满刻度"的块，正常说话完全不受影响。
  if (pk > 1e-6f && pk * gg > 0.88f) {
    gg = 0.88f / pk;
  }
  for (int i = 0; i < n; i++) {
    float v = in[i];
    if (!isfinite(v)) v = 0.0f;
    if (v > 4.0f) v = 4.0f;
    else if (v < -4.0f) v = -4.0f;
    v *= gg;
    // v4.0.52：软膝限幅（0.85 起拐、0.98 封顶）替代硬拍平。硬拍平的方波边沿会被
    // 模型放大成"滋啦/破音"，软膝只把峰顶压圆，听不出代价。
    float a = fabsf(v);
    if (a > 0.85f) {
      float t = (a - 0.85f) / 0.13f;
      if (t > 1.0f) t = 1.0f;
      float comp = 0.85f + 0.13f * (1.5f * t - 0.5f * t * t * t);
      v = (v < 0.0f) ? -comp : comp;
    }
    dst[i] = v;
  }
}

// ---------------- 耳返 ----------------

/// 把一帧变声后的 PCM 排进本地播放器。
/// 只在用户开了耳返时执行；积压超过 250ms 就丢掉这一帧，宁可少一段也不越拖越久。
- (void)feedSidetone:(const int16_t *)pcm count:(int)n {
  if (!_sidetoneOn || !_playFmt || n <= 0) return;
  // 这个方法跑在采集中断线程 / RVC 队列上，而开耳返会从 _engineQueue
  // attach/detach 同一个 node —— 必须用同一把锁，否则 iOS 上直接抛异常。
  @synchronized(self) {
    if (!_selfPlayer) return;
  if (_sidPending > _sampleRate / 4) return;
  AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_playFmt
                                                        frameCapacity:(AVAudioFrameCount)n];
  if (!buf || !buf.floatChannelData) return;
  buf.frameLength = (AVAudioFrameCount)n;
  float *dst = buf.floatChannelData[0];
  for (int i = 0; i < n; i++) dst[i] = (float)pcm[i] / 32768.0f;
  _sidPending += n;
  __weak RbVoicePlugin *weakSelf = self;
  [_selfPlayer scheduleBuffer:buf completionHandler:^{
    RbVoicePlugin *st = weakSelf;
    if (st) st->_sidPending -= n;
  }];
  }
}

/// 自检音：接听后放一声 880Hz/250ms。
/// 听不到这一声，说明本机输出链路（会话/路由/设备）有问题，跟对方无关；
/// 听得到但对方没声，就把责任明确划到对方的发送端。
/// v18：改用独立的 AVAudioPlayer + 临时 WAV，不再依赖采集引擎的 player node。
/// 因为 v17 起引擎默认只建采集图，player node 不存在，旧实现会永远「跳过」。
- (void)playProbe {
  dispatch_async(_engineQueue, ^{
    const int sr = 48000;
    const int n = sr / 4;            // 250ms
    const int fade = sr / 50;        // 20ms
    NSMutableData *wav = [NSMutableData data];
    // WAV 头（16bit / 单声道 / 48k）
    uint32_t chunkSize = 36 + n * 2;
    uint32_t fmtLen = 16;
    uint16_t fmt = 1, ch = 1, bps = 16;
    uint32_t byteRate = sr * ch * bps / 8;
    uint16_t align = ch * bps / 8;
    uint32_t dataLen = n * 2;
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    [wav appendBytes:&fmtLen length:4];
    [wav appendBytes:&fmt length:2];
    [wav appendBytes:&ch length:2];
    [wav appendBytes:&sr length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&align length:2];
    [wav appendBytes:&bps length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataLen length:4];
    for (int i = 0; i < n; i++) {
      double t = (double)i / (double)sr;
      float env = 1.0f;
      if (i < fade) env = (float)i / (float)fade;
      if (i > n - fade) env = (float)(n - i) / (float)fade;
      int16_t v = (int16_t)(0.22f * env * sin(2.0 * M_PI * 880.0 * t) * 32767.0f);
      [wav appendBytes:&v length:2];
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rb_probe.wav"];
    if (![wav writeToFile:path atomically:YES]) {
      rb_flog(@"自检音失败：临时 WAV 写不进去");
      return;
    }
    NSError *e = nil;
    self->_probePlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path]
                                                                error:&e];
    if (!self->_probePlayer) {
      rb_flog(@"自检音失败：%@", e.localizedDescription);
      return;
    }
    self->_probePlayer.volume = 1.0;
    [self->_probePlayer play];
    rb_flog(@"自检音已播放 880Hz/250ms（独立播放器，听不到=本机输出链路坏了）");
  });
}

// ---------------- 采集回调 ----------------

- (void)handleBuffer:(AVAudioPCMBuffer *)buffer {
  int frames = (int)buffer.frameLength;
  if (frames <= 0) return;
  if (!buffer.floatChannelData) return;
  const float *src = buffer.floatChannelData[0];

  // iOS 12 的输入节点不理 bufferSize，一次就丢 4800 帧（100ms）过来；
  // 而 WSOLA / MeanVC2 的内部缓冲都按 20ms 以内设计。直接把 4800 帧
  // 塞进 rb_wsola_process 会踩坏它的内部缓冲——真机崩溃现场就是这个：
  //   Thread 30 Crashed，rb_voice +51388 / +53652 / +53792，
  //   上层是 AVFAudio 的 RealtimeMessenger.mServiceQueue，SIGSEGV。
  // 统一在入口切成 ≤960 帧（20ms @48k）再往下走，三条路径都受益。
  const int kChunk = 960;
  if (frames <= kChunk) {
    [self handleFloats:src frames:frames];
    return;
  }
  for (int off = 0; off < frames; off += kChunk) {
    int n = frames - off;
    if (n > kChunk) n = kChunk;
    [self handleFloats:src + off frames:n];
  }
}

- (void)handleFloats:(const float *)src frames:(int)frames {

  // 采集电平观测：太低对面听不见，太高 MeanVC2 会被压出电音。每 3 秒报一次均值。
  {
    double sq = 0.0;
    for (int i = 0; i < frames; i++) sq += (double)src[i] * (double)src[i];
    _inSumSq += sq;
    _inN += frames;
    if (_inN >= 48000) {
      double rms = sqrt(_inSumSq / (double)_inN);
      double db = 20.0 * log10(rms > 1e-7 ? rms : 1e-7);
      rb_flog(@"采集电平 RMS=%.1f dBFS（-45以下对面基本听不见，-12以上容易压爆）", db);
      _inSumSq = 0.0;
      _inN = 0;
    }
  }
  BOOL mv2On = (_mv2Ready && _mv2);
  BOOL wantModel = (_voice.length > 0);
  BOOL modelUnavailable = wantModel && !mv2On;
  if (modelUnavailable && !_zLoggedMv2Fallback) {
    _zLoggedMv2Fallback = YES;
    rb_flog(@"inline：MeanVC2 音色 %@ 不可用（运行期失效或未就绪），本通降级为原声直通",
            _voice);
  }
  if (!_loggedFirstBuf) {
    _loggedFirstBuf = YES;
    rb_flog(@"收到第一帧麦克风数据 frames=%d 路径=%@ 音色=%@ 降噪=%d/%d 音调=%.1f半音",
            frames,
            mv2On ? @"MeanVC2" : (modelUnavailable ? @"原声直通(MeanVC2不可用)" : @"WSOLA/原声"),
            _voice.length ? _voice : @"-", _nsOn, _nsLevel, _pitch);
    rb_log_footprint(@"首帧");
  }

  // 降噪在源头做：WSOLA 升调会把底噪一起抬上去。
  // 但 MeanVC2 不走这条：模型吃的是干净语料，前面再削一遍谱包络，
  // 气息和泛音没了，出来就是"闷、糊、像变声器"。降噪只留给老链路。
  // 降噪关时也不调用，保证原声路径不被 100Hz 高通染色。
  const float *proc = src;
  if (_nsOn && _ns && _nsBuf && !mv2On) {
    rb_ns_process(_ns, src, _nsBuf, frames);
    proc = _nsBuf;
  }

  // 原声/引擎不可用：不做 WSOLA（pitch=0 的 OLA 仍是带延迟和梳状染色的处理，不是直通）。
  // 4.0 只走 inline；这里直接写回延迟环，保留原采样值。
  if (!mv2On && _inline && (!wantModel || modelUnavailable)) {
    float tmp[1024];
    for (int off = 0; off < frames; off += 1024) {
      int m = frames - off;
      if (m > 1024) m = 1024;
      for (int i = 0; i < m; i++) tmp[i] = proc[off + i];
      [self pushInlinePassthrough:tmp count:m];
    }
    return;
  }

  if (frames > _cap) {
    int newCap = frames * 2;
    // 三个 realloc 必须逐个落地再判：连在一起写"先都 realloc 再一起判断"的话，
    // 第一个成功、第二个失败时旧指针已经被 free，而我们 return 之前没把新指针
    // 赋回去 —— 之后 _in16 就是野指针，下一次回调写进去直接崩（或 double free）。
    int16_t *a = (int16_t *)realloc(_in16, (size_t)newCap * sizeof(int16_t));
    if (!a) return;
    _in16 = a;
    int16_t *b = (int16_t *)realloc(_out16, (size_t)newCap * sizeof(int16_t));
    if (!b) return; // _in16 已升级，_cap 未变，本轮放弃处理但状态是自洽的
    _out16 = b;
    float *c = (float *)realloc(_nsBuf, (size_t)newCap * sizeof(float));
    if (!c) return;
    _nsBuf = c;
    _cap = newCap;
  }

  if (mv2On) {
    const float *mvIn = proc;
    if (_nsBuf) {
      // MeanVC2 走这个：先把电平拉到 -20 dBFS 再进模型
      [self normalizeForMeanvc2:proc count:frames out:_nsBuf];
      mvIn = _nsBuf;
    }
    // v4.0.43 静音跳过推理：门已彻底关死（输入低于 -56dBFS 且门 < 0.02）时
    // 不再每 20ms 跑一遍 content+DiT+vocoder。真机日志里静音段 3 秒照样 256 次
    // 推理、单块 20ms，纯烧 CPU 抬热；热一进 fair，说话的块就 RTF>1 开始丢帧。
    // 静音期改成直通（此时直通本身在 -56dBFS 以下，对面听不见），时间轴照常走，
    // 恢复说话时模型状态是连续的。
    if (_zInRmsSm <= 0.0016 && _zGateSm < 0.02) {
      if (_zSilentRun < 1000000) _zSilentRun++;
      if (_zSilentRun >= 15) { // 连续 300ms 才算真静音，避免吞掉句首
        // v4.0.44：静音期不再把原始底噪直通出去（原来是把 proc 原样推进延迟线，
        // 空调/风扇这种 -57dBFS 的稳态噪声会漏给对方），改成送 0：
        // 这时的门本来就已经压到 0，模型路径输出也是 0，行为一致且更干净。
        // 进入跳过的第一块打一次 _zWasUnderrun，让延迟线做 6ms 淡入，不硬切。
        if (!_zSkipActive) {
          _zSkipActive = YES;
          _zWasUnderrun = YES;
        }
        static const float kSilence[1024] = {0};
        for (int off = 0; off < frames; off += 1024) {
          int m = frames - off;
          if (m > 1024) m = 1024;
          [self pushInlinePassthrough:kSilence count:m];
        }
        _zSkipSilentChunks++;
        if (_zSkipSilentChunks % 500 == 0) {
          rb_flog(@"inline：静音跳过推理 累计%d块（省 %.0f 秒推理），单块耗时不再叠加到热的头上",
                  _zSkipSilentChunks, _zSkipSilentChunks * 0.02);
        }
        return;
      }
    } else {
      _zSilentRun = 0;
      _zSkipActive = NO;
    }
    [self enqueueFloats:mvIn count:frames];
    return;
  }

  if (!_shifter) return;

  for (int i = 0; i < frames; i++) {
    float v = proc[i];
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    _in16[i] = (int16_t)(v * 32767.0f);
  }

  CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
  // 分块喂：rb_wsola 内部输入环只有 IN_CAP=4096，Zego 在某些机型/采样率下
  // 一次给 4800 帧，多出来的部分会被它静默丢掉（不报错、不返回错误），
  // 听感就是「上行吞字、一顿一顿」。process 是 1:1 输出，分块拼接是安全的。
  int outFrames = 0;
  {
    const int kFeedMax = 4096;
    for (int off = 0; off < frames; off += kFeedMax) {
      int n2 = frames - off;
      if (n2 > kFeedMax) n2 = kFeedMax;
      outFrames += rb_wsola_process(_shifter, _in16 + off, n2, _out16 + outFrames);
    }
  }
  double costMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
  _wsolaMsTotal += costMs;
  _wsolaBlocks++;
  if (costMs > _wsolaMaxMs) _wsolaMaxMs = costMs;
  if (_wsolaBlocks % 300 == 0) {
    // 300 块 × 10ms = 3 秒实时；平均耗时必须远小于 10ms，否则一定积压
    rb_flog(@"WSOLA 路径 平均%.2fms 峰值%.2fms / 块(预算10ms) 降噪=%d/%d",
            _wsolaMsTotal / 300.0, _wsolaMaxMs, _nsOn, _nsLevel);
    _wsolaMsTotal = 0;
    _wsolaBlocks = 0;
    _wsolaMaxMs = 0;
  }
  if (outFrames <= 0) return;

  [self feedSidetone:_out16 count:outFrames];

  if (_inline) {
    // inline：结果直接进延迟线，由 Zego 采集回调取走，不再走 Dart 中转。
    // 原来这里固定只取前 1024 个样本，而 Zego 在部分机型/采样率下一次回调
    // 是 4800 帧（100ms）——等于每帧丢掉 79% 的音频，上行严重吞字，
    // 延迟线还一路欠载（听着就是忽断忽续 + 电流感）。这里改成按 1024 分块推。
    float tmp[1024];
    for (int off2 = 0; off2 < outFrames; off2 += 1024) {
      int m = outFrames - off2;
      if (m > 1024) m = 1024;
      for (int i = 0; i < m; i++) tmp[i] = (float)_out16[off2 + i] / 32768.0f;
      [self pushInlineOutput:tmp count:m];
    }
    return;
  }

  NSData *payload = [NSData dataWithBytes:_out16
                                   length:(NSUInteger)outFrames * sizeof(int16_t)];
  // 原来投到 main queue：界面一帧卡住（列表滚动、弹窗动画），PCM 就排队，
  // 玩家听到的是越来越长的延迟。改到专用串行队列，音频链路和 UI 彻底解耦。
  FlutterMethodChannel *ch = _channel;
  dispatch_async(_pcmQueue, ^{
    if (ch) [ch invokeMethod:@"pcm" arguments:payload];
  });
}

// ---------------- MeanVC2 工作线程 ----------------

- (void)enqueueFloats:(const float *)src count:(int)frames {
  @synchronized(self) {
    // 积压上限 1 秒（48k）：原来 4 秒，推理万一跟不上（热降频）会攒 4 秒旧语音，
    // 恢复后一口气变声出来 = 对方听到 4 秒前的自己，且环被顶到 1 秒延迟下不来。
    // 收到 1 秒：短暂抖动照常吸收，持续跟不上就尽早丢最旧的，牺牲少量丢字换延迟不失控。
    const int maxPend = 48000;
    if (_pendN + frames > maxPend) {
      int over = _pendN + frames - maxPend;
      // v4.0.43：丢弃按整帧对齐（960 的整数倍）。原来按任意样本数 memmove，
      // 队列相位被切开，模型看到的流被切在帧中间，接缝更容易听到"咔"；
      // 对齐后每次丢掉的都是完整的 20ms 帧，接缝由延迟线的淡入接管。
      int drop = ((over + RB_WORK_CHUNK - 1) / RB_WORK_CHUNK) * RB_WORK_CHUNK;
      if (drop > _pendN) drop = (_pendN / RB_WORK_CHUNK) * RB_WORK_CHUNK;
      if (drop > 0) {
        // ---- v4.0.51：丢"最安静的那一段"，并在接缝做 15ms 重叠相加交叉淡化 ----
        // 旧做法永远从队头砍掉最旧的整帧：砍在哪里由队头决定，完全不管内容。
        // 真机上（XR 13:37 那通）每秒要丢 24.6% 的输入，于是每秒二十多次
        // "波形相位跳变"，A 端听到的就是咔咔。现在两步：
        //   1) 在待推理队列里按整帧扫能量，挑最安静的一整段丢（说话间隙里丢，听不出来）；
        //   2) 接缝处用 15ms 的升余弦做重叠相加淡化，前后两段平滑过渡，不再是硬接。
        int bestAt = 0;
        if (_pendN >= drop + RB_WORK_CHUNK) {
          // 先把每个 20ms 帧的能量算一遍，再用滑动窗口找"最安静的连续几帧"。
          // 队列上限 1 秒 + 一帧，所以最多 55 个块，O(N) 就够，别在音频锁里做平方级扫描。
          const int nb = _pendN / RB_WORK_CHUNK;
          const int nbUse = nb > 64 ? 64 : nb;
          double blkE[64];
          for (int b = 0; b < nbUse; b++) {
            const float *p = _pend + b * RB_WORK_CHUNK;
            double e = 0.0;
            for (int i = 0; i < RB_WORK_CHUNK; i += 4) e += (double)p[i] * p[i];
            blkE[b] = e;
          }
          int winBlk = (drop + RB_WORK_CHUNK - 1) / RB_WORK_CHUNK;
          if (winBlk < 1) winBlk = 1;
          if (winBlk <= nbUse) {
            double best = 1e30;
            // 从第 1 块起找：接缝前必须留出 15ms 尾巴才能做重叠相加，
            // 队头第一块即使最安静也不选（选它就只能硬砍）。
            for (int b = 1; b + winBlk <= nbUse; b++) {
              double s = 0.0;
              for (int k = 0; k < winBlk; k++) s += blkE[b + k];
              if (s < best) {
                best = s;
                bestAt = b * RB_WORK_CHUNK;
              }
            }
          }
        }
        // 交叉淡化必须做成"重叠相加"，不能是"砍完之后再从接缝前重放一段"：
        //   接缝前 15ms 的尾巴（淡出）× 被丢那段之后 15ms 的开头（淡入），
        //   两段在时间轴上叠着换过去，接缝前后波形都连续，既没有相位跳变也没有空白洞。
        //   代价只是多垫 15ms，换来"丢 1/4 也听不出咔"。
        const int cf = 720; // 15ms（离线验证 10/15/20ms 都不产生尖峰，15ms 命中率最高）
        if (bestAt >= cf && bestAt + drop + cf <= _pendN) {
          float pre[720];
          float head[720];
          memcpy(pre, _pend + bestAt - cf, (size_t)cf * sizeof(float));
          memcpy(head, _pend + bestAt + drop, (size_t)cf * sizeof(float));
          memmove(_pend + bestAt, _pend + bestAt + drop + cf,
                  (size_t)(_pendN - bestAt - drop - cf) * sizeof(float));
          _pendN -= drop + cf;
          _pendDropped += drop;
          _zSpliceDropped += drop;
          for (int i = 0; i < cf; i++) {
            double w = 0.5 - 0.5 * cos(M_PI * (double)(i + 1) / (double)cf);
            _pend[bestAt - cf + i] =
                (float)((double)pre[i] * (1.0 - w) + (double)head[i] * w);
          }
          _zSpliceCross++;
          // 接缝已经在入队时换过去了，延迟线不能再补一次淡入，
          // 否则同一个口子淡两遍，能量会被压出一个能听见的凹坑。
          _zWasUnderrun = NO;
        } else {
          // 队头/队尾留不出 15ms 尾巴的极端情况：只能硬砍，交给延迟线的淡入接管。
          memmove(_pend + bestAt, _pend + bestAt + drop,
                  (size_t)(_pendN - bestAt - drop) * sizeof(float));
          _pendN -= drop;
          _pendDropped += drop;
          _zSpliceDropped += drop;
          _zSpliceHard++;
          _zWasUnderrun = YES;
        }
      }
    }
    // v4.0.43：位置表快用完了（剩 50 次 content ≈ 8 秒）就找静音收段。
    // 静音里重置流状态，听不出接缝；一直没静音就让引擎内部兜底强制收段。
    if (_mv2Ready && _mv2 && !_zNeedSegmentReset) {
      if (rb_meanvc2_pos_left(_mv2) <= 50 && _zInRmsSm <= 0.0016) {
        _zNeedSegmentReset = YES;
      }
    }
    if (_pendCap < _pendN + frames) {
      int n = (_pendN + frames) * 2;
      float *p = (float *)realloc(_pend, (size_t)n * sizeof(float));
      if (!p) return;
      _pend = p;
      _pendCap = n;
    }
    memcpy(_pend + _pendN, src, (size_t)frames * sizeof(float));
    _pendN += frames;
    if (_busy) return;
    _busy = YES;
  }
  __weak RbVoicePlugin *weakSelf = self;
  dispatch_async(_workQueue, ^{
    [weakSelf drainEngine];
  });
}

// 当前引擎还有多少 48k 样本可读
- (int)enginePending {
  @synchronized(self) {
    if (_mv2Ready && _mv2) return rb_meanvc2_pending(_mv2);
    return 0;
  }
}

// 当前引擎还没凑满一片的样本数
- (int)enginePartial {
  @synchronized(self) {
    if (_mv2Ready && _mv2) return rb_meanvc2_partial(_mv2);
    return 0;
  }
}

- (void)drainEngine {
  int guard = 0;
  // v4.0.48：上限从 600 抬到 6000。节流会让这个循环主动 usleep 让出 CPU，
  // 计数不够的话会被"睡"这个动作提前踢出，_busy 提前置 NO。
  while (guard++ < 6000) {
    // ---- v4.0.48 生产端节流（咔咔根治的第一条）----
    // 旧逻辑：只要有积压就满速推理，环水位一旦超过「延迟线 + 一帧」就从环头丢样
    // （遥测里的"溢丢"）。XR 日志实测每秒丢 158ms，即时间轴每秒被砍 15~20 刀，
    // 每刀一个淡入接缝 —— A 端听到的就是咔咔。
    // 新逻辑：环水位到延迟线就停手，睡 1ms 再看。推理快于实时本来是好事，
    // 现在这份"快"变成让出 CPU（顺带降热、降 RTF 波动），而不是丢掉用户的语音。
    if (_inline) {
      int fill = 0;
      int high = 0;
      int pend = 0;
      int engPend = 0;
      @synchronized(self) {
        if (!_running) {
          _busy = NO;
          return;
        }
        fill = _zCount;
        high = _zDelay;
        pend = _pendN;
      }
      if (fill > high) {
        engPend = [self enginePending];
        // 环已经够满，而且再没有待推理的数据：直接收工，别在这里空转。
        // 下一帧采集回调 enqueue 时会重新把 drainEngine 拉起来。
        if (pend <= 0 && engPend <= 0) {
          @synchronized(self) { _busy = NO; }
          return;
        }
        _zPaceSleeps++;
        // v4.0.52：让出粒度 1ms → 0.5ms。iOS 上 usleep 普遍过睡 20~40%，1ms 实际睡
        // 1.2~1.4ms，一秒 92 次就是 110ms 的额外停顿；0.5ms 把过睡误差砍掉一半。
        usleep(500);
        continue;
      }
    }
    float in[RB_WORK_CHUNK];
    int n = 0;
    BOOL needReset = NO;
    BOOL noWork = NO;
    @synchronized(self) {
      if (!_running || !(_mv2Ready && _mv2)) {
        _busy = NO;
        return;
      }
      if (_zNeedEngineReset) {
        _zNeedEngineReset = NO;
        needReset = YES;
      }
      if (_pendN > 0) {
        n = _pendN < RB_WORK_CHUNK ? _pendN : RB_WORK_CHUNK;
        memcpy(in, _pend, (size_t)n * sizeof(float));
        memmove(_pend, _pend + n, (size_t)(_pendN - n) * sizeof(float));
        _pendN -= n;
        _lastInTime = CFAbsoluteTimeGetCurrent();
      } else if ([self enginePending] <= 0) {
        _busy = NO;
        noWork = YES;
      }
    }
    if (needReset) {
      // 格式切换后的重采样器/输出环复位放在推理线程做，实时回调只立标记
      [_engLock lock];
      if (_mv2) rb_meanvc2_reset_ring(_mv2);
      [_engLock unlock];
    }
    if (noWork) return;

    float out[RB_WORK_CHUNK * 2];
    int outN = 0;
    BOOL engineBad = NO;
    char errBuf[256] = {0};
    CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
    // _workQueue 上跑推理，不阻塞 Zego 采集回调；_engLock 只和
    // "引擎复位/销毁/换音色"互斥，推理期间采集回调照常取延迟线。
    rb_meanvc2 *mv2 = NULL;
    [_engLock lock];
    mv2 = _mv2;
    // v4.0.43：位置表到顶前在静音处收段（flush 尾巴 + 清流式状态，延迟线不动）。
    // 放在 _engLock 里、和 process 串行，才不会在推理中途把 ctx 状态清掉。
    if (mv2 && _zNeedSegmentReset) {
      _zNeedSegmentReset = NO;
      if (rb_meanvc2_segment_reset(mv2)) {
        _zSegmentResets++;
        rb_flog(@"inline：content 位置表到顶，静音处收段重置（第%d次）——不重置就是 3.3 分钟全通回退原声",
                _zSegmentResets);
      } else {
        rb_flog(@"inline：收段重置失败：%s（引擎随后按失败处理）",
                rb_meanvc2_last_error(mv2));
      }
    }
    @try {
      if (mv2) {
        outN = rb_meanvc2_process(mv2, n > 0 ? in : NULL, n, out, RB_WORK_CHUNK * 2);
        if (!rb_meanvc2_is_ready(mv2)) {
          engineBad = YES;
          const char *e = rb_meanvc2_last_error(mv2);
          snprintf(errBuf, sizeof(errBuf), "%s", (e && e[0]) ? e : "unknown");
        }
      }
    } @catch (NSException *e) {
      NSLog(@"[RbVoice] 处理异常: %@", e.reason);
      outN = 0;
    }
    [_engLock unlock];
    if (engineBad) {
      // v4.0.43：不再"一次失败整通退原声"。先就地重置引擎把这一通续下去
      // （清 failed/流状态/位置，ONNX 会话不重建），连续 3 次还救不回来才降级。
      BOOL healed = NO;
      if (mv2 && _mv2HealCount < 3) {
        [_engLock lock];
        // 首次/二次：轻量恢复（只清流状态，保住 transport 里已合成的音频）；
        // 第三次还不行才全量 reset（连 48k 输出环一起清，宁可断一下也别卡死）。
        if (_mv2HealCount < 2) rb_meanvc2_recover(mv2);
        else rb_meanvc2_reset(mv2);
        healed = rb_meanvc2_is_ready(mv2);
        [_engLock unlock];
        if (healed) _mv2HealCount++;
      }
      if (healed) {
        rb_flog(@"MeanVC2 推理失败（第%d次自愈），已就地重置引擎继续变声：%.160s",
                _mv2HealCount, errBuf);
        continue; // 这一块输出丢弃，下一块按新状态接着跑
      }
      rb_flog(@"MeanVC2 推理失败，自愈%d次无效，本通回退（不再使用引擎）：%.160s",
              _mv2HealCount, errBuf);
      @synchronized(self) {
        _mv2Ready = NO;
      }
      break;
    }
    {
      // 推理期间可能已经挂断（stopEngine 把 _running 置 NO 并清空延迟线），
      // 或回调采样率/路由切换立起了 _zNeedEngineReset；这两种情况下这块
      // 在途的旧输出都不能再推进延迟线，也不能污染新格式下的链路。
      BOOL alive = NO;
      BOOL resetPending = NO;
      @synchronized(self) {
        alive = _running && _mv2Ready;
        resetPending = _zNeedEngineReset;
      }
      if (!alive) break;
      if (resetPending) continue; // 回到循环顶部做 reset_ring，丢弃本块输出
    }
    CFTimeInterval dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    _workMsTotal += dt;
    _workBlocks++;
    // v4.0.51：平滑 RTF。>1 表示"合成一块的时间比这块音频本身还长"，
    // 此时引擎注定追不上实时，必须降载 + 收增益（见 pushInlineOutput）。
    {
      double rtfNow = (dt > 0.0) ? (dt / (double)(RB_WORK_CHUNK / 48.0)) : 0.0;
      // v4.0.54：切档/自愈后的保护窗口内不喂平滑值。真机日志里切档那一块 RTF 被
      // 抬到 3.6，一喂进去就要多降一次载，越降越乱。
      if (_zRtfHoldBlocks > 0) {
        _zRtfHoldBlocks--;
      } else {
        // v4.0.57：0.05（≈0.4 秒）→ 0.008（≈5 秒）。真机 4.0.56 日志里平滑值在
        // 0.71~1.22 之间来回穿阈值，档位于是每 0.3~4 秒切一次；拉长到 5 秒后
        // 单块尖峰带不动它，判断只反映"这一段时间到底跑不跑得动"。
        _zRtfSm += (rtfNow - _zRtfSm) * 0.008;
      }
    }
    // v4.0.52：自适应降载。语音活跃段 RTF 一过 1.0，ring 就一定见底（4.0.51 实测热机
    // RTF 1.28 → 断流 8.5 次/秒）。这里立刻把 DiT 从 3 步降到 2 步（DiT 占语音段
    // 算力约 2/3，少 1 步省 ~33%）；等 RTF 稳回 0.78 以下满 10 秒，再恢复 3 步保音质。
    // 只在块边界切换（这里刚好是两块之间），引擎 cache/流式状态不受影响。
    // v4.0.53：两条新策略——(a) 阈值 1.00→0.85（真机 10 分钟通话等到 RTF=1.01 才降，
    // 那时已攒了 18 次断流）；(b) 热状态联动：thermalState 一进 fair 就直接切低算力档，
    // 不等 RTF 超标（真机 fair 出现在第 1.8 分钟，RTF 超标在第 3 分钟，中间白丢 1 分钟）。
    {
      double nowS = CFAbsoluteTimeGetCurrent();
      // 热档：0=nominal 1=fair 2=serious/critical
      int tier = 0;
      switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: tier = 0; break;
        case NSProcessInfoThermalStateFair: tier = 1; break;
        default: tier = 2; break;
      }
      if (tier > _zThermalTier) {
        _zNominalSince = 0.0;
        _zThermalTier = tier;
        rb_flog(@"热档升到 %d（thermalState 变热），切低算力档", tier);
      } else if (tier == 0 && _zThermalTier > 0) {
        // 回冷要滞回：nominal 持续 20 秒才允许升回常态，避免来回抖
        if (_zNominalSince <= 0.0) {
          _zNominalSince = nowS;
        } else if (nowS - _zNominalSince > 20.0) {
          _zThermalTier = 0;
          _zNominalSince = 0.0;
          rb_flog(@"热档降回 0（thermalState 已冷却 20 秒）");
        }
      } else if (tier > 0) {
        _zNominalSince = 0.0;
      }

      // v4.0.57：档位单向棘轮。真机 4.0.56（XR 11:04–11:08 那通）实测：平滑 RTF 在
      // 0.71~1.22 之间反复穿越 0.85/0.72 两条线，4 分钟切了 43 次档、拼接 25 次 ——
      // 那 25 次拼接就是"频繁咔咔"的主体。而 16/8 与 12/6 的引擎 RTF 实测都是
      // 0.98~1.05（vocoder 上下文根本不是瓶颈），降档换不来性能，只换来接缝。所以：
      //   1) 通话内只降不升（棘轮），起步 16/8，最低 12/6；
      //   2) 每次切换后 60 秒内不再评估（_zVocFreezeUntil），彻底掐掉抖动；
      //   3) 判断只用 5 秒平滑 RTF，且要求 RTF>0.88 才降，热档 fair 也算一次压力信号。
      int wantCtx = _zVocCtx;
      int wantRight = _zVocRight;
      // v4.0.59：这一级降档实测零收益——XR 4.0.58 日志里 16/8 的 voc 耗时 31.8ms、
      // 12/6 是 31.6ms，只差 0.2ms（vocoder 成本被 ONNX 每次调用的固定开销主导），
      // 但 12/6 的听感比 16/8 差。所以常态通话固定 16/8，只在系统报 serious/critical
      // 时才降（那是真要保命，不是常态负载）。
      if (nowS >= _zVocFreezeUntil && _zVocCtx > 12 && _zCallBlocks > 250) {
        BOOL stressed = (_zThermalTier >= 2);
        if (stressed) {
          wantCtx = 12;
          wantRight = 6;
        }
      }
      // v4.0.54：不再在音频流动中直接换窗口。4.0.53 真机（XR 08:35:54）就在这一步
      // 之后 0.13 秒报 mel underflow → 自愈重置 → 十秒断流 55 次。改成：先把目标
      // 挂起，等"静音（输入门已关）"或"挂起超过 4 秒"这种安全点再切；切完冻结
      // 8 块 RTF 平滑，把自愈那几块慢块挡在平滑值之外。
      if (mv2 && (wantCtx != _zVocCtx || wantRight != _zVocRight)) {
        if (_zVocPendingCtx == 0) {
          _zVocPendingCtx = wantCtx;
          _zVocPendingRight = wantRight;
          _zVocPendingSince = nowS;
        } else {
          _zVocPendingCtx = wantCtx;
          _zVocPendingRight = wantRight;
        }
      } else if (mv2 && _zVocPendingCtx != 0) {
        _zVocPendingCtx = 0; // 目标已经不需要了（热档回去/RTF 回落），撤销挂起
        _zVocPendingRight = 0;
      }
      if (mv2 && _zVocPendingCtx != 0) {
        BOOL silentNow = (_zInRmsSm <= 0.0016 && _zGateSm < 0.02);
        BOOL timeout = (nowS - _zVocPendingSince > 4.0);
        if (silentNow || timeout) {
          int got = _zVocCtx;
          [_engLock lock];
          got = rb_meanvc2_set_voc_ctx(mv2, _zVocPendingCtx, _zVocPendingRight);
          [_engLock unlock];
          rb_flog(@"vocoder 上下文 %d/%d → %d/%d（热档=%d RTF平滑=%.2f %@）",
                  _zVocCtx, _zVocRight, got, _zVocPendingRight, _zThermalTier, _zRtfSm,
                  silentNow ? @"静音点切换" : @"超时兜底切换");
          _zVocCtx = got;
          _zVocRight = _zVocPendingRight;
          _zVocPendingCtx = 0;
          _zVocPendingRight = 0;
          _zRtfHoldBlocks = timeout ? 16 : 8;
          // v4.0.57：切完冻结 60 秒，期间不再评估下一次降档（真机抖动最短 0.3 秒）
          _zVocFreezeUntil = nowS + 60.0;
        }
      }

      // v4.0.55：DiT 步数不再自适应（常态就是 2 步），这段"降步 / 10 秒后自动回升 3 步"
      // 整体删除。原因是：常态 2 步之后，回升分支会不停把步数切回 3 步、热了再切回 2 步，
      // 每切一次都是引擎一次重排 —— 4.0.53 那十秒断流就是这么放大的。固定档位 = 零切换。
    }
    // v4.0.52 遥测：每块的样本数与调用次数，下次真机日志一眼就能看出
    // "引擎每秒被喂了几块、每块多大"，不用再靠推理。
    if (_zProcCalls < 100000000) _zProcCalls++;
    _zProcSamples += n;
    _zCallBlocks++;
    // v4.0.45：换声 250ms 后复查一次——新声纹到底有没有合成出声音。
    // 日志里"换声后已合成DiT块>0"就是铁证，下次不用再靠猜。
    BOOL spkCheckDue = NO;
    NSString *spkCheckVoice = nil;
    int spkCheckGen = -1;
    @synchronized(self) {
      if (_spkCheckAt > 0 && CFAbsoluteTimeGetCurrent() >= _spkCheckAt) {
        _spkCheckAt = 0;
        spkCheckDue = YES;
        spkCheckVoice = _spkCheckVoice; // 在锁内取，避免和换声线程改 ivar 打架
        spkCheckGen = _spkCheckGen;
      }
    }
    if (spkCheckDue) {
      int gen = -1, since = -1;
      float cs = 0.0f;
      if (mv2) {
        [_engLock lock];
        gen = rb_meanvc2_spk_gen(mv2);
        since = rb_meanvc2_dit_since_spk(mv2);
        cs = rb_meanvc2_spk_checksum(mv2);
        [_engLock unlock];
      }
      rb_flog(@"换声复查 目标=%@ spk代=%d(换声时%d) 换声后已合成DiT块=%d 指纹=%.3f → %@",
              spkCheckVoice ?: @"-", gen, spkCheckGen, since, cs,
              since > 0 ? @"新音色已在出声" : @"还没出声（静音/断流中，恢复后立即生效）");
    }
    _teleMsSum += dt;
    _teleBlocks++;
    {
      // v4.0.40/5.0.2：长通话遥测——热状态 + RTF + 积压/丢弃 + 延迟线，每 3 秒一行。
      // 判读：热=serious/critical 且 RTF 上升 → XR 热降频；热=nominal 但积压/丢弃涨 → 推理或调度问题。
      CFTimeInterval nowT = CFAbsoluteTimeGetCurrent();
      if (_teleLastAt == 0) _teleLastAt = nowT;
      if (nowT - _teleLastAt >= 3.0) {
        _teleLastAt = nowT;
        double avgT = _teleBlocks > 0 ? _teleMsSum / (double)_teleBlocks : 0.0;
        double rtfT = avgT / (double)(RB_WORK_CHUNK / 48.0);
        NSString *th = @"unknown";
        switch (NSProcessInfo.processInfo.thermalState) {
          case NSProcessInfoThermalStateNominal: th = @"nominal"; break;
          case NSProcessInfoThermalStateFair: th = @"fair"; break;
          case NSProcessInfoThermalStateSerious: th = @"serious"; break;
          case NSProcessInfoThermalStateCritical: th = @"critical"; break;
          default: break;
        }
        int baseD = (_zDelayBase > 0 ? _zDelayBase : RB_MEANVC2_BASE_DELAY);
        int ringMs = 0;
        @synchronized(self) {
          ringMs = (int)(_zCount / 48);
        }
        // 位余要在 _engLock 内读，推理线程正在推进 nContent
        int posLeft = -1;
        if (_mv2) {
          [_engLock lock];
          posLeft = rb_meanvc2_pos_left(_mv2);
          [_engLock unlock];
        }
        rb_flog(@"长通话遥测 热=%@ 热档=%d RTF=%.2f 单块=%.0fms 积压=%d 丢弃=%d 溢丢=%d 延迟=%.0fms(基准%.0fms) 环余量=%dms 断流=%d 微洞=%d 节流=%d 段重置=%d 静跳=%d 拼接=%d 位余=%d 变速=%.2f%%(补%d/削%d) 已通话=%.1f分钟",
                th, _zThermalTier, rtfT, avgT, _pendN, _pendDropped, _zOverflowDrops, _zDelay / 48.0, baseD / 48.0,
                ringMs, _zUnderrunEvents, _zMicroGaps, _zPaceSleeps, _zSegmentResets,
                _zSkipSilentChunks, _zSpliceCross, posLeft, _zRateTrim * 100.0,
                _zRateTrimInserts, _zRateTrimDrops, (nowT - _teleCallStart) / 60.0);
        // v4.0.51：分段耗时——thread 到底压住了哪一段，看这行。
        // 3 秒窗口内各段累计毫秒 / 调用次数；引擎 RTF = 三段总耗时 / 3000ms。
        if (_mv2) {
          double cMs = 0, dMs = 0, vMs = 0;
          int cN = 0, dN = 0, vN = 0;
          [_engLock lock];
          rb_meanvc2_sections(_mv2, &cMs, &cN, &dMs, &dN, &vMs, &vN, 1);
          [_engLock unlock];
          double secRtf = (cMs + dMs + vMs) / 3000.0;
          double callsPerSec = _zProcCalls / 3.0;
          double blockSamples = (_zProcCalls > 0) ? (double)_zProcSamples / (double)_zProcCalls : 0.0;
          rb_flog(@"分段耗时 content=%.1fms×%d dit=%.1fms×%d voc=%.1fms×%d（3 秒窗口）引擎RTF=%.2f 拼接=%d次 硬砍=%d次/%d样本 DiT步=%d 词上下文=%d/%d 调用=%.1f次/秒 块=%.0f样",
                  cN > 0 ? cMs / cN : 0.0, cN, dN > 0 ? dMs / dN : 0.0, dN,
                  vN > 0 ? vMs / vN : 0.0, vN, secRtf, _zSpliceCross, _zSpliceHard,
                  _zSpliceDropped, _zDitSteps, _zVocCtx, _zVocRight, callsPerSec, blockSamples);
          _zProcCalls = 0;
          _zProcSamples = 0;
        }
        _teleMsSum = 0.0;
        _teleBlocks = 0;
      }
    }
    if (_workBlocks % 50 == 0) {
      // 每 50 次推理调用（约 1 秒音频）汇报一次单次耗时
      double rtf = (_workMsTotal / 50.0) / (RB_WORK_CHUNK / 48.0);
      rb_flog(@"MeanVC2 RTF=%.2f 单块=%.0fms 丢弃样本=%d 积压=%d",
              rtf, _workMsTotal / 50.0, _pendDropped, _pendN);
      rb_log_footprint(@"推理中");
      _workMsTotal = 0.0;
      _workBlocks = 0;
    }
    if (outN <= 0) continue;
    {
      double sq = 0.0;
      for (int i = 0; i < outN; i++) sq += (double)out[i] * (double)out[i];
      _outSumSq += sq;
      _outN += outN;
    }

    if (_mv2Ready && _mv2) {
      double avgMs = 0, maxMs = 0;
      int blocks = 0;
      int pendingNow = 0;
      @synchronized(self) {
        if (_mv2) {
          rb_meanvc2_stats(_mv2, &avgMs, &maxMs, &blocks);
          pendingNow = rb_meanvc2_pending(_mv2);
        }
      }
      if (blocks >= _mv2LoggedBlocks + 256) {
        _mv2LoggedBlocks = blocks;
        double outRms = _outN > 0 ? sqrt(_outSumSq / (double)_outN) : 0.0;
        double outDb = 20.0 * log10(outRms > 1e-7 ? outRms : 1e-7);
        _outSumSq = 0.0;
        _outN = 0;
        rb_flog(@"MeanVC2 路径 调用=%d 平均%.1fms 峰值%.1fms 缓冲=%.0fms 输出=%.1f dBFS 输入=%.1f dBFS 门=%.2f 输出增益=%.2f",
                blocks, avgMs, maxMs, pendingNow / 48.0, outDb,
                20.0 * log10(_zInRmsSm > 1e-7 ? _zInRmsSm : 1e-7), _zGateSm, _zOutGainSm);
        rb_log_footprint(@"MeanVC2推理中");
      }
    }

    // 切成 20ms 帧回吐，Zego 自定义采集就是这个粒度
    int off = 0;
    while (off < outN) {
      int take = (outN - off < RB_FRAME_OUT) ? (outN - off) : RB_FRAME_OUT;
      int16_t pcm[RB_FRAME_OUT];
      for (int i = 0; i < take; i++) {
        float v = out[off + i];
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        pcm[i] = (int16_t)(v * 32767.0f);
      }
      [self feedSidetone:pcm count:take];
      if (_inline) {
        // inline：写回延迟线，Zego 采集回调会把它当成"采集到的声音"发出去
        float f[RB_FRAME_OUT];
        for (int i = 0; i < take; i++) f[i] = (float)pcm[i] / 32768.0f;
        [self pushInlineOutput:f count:take];
        off += take;
        continue;
      }
      NSData *payload = [NSData dataWithBytes:pcm
                                       length:(NSUInteger)take * sizeof(int16_t)];
      FlutterMethodChannel *ch = _channel;
      dispatch_async(_pcmQueue, ^{
        if (ch) [ch invokeMethod:@"pcm" arguments:payload];
      });
      off += take;
    }
  }
  @synchronized(self) {
    _busy = NO;
  }
}

- (void)stopEngine {
  rb_flog(@"stopEngine 开始");
  // v33：收尾时把这一通的延迟体检结论打一行，下次真机排查直接看这句，
  // 不用再从几百行 RTF 里算。断流次数多 = 垫子不够；一直在 base+40ms = 抖动长。
  if (_zCallbacks > 0) {
    rb_flog(@"inline 收尾 回调=%d 次 最终延迟=%.0fms（基准 %.0fms）断流=%d 次 微洞=%d 次 节流=%d 次 溢丢=%d 样本 拼接=%d 次 硬砍=%d 次/%d 样本 输出增益=%.2f",
            _zCallbacks, _zDelay / 48.0, _zDelayBase / 48.0, _zUnderrunEvents,
            _zMicroGaps, _zPaceSleeps, _zOverflowDrops, _zSpliceCross, _zSpliceHard,
            _zSpliceDropped,
            _zOutGainSm);
  }
  if (_inline) {
    // 顺序很重要：先把闸门关掉（回调进来会立刻 return），再去撤销 SDK 回调，
    // 最后才销毁模型。反过来的话，Zego 音频线程可能在销毁 model 的同时还在跑一条。
    _inline = NO;
    _running = NO;
    [self rb_detachZegoInlineHandler];
    rb_flog(@"inline：已关闭 Zego 采集处理回调");
  }
  _playFmt = nil;
  if (_probePlayer) {
    @try { [_probePlayer stop]; } @catch (NSException *e) {}
    _probePlayer = nil;
  }
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (_selfPlayer) {
    @try {
      [_selfPlayer stop];
    } @catch (NSException *e) {
    }
    _selfPlayer = nil;
  }
  _sidPending = 0;
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  // 注意：_shifter / _ns / _nsBuf / _in16 / _out16 不在 stopEngine 里释放。
  // Zego 音频线程可能还停在上一帧 handleFloats 的半路（WSOLA 兜底路径会直接用
  // 它们），跨通话复用、startInlineEngine 里 reset，dealloc 统一销毁。
  // 销毁模型要等当前这一块推理跑完（_engLock），但采集回调不参与这把锁，
  // 所以这里最坏只等 26ms，不会像原来那样把音频线程连坐。
  // 锁序统一 self → _engLock（推理线程拿锁时并不持有 self），不会反序。
  // 模型跨通话保留（与前面 switchVoice 的复用设计一致）：只复位流状态，
  // 不销毁 103MB 的 ONNX 会话。否则挂断后再接听要重新装载 1~3 秒，
  // Dart 侧 enable 的超时会把这一通直接打回原声。
  // 真正销毁在 dealloc 或切到原声/换音色时由 switchVoice 完成。
  @synchronized(self) {
    [_engLock lock];
    if (_mv2) rb_meanvc2_reset(_mv2);
    [_engLock unlock];
  }
  // _nsBuf/_in16/_out16/_ns 同理由 dealloc 统一释放（见上）
  if (_zIn) {
    free(_zIn);
    _zIn = NULL;
  }
  if (_zOut) {
    free(_zOut);
    _zOut = NULL;
  }
  // v23：inline 的回调跑在 Zego 的音频线程上，stopEngine 返回的那一刻它可能还在半路。
  // 这里不再 free 这几块缓冲（合计不到 300KB），只复位游标，真正的释放在 dealloc。
  // 原来这里 free 掉 _zRing/_zIn48/_zOut48，理论上存在「挂断瞬间偶发闪退」的窗口。
  _zResPhase = 0.0;
  _zPrevTail = 0.0f;
  _zWasUnderrun = YES;
  @synchronized(self) {
    _zRead = 0;
    _zCount = 0;
    _zUnderrun = 0;
    _zCallbacks = 0;
    _zLoggedFirstOut = NO;
  }
  @synchronized(self) {
    if (_pend) {
      free(_pend);
      _pend = NULL;
    }
    _pendN = 0;
    _pendCap = 0;
    _busy = NO;
  }
  _cap = 0;
  _running = NO;
}

- (void)dealloc {
  // v4.0.56：漏关一次近距离熄屏会让整个 App 贴脸黑屏，析构时无条件还原
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  [UIDevice currentDevice].proximityMonitoringEnabled = NO;
  [_proxCover removeFromSuperview];
  if (_proxDimmed) [UIScreen mainScreen].brightness = _proxSavedBrightness;
  _proxCover = nil;
  // 顺序很重要：先摘回调、停引擎，再释放采集回调会碰到的缓冲。
  // 原来先 free 后 stopEngine，最后那一小段时间里 Zego 音频线程还能读写已释放内存。
  [self stopEngine];
  @synchronized(self) {
    [_engLock lock];
    if (_mv2) {
      rb_meanvc2_destroy(_mv2);
      _mv2 = NULL;
    }
    _mv2Ready = NO;
    _mv2Primed = NO;
    [_engLock unlock];
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  if (_in16) free(_in16);
  if (_out16) free(_out16);
  if (_nsBuf) free(_nsBuf);
  if (_zIn) free(_zIn);
  if (_zOut) free(_zOut);
  if (_zIn48) free(_zIn48);
  if (_zOut48) free(_zOut48);
  if (_zRing) free(_zRing);
  if (_zRouteObserverOn) {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:AVAudioSessionRouteChangeNotification
                                                  object:nil];
    _zRouteObserverOn = NO;
  }
}

@end
