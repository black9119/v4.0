import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

/// 离线号码归属地查询。
///
/// - 手机号：读取包内 `assets/phone/phone.dat`，按前 7 位二分查找省/市/运营商
/// - 10086 / 10010 等特服号码：直接返回运营商客服名称
/// - 座机：内置常用区号表，返回 `座机 · 城市`
class PhoneAttribution {
  static const String _dbAsset = 'assets/phone/phone.dat';
  static Uint8List? _db;
  static int _firstIndex = 0;
  static int _recordCount = 0;

  static const Map<int, String> _cardTypes = <int, String>{
    0x01: '中国移动',
    0x02: '中国联通',
    0x03: '中国电信',
    0x04: '中国电信',
    0x05: '中国联通',
    0x06: '中国移动',
    0x07: '中国广电',
    0x08: '中国广电',
  };

  static const Map<String, String> _specialNumbers = <String, String>{
    '10086': '中国移动客服热线',
    '10010': '中国联通客服热线',
    '10000': '中国电信客服热线',
    '10001': '中国电信客服热线',
    '10085': '中国移动外呼热线',
    '10016': '中国联通外呼热线',
    '10015': '中国联通投诉热线',
    '10018': '中国联通贵宾热线',
    '10011': '中国联通充值热线',
    '12345': '政务服务便民热线',
    '12315': '消费者投诉举报热线',
    '110': '报警服务台',
    '120': '急救中心',
    '119': '火警',
    '122': '交通事故报警',
    '114': '号码百事通',
  };

