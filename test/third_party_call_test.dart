import 'package:flutter_test/flutter_test.dart';
import 'package:ios_voice_controller/third_party_call.dart';

void main() {
  test('运营商来电/拨出/接通都算真实通话事件', () {
    expect(ThirdPartyCall.isCarrierKind('carrierIncoming'), isTrue);
    expect(ThirdPartyCall.isCarrierKind('carrierOutgoing'), isTrue);
    expect(ThirdPartyCall.isCarrierKind('carrierAnswered'), isTrue);
    expect(ThirdPartyCall.isCarrierKind('carrierEnded'), isFalse);
  });

  test('真实通话事件必须结束本通，carrierEnded 与 sessionResumed 不结束', () {
    expect(ThirdPartyCall.mustEndOurCall('carrierIncoming'), isTrue);
    expect(ThirdPartyCall.mustEndOurCall('sessionInterrupted'), isTrue);
    // 真实通话已经结束、会话恢复：本通早就收过了，不能再触发一次收尾
    expect(ThirdPartyCall.mustEndOurCall('carrierEnded'), isFalse);
    expect(ThirdPartyCall.mustEndOurCall('sessionResumed'), isFalse);
    expect(ThirdPartyCall.mustEndOurCall('unknown'), isFalse);
  });

  test('结束原因区分来电与别的抢占', () {
    expect(ThirdPartyCall.endReason('carrierIncoming'), 'carrier_incoming');
    expect(ThirdPartyCall.endReason('carrierAnswered'), 'carrier_incoming');
    expect(ThirdPartyCall.endReason('sessionInterrupted'), 'audio_interrupted');
  });

  test('对端提示文案按原因区分', () {
    expect(ThirdPartyCall.peerEndedText('carrier_incoming'), '对方有来电，通话已结束');
    expect(ThirdPartyCall.peerEndedText('audio_interrupted'), '对方音频被打断，通话已结束');
    expect(ThirdPartyCall.peerEndedText(''), '对方音频被打断，通话已结束');
  });
}
