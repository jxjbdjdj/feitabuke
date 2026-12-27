// 全屏聊天解析器的回归用例。
//
// 为什么必须写：这台构建机没有安卓设备，无法真机验证"点刷新能不能认对"。
// 而"去掉框选"最大的风险不是识别不准，是**认错页面还硬给建议**——
// 用户停在微信联系人列表点刷新，如果被当成聊天页，就会拿人名当消息分析，
// 那种错误比"认不出来"恶劣得多。所以用模拟屏幕把边界钉死。
//
// 跑法：flutter test test/chat_screen_parser_test.dart

import 'package:flutter_test/flutter_test.dart';

import 'package:chat_insight/core/constants.dart';
import 'package:chat_insight/services/ocr/ocr_service.dart';
import 'package:chat_insight/services/snap/chat_screen_parser.dart';

/// 屏幕按 1080 宽、2400 高模拟（iQOO 15 一类的竖屏）
const _w = 1080;
const _h = 2400;

OcrLine line(String text, double left, double top,
        {double width = 200, double height = 46, double conf = 0.95}) =>
    OcrLine(
      text: text,
      confidence: conf,
      left: left,
      top: top,
      right: left + width,
      bottom: top + height,
    );

/// 居中一行（状态栏 / 标题 / 时间条）
OcrLine center(String text, double top, {double width = 120}) =>
    line(text, (_w - width) / 2, top, width: width);

