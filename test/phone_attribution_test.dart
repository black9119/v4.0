import 'package:flutter_test/flutter_test.dart';
import 'package:ios_voice_controller/phone_attribution.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('特服号码与手机号归属地查询', () async {
    expect(PhoneAttribution.isHotline('10086'), true);
    expect(PhoneAttribution.isHotline('10010'), true);
    expect(PhoneAttribution.isHotline('10000'), false);
    expect(await PhoneAttribution.lookup('10086'), '中国移动客服热线');
    expect(await PhoneAttribution.lookup('10010'), '中国联通客服热线');
    expect(await PhoneAttribution.lookup('13963800000'), '山东 烟台 · 中国移动');
    expect(await PhoneAttribution.lookup('15653500000'), '山东 烟台 · 中国联通');
    expect(await PhoneAttribution.lookup('0535-1234567'), '座机 · 烟台');
    expect(await PhoneAttribution.lookup('+86 138 0013 8000'), '北京 · 中国移动');
  });
}
