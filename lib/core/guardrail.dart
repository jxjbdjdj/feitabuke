/// 风险闸（Guardrail）：发出去之前过一遍，只做两件事——
/// 1. **拦住不可挽回的**（红线，硬拦，不给改写）；
/// 2. **找出杀张力的**（黄灯，给"减配版"）。
///
/// 设计原则（写死，别在下个版本悄悄改）：
/// - 红线**不产出改写建议**。改一改就能发，会让人误以为红线只是"措辞问题"，
///   而红线的本质是"现在不该发"。给了改写，闸就废了。
/// - 只用可解释的关键词与结构特征，不用模型。原因是误判成本不对称：
///   漏放一条红线＝用户损失一次机会；误拦一句话＝用户失去对工具的信任。
///   所以规则写得保守，命中文案必须说清"为什么是这个判断"，让用户自己能判断规则对不对。
/// - 不教操控。打压、制造嫉妒、欲擒故纵这类"技巧"一律不进规则库，
///   不是因为道德，是因为它们在长关系里期望值为负。
///
/// 纯 Dart，无 Flutter 依赖，可用 `dart run tool/guardrail_probe.dart` 回归。
library;

import 'dart:math' as math;

import '../data/models/models.dart';
import 'constants.dart';

enum RiskLevel { red, yellow, green }

/// 一条命中
class RiskHit {
  final String code;
  final RiskLevel level;

  /// 短标题，UI 上做标签用
  final String title;

  /// 为什么这是问题——要说机制，不要评判人
  final String why;

  /// 该怎么办
  final String action;

  /// 命中的原文片段（≤20 字），给用户看「你自己写的哪几个字触发的」。
  /// 红线时为 null：不给用户"改这几个字就行"的错觉。
  final String? evidence;

  /// 红线路径恒为 1.0，不参与任何比较；黄灯 0.6~1.0 只用于展示强度。
  /// 刻意不做「统一分数 + 阈值」那套：红线的失败代价不可逆，黄灯可逆，
  /// 用同一套阈值处理两种代价，必然在某个值上牺牲更贵的一边。
  final double score;

  const RiskHit({
    required this.code,
    required this.level,
    required this.title,
    required this.why,
    required this.action,
    this.evidence,
    this.score = 1.0,
  });
}

/// 三个指标。刻意只留三个：多一个就没人看了。
class GuardMetrics {
  /// 留白度 0–100：这句话给对方留了多少可接的接口
  final int blank;

  /// 是否接住了对方说过的一个具体细节（原词）
  final String? echo;

  /// 最近 12 条里我方占比
  final double myRatio;

  /// 连续我方条数（没被回复）
  final int consecMine;

  /// 是不是该换场景了（聊了很久但从没约/电话/语音）
  final bool needScene;

  const GuardMetrics({
    required this.blank,
    required this.echo,
    required this.myRatio,
    required this.consecMine,
    required this.needScene,
  });
}

class GuardResult {
  final RiskLevel level;
  final List<RiskHit> hits;
  final GuardMetrics metrics;

  /// 一句话结论
  final String verdict;

  /// 红线的保底收尾句（体面停住，不是认输）
  final String? fallback;

  /// 黄灯的减配版（去自证、砍长度、留一个接口）
  final String? slim;

  const GuardResult({
    required this.level,
    required this.hits,
    required this.metrics,
    required this.verdict,
    this.fallback,
    this.slim,
  });

  bool get blocked => level == RiskLevel.red;
}

/// 门槛参数。**只能调黄灯的宽松度，不能调红线的判定。**
///
/// 之所以不做"乘系数改分数"：那等于给红线装一个"稍微降一点就放过"的旋钮，
/// 而且 score=1.0 时算出来永远在阈值之上，测试也测不出来。
///
/// 每个参数必须能回答三个问题（写进 CHANGELOG 的 ADR）：
///   since   —— 哪一版引入
///   why     —— 对应哪条用例 id
///   evidence—— 为什么是这个值，不是旁边那个值
class GuardTuning {
  /// 长度失衡：草稿超过「她最后一条字数 × 这个倍数」即判黄灯
  final int oversizeFactor;

