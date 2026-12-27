import 'package:flutter_test/flutter_test.dart';
import 'package:ios_voice_controller/zego_endpoint_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ZegoEndpointStore.debugReset();
    await ZegoEndpointStore.load();
  });

  test('默认只有内置线路，选中的就是 4.0/5.0 原来那套', () {
    expect(ZegoEndpointStore.endpoints.length, 1);
    expect(ZegoEndpointStore.current, 0);
    expect(ZegoEndpointStore.active.appId, 491443522);
    expect(ZegoEndpointStore.active.appSign.isNotEmpty, true);
    expect(ZegoEndpointStore.active.isValid, true);
  });

  test('新增线路：同 appId 原地更新，不同 appId 追加', () async {
    final int a = await ZegoEndpointStore.upsert('线路', 111111, 'signA');
    final int b = await ZegoEndpointStore.upsert('线路', 222222, 'signB');
    expect(a, 1);
    expect(b, 2);
    final int a2 = await ZegoEndpointStore.upsert('线路', 111111, 'signA2');
    expect(a2, 1);
    expect(ZegoEndpointStore.endpoints.length, 3);
    expect(ZegoEndpointStore.endpoints[1].appSign, 'signA2');
  });

  test('切换成功后 markGood：current/lastGood 一起更新，pending 清空', () async {
    await ZegoEndpointStore.upsert('线路', 222222, 'signB');
    await ZegoEndpointStore.beginPending(1, 'n1');
    expect(ZegoEndpointStore.pending, 1);
    await ZegoEndpointStore.markGood(1);
    expect(ZegoEndpointStore.current, 1);
    expect(ZegoEndpointStore.lastGood, 1);
    expect(ZegoEndpointStore.pending, null);
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('zego_endpoint_pending'), null);
  });

  test('切换途中被杀：冷启动自动回滚到上一条可用线路', () async {
    await ZegoEndpointStore.upsert('线路', 222222, 'signB');
    await ZegoEndpointStore.markGood(0);
    await ZegoEndpointStore.beginPending(1, 'n2');
    // 模拟 App 被杀后重新进：只把静态状态清掉，prefs 留着
    ZegoEndpointStore.debugReset();
    await ZegoEndpointStore.load();
    expect(ZegoEndpointStore.current, 0);
    expect(ZegoEndpointStore.pending, null);
  });

  test('内置线路不可删', () async {
    await ZegoEndpointStore.upsert('线路', 222222, 'signB');
    await ZegoEndpointStore.removeAt(0);
    expect(ZegoEndpointStore.endpoints.length, 2);
    await ZegoEndpointStore.removeAt(1);
    expect(ZegoEndpointStore.endpoints.length, 1);
  });

  test('展示名只露 AppID 尾号，不含 AppSign', () {
    const ZegoEndpoint ep = ZegoEndpoint('线路', 491443522, 'secret-sign');
    expect(ep.displayName.contains('secret'), false);
    expect(ep.displayName.contains('3522'), true);
  });
}
