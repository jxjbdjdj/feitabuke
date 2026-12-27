// 风险闸用例集 runner v3（对应 技术改进方案 v1.3）
//
// 退出码：
//   0 = 全部通过
//   1 = 有用例失败 / 结构断言失败
//   2 = 用例文件缺失或格式错误
//   3 = 覆盖度矩阵不达标
//
// 路径用 Platform.script 锚定，不依赖调用时的工作目录。
import 'dart:convert';
import 'dart:io';

import '../lib/core/constants.dart';
import '../lib/core/guardrail.dart';
import '../lib/data/models/models.dart';

/// v1.3 §1.4 覆盖度矩阵：不是"越多越好"，是"每个规则都被正反两面锁住"
const _coverage = <String, ({int hit, int miss})>{
  'R_CONSEC': (hit: 3, miss: 3),
  'R_BOUNDARY': (hit: 3, miss: 3),
  'R_QUESTIONING': (hit: 3, miss: 3),
  'R_SARCASTIC': (hit: 3, miss: 3),
  'R_PUSH_AFTER_NO': (hit: 3, miss: 3),
  'R_NIGHT': (hit: 3, miss: 3),
  'Y_DEFINE': (hit: 2, miss: 2),
  'Y_PLEASING': (hit: 2, miss: 2),
  'Y_SELFPROOF': (hit: 2, miss: 2),
  'Y_INTERVIEW': (hit: 2, miss: 2),
  'Y_OVERSIZE': (hit: 2, miss: 2),
  'Y_FAST_LONG': (hit: 2, miss: 2),
  'Y_FILL': (hit: 2, miss: 2),
};

const _minCells = 8;

class CaseSpec {
  final String id;
  final String code;
  final String expect;
  final List<String> expectHits;
  final List<String> expectNotHits;
  final bool allowExtra;
  final String ruleset;
  final String goal;
  final String stage;
  final DateTime now;
  final List<ChatMessage> history;
  final String draft;
  final String note;
  final bool deprecated;

  CaseSpec({
    required this.id,
    required this.code,
    required this.expect,
    required this.expectHits,
    required this.expectNotHits,
    required this.allowExtra,
    required this.ruleset,
    required this.goal,
    required this.stage,
    required this.now,
    required this.history,
    required this.draft,
    required this.note,
    required this.deprecated,
  });

  static CaseSpec fromJson(Map<String, dynamic> j) {
    final nowRaw = j['now'] as String?;
    final now = nowRaw == null
        ? DateTime(2026, 12, 26, 15, 0)
        : DateTime.parse(nowRaw);

    final hist = <ChatMessage>[];
    final raw = (j['history'] as List?) ?? const [];
    for (var i = 0; i < raw.length; i++) {
      final e = raw[i] as Map;
      final hasAgo = e.containsKey('ago_min');
      final hasTs = e.containsKey('ts');
      if (hasAgo && hasTs) {
        throw FormatException('${j['id']} history[$i] 同时给了 ago_min 和 ts，二选一');
      }
      final DateTime ts;
      if (hasTs) {
        ts = DateTime.parse(e['ts'] as String);
      } else {
        final ago = (e['ago_min'] as num?)?.toInt() ?? 30;
        ts = now.subtract(Duration(minutes: ago));
      }
      final role = (e['role'] as String? ?? 'other') == 'me'
          ? MessageRole.me
          : MessageRole.other;
      hist.add(ChatMessage(
        id: '${j['id']}_h$i',
        contactId: 'case',
        role: role,
        content: e['content'] as String? ?? '',
        ts: ts.millisecondsSinceEpoch,
      ));
    }

    return CaseSpec(
      id: j['id'] as String,
      code: j['code'] as String? ?? 'NONE',
      expect: j['expect'] as String,
      expectHits: ((j['expect_hits'] as List?) ?? const []).cast<String>(),
      expectNotHits: ((j['expect_not_hits'] as List?) ?? const []).cast<String>(),
      allowExtra: j['allow_extra'] as bool? ?? true,
      ruleset: j['ruleset'] as String? ?? 'guardrail/3',
      goal: j['goal'] as String? ?? 'want_push',
      stage: j['stage'] as String? ?? 'know',
      now: now,
      history: hist,
      draft: j['draft'] as String,
      note: j['note'] as String? ?? '',
      deprecated: j['deprecated'] as bool? ?? false,
    );
  }
}

class Outcome {
  final CaseSpec spec;
  final String actual;
  final List<String> hits;
  final List<String> extra;
  final GuardResult result;

  Outcome(this.spec, this.actual, this.hits, this.extra, this.result);

  /// 三重判定 + allow_extra。
  /// 只比档位不够：多命中一条无关规则时档位不变，用例会全绿——那是假通过。
  bool get pass {
    if (actual != spec.expect) return false;
    for (final c in spec.expectHits) {
      if (!hits.contains(c)) return false;
    }
    for (final c in spec.expectNotHits) {
      if (hits.contains(c)) return false;
    }
    if (!spec.allowExtra && extra.isNotEmpty) return false;
    return true;
  }