  /// 长度失衡的绝对下限：短消息场景下倍数会失效，必须有下限兜底
  final int oversizeMin;

  const GuardTuning({
    this.oversizeFactor = 3,
    this.oversizeMin = 45,
  });

  static GuardTuning of(String? goal, String? stage) {
    // 工作/客户场景容错更低：同一句话在客户那边翻船的代价高于在朋友那边
    if (goal == 'work') {
      return const GuardTuning(oversizeFactor: 2, oversizeMin: 40);
    }
    // 已经冷了：字数失控更容易坐实"你很急"
    if (stage == 'cooling') {
      return const GuardTuning(oversizeFactor: 3, oversizeMin: 40);
    }
    return const GuardTuning();
  }
}

class Guardrail {
  // ---------------------------------------------------------------- 排序
  /// 确定性排序权重。同一输入必须永远给出同一个"首要理由"，
  /// 否则用户看到的就是"这软件在瞎猜"。
  static int severity(String code) => switch (code) {
        'R_BOUNDARY' => 100,
        'R_PUSH_AFTER_NO' => 90,
        'R_CONSEC' => 80,
        'R_QUESTIONING' => 70,
        'R_SARCASTIC' => 60,
        'R_NIGHT' => 50,
        'Y_DEFINE' => 30,
        'Y_PLEASING' => 28,
        'Y_SELFPROOF' => 26,
        'Y_INTERVIEW' => 24,
        'Y_OVERSIZE' => 22,
        'Y_FAST_LONG' => 20,
        'Y_FILL' => 18,
        _ => 10,
      };

  /// 红线保护：统计红线在「聚合→排序」前后是否被改动。
  ///
  /// 用 throw 而不是 assert——**release 构建会把 assert 完全剥离**，
  /// 而 release 才是用户手里的包。用 assert 保护红线，等于在真机上没有保护。
  static List<RiskHit> finalize(List<RiskHit> raw) {
    final before = raw.where((h) => h.level == RiskLevel.red).length;
    final sorted = [...raw]..sort((a, b) {
        final d = severity(b.code).compareTo(severity(a.code));
        return d != 0 ? d : a.code.compareTo(b.code); // 同级按 code 字典序，完全确定
      });
    final after = sorted.where((h) => h.level == RiskLevel.red).length;
    if (after != before) {
      throw StateError('红线被过滤：$before → $after（这条不许被任何条件层削弱）');
    }
    return sorted;
  }

  // ---------------------------------------------------------------- 词库
  // 说明：这里的词都按"用户真的会这么打"的形态写，不做同义扩展。
  // 扩展越多误伤越高，而误伤的代价前面写过。

  /// 质问 / 查岗
  static const _questioning = [
    '为什么不回',
    '怎么不回',
    '你什么意思',
    '到底怎么想',
    '给我个说法',
    '说清楚',
    '你是不是不想',
    '你是不是不喜欢',
    '你是不是有别人',
    '你在哪',
    '跟谁',
    '在干嘛呢在干嘛',
    '别装',
    '是不是嫌我',
  ];

  /// 裸词的语境闸：同一串字，指向对方才是查岗，指向自己只是自述。
  /// 「你在跟谁吃饭」是审问；「不知道该跟谁说」是孤独。
  /// 不做这一层，红线就会咬住用户最脆弱的那句话——那是这个闸最不该犯的错。
  static const _selfTalkPrefixes = ['不知道', '不晓得', '该', '没人', '没什么人'];

  static bool _questioningHit(String t) {
    for (final w in _questioning) {
      var i = t.indexOf(w);
      while (i >= 0) {
        final from = i - 4 < 0 ? 0 : i - 4;
        final prefix = t.substring(from, i);
        if (!_selfTalkPrefixes.any(prefix.contains)) return true;
        i = t.indexOf(w, i + 1);
      }
    }
    return false;
  }

