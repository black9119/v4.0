import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_slidable/flutter_slidable.dart';

import 'globals.dart';
import 'ios_ui.dart';
import 'phone_attribution.dart';
import 'pressable.dart';

/// 最近通话（严格对齐用户提供的 iOS 12 原生 Phone「最近通话」截图）
///
/// 全部尺寸按 1242×2208 @3x = 414×736pt 逐像素实测，坐标以 body 顶（状态栏下）为 0：
///   分段控件 152.33×29，居中，y 7.33–36.33；「编辑」右缘 393.67、17pt 蓝
///   大标题「最近通话」34pt Bold，字形顶 52、左 21.67
///   列表顶线 96（全宽），行高 60.33，行内分隔线在行顶、左缩进 33.67
///   号码 17pt（左 34.67）、归属地 15pt 灰、时间 15pt 灰（右缘 360）、
///   ⓘ 21.5pt 蓝（右缘 393.67）；拨出/来电方向箭头 11.67pt（x 11–22.67）
///   原生这一页没有搜索框、没有头像、没有「主号」标签，全部去掉。
class RecordsScreen extends StatelessWidget {
  const RecordsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(child: const RecentCallsView()),
    );
  }
}

class RecentCallsView extends StatefulWidget {
  const RecentCallsView({super.key});

  @override
  State<RecentCallsView> createState() => _RecentCallsViewState();
}

class _RecentCallsViewState extends State<RecentCallsView> {
  static const Color _blue = IosTheme.blue;
  static const Color _grey = IosTheme.grey;
  static const Color _red = IosTheme.red;
  static const Color _separator = Color(0xFFC6C6C8);

  // ---- 原生实测几何（414×736pt）----
  static const double _segW = 152.33;
  static const double _segH = 29.0;
  static const double _segTop = 7.33;
  static const double _sidePad = 20.33;
  static const double _titleLeft = 21.67;
  static const double _titleTop = 50.4; // 34pt 行框顶（字形顶 52）
  static const double _listTop = 96.0;
  static const double _rowH = 60.33;
  static const double _arrowLeft = 11.0;
  static const double _arrowW = 11.67;
  static const double _sepInset = 33.67;