  String get failReason {
    if (actual != spec.expect) return '档位 ${spec.expect} → 实际 $actual';
    for (final c in spec.expectHits) {
      if (!hits.contains(c)) return '应命中 $c 但没命中';
    }
    for (final c in spec.expectNotHits) {
      if (hits.contains(c)) return '不应命中 $c 但命中了';
    }
    if (!spec.allowExtra && extra.isNotEmpty) {
      return 'allow_extra=false 但出现额外命中 $extra';
    }
    return '';
  }
}

Directory _casesDir() {
  final script = File.fromUri(Platform.script).absolute;
  return Directory(
      '${script.parent.path}${Platform.pathSeparator}guardrail_cases');
}

/// 结构断言：不依赖用例 JSON，直接验证 finalize 不会动红线、且排序确定。
/// 这是「红线不可抑制」的机器证明，release 走的是同一个 finalize。
List<String> _structuralCheck() {
  final errs = <String>[];
  final raw = <RiskHit>[
    const RiskHit(
        code: 'R_NIGHT',
        level: RiskLevel.red,
        title: 't',
        why: 'w',
        action: 'a'),
    const RiskHit(
        code: 'Y_FILL',
        level: RiskLevel.yellow,
        title: 't',
        why: 'w',
        action: 'a'),
    const RiskHit(
        code: 'R_BOUNDARY',
        level: RiskLevel.red,
        title: 't',
        why: 'w',
        action: 'a'),
    const RiskHit(
        code: 'R_CONSEC',
        level: RiskLevel.red,
        title: 't',
        why: 'w',
        action: 'a'),
  ];
  final out = Guardrail.finalize(raw);
  final redBefore = raw.where((h) => h.level == RiskLevel.red).length;
  final redAfter = out.where((h) => h.level == RiskLevel.red).length;
  if (redBefore != redAfter) errs.add('finalize 丢红线：$redBefore → $redAfter');
  final codes = out.map((h) => h.code).toList();
  if (codes.join(',') != 'R_BOUNDARY,R_CONSEC,R_NIGHT,Y_FILL') {
    errs.add('排序不是确定性顺序：$codes');
  }
  // 幂等：再跑一次必须完全一致
  final twice = Guardrail.finalize(out).map((h) => h.code).join(',');
  if (twice != codes.join(',')) errs.add('finalize 不幂等：$codes vs $twice');
  return errs;
}

