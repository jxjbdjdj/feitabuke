import '../../core/constants.dart';
import '../../data/models/models.dart';

/// 本地规则引擎：不联网、不花钱、不上传任何内容的"兜底判断"。
///
/// 定位：**默认引擎**。它输出的是和云端模型**完全相同的 JSON 结构**，
/// 上层（AnalysisService）拿同一套解析与校验逻辑处理，所以切引擎不用改 UI。
///
/// 能力边界（必须让用户知道）：
/// - 关键词/句式规则，能判"这句话是在邀约还是在冷处理"，判不了微妙的潜台词；
/// - 建议是模板，不是为这句话量身写的；
/// - 没有跨会话记忆的语义理解，只能看最近几十条。
/// 所以 UI 上所有本地结果都带 `本地规则` 标记，confidence 也压在 0.6 以下。
class LocalEngine {
  const LocalEngine._();

  static const String modelName = 'local-rules';

  // ---------------------------------------------------------------- analyze

  /// 产出与 mode=analyze 完全同构的 JSON
  static Map<String, dynamic> analyzeJson({
    required String target,
    required List<ChatMessage> history,
    String goal = Goal.watch,
  }) {
    final t = target.trim();
    final info = _IntentInfo.detect(t);
    final emo = _EmotionInfo.detect(t);
    final suggest = _suggestByGoal(info.type, goal);

    return <String, dynamic>{
      'mode': 'analyze',
      'intent': {
        'type': info.type,
        'summary': info.summary,
        'expects': info.expects,
        'evidence': [_snippet(t)],
        'confidence': info.confidence,
      },
      'emotion': {
        'label': emo.label,
        'valence': emo.valence,
        'arousal': emo.arousal,
        'cues': [_snippet(t)],
      },
      'gender_hint': 'unknown',
      'gender_basis': '本地规则不判断性别（无显式称谓依据）',
      'traits_update': const <Map<String, Object?>>[],
      'need_more_context': info.lowInfo,
      'suggestions': [
        {'strategy': '推进', 'text': suggest.$1, 'why': '对方在${info.type}'},
        {'strategy': '稳住', 'text': suggest.$2, 'why': '接住情绪或信息'},
        {'strategy': '降温', 'text': suggest.$3, 'why': '降低投入，留出空间'},
      ],
      'avoid': _avoidByIntent(info.type),
      'next_reply_guess': _guessByIntent(info.type),
      'fallback': true,
      'scores': null,
      'verdict': null,
      'risks': null,
      'rewrite': null,
      'note': '本地规则引擎（离线，未调用接口）',
    };
  }

  // ---------------------------------------------------------------- evaluate