  /// 常用座机区号（省会和主要城市）。
  static const Map<String, String> _areaCodes = <String, String>{
    '010': '北京', '021': '上海', '022': '天津', '023': '重庆',
    '024': '沈阳', '025': '南京', '027': '武汉', '028': '成都', '029': '西安',
    // 河北
    '0310': '邯郸', '0311': '石家庄', '0312': '保定', '0313': '张家口',
    '0314': '承德', '0315': '唐山', '0316': '廊坊', '0317': '沧州',
    '0318': '衡水', '0319': '邢台', '0335': '秦皇岛',
    // 山西 / 内蒙古
    '0351': '太原', '0352': '大同', '0353': '阳泉', '0354': '晋中',
    '0355': '长治', '0356': '晋城', '0357': '临汾', '0358': '吕梁',
    '0359': '运城', '0349': '朔州', '0350': '忻州',
    '0471': '呼和浩特', '0472': '包头', '0473': '乌海', '0474': '集宁',
    '0475': '通辽', '0476': '赤峰', '0477': '鄂尔多斯', '0478': '巴彦淖尔',
    '0479': '锡林浩特', '0482': '乌兰浩特', '0483': '阿拉善',
    // 辽宁 / 吉林 / 黑龙江
    '0411': '大连', '0412': '鞍山', '0413': '抚顺', '0414': '本溪',
    '0415': '丹东', '0416': '锦州', '0417': '营口', '0418': '阜新',
    '0419': '辽阳', '0421': '朝阳', '0427': '盘锦', '0429': '葫芦岛',
    '0431': '长春', '0432': '吉林', '0433': '延吉', '0434': '四平',
    '0435': '通化', '0436': '白城', '0437': '辽源', '0438': '松原', '0439': '白山',
    '0451': '哈尔滨', '0452': '齐齐哈尔', '0453': '牡丹江', '0454': '佳木斯',
    '0455': '绥化', '0456': '黑河', '0457': '大兴安岭', '0458': '伊春',
    '0459': '大庆', '0464': '七台河', '0467': '鸡西', '0468': '鹤岗', '0469': '双鸭山',
    // 江苏 / 安徽 / 浙江 / 福建 / 江西
    '0510': '无锡', '0511': '镇江', '0512': '苏州', '0513': '南通',
    '0514': '扬州', '0515': '盐城', '0516': '徐州', '0517': '淮安',
    '0518': '连云港', '0519': '常州', '0523': '泰州', '0527': '宿迁',
    '0551': '合肥', '0552': '蚌埠', '0553': '芜湖', '0554': '淮南',
    '0555': '马鞍山', '0556': '安庆', '0557': '宿州', '0558': '阜阳',
    '0559': '黄山', '0561': '淮北', '0562': '铜陵', '0563': '宣城',
    '0564': '六安', '0565': '巢湖', '0566': '池州',
    '0570': '衢州', '0571': '杭州', '0572': '湖州', '0573': '嘉兴',
    '0574': '宁波', '0575': '绍兴', '0576': '台州', '0577': '温州',
    '0578': '丽水', '0579': '金华', '0580': '舟山',
    '0591': '福州', '0592': '厦门', '0593': '宁德', '0594': '莆田',
    '0595': '泉州', '0596': '漳州', '0597': '龙岩', '0598': '三明', '0599': '南平',
    '0791': '南昌', '0792': '九江', '0793': '上饶', '0794': '抚州',
    '0795': '宜春', '0796': '吉安', '0797': '赣州', '0798': '景德镇',
    '0799': '萍乡', '0701': '鹰潭', '0790': '新余',
    // 山东 / 河南 / 湖北 / 湖南 / 广东 / 广西 / 海南
    '0531': '济南', '0532': '青岛', '0533': '淄博', '0534': '德州',
    '0535': '烟台', '0536': '潍坊', '0537': '济宁', '0538': '泰安',
    '0539': '临沂', '0543': '滨州', '0546': '东营', '0631': '威海',
    '0632': '枣庄', '0633': '日照', '0634': '莱芜', '0635': '聊城',
    '0370': '商丘', '0371': '郑州', '0372': '安阳', '0373': '新乡',
    '0374': '许昌', '0375': '平顶山', '0376': '信阳', '0377': '南阳',
    '0378': '开封', '0379': '洛阳', '0391': '焦作', '0392': '鹤壁',
    '0393': '濮阳', '0394': '周口', '0395': '漯河', '0396': '驻马店',
    '0398': '三门峡', '0390': '济源',
    '0710': '襄阳', '0711': '鄂州', '0712': '孝感', '0713': '黄冈',
    '0714': '黄石', '0715': '咸宁', '0716': '荆州', '0717': '宜昌',
    '0718': '恩施', '0719': '十堰', '0722': '随州', '0724': '荆门', '0728': '仙桃',
    '0730': '岳阳', '0731': '长沙', '0732': '湘潭', '0733': '株洲',
    '0734': '衡阳', '0735': '郴州', '0736': '常德', '0737': '益阳',
    '0738': '娄底', '0739': '邵阳', '0743': '吉首', '0744': '张家界',
    '0745': '怀化', '0746': '永州',
    '0751': '韶关', '0752': '惠州', '0753': '梅州', '0754': '汕头',
    '0755': '深圳', '0756': '珠海', '0757': '佛山', '0758': '肇庆',
    '0759': '湛江', '0760': '中山', '0762': '河源', '0763': '清远',
    '0766': '云浮', '0768': '潮州', '0769': '东莞', '0660': '汕尾',
    '0662': '阳江', '0663': '揭阳', '0668': '茂名',
    '0771': '南宁', '0772': '柳州', '0773': '桂林', '0774': '梧州',
    '0775': '玉林', '0776': '百色', '0777': '钦州', '0778': '河池', '0779': '北海',
    '0898': '海口',
    // 四川 / 贵州 / 云南 / 西藏
    '0812': '攀枝花', '0813': '自贡', '0816': '绵阳', '0817': '南充', '0818': '达州',
    '0825': '遂宁', '0826': '广安', '0827': '巴中', '0830': '泸州',
    '0831': '宜宾', '0832': '内江', '0833': '乐山', '0834': '西昌',
    '0835': '雅安', '0836': '康定', '0837': '马尔康', '0838': '德阳', '0839': '广元',
    '0851': '贵阳', '0852': '遵义', '0853': '安顺', '0854': '都匀',
    '0855': '凯里', '0856': '铜仁', '0857': '毕节', '0858': '六盘水',
    '0870': '昭通', '0871': '昆明', '0872': '大理', '0873': '个旧',
    '0874': '曲靖', '0875': '保山', '0876': '文山', '0877': '玉溪',
    '0878': '楚雄', '0879': '普洱', '0883': '临沧', '0886': '怒江',
    '0887': '香格里拉', '0888': '丽江', '0891': '拉萨', '0892': '日喀则',
    '0893': '山南', '0894': '林芝', '0895': '昌都', '0896': '那曲', '0897': '阿里',
    // 西北
    '0931': '兰州', '0932': '定西', '0933': '平凉', '0934': '庆阳',
    '0935': '武威', '0936': '张掖', '0937': '酒泉', '0938': '天水',
    '0939': '陇南', '0941': '甘南', '0943': '白银',
    '0951': '银川', '0952': '石嘴山', '0953': '吴忠', '0954': '固原', '0955': '中卫',
    '0971': '西宁', '0972': '海东', '0973': '黄南', '0974': '海南州',
    '0975': '果洛', '0976': '玉树', '0977': '海西',
    '0991': '乌鲁木齐', '0992': '奎屯', '0993': '石河子', '0994': '昌吉',
    '0995': '吐鲁番', '0996': '库尔勒', '0997': '阿克苏', '0998': '喀什', '0999': '伊宁',
  };