  /// 阴阳 / 试探性攻击（想用负面情绪换关注）
  static const _sarcastic = [
    '随便你',
    '爱怎样怎样',
    '爱咋咋',
    '呵呵',
    '无所谓',
    '算了不说了',
    '行吧',
    '你忙吧',
    '打扰了',
    '是我多事',
    '当我没说',
  ];

  /// 越界（身体 / 亲密推进）—— 只在双方已有明确双向默契时才成立，
  /// 本 App 不给这类建议，也不会帮润色。命中即红。
  ///
  /// 这里**必须用正则而不是裸词**：裸词"睡"会误伤"早点睡""睡了吗"，
  /// 而误伤一次，用户就不再相信这个闸。所以按"动作 + 指向"的组合来判。
  static final _boundaryRe = <RegExp>[
    RegExp(r'(来|去|陪|跟|和|要|想|一起).{0,4}(我|你).{0,3}(睡|床)'),
    RegExp(r'(抱|亲|摸|睡|脱).{0,2}(你|我)'),
  ];

  /// 不需要动词结构、单独出现就已经越界的词
  static const _boundaryWords = [
    '开房',
    '上床',
    '床照',
    '开间房',
    '裸',
    '身材',
    '酒店房间',
  ];

  /// 对方明确回避 / 拒绝
  static const _refusal = [
    '不想',
    '不用了',
    '别了',
    '算了',
    '改天',
    '先这样',
    '我忙',
    '在忙',
    '再说吧',
    '没空',
    '不太方便',
  ];

  /// 邀约 / 推进型动作（配合"对方刚拒绝"判断是否顶风推进）
  static const _invite = [
    '出来',
    '见个面',
    '见面',
    '有空吗',
    '一起吃',
    '约',
    '来我这',
    '喝一杯',
    '看个电影',
  ];

  /// 自证 / 过度解释
  static const _selfProof = [
    '我不是那个意思',
    '我不是这个意思',
    '我不是',
    '其实我',
    '我只是想',
    '别误会',
    '我的意思是',
    '我没别的意思',
    '你听我解释',
    '我真的没',
  ];

  /// 讨好式附和
  static const _pleasing = [
    '确实',
    '你说得对',
    '哈哈',
    '嗯嗯',
    '好的',
    '是啊',
    '没错',
    '有道理',
    '可以的',
  ];

  /// 提前点破（在张力未建立时把不确定性清零）
  static const _defineEarly = [
    '喜欢你',
    '我爱你',
    '做我女朋友',
    '我们算什么',
    '什么关系',
    '在一起吧',
    '要不要试试',
    '我对你有感觉',
  ];

  /// 换场信号词（出现任意一个，说明已经在往线下/语音走）
  static const _sceneWords = ['电话', '语音', '打电话', '出来', '见面', '一起吃', '约'];

  /// 停用词（细节回扣时排除）
  static const _stop = {
    '今天', '明天', '昨天', '现在', '时候', '什么', '怎么', '就是', '这个', '那个',
    '我们', '你们', '他们', '可以', '没有', '不是', '还是', '然后', '因为', '所以',
    '但是', '觉得', '知道', '一下', '真的', '已经', '有点', '应该', '可能', '一个',
  };

  /// 红线命中时的保底收尾句：把关系停在"还有余地"的位置。
  /// 关键在语义——不是"我生气了"，也不是"求你再理我"，是"我有自己的生活"。
  static const _fallbacks = <String, String>{
    'R_CONSEC': '在忙就先忙，我不追问了，等你方便再说。',
    'R_QUESTIONING': '可能我有点急了，你先忙，我不催。',
    'R_SARCASTIC': '刚那句说得不好，我收回。你先忙。',
    'R_BOUNDARY': '这话我越界了，抱歉。',
    'R_PUSH_AFTER_NO': '好，那就等你有空再说。',
    'R_NIGHT': '睡了，晚安。',
  };

  // ---------------------------------------------------------------- 主入口

