import 'package:flutter_test/flutter_test.dart';
import 'package:ios_voice_controller/phone_attribution.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('特服号码与手机号归属地查询', () async {
    expect(PhoneAttribution.isHotline('10086'), true);
    expect(PhoneAttribution.isHotline('10010'), true);
    expect(PhoneAttribution.isHotline('10000'), false);
    // 原生「最近通话」的归属地只显示「省 市」，不带运营商；特服号原生显示「未知」
    expect(await PhoneAttribution.lookup('10086'), '未知');
    expect(await PhoneAttribution.lookup('10010'), '未知');
    expect(await PhoneAttribution.lookup('13963800000'), '山东 烟台');
    expect(await PhoneAttribution.lookup('15653500000'), '山东 烟台');
    expect(await PhoneAttribution.lookup('0535-1234567'), '山东 烟台');
    expect(await PhoneAttribution.lookup('+86 138 0013 8000'), '北京');
  });
}