  /// 产出与 mode=evaluate 同构的 JSON（打分是启发式的，不假装精确）
  static Map<String, dynamic> evaluateJson({
    required String draft,
    required String target,
    String goal = Goal.watch,
  }) {
    final d = draft.trim();
    final emo = _EmotionInfo.detect(target);
    final risks = <String>[];

    // 需求感：问号多、连环追问、长段解释、秒回式表态都会拉低
    var neediness = 88;
    final qCount = _countChar(d, '？') + _countChar(d, '?');
    if (qCount >= 2) {
      neediness -= 12 * (qCount - 1);
      risks.add('一屏里问了 $qCount 个问题（「$d」），容易像在审问');
    }
    if (d.contains('为什么不') || d.contains('你是不是') || d.contains('你到底')) {
      neediness -= 15;
      risks.add('「${_firstHit(d, ['为什么不', '你是不是', '你到底'])}」带压迫感');
    }
    if (d.length > 60) {
      neediness -= 12;
      risks.add('这条 ${d.length} 字，太长，对方只会挑一句回');
    }

    // 温度：对方冷的时候还热络、对方热的时候你太冷，都拉低
    var warmth = 78;
    if (emo.valence < -0.2 && _has(d, ['哈哈', '开心', '太好', '好棒'])) {
      warmth -= 22;
      risks.add('对方话里偏冷，你还在用「哈哈/好棒」，温度不匹配');
    }
    if (emo.valence > 0.3 && _has(d, ['随便', '都行', '哦', '嗯'])) {
      warmth -= 18;
      risks.add('对方是有兴致的，你这条「${_firstHit(d, ['随便', '都行', '哦', '嗯'])}」太冷');
    }

    // 框架：抢责任、先道歉、过度解释会掉
    var frame = 84;
    if (_has(d, ['对不起', '抱歉', '是我不好'])) {
      frame -= 16;
      risks.add('「${_firstHit(d, ['对不起', '抱歉', '是我不好'])}」把责任先揽了');
    }
    if (d.contains('我解释一下') || d.contains('其实我是')) {
      frame -= 10;
      risks.add('「我解释一下」开启了解释模式，容易被牵着走');
    }

    // 可撤回性：把话说死、逼对方表态
    var revocability = 86;
    if (_has(d, ['必须', '一定', '现在就', '马上给我', '给个答复'])) {
      revocability -= 20;
      risks.add('「${_firstHit(d, ['必须', '一定', '现在就', '马上给我', '给个答复'])}」把话说死了');
    }
    if (d.contains('喜不喜欢我') || d.contains('要不要在一起')) {
      revocability -= 30;
      risks.add('直接逼表态，撤不回来');
    }

    int clamp(int v) => v.clamp(0, 100);
    final n = clamp(neediness), w = clamp(warmth), f = clamp(frame), r = clamp(revocability);
    final total = ((n * 0.2) + (w * 0.3) + (f * 0.3) + (r * 0.2)).round();

    final verdict = total >= 75
        ? '可以发，问题不大'
        : (total >= 55 ? '能发，但这段里有地方可以收一收' : '先别发，改一版再发');

    // 改写：压掉问号、砍长度、去掉压迫词
    var rewrite = d.replaceAll(RegExp(r'[?？]+'), '');
    for (final w0 in ['你到底', '你是不是', '为什么不', '必须', '一定']) {
      rewrite = rewrite.replaceAll(w0, '');
    }
    rewrite = rewrite.trim();
    if (rewrite.length > 30) rewrite = '${rewrite.substring(0, 30)}…';
    if (goal == Goal.work && rewrite.isEmpty) rewrite = '收到，我安排一下，晚点回你';

    return <String, dynamic>{
      'mode': 'evaluate',
      'intent': {
        'type': _IntentInfo.detect(target).type,
        'summary': '本地规则按关键词判断',
        'expects': _IntentInfo.detect(target).expects,
        'evidence': [_snippet(target)],
        'confidence': _IntentInfo.detect(target).confidence,
      },
      'emotion': {
        'label': emo.label,
        'valence': emo.valence,
        'arousal': emo.arousal,
        'cues': [_snippet(target)],
      },
      'gender_hint': 'unknown',
      'gender_basis': '本地规则不判断性别',
      'traits_update': const <Map<String, Object?>>[],
      'need_more_context': false,
      'suggestions': const <Object>[],
      'avoid': _avoidByIntent(_IntentInfo.detect(target).type),
      'next_reply_guess': const <Object>[],
      'fallback': true,
      'scores': {
        'neediness': n,
        'warmth': w,
        'frame': f,
        'revocability': r,
      },
      'verdict': verdict,
      'risks': risks.isEmpty ? ['没发现明显硬伤，注意别连发'] : risks.take(3).toList(),
      'rewrite': rewrite,
      'note': '本地规则引擎（离线打分，只做硬伤检查）',
    };
  }

  // ---------------------------------------------------------------- advise

  /// 产出与 mode=advise 同构的 JSON
  static Map<String, dynamic> adviseJson({
    required List<ChatMessage> recent,
    required String question,
    String goal = Goal.watch,
    String contactName = '对方',
  }) {
    final tail = recent.length > 20 ? recent.sublist(recent.length - 20) : recent;
    final mine = tail.where((m) => m.role == MessageRole.me).toList();
    final other = tail.where((m) => m.role == MessageRole.other).toList();

    final myLen = mine.isEmpty
        ? 0
        : mine.map((m) => m.content.length).reduce((a, b) => a + b) ~/ mine.length;
    final otherLen = other.isEmpty
        ? 0
        : other.map((m) => m.content.length).reduce((a, b) => a + b) ~/ other.length;

    // 最近三条里对方是否明显变冷
    final lastOtherCold = other.isNotEmpty && _IntentInfo.detect(other.last.content).type == '冷处理';

    String verdict;
    final evidence = <String>[];
    if (mine.length >= 3 && other.isNotEmpty && mine.length >= other.length * 2) {
      verdict = '放缓';
      evidence.add('最近 ${tail.length} 条里你发了 ${mine.length} 条，对方 ${other.length} 条');
    } else if (lastOtherCold && other.length >= 2) {
      verdict = '等对方先动';
      evidence.add('对方最近在回「${_snippet(other.last.content)}」这类短回复');
    } else if (other.isNotEmpty && myLen > 0 && otherLen > myLen * 2) {
      verdict = '继续';
      evidence.add('对方平均 ${otherLen} 字，比你长，说明还愿意展开');
    } else if (goal == Goal.close) {
      verdict = '收手';
      evidence.add('你把这个联系人的目标设成了「想收尾」');
    } else {
      verdict = '放缓';
      evidence.add('信息量偏少，先别加码');
    }
    if (other.isNotEmpty) {
      evidence.add('对方最近一条：「${_snippet(other.last.content)}」');
    }

    final nextSteps = <Map<String, String>>[];
    switch (verdict) {
      case '继续':
        nextSteps.add({
          'when': '今晚',
          'action': '顺着她刚说的话题往前推一步',
          'script': '你刚说的那个我还挺感兴趣，细说说？',
        });
      case '放缓':
        nextSteps.add({
          'when': '明天',
          'action': '只回她这一句，不主动开新话题',
          'script': '好，那你先忙，忙完说',
        });
      case '等对方先动':
        nextSteps.add({
          'when': '等对方先动',
          'action': '这轮不主动，等她先开口',
          'script': '',
        });
      default:
        nextSteps.add({
          'when': '这周',
          'action': '把话题收干净，不再追问',
          'script': '那就先这样，有事再找我',
        });
    }

    final gaps = <String>[];
    if (other.isEmpty) gaps.add('还缺对方的消息（现在只有你发的）');
    if (tail.length < 8) gaps.add('最近记录太少，至少给 8 条再判断更准');

    return <String, dynamic>{
      'mode': 'advise',
      'verdict': verdict,
      'conclusion': '本地规则给出 $verdict：按最近 $tail.length 条记录看，'
          '你发 ${mine.length} 条、对方 ${other.length} 条'
          '${myLen > 0 ? '，平均字数你 $myLen 她 $otherLen' : ''}。'
          '这只是硬指标推算，想要更细的判断去设置里切到 API 引擎。',
      'evidence': evidence,
      'next_steps': nextSteps,
      'gaps': gaps,
      'fallback': true,
      'note': '本地规则引擎（离线，未调用接口）',
    };
  }