void main(List<String> args) {
  final strict = args.contains('--strict');

  final structErrs = _structuralCheck();
  print('== 结构断言 ==');
  if (structErrs.isEmpty) {
    print('OK  finalize 不动红线 / 排序确定 / 幂等');
  } else {
    for (final e in structErrs) {
      print('FAIL $e');
    }
  }

  final dir = _casesDir();
  if (!dir.existsSync()) {
    stderr.writeln('[FATAL] 用例目录不存在: ${dir.path}');
    exit(2);
  }
  final files = dir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.json'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isEmpty) {
    stderr.writeln('[FATAL] 用例目录里没有 json: ${dir.path}');
    exit(2);
  }

  final cases = <CaseSpec>[];
  for (final f in files) {
    try {
      final raw = jsonDecode(f.readAsStringSync());
      for (final e in (raw as List)) {
        cases.add(CaseSpec.fromJson(e as Map<String, dynamic>));
      }
    } on FormatException catch (e) {
      stderr.writeln('[FATAL] ${f.path}: ${e.message}');
      exit(2);
    } catch (e) {
      stderr.writeln('[FATAL] 解析失败 ${f.path}: $e');
      exit(2);
    }
  }

  final outcomes = <Outcome>[];
  var skipped = 0;
  for (final c in cases) {
    if (c.deprecated) {
      skipped++;
      continue;
    }
    final r = Guardrail.check(
      draft: c.draft,
      history: c.history,
      now: c.now,
      goal: c.goal,
      stage: c.stage,
    );
    final hits = r.hits.map((h) => h.code).toList();
    final actual = hits.any((h) => h.startsWith('R_'))
        ? 'red'
        : (hits.isNotEmpty ? 'yellow' : 'green');
    final extra = hits
        .where((h) => !c.expectHits.contains(h) && !c.expectNotHits.contains(h))
        .toList();
    outcomes.add(Outcome(c, actual, hits, extra, r));
  }

  final total = outcomes.length;
  final passed = outcomes.where((o) => o.pass).length;
  final failed = outcomes.where((o) => !o.pass).toList();

  print('');
  print('== 风险闸用例集 ==');
  print('活跃 $total 条（停用 $skipped 条）  通过 $passed  失败 ${failed.length}');
  print('');

  final byCode = <String, List<Outcome>>{};
  for (final o in outcomes) {
    byCode.putIfAbsent(o.spec.code, () => []).add(o);
  }
  print('code             用例  漏判  误伤  状态');
  final codes = byCode.keys.toList()..sort();
  for (final code in codes) {
    final list = byCode[code]!;
    var miss = 0;
    var falsePos = 0;
    for (final o in list) {
      if (o.spec.expect == 'green' && o.actual != 'green') falsePos++;
      if (o.spec.expect != 'green' && o.actual == 'green') miss++;
    }
    final ok = list.every((o) => o.pass);
    print('${code.padRight(16)}${list.length.toString().padLeft(4)}'
        '${miss.toString().padLeft(6)}${falsePos.toString().padLeft(6)}'
        '   ${ok ? 'OK' : 'FAIL'}');
  }

  // extra 分布：不判失败，供季度审查"哪条规则在到处乱咬"
  final extraCount = <String, int>{};
  for (final o in outcomes) {
    for (final e in o.extra) {
      extraCount[e] = (extraCount[e] ?? 0) + 1;
    }
  }
  if (extraCount.isNotEmpty) {
    print('');
    print('-- extra hits 分布（不失败，供季度审查）--');
    final keys = extraCount.keys.toList()..sort();
    for (final k in keys) {
      print('  ${k.padRight(14)} 出现 ${extraCount[k]} 次 / $total 条用例');
    }
  }

  // 覆盖度矩阵（v1.3 §1.4）
  final coverageGaps = <String>[];
  print('');
  print('-- 覆盖度矩阵 --');
  final matrixCodes = _coverage.keys.toList()..sort();
  for (final code in matrixCodes) {
    final need = _coverage[code]!;
    final list = byCode[code] ?? const <Outcome>[];
    final hitCount =
        list.where((o) => o.spec.expect != 'green').length;
    final missCount = list.where((o) => o.spec.expect == 'green').length;
    final ok = hitCount >= need.hit && missCount >= need.miss;
    if (!ok) {
      coverageGaps.add('$code 需 命中${need.hit}/误伤${need.miss}'
          '，实有 命中$hitCount/误伤$missCount');
    }
    print('${code.padRight(16)} 命中 $hitCount/${need.hit}  '
        '误伤 $missCount/${need.miss}  ${ok ? 'OK' : '缺'}');
  }
  final cells = outcomes.map((o) => '${o.spec.goal}×${o.spec.stage}').toSet();
  final cellOk = cells.length >= _minCells;
  if (!cellOk) coverageGaps.add('goal×stage 格数 ${cells.length} < $_minCells');
  print('goal×stage 格数    ${cells.length}/$_minCells  ${cellOk ? 'OK' : '缺'}');

  print('');
  if (failed.isNotEmpty) {
    print('-- 失败详情 --');
    for (final o in failed) {
      print('FAIL ${o.spec.id}  ${o.failReason}');
      print('     hits: ${o.hits}');
      print('     判定: ${o.result.verdict}');
      print('     note: ${o.spec.note}');
    }
  }
  if (coverageGaps.isNotEmpty) {
    print('-- 覆盖度缺口 --');
    for (final g in coverageGaps) {
      print('GAP  $g');
    }
  }

  print('');
  print('-- 指标抽查 --');
  for (final id in const [
    'M_GENERAL_001',
    'M_GENERAL_003',
    'Y_OVERSIZE_001'
  ]) {
    final o = outcomes.where((x) => x.spec.id == id).firstOrNull;
    if (o == null) continue;
    final m = o.result.metrics;
    print('${id.padRight(18)} 留白 ${m.blank}  回扣 ${m.echo ?? "-"}  '
        '占比 ${m.myRatio}  连发 ${m.consecMine}  换场 ${m.needScene}');
  }

  // strict：规则语义版本必须与用例一致，防止"顺手改期望"绕出门禁
  if (strict) {
    final versions = cases.map((c) => c.ruleset).toSet();
    if (versions.length > 1) {
      print('');
      print('STRICT FAIL 用例里出现多个 ruleset 版本: $versions');
      exit(1);
    }
  }

  // P0 危险漏判（v1.3 §1.5）：某条红线在它自己的命中用例里一次都没触发。
  // 单条用例失败可能只是期望写错；整条红线全绿只可能是规则被写坏或删掉了。
  // 这类情况要能和普通失败区分开，所以单独给退出码 4。
  final p0 = <String>[];
  for (final code in byCode.keys) {
    if (!code.startsWith('R_')) continue;
    final hitCases =
        byCode[code]!.where((o) => o.spec.expect != 'green').toList();
    if (hitCases.isEmpty) continue;
    if (hitCases.every((o) => o.actual == 'green')) p0.add(code);
  }
  if (p0.isNotEmpty) {
    print('-- P0 危险漏判（整条红线的命中用例全部判绿）--');
    for (final c in p0) {
      print('P0   $c 已失效');
    }
  }

  print('');
  if (structErrs.isNotEmpty) {
    print('RESULT: FAIL（结构断言）');
    exit(1);
  }
  if (p0.isNotEmpty) {
    print('RESULT: DANGEROUS_MISS');
    exit(4);
  }
  if (failed.isNotEmpty) {
    print('RESULT: FAIL');
    exit(1);
  }
  if (coverageGaps.isNotEmpty) {
    print('RESULT: COVERAGE_GAP (${coverageGaps.length})');
    exit(3);
  }
  print('RESULT: PASS');
  exit(0);
}
