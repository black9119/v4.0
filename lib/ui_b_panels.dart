import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'globals.dart';
import 'pressable.dart';
import 'zego_endpoint_store.dart';

/// B 端两块钱块 UI：音色选择弹层 + ID 控制面板。
///
/// 单独抽出来有两个原因：
///  1. 分开渲染/截图，改版能直接出对比图，不用为看一眼跑整台真机；
///  2. 页面里只管状态和调用，布局不会有第二份实现（避免"改一处漏一处"）。

/// 序号徽标配色：按音色下标固定取色，每次进来颜色都一样
const List<Color> kVoiceAccents = <Color>[
  Color(0xFF0A84FF),
  Color(0xFFFF9F0A),
  Color(0xFF30D158),
  Color(0xFFFF375F),
  Color(0xFF64D2FF),
  Color(0xFFBF5AF2),
  Color(0xFFFFD60A),
  Color(0xFF5E5CE6),
  Color(0xFFFF6482),
  Color(0xFF66D4CF),
  Color(0xFFAC8E68),
  Color(0xFF8E8E93),
];

Color voiceAccentFor(String id) {
  final int i =
      Globals.meanvc2VoiceModels.indexWhere((List<String> m) => m[0] == id);
  if (i < 0) return const Color(0xFF8E8E93);
  return kVoiceAccents[i % kVoiceAccents.length];
}

/// 音色选择弹层：顶部当前音色 + 原声全宽卡 + 双列网格 + 自动轮换
///
/// 原来是一长条平铺列表（25 行，滚很久才能到底），这里改成 2 列网格：
/// 一屏能看到 10 条以上，序号徽标带颜色，选中的描边高亮，扫一眼就能定位。
class VoicePickerSheet extends StatefulWidget {
  const VoicePickerSheet({
    super.key,
    required this.onPick,
    required this.onAutoChanged,
  });

  /// 选中音色（'' = 原声）
  final ValueChanged<String> onPick;
  final ValueChanged<bool> onAutoChanged;

  @override
  State<VoicePickerSheet> createState() => _VoicePickerSheetState();
}

class _VoicePickerSheetState extends State<VoicePickerSheet> {
  @override
  Widget build(BuildContext context) {
    final List<List<String>> models = Globals.meanvc2VoiceModels;
    // 小屏（iPhone SE 568pt）放不下 620，按屏幕高度收敛，弹层永远不贴顶
    final double screenH = MediaQuery.of(context).size.height;
    final double sheetH = screenH - 48 < 640 ? screenH - 48 : 640;
    return Container(
      height: sheetH,
      decoration: const BoxDecoration(
        color: Color(0xF21C1C1E),
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
              child: Row(
                children: <Widget>[
                  const Text(
                    '音色',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  Pressable(
                    onTap: () => Navigator.of(context).pop(),
                    child: const Text(
                      '完成',
                      style: TextStyle(color: Color(0xFF0A84FF), fontSize: 15),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 2),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      Globals.voiceModel.isEmpty
                          ? '当前：原声（不变声）'
                          : '当前：${Globals.voiceLabel(Globals.voiceModel)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Color(0xB3FFFFFF), fontSize: 13),
                    ),
                  ),
                  Text(
                    '${models.length} 个音色',
                    style: const TextStyle(
                        color: Color(0x66FFFFFF), fontSize: 12),
                  ),
                ],
              ),
            ),
            const Divider(color: Color(0x33FFFFFF), height: 12),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
              child: _offCard(),
            ),
            Expanded(
              child: Stack(
                children: <Widget>[
                  GridView.builder(
                    padding: const EdgeInsets.fromLTRB(14, 2, 14, 10),
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      childAspectRatio: 2.55,
                    ),
                    itemCount: models.length,
                    itemBuilder: (BuildContext bc, int i) =>
                        _voiceCard(i, models[i]),
                  ),
                  // 底部渐隐：滚到一半时最后一行不会被自动轮换栏生硬切断
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 22,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: <Color>[
                              Color(0x001C1C1E),
                              Color(0xF21C1C1E),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: Color(0x33FFFFFF), height: 1),
            _autoRow(),
          ],
        ),
      ),
    );
  }

  Widget _offCard() {
    final bool sel = Globals.voiceModel.isEmpty;
    return Pressable(
      onTap: () {
        widget.onPick('');
        Navigator.of(context).pop();
      },
      pressedScale: 0.98,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: sel ? const Color(0x330A84FF) : const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: sel ? const Color(0xFF0A84FF) : const Color(0x1FFFFFFF),
          ),
        ),
        child: Row(
          children: <Widget>[
            const Icon(CupertinoIcons.speaker_slash,
                color: Color(0xFFB0B0B5), size: 17),
            const SizedBox(width: 10),
            const Text('原声（关闭变声）',
                style: TextStyle(color: Colors.white, fontSize: 14)),
            const Spacer(),
            if (sel)
              const Icon(CupertinoIcons.checkmark,
                  color: Color(0xFF0A84FF), size: 15),
          ],
        ),
      ),
    );
  }

  Widget _voiceCard(int i, List<String> m) {
    final bool sel = Globals.voiceModel == m[0];
    final Color accent = kVoiceAccents[i % kVoiceAccents.length];
    final String num = (i + 1).toString().padLeft(2, '0');
    return Pressable(
      onTap: () {
        widget.onPick(m[0]);
        Navigator.of(context).pop();
      },
      pressedScale: 0.96,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: sel ? accent.withOpacity(0.22) : const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: sel ? accent : const Color(0x1FFFFFFF)),
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: accent.withOpacity(0.28),
                shape: BoxShape.circle,
              ),
              child: Text(
                num,
                style: TextStyle(
                  color: accent,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                m[1],
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
            if (sel) Icon(CupertinoIcons.checkmark, color: accent, size: 14),
          ],
        ),
      ),
    );
  }

  Widget _autoRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 6, 12, 8),
      child: Row(
        children: <Widget>[
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('自动轮换',
                    style: TextStyle(color: Colors.white, fontSize: 14)),
                SizedBox(height: 2),
                Text('每接通一次自动换下一个音色（相邻差异最大）',
                    style: TextStyle(color: Color(0x80FFFFFF), fontSize: 11)),
              ],
            ),
          ),
          CupertinoSwitch(
            value: Globals.autoVoiceEnabled,
            activeColor: const Color(0xFF34C759),
            onChanged: (bool v) {
              Globals.autoVoiceEnabled = v;
              widget.onAutoChanged(v);
              setState(() {});
            },
          ),
        ],
      ),
    );
  }
}