  // ---------------------------------------------------------------- 内部规则

  static (String, String, String) _suggestByGoal(String intent, String goal) {
    // 工作客户维护：一律不许暧昧化，全部走事务口径
    if (goal == Goal.work) {
      return (
        '收到，我安排一下，晚点回你',
        '收到，我看下再回你',
        '好的，有进展我同步你',
      );
    }
    // 想收尾：推进也只是一小步，不制造新的期待
    if (goal == Goal.close) {
      return ('嗯，那就先这样', '好', '先不聊了，忙');
    }

    switch (intent) {
      case '邀约':
        return (
          '周六下午怎么样？地点你挑，我过去',
          '听起来不错，我看看那两天排得开不',
          '这周排得比较满，之后再看',
        );
      case '索取信息':
        return ('在的，你问', '在，你说', '刚看到，你说吧');
      case '求认同':
        return ('我觉得你这样想没错', '有点道理，你继续说', '嗯，各有各的想法');
      case '情绪宣泄':
        return ('听着就够累的，别硬撑', '这么累啊，那先歇会儿', '嗯，先缓缓');
      case '冷处理':
        return ('那我先不打扰你', '嗯，在的', '好，你先忙');
      case '明确请求':
        return ('可以，什么时候要', '我看看，稍后回你', '这个我得想一下');
      case '试探边界':
        return ('这个先不说，换个话题', '怎么突然问这个', '不太方便聊这个');
      case '试探':
        return ('在，刚忙完', '在的', '刚看到');
      case '其他':
      default:
        return ('在，你说', '嗯，我看到了', '好，晚点聊');
    }
  }

  static List<String> _avoidByIntent(String intent) {
    switch (intent) {
      case '冷处理':
        return ['连发追问', '质问她为什么回得慢'];
      case '情绪宣泄':
        return ['上来就给解决方案', '说“这有什么好烦的”'];
      case '邀约':
        return ['一次抛出三天备选', '追问“到底行不行”'];
      case '试探边界':
        return ['正面答隐私问题', '反问她动机'];
      default:
        return ['连发三条以上', '在没有新信息时重复问同一个问题'];
    }
  }

  static List<String> _guessByIntent(String intent) {
    switch (intent) {
      case '冷处理':
        return ['继续冷处理', '过半天再发一句'];
      case '邀约':
        return ['答应并给时间', '找理由推掉'];
      case '情绪宣泄':
        return ['继续吐槽', '转成玩笑'];
      default:
        return ['回你一句', '已读不回'];
    }
  }

  // ---------------------------------------------------------------- 小工具

  static bool _has(String s, List<String> words) =>
      words.any((w) => s.contains(w));

  static String _firstHit(String s, List<String> words) =>
      words.firstWhere((w) => s.contains(w), orElse: () => '');

  static int _countChar(String s, String c) => c.allMatches(s).length;
  static int _countAny(String s, List<String> cs) =>
      cs.fold(0, (a, c) => a + _countChar(s, c));

  /// 逐字引用用的片段：取前 20 字，保证一定能在原文里找到
  static String _snippet(String s) {
    final t = s.replaceAll('\n', ' ').trim();
    if (t.isEmpty) return '（空）';
    return t.length <= 20 ? t : t.substring(0, 20);
  }
}

/// 意图判定结果
class _IntentInfo {
  final String type;
  final String summary;
  final String expects;
  final double confidence;
  final bool lowInfo;

