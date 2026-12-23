import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_slidable/flutter_slidable.dart';

import 'app_fonts.dart';
import 'globals.dart';
import 'ios_ui.dart';
import 'pressable.dart';

/// 最近通话（对齐 iOS 原生 Phone「最近通话」界面）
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
  static const Color _separator = Color(0xFFE5E5EA);
  static const Color _badgeBg = Color(0xFFE5E5EA);

  // 原生实测（414×896pt）
  static const double _rowHeight = 69.5;
  static const double _avatarSize = 45;

  List<CallRecord> _records = <CallRecord>[];
  int _filter = 0; // 0 所有通话 / 1 未接来电
  String _keyword = '';
  final TextEditingController _searchController = TextEditingController();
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
    _searchController.dispose();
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
      if (_keyword.isNotEmpty && !r.number.contains(_keyword)) return false;
      return true;
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        // 「编辑」：左 20pt，17pt 蓝字
        Positioned(
          left: 20,
          top: 6,
          height: 32,
          child: Center(
            child: Pressable(
              haptic: false,
              onTap: () {},
              child: const Text('编辑', style: IosTheme.navBlue),
            ),
          ),
        ),

        // 居中分段控件：151.5×31.5pt，外底 #1C1C1E，选中块 #5B5A5F
        Positioned(
          top: 6,
          left: 0,
          right: 0,
          height: 31.5,
          child: Center(child: _buildSegmented()),
        ),

        // 大标题「最近通话」34pt Bold
        const Positioned(
          left: 20,
          top: 46,
          child: Text('最近通话', style: IosTheme.largeTitle),
        ),

        // 搜索框 374×36，y=145
        Positioned(
          left: 20,
          right: 20,
          top: 97,
          height: 36,
          child: IosSearchBar(
            controller: _searchController,
            onChanged: (String v) => setState(() => _keyword = v),
          ),
        ),

        // 列表：首行从 y=180.5 开始，行高 69.5pt
        Positioned(
          left: 0,
          right: 0,
          top: 132.5,
          bottom: 0,
          child: _visible.isEmpty
              ? const Center(
                  child: Text(
                    '暂无通话记录',
                    style: TextStyle(
                      color: IosTheme.dimGrey,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                      fontSize: 20,
                      fontWeight: FontWeight.w400,
                      height: 1.0,
                    ),
                  ),
                )
              : ListView.builder(
                  padding: EdgeInsets.zero,
                  itemExtent: _rowHeight,
                  itemCount: _visible.length,
                  itemBuilder: (BuildContext context, int index) {
                    return _buildRow(_visible[index]);
                  },
                ),
        ),
      ],
    );
  }

  // ================= 顶部胶囊分段控件 =================
  Widget _buildSegmented() {
    return Container(
      width: 151.5,
      height: 31.5,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: IosTheme.field,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        children: <Widget>[
          _segItem('所有通话', 0),
          _segItem('未接来电', 1),
        ],
      ),
    );
  }

  Widget _segItem(String text, int value) {
    final bool active = _filter == value;
    return Pressable(
      onTap: () => setState(() => _filter = value),
      pressedScale: 0.95,
      child: SizedBox(
        width: 73.75,
        height: 27.5,
        child: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            // 原生选中块：71×27.5pt、全圆角；首段贴左、次段贴右
            if (active)
              Align(
                alignment: value == 0 ? Alignment.centerLeft : Alignment.centerRight,
                child: Container(
                  width: 71,
                  height: 27.5,
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            Text(
              text,
              style: TextStyle(
                color: Colors.black,
                fontFamily: AppFonts.family,
                fontFamilyFallback: AppFonts.fallback,
                fontSize: 13,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                height: 1.0,
                letterSpacing: 0,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ================= 单条记录 =================
  Widget _buildRow(CallRecord record) {
    final bool missed = !record.answered;
    final String subline = missed
        ? '未接通'
        : '电话 · ${Globals.formatDuration(record.duration)}';

    // iOS 原生「最近通话」左滑删除：从右往左滑，右侧滑出红色「删除」按钮。
    return Slidable(
      key: ValueKey<String>(record.id),
      endActionPane: ActionPane(
        motion: const ScrollMotion(),
        extentRatio: 0.22,
        children: <Widget>[
          CustomSlidableAction(
            onPressed: (BuildContext context) => _deleteRecord(record),
            backgroundColor: const Color(0xFFFF3B30),
            child: const Center(
              child: Text(
                '删除',
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  height: 1.0,
                ),
              ),
            ),
          ),
        ],
      ),
      child: SizedBox(
        height: _rowHeight,
        child: Column(
        children: <Widget>[
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 20, right: 20),
              child: Row(
                children: <Widget>[
                  // 45pt 原生默认头像
                  const NativeAvatar(size: _avatarSize),
                  const SizedBox(width: 10),
                  // 号码 + 副行（整组垂直居中）
                  Expanded(
                    child: Transform.translate(
                      offset: const Offset(0, -0.5),
                      child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          height: 20,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              Globals.displayNumber(record),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: missed ? _red : Colors.black,
                                fontFamily: AppFonts.family,
                                fontFamilyFallback: AppFonts.fallback,
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                height: 1.0,
                                letterSpacing: 0,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        SizedBox(
                          height: 20,
                          child: Row(
                            children: <Widget>[
                              // 原生：接通/拨出的记录前面带电话方向小图标（实心）；未接不显示
                              if (!missed) ...<Widget>[
                                SizedBox(
                                  width: 14,
                                  child: Center(
                                    child: Icon(
                                      record.direction == 'in'
                                          ? CupertinoIcons.phone_fill_arrow_down_left
                                          : CupertinoIcons.phone_fill_arrow_up_right,
                                      color: _grey,
                                      size: 12.5,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              _buildSimBadge(),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  subline,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: _grey,
                                    fontFamily: AppFonts.family,
                                    fontFamilyFallback: AppFonts.fallback,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w400,
                                    height: 1.0,
                                    letterSpacing: 0,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 时间 15pt 灰
                  Text(
                    Globals.formatRecordTime(record.time),
                    style: const TextStyle(
                      color: _grey,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                      fontSize: 15,
                      fontWeight: FontWeight.w400,
                      height: 1.0,
                      letterSpacing: 0,
                    ),
                  ),
                  const SizedBox(width: 4.5),
                  // 蓝色 ⓘ（原生 ink 21.5pt，对应 Cupertino 图标 25.5）
                  Transform.translate(
                    offset: const Offset(0.75, 1.75),
                    child: const Icon(CupertinoIcons.info_circle, color: _blue, size: 25.5),
                  ),
                ],
              ),
            ),
          ),
          // 分隔线：左缩进 75pt，延伸到右边缘，#323232
          Container(
            height: 0.5,
            margin: const EdgeInsets.only(left: 75),
            color: _separator,
          ),
        ],
      ),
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

  /// 原生「主号/副号」小标签：灰底 #464548 + 黑字 10pt，高 13pt
  Widget _buildSimBadge() {
    return Container(
      height: 13,
      padding: const EdgeInsets.symmetric(horizontal: 2.5),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: _badgeBg,
        borderRadius: BorderRadius.circular(3.5),
      ),
      child: Text(
        Globals.currentPort,
        style: const TextStyle(
          color: Colors.black,
          fontFamily: AppFonts.family,
          fontFamilyFallback: AppFonts.fallback,
          fontSize: 10,
          fontWeight: FontWeight.w500,
          height: 1.0,
          letterSpacing: 0,
        ),
      ),
    );
  }
}