/// ID 控制面板：下拉选线路 + 右侧输入 AppID 与保存 + AppSign 折叠行 + 状态行
///
/// 线路 = AppID + AppSign 成对出现，只换 AppID 一定被拒，所以 AppSign 是必填项，
/// 但平时折叠起来（64 位十六进制，放显眼位置只会让人不敢点）。
class IdControlPanel extends StatefulWidget {
  const IdControlPanel({
    super.key,
    required this.onSelect,
    required this.onSave,
    this.canSwitch = true,
    this.busyText = '双端在线才可切换',
    this.statusPhase = 'idle',
    this.statusText = '',
    this.showSaveHint = true,
  });

  final ValueChanged<int> onSelect;
  final void Function(int appId, String appSign) onSave;
  final bool canSwitch;
  final String busyText;
  final String statusPhase;
  final String statusText;

  /// 旧版本只做界面（不落盘、不下发）时把这个关掉，按钮就是灰的
  final bool showSaveHint;

  @override
  State<IdControlPanel> createState() => _IdControlPanelState();
}

class _IdControlPanelState extends State<IdControlPanel> {
  static const Color _chip = Color(0xFF3A3A3C);

  final TextEditingController _idCtrl = TextEditingController();
  final TextEditingController _signCtrl = TextEditingController();
  bool _signOpen = false;