  /// 是否本次需求中的 10086 / 10010 特服语音。
  static bool isHotline(String input) {
    final String n = _digits(input);
    return n == '10086' || n == '10010';
  }

  static Future<String> lookup(String input) async {
    final String number = _digits(input);
    if (number.isEmpty) return '';

    final String? special = _specialNumbers[number];
    if (special != null) return special;

    // 手机号：11 位 1 开头，前 7 位查离线号段库。
    if (number.length == 11 && number.startsWith('1')) {
      try {
        await _ensureLoaded();
        final Uint8List? db = _db;
        if (db != null) {
          final String? found = _lookupMobile(db, number.substring(0, 7));
          if (found != null && found.isNotEmpty) return found;
        }
      } catch (_) {}
      return '中国大陆手机号';
    }

    if (number.startsWith('0')) {
      for (final int len in <int>[4, 3]) {
        if (number.length > len) {
          final String city = _areaCodes[number.substring(0, len)] ?? '';
          if (city.isNotEmpty) return '座机 · $city';
        }
      }
      return '座机';
    }

    if (number.startsWith('400') || number.startsWith('800')) {
      return '全国服务热线';
    }
    return '归属地未知';
  }

  static Future<void> _ensureLoaded() async {
    if (_db != null) return;
    final ByteData data = await rootBundle.load(_dbAsset);
    final Uint8List bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    if (bytes.length < 8) throw StateError('phone.dat 损坏');
    final ByteData bd = ByteData.sublistView(bytes);
    final int first = bd.getInt32(4, Endian.little);
    if (first < 8 || first >= bytes.length) throw StateError('phone.dat 索引异常');
    _firstIndex = first;
    _recordCount = (bytes.length - first) ~/ 9;
    _db = bytes;
  }

  static String? _lookupMobile(Uint8List db, String prefixText) {
    final int target = int.tryParse(prefixText) ?? -1;
    if (target < 0) return null;
    final ByteData bd = ByteData.sublistView(db);
    int lo = 0;
    int hi = _recordCount - 1;
    while (lo <= hi) {
      final int mid = (lo + hi) >> 1;
      final int off = _firstIndex + mid * 9;
      if (off + 9 > db.length) break;
      final int cur = bd.getInt32(off, Endian.little);
      if (cur == target) {
        final int recOff = bd.getInt32(off + 4, Endian.little);
        if (recOff < 8 || recOff >= _firstIndex) return null;
        final int cardType = db[off + 8];
        int end = recOff;
        while (end < _firstIndex && db[end] != 0) {
          end++;
        }
        final String raw =
            utf8.decode(db.sublist(recOff, end), allowMalformed: true);
        final List<String> parts = raw.split('|');
        final String province = parts.isNotEmpty ? parts[0] : '';
        final String city = parts.length > 1 ? parts[1] : '';
        final String location =
            (city.isEmpty || city == province) ? province : '$province $city';
        final String carrier = _cardTypes[cardType] ?? '';
        if (location.isEmpty) return carrier;
        if (carrier.isEmpty) return location;
        return '$location · $carrier';
      }
      if (cur < target) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return null;
  }

  static String _digits(String input) {
    String s = input.replaceAll(RegExp(r'[^0-9+]'), '');
    s = s.replaceAll('+', '');
    if (s.length == 14 && s.startsWith('0086')) {
      s = s.substring(4);
    } else if (s.length == 13 && s.startsWith('86')) {
      s = s.substring(2);
    }
    return s;
  }
}