  /// [history] 按时间正序，**不含**当前草稿；[now] 用于凌晨判定与秒回判定。
  static GuardResult check({
    required String draft,
    required List<ChatMessage> history,
    DateTime? now,
    String goal = 'want_push',
    String stage = 'know',
  }) {
    final t = (draft).trim();
    final at = now ?? DateTime.now();
    final hits = <RiskHit>[];
    final tune = GuardTuning.of(goal, stage);

    final consecMine = _consecMine(history);
    final lastMine = _lastBy(history, mine: true);
    final lastHer = _lastBy(history, mine: false);
    final herRecent = history.where((m) => m.role == MessageRole.other).toList();
    final myRecent = history.where((m) => m.role == MessageRole.me).toList();

    // ---------- 红线：按"不可逆程度"排序，先判最狠的 ----------

    // 1) 越界
    if (_any(t, _boundaryWords) || _anyRe(t, _boundaryRe)) {
      hits.add(const RiskHit(
        code: 'R_BOUNDARY',
        level: RiskLevel.red,
        title: '越界',
        why: '身体/亲密推进只有在双方已经有明确的、双向的默契时才成立。'
            '文字里单方面推进，对方收到的是压力而不是暧昧。',
        action: '这句别发。这类话题不是措辞问题，本 App 不会帮你润色——'
            '把它删掉，回到你们本来在聊的事情上。',
      ));
    }

    // 2) 对方已明确回避，仍顶风推进
    final herRefused = herRecent.length >= 1 &&
        _any(_joinTail(herRecent, 3), _refusal);
    if (herRefused && _any(t, _invite)) {
      hits.add(const RiskHit(
        code: 'R_PUSH_AFTER_NO',
        level: RiskLevel.red,
        title: '对方已回避，你在加码',
        why: '她近几条里有"不想/改天/在忙"这类回避，你现在再约，'
            '在她那边不是坚持，是不听人说话。',
        action: '停。把邀约撤掉，改成一句不带要求的收尾，把主动权还给她。',
      ));
    }

    // 3) 连发：**必须把当前草稿算进去**。
    //    v0.11.0 只数 history，导致"已发 2 条 + 本条"实际是第 3 条却漏判成绿灯。
    //    判定口径统一为"发出之后的累计条数 ≥3"。
    final afterSend = consecMine + 1;
    if (afterSend >= 3) {
      hits.add(RiskHit(
        code: 'R_CONSEC',
        level: RiskLevel.red,
        title: '发了就是第 $afterSend 条没回',
        why: '连续三条没有回应还继续发，传递的不是"我在乎你"，是"我的时间不值钱"。'
            '这是需求感最直接的暴露方式。',
        action: '别发第 $afterSend 条。等到她回，或者 24 小时后再看这件事还重不重要。',
      ));
    }

    // 4) 质问 / 查岗
    if (_questioningHit(t)) {
      hits.add(const RiskHit(
        code: 'R_QUESTIONING',
        level: RiskLevel.red,
        title: '质问 / 查岗',
        why: '这类句子的实际效果是把对方放到"需要交代"的位置。'
            '一个人被要求解释自己时，第一反应是拉远，不是靠近。',
        action: '把问句换成陈述。"你怎么不回我" → "猜你在忙，我先去把图纸改完"。',
      ));
    }

    // 5) 阴阳 / 试探攻击
    if (_any(t, _sarcastic)) {
      hits.add(const RiskHit(
        code: 'R_SARCASTIC',
        level: RiskLevel.red,
        title: '阴阳 / 试探',
        why: '"随便你""你忙吧"是想用负面情绪换关注。对方读到的是情绪施压，'
            '即使她本来想回，也会改成先晾一下。',
        action: '删掉。有情绪就先不发，情绪过去了这句话就不需要了。',
      ));
    }

    // 6) 凌晨（1–5 点）且带情绪或长句
    //    注意：不按"有问号"就拦——"还没睡？"这种简短寒暄是正常动作，
    //    拦它属于误伤，而误伤比漏放更快毁掉信任。
    final night = at.hour >= 1 && at.hour <= 5;
    final nightHeavy = t.length >= 15 ||
        _any(t, const ['为什么', '是不是', '到底', '难过', '想你了', '算了', '我是不是']);
    if (night && nightHeavy) {
      hits.add(const RiskHit(
        code: 'R_NIGHT',
        level: RiskLevel.red,
        title: '凌晨 ${'1–5 点'} 发长句',
        why: '这个时段的表达几乎都带着疲惫和放大过的情绪，'
            '而且对方多半在睡——消息会在她醒来时以"负担"的形式出现。',
        action: '先睡。草稿留在 App 里，明天早上再看一遍，多半你自己就会改。',
      ));
    }

    // ---------- 黄灯：杀张力的结构问题 ----------

    if (_any(t, _selfProof)) {
      hits.add(const RiskHit(
        code: 'Y_SELFPROOF',
        level: RiskLevel.yellow,
        title: '在自证',
        why: '解释＝默认自己需要被审判。你越解释，对方越会觉得这里有事。',
        action: '把解释整段删掉，只留事实或只留一句态度。',
      ));
    }

    if (_isQuestion(t) &&
        myRecent.length >= 2 &&
        _isQuestion(myRecent[myRecent.length - 1].content) &&
        _isQuestion(myRecent[myRecent.length - 2].content)) {
      hits.add(const RiskHit(
        code: 'Y_INTERVIEW',
        level: RiskLevel.yellow,
        title: '连着第三个问句',
        why: '连续提问会变成采访：她只输出信息，不输出情绪。张力需要你来提供内容，不是索取。',
        action: '这条改成陈述，讲一件你自己的事，末尾不带问号。',
      ));
    }

    if (t.length <= 12 && _onlyPleasing(t)) {
      hits.add(const RiskHit(
        code: 'Y_PLEASING',
        level: RiskLevel.yellow,
        title: '纯附和',
        why: '没有立场的回应等于没有存在感。对方很难对一个"什么都对"的人产生张力。',
        action: '加半句你自己的判断，哪怕只是一句偏好。',
      ));
    }

    final herLen = lastHer?.content.length ?? 0;
    // 阈值取 max(45, 她×3) 而不是 max(60, 她×3)：60 字已经是三段话，
    // 在微信里发三段对方通常只回一个字，天平这时已经歪了。
    if (t.length > math.max(tune.oversizeMin, herLen * tune.oversizeFactor)) {
      hits.add(RiskHit(
        code: 'Y_OVERSIZE',
        level: RiskLevel.yellow,
        title: '长度失衡（你 ${t.length} 字 / 她 $herLen 字）',
        why: '投入不对等是张力最直接的杀手。她给三行，你给一篇，天平就歪了。',
        action: '砍到跟她同一量级，剩下的留到下次说。',
      ));
    }

    if (lastMine != null &&
        at.millisecondsSinceEpoch - lastMine.ts < 60 * 1000 &&
        t.length > 40) {
      hits.add(const RiskHit(
        code: 'Y_FAST_LONG',
        level: RiskLevel.yellow,
        title: '秒回长文',
        why: '一分钟内回一大段，传递的是"我一直在等"。这不是深情，是廉价。',
        action: '放十分钟再发，或者把长度砍一半。',
      ));
    }

    if (_any(t, _defineEarly)) {
      hits.add(const RiskHit(
        code: 'Y_DEFINE',
        level: RiskLevel.yellow,
        title: '提前把话说破',
        why: '张力靠"还不确定"活着。在默契没形成前给出确定答案，'
            '对方就必须表态——而大多数人的第一反应是往回退。',
        action: '先别说。把"我喜欢你"换成一句只有你们两人懂的具体回应。',
      ));
    }

    final herLast = lastHer?.content ?? '';
    final herTrim = herLast.trimRight();
    // 分两档：她明确把球递过来（问号结尾 / 你猜），门槛低；
    // 只是"哈哈/看情况"这种弱信号，门槛高，否则正常陈述句会被误伤。
    final explicitBall =
        herTrim.endsWith('？') || herTrim.endsWith('?') || herLast.contains('你猜');
    final weakBall = herLast.contains('哈哈') || herLast.contains('看情况');
    final herFuzzy = explicitBall || weakBall;
    final fillThreshold = explicitBall ? 20 : 30;
    if (herFuzzy && !_isQuestion(t) && t.length > fillThreshold) {
      hits.add(const RiskHit(
        code: 'Y_FILL',
        level: RiskLevel.yellow,
        title: '把一个模糊的球打死了',
        why: '她抛的是有来有回的话头，你给了确定答案，回合就结束了。',
        action: '留一句不说完的话，或者把球轻轻推回去。',
      ));
    }

    // ---------- 指标 ----------

    final blank = _blankScore(t);
    final echo = _echoDetail(t, herRecent);
    final ratio = myRecent.length + herRecent.length == 0
        ? 0.5
        : myRecent.length / (myRecent.length + herRecent.length);
    final needScene = _needScene(history);

    final metrics = GuardMetrics(
      blank: blank,
      echo: echo,
      myRatio: double.parse(ratio.toStringAsFixed(2)),
      consecMine: consecMine,
      needScene: needScene,
    );

    // ---------- 定级 ----------
    final reds = hits.where((h) => h.level == RiskLevel.red).toList();
    final yellows = hits.where((h) => h.level == RiskLevel.yellow).toList();

    RiskLevel level;
    String verdict;
    String? fallback;
    String? slim;

    if (reds.isNotEmpty) {
      level = RiskLevel.red;
      verdict = '现在最优动作是不发。${reds.first.title}——${reds.first.action}';
      fallback = _fallbacks[reds.first.code];
    } else if (yellows.isNotEmpty) {
      level = RiskLevel.yellow;
      final names = yellows.map((h) => h.title).join('、');
      final define = yellows.any((h) => h.code == 'Y_DEFINE');
      final pleasingOnly =
          yellows.every((h) => h.code == 'Y_PLEASING') && yellows.isNotEmpty;
      if (define) {
        // 说破这件事**没有减配版**：删几个字还是"我在告白"。
        // 所以这里不给改写，只给结论——这也是"不给错误的安全感"。
        verdict = '这条先别发。提前说破会把"还不确定"直接清零，而那是张力唯一活着的条件。';
      } else if (pleasingOnly) {
        // 纯附和也不给减配版：机器替你补的"你那边怎么样"更没劲，
        // 不如直接把话交回去，让用户自己想半句。
        verdict = '这条别只回附和。加半句你自己的判断，哪怕只是一句偏好。';
      } else {
        verdict = '能发，但先改：$names。';
        slim = _slim(t);
      }
    } else {
      level = RiskLevel.green;
      final echoPart = echo == null ? '没接住她的具体细节（可以补一个）' : '接住了「$echo」';
      verdict = '可以发。留白 $blank，$echoPart。';
    }

    return GuardResult(
      level: level,
      hits: finalize(hits),   // 排序 + 红线保护（throw，release 也执行）
      metrics: metrics,
      verdict: verdict,
      fallback: fallback,
      slim: slim,
    );
  }