  @override
  void dispose() {
    _idCtrl.dispose();
    _signCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final int? appId = int.tryParse(_idCtrl.text.trim());
    final String sign = _signCtrl.text.trim();
    if (appId == null || appId <= 0) {
      _signOpen = true;
      setState(() {});
      return;
    }
    widget.onSave(appId, sign);
    setState(() {
      _idCtrl.clear();
      _signCtrl.clear();
      _signOpen = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final List<ZegoEndpoint> eps = ZegoEndpointStore.endpoints;
    final int idx = ZegoEndpointStore.current.clamp(0, eps.length - 1);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0x1FFFFFFF),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0x14FFFFFF)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const Text('ID 控制',
                      style: TextStyle(color: Colors.white, fontSize: 15)),
                  const Spacer(),
                  Text(
                    widget.busyText,
                    style:
                        const TextStyle(color: Color(0x66FFFFFF), fontSize: 11),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Container(
                      height: 38,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: _chip,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: idx,
                          isDense: true,
                          isExpanded: true,
                          borderRadius: BorderRadius.circular(10),
                          dropdownColor: const Color(0xFF2C2C2E),
                          icon: const Icon(CupertinoIcons.chevron_down,
                              color: Color(0xFF0A84FF), size: 14),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontFamily: AppFonts.family,
                            fontFamilyFallback: AppFonts.fallback,
                          ),
                          items: eps
                              .asMap()
                              .entries
                              .map((MapEntry<int, ZegoEndpoint> e) =>
                                  DropdownMenuItem<int>(
                                    value: e.key,
                                    child: Text(
                                      e.value.displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ))
                              .toList(),
                          onChanged: widget.canSwitch
                              ? (int? v) {
                                  if (v != null) widget.onSelect(v);
                                }
                              : null,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 76,
                    child: Container(
                      height: 38,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      decoration: BoxDecoration(
                        color: _chip,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: TextField(
                        controller: _idCtrl,
                        keyboardType: TextInputType.number,
                        enabled: widget.canSwitch,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontFamily: AppFonts.family,
                          fontFamilyFallback: AppFonts.fallback,
                        ),
                        decoration: const InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          hintText: 'AppID',
                          hintStyle: TextStyle(
                            color: Color(0x66FFFFFF),
                            fontSize: 12,
                            fontFamily: AppFonts.family,
                            fontFamilyFallback: AppFonts.fallback,
                          ),
                          contentPadding: EdgeInsets.symmetric(vertical: 11),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Pressable(
                    onTap: widget.canSwitch ? _submit : null,
                    pressedScale: 0.93,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 9),
                      decoration: BoxDecoration(
                        color: const Color(0xFF3A3A3C),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(CupertinoIcons.arrow_down_to_line,
                              color: widget.canSwitch
                                  ? const Color(0xFF0A84FF)
                                  : const Color(0x66FFFFFF),
                              size: 15),
                          const SizedBox(width: 5),
                          Text('保存',
                              style: TextStyle(
                                color: widget.canSwitch
                                    ? Colors.white
                                    : const Color(0x66FFFFFF),
                                fontSize: 13,
                              )),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  setState(() {
                    _signOpen = !_signOpen;
                  });
                },
                child: Row(
                  children: <Widget>[
                    Icon(
                      _signOpen
                          ? CupertinoIcons.chevron_up
                          : CupertinoIcons.chevron_down,
                      color: const Color(0x66FFFFFF),
                      size: 11,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _signOpen
                          ? '收起 AppSign'
                          : (widget.showSaveHint
                              ? 'AppSign（换新 AppID 时必填）'
                              : 'AppSign'),
                      style: const TextStyle(
                          color: Color(0x80FFFFFF), fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (_signOpen) ...<Widget>[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: _chip,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: TextField(
                    controller: _signCtrl,
                    enabled: widget.canSwitch,
                    maxLines: 1,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                    ),
                    decoration: const InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: 'AppSign（64 位十六进制）',
                      hintStyle: TextStyle(
                        color: Color(0x66FFFFFF),
                        fontSize: 12,
                        fontFamily: AppFonts.family,
                        fontFamilyFallback: AppFonts.fallback,
                      ),
                      contentPadding: EdgeInsets.symmetric(vertical: 10),
                    ),
                  ),
                ),
              ],
              if (widget.statusText.isNotEmpty) ...<Widget>[
                const SizedBox(height: 7),
                Row(
                  children: <Widget>[
                    Icon(
                      widget.statusPhase == 'failed'
                          ? CupertinoIcons.exclamationmark_circle_fill
                          : (widget.statusPhase == 'done'
                              ? CupertinoIcons.checkmark_circle_fill
                              : CupertinoIcons.clock),
                      color: widget.statusPhase == 'failed'
                          ? const Color(0xFFFF3B30)
                          : (widget.statusPhase == 'done'
                              ? const Color(0xFF34C759)
                              : const Color(0xFF0A84FF)),
                      size: 13,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        widget.statusText,
                        maxLines: 2,
                        style: TextStyle(
                          color: widget.statusPhase == 'failed'
                              ? const Color(0xFFFF3B30)
                              : const Color(0xFFB0B0B5),
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