  List<CallRecord> _records = <CallRecord>[];
  int _filter = 0; // 0 所有通话 / 1 未接来电
  final Map<String, String> _attr = <String, String>{};
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    _load();
    // 呼出记录 5 分钟伪装窗口到期后自动恢复真实号码
    _refreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final List<CallRecord> list = await Globals.loadRecords();
    if (!mounted) return;
    setState(() => _records = list);
  }

  List<CallRecord> get _visible {
    return _records.where((CallRecord r) {
      if (_filter == 1 && r.answered) return false;
      return true;
    }).toList();
  }

  /// 归属地异步查询，结果进缓存；未回来之前显示空串（不留占位灰条）。
  String _attrOf(String number) {
    final String? v = _attr[number];
    if (v != null) return v;
    _attr[number] = '';
    PhoneAttribution.lookup(number).then((String s) {
      if (mounted) setState(() => _attr[number] = s);
    });
    return '';
  }

  /// 11 位手机号按原生 3-4-4 分组；其它（固话、特服号）原样显示。
  String _groupNumber(String raw) {
    final String d = raw.replaceAll(RegExp(r'[^0-9]'), '');
    if (d.length == 11 && d.startsWith('1') && d == raw) {
      return '${d.substring(0, 3)} ${d.substring(3, 7)} ${d.substring(7)}';
    }
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        // 「编辑」：右侧，与分段控件同一中线
        Positioned(
          right: _sidePad,
          top: _segTop + 5.8,
          height: _segH,
          child: Pressable(
            haptic: false,
            onTap: () {},
            child: const Text(
              '编辑',
              style: TextStyle(
                color: _blue,
                fontFamily: '.SF UI Text',
                fontFamilyFallback: <String>['PingFang SC'],
                fontSize: 17,
                fontWeight: FontWeight.w400,
                height: 1.0,
                letterSpacing: 0,
              ),
            ),
          ),
        ),

        // 居中分段控件（iOS 12 样式：选中蓝底白字 + 白底蓝字，整体 1pt 蓝边）
        Positioned(
          top: _segTop,
          left: 0,
          right: 0,
          height: _segH,
          child: Center(child: _buildSegmented()),
        ),

        // 大标题 34pt Bold
        const Positioned(
          left: _titleLeft,
          top: _titleTop,
          child: Text(
            '最近通话',
            style: TextStyle(
              color: Colors.black,
              fontFamily: '.SF UI Display',
              fontFamilyFallback: <String>['PingFang SC'],
              fontSize: 34,
              fontWeight: FontWeight.w700,
              height: 1.0,
              letterSpacing: 0.4,
            ),
          ),
        ),

        // 列表：顶线全宽，行高 60.33，行内顶线左缩进 33.67
        Positioned(
          left: 0,
          right: 0,
          top: _listTop,
          bottom: 0,
          child: Column(
            children: <Widget>[
              Container(height: 0.5, color: _separator),
              Expanded(
                child: _visible.isEmpty
                    ? const Center(
                        child: Text(
                          '暂无通话记录',
                          style: TextStyle(
                            color: _grey,
                            fontFamily: '.SF UI Text',
                            fontFamilyFallback: <String>['PingFang SC'],
                            fontSize: 20,
                            height: 1.0,
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: EdgeInsets.zero,
                        itemExtent: _rowH,
                        itemCount: _visible.length,
                        itemBuilder: (BuildContext context, int index) =>
                            _buildRow(_visible[index]),
                      ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ================= 分段控件 =================
  Widget _buildSegmented() {
    return Container(
      width: _segW,
      height: _segH,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8.5),
        border: Border.all(color: _blue, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: <Widget>[
          _segCell('所有通话', 0),
          _segCell('未接来电', 1),
        ],
      ),
    );
  }

  Widget _segCell(String text, int value) {
    final bool active = _filter == value;
    return Expanded(
      child: Pressable(
        onTap: () => setState(() => _filter = value),
        haptic: false,
        child: Container(
          color: active ? _blue : Colors.white,
          alignment: Alignment.center,
          child: Text(
            text,
            style: TextStyle(
              color: active ? Colors.white : _blue,
              fontFamily: '.SF UI Text',
              fontFamilyFallback: <String>['PingFang SC'],
              fontSize: 13,
              fontWeight: FontWeight.w600,
              height: 1.0,
              letterSpacing: 0,
            ),
          ),
        ),
      ),
    );
  }

  // ================= 单条记录 =================
  Widget _buildRow(CallRecord record) {
    final bool missed = !record.answered;
    final String number = _groupNumber(Globals.displayNumber(record));

    return Slidable(
      key: ValueKey<String>(record.id),
      endActionPane: ActionPane(
        motion: const ScrollMotion(),
        extentRatio: 0.22,
        children: <Widget>[
          CustomSlidableAction(
            onPressed: (BuildContext context) => _deleteRecord(record),
            backgroundColor: _red,
            child: const Center(
              child: Text(
                '删除',
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: '.SF UI Text',
                  fontFamilyFallback: <String>['PingFang SC'],
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  height: 1.0,
                ),
              ),
            ),
          ),
        ],
      ),
      child: Column(
        children: <Widget>[
          Container(
            height: 0.5,
            margin: const EdgeInsets.only(left: _sepInset),
            color: _separator,
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: _arrowLeft, right: _sidePad),
              child: Row(
                children: <Widget>[
                  // 方向箭头占位：无论有没有箭头，号码起点都在 34.67pt
                  SizedBox(
                    width: _arrowW,
                    child: missed
                        ? null
                        : Icon(
                            record.direction == 'in'
                                ? CupertinoIcons.phone_fill_arrow_down_left
                                : CupertinoIcons.phone_fill_arrow_up_right,
                            color: _grey,
                            size: _arrowW,
                          ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Transform.translate(
                      offset: const Offset(0, -0.2),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            number,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: missed ? _red : Colors.black,
                              fontFamily: '.SF UI Text',
                              fontFamilyFallback: <String>['PingFang SC'],
                              fontSize: 17,
                              fontWeight: FontWeight.w400,
                              height: 1.0,
                              letterSpacing: 0,
                            ),
                          ),
                          const SizedBox(height: 4.7),
                          Text(
                            _attrOf(record.number),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: _grey,
                              fontFamily: '.SF UI Text',
                              fontFamilyFallback: <String>['PingFang SC'],
                              fontSize: 15,
                              fontWeight: FontWeight.w400,
                              height: 1.0,
                              letterSpacing: 0,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    Globals.formatRecordTime(record.time),
                    style: const TextStyle(
                      color: _grey,
                      fontFamily: '.SF UI Text',
                      fontFamilyFallback: <String>['PingFang SC'],
                      fontSize: 15,
                      fontWeight: FontWeight.w400,
                      height: 1.0,
                      letterSpacing: 0,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Icon(CupertinoIcons.info_circle, color: _blue, size: 22.5),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 左滑删除：移除单条记录并刷新列表。
  Future<void> _deleteRecord(CallRecord record) async {
    await Globals.deleteCallRecord(record.id);
    if (!mounted) return;
    setState(() {
      _records.removeWhere((CallRecord r) => r.id == record.id);
    });
  }
}
