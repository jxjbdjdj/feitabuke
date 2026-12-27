/// 全局常量与表名定义。
/// 所有涉及"数据存在哪张表、哪个 key"的地方都从这里取，避免字符串散落。
library;

/// ---------------- 数据库 ----------------
const String kDbName = 'chat_insight.db';
const int kDbVersion = 4;

/// ---------------- 版本 ----------------
/// 单一来源：构建命令里 `--dart-define=APP_VERSION=0.11.1 --dart-define=APP_BUILD=17`。
/// 早期版本号在 pubspec.yaml 和这里各写一份，两次发版都出现过"文档写 0.11、包里是 0.10"，
/// 所以这里只允许读注入值；默认值仅用于 `dart run` 这类不走构建的场景。
/// `tool/pre_build.ps1` 会校验 pubspec 的 version 与注入值一致，不一致直接中止构建。
const String kAppVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '0.0.0-dev',
);
const int kAppBuild = int.fromEnvironment('APP_BUILD', defaultValue: 0);

/// 表名
class T {
  static const contacts = 'contacts';
  static const messages = 'messages';
  static const analyses = 'analyses';
  static const suggestions = 'suggestions';
  static const evaluations = 'evaluations';
  static const embeddings = 'embeddings';
  static const settings = 'app_settings';
  static const traits = 'contact_traits';
  static const digests = 'history_digests';
  static const advice = 'advice_messages';
}

/// ---------------- 设置项 key ----------------
/// 注意：API Key 不放这里（settings 表是明文），单独放 secure storage。
class SK {
  static const baseUrl = 'llm_base_url';           // 例：https://api.openai.com/v1
  static const chatModel = 'llm_chat_model';       // 例：gpt-4o-mini / doubao-seed-1-6
  static const temperature = 'llm_temperature';
  static const timeoutSec = 'llm_timeout_sec';

  static const embedBaseUrl = 'embed_base_url';     // 留空则复用 baseUrl
  static const embedModel = 'embed_model';         // 例：text-embedding-3-small
  static const embedEnabled = 'embed_enabled';     // '1' / '0'

  static const privacyAccepted = 'privacy_accepted'; // '1' 表示已读隐私说明
  static const myNickname = 'my_nickname';           // 用于提示词里区分"我"
  static const engine = 'analysis_engine';          // 'local' = 本地规则（默认）| 'api' = 调接口
}

/// secure storage 里存 API Key 的键
class SecureKey {
  static const apiKey = 'llm_api_key';
  static const embedApiKey = 'embed_api_key';
}

/// ---------------- 业务参数 ----------------
class Limits {
  /// 长截屏切块的「原始高度」上限（像素）。太大会 OOM，太小会切断行。
  static const int sliceHeight = 1600;

  /// 相邻切块重叠高度，用于跨块去重。
  static const int sliceOverlap = 220;

  /// 两段文本判定为"同一行重复"的相似度阈值。
  static const double dedupeThreshold = 0.86;

  /// 送进模型的上下文消息条数上限（按时间倒序取最近 N 条）。
  static const int contextWindow = 40;

  /// 向量召回条数。
  static const int recallTopK = 8;

  /// 单条消息送模型的最大字符数（防止一条超长文本吃满上下文）。
  static const int maxCharsPerMessage = 800;
}

/// 角色：左 = 对方，右 = 我方
enum MessageRole {
  other('other', '对方'),
  me('me', '我');

  const MessageRole(this.db, this.label);
  final String db;
  final String label;

  static MessageRole fromDb(String? v) =>
      v == MessageRole.me.db ? MessageRole.me : MessageRole.other;
}

/// 消息来源
enum MessageSource {
  ocr('ocr', '截图识别'),
  manual('manual', '手动录入'),
  imported('imported', '导入备份');

  const MessageSource(this.db, this.label);
  final String db;
  final String label;

  static MessageSource fromDb(String? v) => MessageSource.values
      .firstWhere((e) => e.db == v, orElse: () => MessageSource.manual);
}

/// 回复风格：v0.4.0 起改为"目标驱动"的三策略。
/// 旧版本的 warm/direct/playful 仍能显示（label 原样回显文字），保证历史数据不炸。
class ReplyStyle {
  static const push = '推进';    // 在目标方向上走一小步
  static const hold = '稳住';    // 保底不出错
  static const cool = '降温';    // 体面降低投入

  static const all = [push, hold, cool];

  // ---- 旧值（兼容历史数据）----
  static const warm = 'warm';
  static const direct = 'direct';
  static const playful = 'playful';

  static bool isNew(String s) => all.contains(s);

  static String label(String s) {
    if (s == warm) return '温和共情（旧）';
    if (s == direct) return '直接坦率（旧）';
    if (s == playful) return '轻松幽默（旧）';
    return s.isEmpty ? '未标注' : s;
  }
}

/// 我对这个联系人的目标（决定建议往哪个方向走）
class Goal {
  static const push = 'push';
  static const keep = 'keep';
  static const work = 'work';
  static const close = 'close';
  static const watch = 'watch';

  static const all = [watch, push, keep, work, close];

  static String label(String s) {
    switch (s) {
      case push:
        return '想推进';
      case keep:
        return '维持朋友';
      case work:
        return '工作客户维护';
      case close:
        return '想收尾';
      default:
        return '观察中';
    }
  }

  /// 送进提示词的中文值
  static String prompt(String s) => label(s);
}

/// 关系阶段
class Stage {
  static const stranger = 'stranger';
  static const known = 'known';
  static const flirty = 'flirty';
  static const established = 'established';
  static const cooling = 'cooling';

  static const all = [stranger, known, flirty, established, cooling];

  static String label(String s) {
    switch (s) {
      case known:
        return '认识';
      case flirty:
        return '暧昧';
      case established:
        return '已确立';
      case cooling:
        return '降温';
      default:
        return '陌生';
    }
  }

  static String prompt(String s) => label(s);
}

/// 对方性别（由用户确认，不做自动猜测）
class GenderKnown {
  static const male = 'male';
  static const female = 'female';
  static const unknown = 'unknown';

  static const all = [unknown, male, female];

  static String label(String s) {
    if (s == male) return '男';
    if (s == female) return '女';
    return '未确认';
  }
}

/// 沟通风格四维度（落库用固定 key，值也固定，便于聚合）
class TraitDim {
  static const expression = 'expression';
  static const priority = 'priority';
  static const initiative = 'initiative';
  static const pace = 'pace';

  static const all = [expression, priority, initiative, pace];

  /// 四维固定枚举（v0.8.0 起与提示词的 key 一一对应：表达 / 关注点 / 主动性 / 节奏）。
  /// 固定值是为了跨联系人可比、也为了不把模型的脏描述写进库里。
  static const values = <String, List<String>>{
    expression: ['整段表达', '碎句连发', '极简'],
    priority: ['情绪优先', '事实优先'],
    initiative: ['主动', '被动'],
    pace: ['快', '中', '慢'],
  };

  static String label(String key) {
    switch (key) {
      case expression:
        return '表达';
      case priority:
        return '关注点';
      case initiative:
        return '主动性';
      case pace:
        return '节奏';
      default:
        return key;
    }
  }

  static bool isValid(String key, String value) =>
      values[key]?.contains(value) ?? false;
}