void main() {
  final parser = ChatScreenParser();

  group('正常单聊页', () {
    test('左右都有消息 → 认成聊天页，角色分对', () {
      final lines = [
        center('9:41', 20, width: 90), // 状态栏
        center('张三', 140, width: 100), // 标题栏
        center('14:32', 380, width: 80), // 时间条
        line('在吗', 200, 600, width: 180), // 对方
        line('在', 800, 900, width: 220), // 我
        line('明天有空吗', 200, 1200, width: 360), // 对方
        line('有啊 几点', 700, 1500, width: 300), // 我
        center('按住 说话', 2100, width: 400), // 输入栏
      ];
      final r = parser.parse(lines, _w, _h);

      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      expect(r.count, 4);
      expect(r.scene, 'chat');

      // 顺序必须自上而下
      expect(r.messages[0].content, '在吗');
      expect(r.messages[1].content, '在');
      expect(r.messages[2].content, '明天有空吗');
      expect(r.messages[3].content, '有啊 几点');

      // 角色：左 = 对方，右 = 我
      expect(r.messages[0].role, MessageRole.other);
      expect(r.messages[1].role, MessageRole.me);
      expect(r.messages[2].role, MessageRole.other);
      expect(r.messages[3].role, MessageRole.me);

      // 状态栏、标题栏、时间条、输入栏都不许进结果
      final all = r.messages.map((m) => m.content).join('|');
      expect(all.contains('9:41'), isFalse);
      expect(all.contains('张三'), isFalse);
      expect(all.contains('14:32'), isFalse);
      expect(all.contains('按住'), isFalse);
    });

    test('同一气泡内换行要合并成一条', () {
      final lines = [
        center('张三', 140, width: 100),
        line('今天下班早', 200, 600, width: 300),
        line('要不要一起吃个饭', 202, 650, width: 340), // 紧贴上一行
        line('好啊', 800, 1000, width: 160),
        center('按住 说话', 2100, width: 400),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      expect(r.count, 2);
      expect(r.messages[0].content.contains('今天下班早'), isTrue);
      expect(r.messages[0].content.contains('要不要一起吃个饭'), isTrue);
    });

    test('全屏都是对方连发 → 有输入栏时认成单侧聊天', () {
      final lines = [
        center('张三', 140, width: 100),
        line('在吗', 200, 600, width: 180),
        line('看到消息了吗', 200, 800, width: 420),
        line('我等你回一下', 200, 1000, width: 400),
        center('发送', 2100, width: 100),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      expect(r.scene, 'oneSided');
      expect(r.count, 3);
      expect(r.messages.every((m) => m.role == MessageRole.other), isTrue);
    });
  });

  group('角色判定（v0.13.1 锚点法）', () {
    // 这组用例来自用户真机反馈：他说"后面两个是我发的，但是识别为对方发的了"。
    // 逐条比较左右边距的做法，遇到跨掉大半屏宽的长消息就会算反。
    // 锚点法不看单条多长，只看它贴不贴那两条公共边线。
    test('长短消息交替 → 长消息也必须判成我', () {
      final lines = [
        center('张三', 140, width: 100),
        line('在吗', 200, 600, width: 180), // 对方，短
        line('就是很断崖那种，前面感觉都挺好', 300, 800, width: 740), // 我，长
        line('没有义务', 200, 1100, width: 200), // 对方，短
        line('那你可以在跟我测试一个问题吗，就是我最弄了一个软件', 280, 1300, width: 760), // 我，长
        center('按住 说话', 2100, width: 400),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      expect(r.count, 4);
      expect(r.messages[0].role, MessageRole.other);
      expect(r.messages[1].role, MessageRole.me);
      expect(r.messages[2].role, MessageRole.other);
      expect(r.messages[3].role, MessageRole.me);
      expect(r.uncertainCount, 0);
    });

    test('长消息跨到左边缘（两侧都贴）→ 记一条没把握，但角色仍要判对', () {
      final lines = [
        center('张三', 140, width: 100),
        line('没有义务', 200, 700, width: 200), // 对方：左 200 / 右 400
        line('我先跟你说清楚，这件事我不是不做，是顺序得改一下，'
            '你先别急着定结论，我把前后跟你说一遍', 180, 1000, width: 860), // 我：左 180 / 右 1040
        center('按住 说话', 2100, width: 400),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      expect(r.count, 2);
      expect(r.messages[0].role, MessageRole.other);
      // 这一条左右两条边线都贴住了，锚点法分不开，只能退回边距比较
      expect(r.messages[1].role, MessageRole.me);
      expect(r.uncertainCount, greaterThanOrEqualTo(1));
    });
    test('"可按住转文字" 这种操作浮层 → 不许变成消息', () {
      final lines = <OcrLine>[
        center('张三', 140, width: 100),
        line('不喜欢', 200, 600, width: 200),
        center('可按住转文字', 900, width: 320), // 长按语音时浮在屏幕中间
        line('没有义务', 200, 1200, width: 220),
        center('按住 说话', 2100, width: 400),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      final all = r.messages.map((m) => m.content).join('|');
      expect(all.contains('转文字'), isFalse);
      expect(r.count, 2);
    });

    test('输入框里的多行草稿不能当消息', () {
      // 真实布局：多行草稿让输入框整体变高，"发送"按钮垂直居中于输入框内。
      // 输入框 1820~2130，发送按钮 center 1975 / top 1952，草稿两行 1850~1946。
      final lines = <OcrLine>[
        center('张三', 140, width: 100),
        line('第一句对方说的', 200, 600, width: 380),
        line('我打了一半的话', 220, 1850, width: 420),
        line('还没发出去的第二行', 220, 1900, width: 460),
        center('发送', 1952, width: 100),
      ];
      final r = parser.parse(lines, _w, _h);
      final all = r.messages.map((m) => m.content).join('|');
      expect(all.contains('打了一半'), isFalse);
      expect(all.contains('还没发出去'), isFalse);
    });
  });

  group('不该认成聊天页的屏幕', () {
    test('微信联系人列表 → 必须拒绝', () {
      // 列表页：一列左对齐的名字，没有输入栏，右侧偶有"昨天"这种时间
      final lines = <OcrLine>[
        center('微信', 140, width: 100),
        line('文件传输助手', 120, 400, width: 320),
        line('今天 09:12', 860, 410, width: 180),
        line('张三', 120, 560, width: 120),
        line('昨天', 900, 570, width: 90),
        line('李四', 120, 720, width: 120),
        line('星期二', 880, 730, width: 120),
        line('王五', 120, 880, width: 120),
        line('星期一', 880, 890, width: 120),
        line('家庭群', 120, 1040, width: 200),
        line('昨天', 900, 1050, width: 90),
        // 底部导航（这些不该被当成输入栏）
        center('微信', 2280, width: 80),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isFalse);
      expect(r.messages, isEmpty);
      expect(r.reason, isNotNull);
    });

    test('朋友圈 / 公众号列表这种单列文字 → 必须拒绝', () {
      final lines = <OcrLine>[
        center('朋友圈', 140, width: 140),
        line('张三 分享了照片', 100, 500, width: 400),
        line('李四 赞了这条', 100, 660, width: 360),
        line('王五 发布了新文章', 100, 820, width: 420),
        line('赵六 评论了你的动态', 100, 980, width: 460),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isFalse);
    });

    test('空屏 / 只有界面文字 → 拒绝且给出原因', () {
      final r1 = parser.parse(const [], _w, _h);
      expect(r1.looksLikeChat, isFalse);
      expect(r1.reason, contains('一个字都没认出来'));

      final r2 = parser.parse([center('9:41', 20, width: 90)], _w, _h);
      expect(r2.looksLikeChat, isFalse);
    });

    test('居中提示（正在输入 / 时间）不能变成消息', () {
      final lines = <OcrLine>[
        center('张三', 140, width: 100),
        center('对方正在输入…', 500, width: 260),
        line('在吗', 200, 700, width: 180),
        line('在', 800, 900, width: 120),
        center('以下为新消息', 1100, width: 300),
        center('按住 说话', 2100, width: 400),
      ];
      final r = parser.parse(lines, _w, _h);
      expect(r.looksLikeChat, isTrue, reason: r.reason ?? '');
      final all = r.messages.map((m) => m.content).join('|');
      expect(all.contains('正在输入'), isFalse);
      expect(all.contains('以下为新消息'), isFalse);
      expect(r.count, 2);
    });
  });
}
