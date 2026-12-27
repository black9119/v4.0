/// 第三方通话（运营商来电 / 自己拨出的蜂窝电话 / 其他 App 抢音频会话）的判定。
///
/// 我们这通走 Zego，不是 CallKit 通话：系统遇到真实来电只会把音频会话收走，
/// 既不会通知对端，也不会给我们「被保持」的回调。所以来电必须自己判、自己收尾。
/// 这里只放纯函数，方便单测；具体收尾动作在 A/B 两个通话页里。
class ThirdPartyCall {
  const ThirdPartyCall._();

  /// 真实（蜂窝）通话相关的事件：来电铃响、本机拨出、已接通。
  /// 注意 `carrierEnded` 不在此列 —— 那是真实通话结束，我们这通早就收过了，
  /// 再收一次会把界面状态搅乱。
  static bool isCarrierKind(String kind) {
    return kind == 'carrierIncoming' ||
        kind == 'carrierOutgoing' ||
        kind == 'carrierAnswered';
  }

  /// 会话被系统收走（运营商来电、闹钟、Siri、其他 App 抢占）。
  static bool isSessionInterrupted(String kind) => kind == 'sessionInterrupted';

  /// 这个事件是否意味着「本通必须立刻结束」。
  ///
  /// 判据只有一条：麦克风还在不在我们手里。两种事件都代表已经不在，
  /// 所以无论是运营商来电还是别的抢占，都不能继续挂着显示「通话中」。
  static bool mustEndOurCall(String kind) {
    return isCarrierKind(kind) || isSessionInterrupted(kind);
  }

  /// 发给对端的结束原因，用于对端日志与提示文案。
  static String endReason(String kind) {
    return isCarrierKind(kind) ? 'carrier_incoming' : 'audio_interrupted';
  }

  /// 对端来电时给用户看的提示（A 端收到 B 端因来电结束本通时，B 端同理）。
  static String peerEndedText(String reason) {
    return reason == 'carrier_incoming' ? '对方有来电，通话已结束' : '对方音频被打断，通话已结束';
  }
}