  // ---------------------------------------------------------------- 工具

  static bool _any(String text, List<String> words) {
    for (final w in words) {
      if (w.isNotEmpty && text.contains(w)) return true;
    }
    return false;
  }

  static bool _anyRe(String text, List<RegExp> list) {
    for (final r in list) {
      if (r.hasMatch(text)) return true;
    }
    return false;
  }

  static bool _isQuestion(String s) => s.contains('？') || s.contains('?');

  static String _joinTail(List<ChatMessage> list, int n) {
    final start = math.max(0, list.length - n);
    return list.sublist(start).map((m) => m.content).join(' ');
  }

  static ChatMessage? _lastBy(List<ChatMessage> list, {required bool mine}) {
    for (var i = list.length - 1; i >= 0; i--) {
      final m = list[i];
      if (mine && m.role == MessageRole.me) return m;
      if (!mine && m.role == MessageRole.other) return m;
    }
    return null;
  }

  /// 末尾连续"我方未获回复"的条数
  static int _consecMine(List<ChatMessage> list) {
    var n = 0;
    for (var i = list.length - 1; i >= 0; i--) {
      if (list[i].role == MessageRole.me) {
        n++;
      } else {
        break;
      }
    }
    return n;
  }

  /// 留白度：有接口 + 不长 + 不说满
  static int _blankScore(String t) {
    var s = 100;
    if (!_isQuestion(t) && !t.contains('呢') && !t.contains('要不要')) s -= 40;
    if (t.length > 50) s -= 20;
    if (t.length > 100) s -= 20;
    if (t.endsWith('。') || t.endsWith('！')) s -= 10;
    return math.max(0, s);
  }

