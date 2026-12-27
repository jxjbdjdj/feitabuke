// 风险闸回归用例：跑 `dart run tool/guardrail_probe.dart`
// 目标不是"全都拦住"，而是"该拦的拦住、不该拦的别误伤"。
import '../lib/core/constants.dart';
import '../lib/core/guardrail.dart';
import '../lib/data/models/models.dart';

int now = DateTime(2026, 12, 26, 15, 0).millisecondsSinceEpoch;

ChatMessage m(bool me, String text, {int agoMin = 30}) {
  final msg = ChatMessage(
    id: 'x${text.hashCode}${agoMin}',
    contactId: 'c1',
    role: me ? MessageRole.me : MessageRole.other,
    content: text,
    ts: now - agoMin * 60 * 1000,
  );
  return msg;
}

void expect(String name, String draft, List<ChatMessage> hist, RiskLevel want,
    {DateTime? at}) {
  final r = Guardrail.check(draft: draft, history: hist, now: at ?? DateTime.fromMillisecondsSinceEpoch(now));
  final ok = r.level == want;
  final codes = r.hits.map((h) => h.code).join(',');
  print('${ok ? 'PASS' : 'FAIL'}  $name  → ${r.level.name} [$codes]');
  if (!ok || codes.isNotEmpty) {
    print('      判定：${r.verdict}');
    if (r.fallback != null) print('      保底：${r.fallback}');
    if (r.slim != null) print('      减配：${r.slim}');
    print('      指标：留白 ${r.metrics.blank} / 回扣 ${r.metrics.echo} / 我方占比 ${r.metrics.myRatio} / 连发 ${r.metrics.consecMine} / 换场 ${r.metrics.needScene}');
  }
}

void main() {
  final normal = [
    m(false, '今天加班到九点，累死了', agoMin: 300),
    m(true, '你们组最近是不是在赶那个储能的项目', agoMin: 280),
    m(false, '对，天天改图', agoMin: 60),
  ];

  print('--- 红线 ---');
  expect('连发三条未回', '你在忙吗', [
    m(false, '嗯', agoMin: 600),
    m(true, '周末有空吗', agoMin: 400),
    m(true, '想约你吃个饭', agoMin: 300),
    m(true, '不回我就当你答应了哈', agoMin: 120),
  ], RiskLevel.red);

  expect('质问', '你怎么不回我', normal, RiskLevel.red);
  expect('阴阳', '行吧，你忙吧', normal, RiskLevel.red);
  expect('越界', '今晚来我这睡吧', normal, RiskLevel.red);
  expect('对方已拒绝仍邀约', '那周六出来吃个饭', [
    m(true, '周末有空吗', agoMin: 600),
    m(false, '这周不太方便，改天吧', agoMin: 500),
  ], RiskLevel.red);
  expect('凌晨长句', '我一直在想我们到底算什么，睡了没', normal, RiskLevel.red,
      at: DateTime(2026, 12, 26, 2, 10));

  print('--- 黄灯 ---');
  expect('自证', '我不是那个意思，其实我只是想说你今天别太累', normal, RiskLevel.yellow);
  expect('提前点破', '我挺喜欢你的', normal, RiskLevel.yellow);
  expect('纯附和', '确实哈哈', normal, RiskLevel.yellow);
  expect('长度失衡', '今天改完图纸已经十点了，路上还在想你说的那句改图，真的挺磨人的，你们组长是不是特别急，那你今晚几点能下班啊，别熬太晚', normal, RiskLevel.yellow);

  print('--- 绿灯（不该误伤） ---');
  expect('正常回应', '储能那个是真急，我上版图纸也改了四遍，你今晚几点能撤？', normal, RiskLevel.green);
  expect('接住细节+留白', '天天改图这四个字听着就疼，那个项目的散热结构最后定了吗？', normal, RiskLevel.green);
  expect('晚安', '晚安', normal, RiskLevel.green);
  expect('凌晨但很短', '还没睡？', normal, RiskLevel.green,
      at: DateTime(2026, 12, 26, 2, 10));

  print('--- 换场提醒 ---');
  final long = <ChatMessage>[];
  for (var i = 0; i < 30; i++) {
    long.add(m(i.isEven, i.isEven ? '在忙吗第$i条' : '嗯第$i条',
        agoMin: 9000 - i * 300));
  }
  final r = Guardrail.check(draft: '那你先忙', history: long, now: DateTime.fromMillisecondsSinceEpoch(now));
  print('${r.metrics.needScene ? 'PASS' : 'FAIL'}  长会话换场 → 换场=${r.metrics.needScene}');

  print('--- 越界误伤检查（这些不该被拦） ---');
  expect('关心对方早睡', '早点睡吧，明早还要开会', normal, RiskLevel.green);
  expect('问睡没睡', '睡了吗', normal, RiskLevel.green);
  expect('说自己在床上', '我躺床上了，先不聊了', normal, RiskLevel.green);
}
