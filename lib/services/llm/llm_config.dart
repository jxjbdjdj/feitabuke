import '../../core/constants.dart';
import '../../data/repositories/settings_repository.dart';

/// 大模型连接配置。全部由用户自己填，App 不内置任何厂商密钥。
///
/// 兼容任意 OpenAI 协议实现（OpenAI / DeepSeek / 火山方舟 / 通义 / 自建网关…），
/// 只要能提供 `POST {baseUrl}/chat/completions` 即可。
class LlmConfig {
  final String baseUrl;   // 例如 https://api.openai.com/v1（末尾斜杠会自动去掉）
  final String apiKey;
  final String chatModel;
  final double temperature;
  final int timeoutSec;

  final String embedBaseUrl;
  final String embedModel;
  final String embedApiKey;
  final bool embedEnabled;

  const LlmConfig({
    required this.baseUrl,
    required this.apiKey,
    required this.chatModel,
    this.temperature = 0.7,
    this.timeoutSec = 60,
    this.embedBaseUrl = '',
    this.embedModel = '',
    this.embedApiKey = '',
    this.embedEnabled = false,
  });

  /// 聊天接口是否可用
  bool get chatReady =>
      baseUrl.isNotEmpty && apiKey.isNotEmpty && chatModel.isNotEmpty;

  /// 向量接口是否可用（未单独配置 baseUrl 时复用聊天接口的）
  bool get embedReady =>
      embedEnabled &&
      effectiveEmbedBaseUrl.isNotEmpty &&
      effectiveEmbedApiKey.isNotEmpty &&
      embedModel.isNotEmpty;

  String get effectiveEmbedBaseUrl =>
      embedBaseUrl.isNotEmpty ? _trim(embedBaseUrl) : _trim(baseUrl);

  String get effectiveEmbedApiKey =>
      embedApiKey.isNotEmpty ? embedApiKey : apiKey;

  /// chat/completions 完整地址
  Uri get chatUri => Uri.parse('${_trim(baseUrl)}/chat/completions');

  Uri get embeddingUri =>
      Uri.parse('${effectiveEmbedBaseUrl}/embeddings');

  static String _trim(String s) {
    var t = s.trim();
    while (t.endsWith('/')) {
      t = t.substring(0, t.length - 1);
    }
    return t;
  }

  static Future<LlmConfig> load(SettingsRepository repo) async {
    return LlmConfig(
      baseUrl: _trim(await repo.getOrDefault(SK.baseUrl, '')),
      apiKey: (await repo.readApiKey()) ?? '',
      chatModel: await repo.getOrDefault(SK.chatModel, ''),
      temperature:
          (await repo.getInt(SK.temperature, 70)) / 100.0, // 存整数 70 = 0.7
      timeoutSec: await repo.getInt(SK.timeoutSec, 60),
      embedBaseUrl: await repo.getOrDefault(SK.embedBaseUrl, ''),
      embedModel: await repo.getOrDefault(SK.embedModel, ''),
      embedApiKey: (await repo.readEmbedApiKey()) ?? '',
      embedEnabled: await repo.getBool(SK.embedEnabled),
    );
  }

  /// 缺什么就明确告诉用户缺什么，别让请求静默失败
  String? get chatValidationError {
    if (baseUrl.isEmpty) return '未填写 Base URL';
    if (!baseUrl.startsWith('http')) return 'Base URL 必须以 http(s):// 开头';
    if (apiKey.isEmpty) return '未填写 API Key';
    if (chatModel.isEmpty) return '未填写模型名';
    return null;
  }
}