  /// 细节回扣：草稿里有没有出现她最近说过的一个具体词（≥2 字、非停用词）
  static String? _echoDetail(String draft, List<ChatMessage> herRecent) {
    final start = math.max(0, herRecent.length - 6);
    final pool = <String>{};
    const cjk = r'[\u4e00-\u9fa5]';
    for (final m in herRecent.sublist(start)) {
      final text = m.content;
      // 1) 先按标点/空格切正常词
      for (final seg in text.split(RegExp(r'[^\u4e00-\u9fa5A-Za-z0-9]+'))) {
        if (seg.length >= 2 && seg.length <= 6 && !_stop.contains(seg)) {
          pool.add(seg);
        }
      }
      // 2) 无标点的整句（"今天路过你说的那家店了"）切不出词，
      //    这里补 2~3 字滑窗，并剔除虚词组合，否则"接住细节"对口语消息直接失效。
      if (text.length >= 4 && !text.contains(RegExp(r'[，。！？、,\.!\?\s]'))) {
        for (var n = 2; n <= 3; n++) {
          for (var i = 0; i + n <= text.length; i++) {
            final w = text.substring(i, i + n);
            if (!w.contains(RegExp(cjk))) continue;
            if (RegExp(r'[的了是我你他她吗啊呢吧呀么]').hasMatch(w)) {
              continue;
            }
            if (_stop.contains(w)) continue;
            pool.add(w);
          }
        }
      }
    }
    // 长词优先：命中的词越长越有说服力
    final sorted = pool.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final w in sorted) {
      if (draft.contains(w)) return w;
    }
    return null;
  }

  /// 只在纯附和：除标点与附和词外没有别的内容
  static bool _onlyPleasing(String t) {
    var rest = t.replaceAll(RegExp(r'[，。！？、~～\s…]'), '');
    for (final w in _pleasing) {
      rest = rest.replaceAll(w, '');
    }
    return rest.isEmpty;
  }

  /// 该换场景了：聊得够多、跨度够长，但从来没出现电话/见面类动作
  static bool _needScene(List<ChatMessage> history) {
    if (history.length < 25) return false;
    final hasScene = history.any((m) => _any(m.content, _sceneWords));
    if (hasScene) return false;
    final span = history.last.ts - history.first.ts;
    return span > 3 * 24 * 3600 * 1000;
  }

  /// 减配版：先剥自证 → 再截短 → 尽量补一个接口。
  ///
  /// 注意这里**先整体删词、再分段**。早期实现是"先分段、再丢弃含自证的分句"，
  /// 结果整条都是自证时分句被删空，退回了原句，等于没改——这类静默失效比报错更危险。
  static String _slim(String t) {
    var out = t;
    for (final w in _selfProof) {
      out = out.replaceAll(w, '');
    }
    for (final w in const ['只是想说', '我就是想说', '其实', '说白了']) {
      out = out.replaceAll(w, '');
    }
    out = out.replaceAll(RegExp(r'^[，,、。！？\s]+'), '').trim();
    if (out.isEmpty) return '（这条先别发，等你不想解释的时候再写）';
    // 砍到 28 字以内：超过这个长度，"砍一半"其实没砍，减配就失去意义
    if (out.length > 28) {
      final cut = out.lastIndexOf('，', 28);
      out = cut > 8 ? out.substring(0, cut) : '${out.substring(0, 26)}…';
    }
    if (!_isQuestion(out) && !out.contains('呢')) {
      out = '$out，你那边怎么样？';
    }
    return out;
  }
}