  const _IntentInfo(this.type, this.summary, this.expects, this.confidence,
      this.lowInfo);

  static const _lowInfoWords = [
    '嗯', '哦', '好', '在', '随便', '行', 'ok', '好的', '嗯嗯', '是',
  ];

  static _IntentInfo detect(String raw) {
    final t = raw.trim();
    final compact = t.replaceAll(RegExp(r'\s'), '');

    // 低信息量：表情/单字/纯标点
    final onlyEmoji = compact.isNotEmpty &&
        compact.replaceAll(RegExp(r'[^\u4e00-\u9fa5a-zA-Z0-9]'), '').isEmpty;
    if (t.isEmpty || onlyEmoji ||
        (compact.length <= 3 && _lowInfoWords.contains(compact))) {
      return const _IntentInfo(
        '其他',
        '信息量很低，判断不出明确意图',
        '信息不足，需要更多上下文',
        0.3,
        true,
      );
    }

    if (LocalEngine._has(t, ['一起', '约', '出来玩', '见面', '吃个饭', '看电影', '喝一杯', '有空吗', '周末有空'])) {
      return const _IntentInfo('邀约', '在探你是否愿意出来', '等我给时间和态度', 0.55, false);
    }
    if (LocalEngine._has(t, ['你在干嘛', '睡了吗', '对象', '男朋友', '女朋友', '结婚', '谈恋爱', '多大了', '住哪', '工资'])) {
      return const _IntentInfo('试探边界', '在试探你的私人边界', '看我会不会正面回答', 0.5, false);
    }
    if (LocalEngine._has(t, ['烦', '累', '崩溃', 'emo', '难受', '委屈', '无语', '气死', '哭了', '不想上班'])) {
      return const _IntentInfo('情绪宣泄', '在倒情绪，不一定需要方案', '只是发泄，不需要方案', 0.55, false);
    }
    if (LocalEngine._has(t, ['帮我', '能不能帮', '麻烦你', '给我发', '发我一下', '发我'])) {
      return const _IntentInfo('明确请求', '在提一个具体请求', '等我说行或不行', 0.55, false);
    }
    if (LocalEngine._has(t, ['对吧', '是不是', '你不觉得', '好不好', '行不行', '可以吧'])) {
      return const _IntentInfo('求认同', '在等你认同她的判断', '等我夸她或站在她那边', 0.5, false);
    }
    if (LocalEngine._has(t, ['在吗', '你在', '忙吗', '在忙'])) {
      return const _IntentInfo('试探', '在确认你有没有空', '等我回应', 0.45, false);
    }
    if (LocalEngine._has(t, ['？', '?', '吗', '什么', '怎么', '哪', '多少', '为什么', '几个'])) {
      return const _IntentInfo('索取信息', '在问一个具体的信息', '等我给答案', 0.5, false);
    }
    if (LocalEngine._has(t, ['算了', '不需要', '不用了', '没空', '再说吧'])) {
      return const _IntentInfo('冷处理', '在往回收，不想继续这个话题', '等我别再追', 0.5, false);
    }
    return const _IntentInfo('其他', '陈述性内容，意图不明确', '等我接话', 0.35, false);
  }
}

/// 情绪判定结果
class _EmotionInfo {
  final String label;
  final double valence;
  final double arousal;

  const _EmotionInfo(this.label, this.valence, this.arousal);

  static const _pos = ['哈哈', '开心', '谢谢', '好呀', '可爱', '不错', '喜欢', '好棒', '赞', '嘿嘿'];
  static const _neg = ['烦', '累', '忙', '无语', '算了', '随便', '不需要', '不用', '没空', '不想', '难受'];

  static _EmotionInfo detect(String raw) {
    final t = raw.trim();
    var valence = 0.0;
    if (LocalEngine._has(t, _pos)) valence += 0.45;
    if (LocalEngine._has(t, _neg)) valence -= 0.4;
    final ex = LocalEngine._countAny(t, ['！', '!', '？', '?']);
    final repeat = RegExp(r'(.)\1{2,}').hasMatch(t); // 哈哈哈 / 好好好
    var arousal = 0.25 + ex * 0.12 + (repeat ? 0.15 : 0.0);
    if (t.length <= 3) arousal -= 0.1;
    arousal = arousal.clamp(0.05, 0.95);

    String label;
    if (valence <= -0.3) {
      label = arousal > 0.5 ? '不悦' : '冷淡';
    } else if (valence >= 0.3) {
      label = arousal > 0.5 ? '兴奋' : '愉快';
    } else {
      label = arousal > 0.5 ? '试探' : '平静';
    }
    return _EmotionInfo(label, double.parse(valence.toStringAsFixed(2)),
        double.parse(arousal.toStringAsFixed(2)));
  }
}
