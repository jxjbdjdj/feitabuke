import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../core/utils/logger.dart';
import 'llm_config.dart';

class LlmException implements Exception {
  final String message;
  final int? statusCode;
  const LlmException(this.message, {this.statusCode});
  @override
  String toString() => message;
}

/// OpenAI 兼容协议的极简客户端。
///
/// 只实现本项目用到的两个端点：
///   - POST /chat/completions
///   - POST /embeddings
///
/// 设计取舍：
/// * 不引入任何 SDK，减少依赖和体积，也方便用户换成任意兼容网关；
/// * 不做流式（分析类请求一次性返回 JSON，流式反而增加解析复杂度）；
/// * 对 429 / 5xx 做有限退避重试，对 4xx 直接抛错（重试也没用）。
class LlmClient {
  LlmClient({required this.config, http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  final LlmConfig config;
  final http.Client _http;

  static const int _maxRetry = 2;

  Map<String, String> _headers(String key) => {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $key',
      };

  /// 聊天补全，返回纯文本内容
  ///
  /// [jsonMode] 为 true 时请求 response_format=json_object，
  /// 部分服务不支持该字段会自动忽略；不支持时靠提示词约束 + 解析兜底。
  Future<String> chat({
    required String systemPrompt,
    required String userPrompt,
    double? temperature,
    bool jsonMode = true,
    int? maxTokens,
  }) async {
    final err = config.chatValidationError;
    if (err != null) throw LlmException('模型配置不完整：$err');

    final body = <String, Object?>{
      'model': config.chatModel,
      'messages': [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userPrompt},
      ],
      'temperature': temperature ?? config.temperature,
      'stream': false,
      if (maxTokens != null) 'max_tokens': maxTokens,
      if (jsonMode) 'response_format': {'type': 'json_object'},
    };

    final resp = await _postWithRetry(
      config.chatUri,
      body,
      config.apiKey,
      timeoutSec: config.timeoutSec,
    );

    final content = _extractContent(resp);
    if (content.trim().isEmpty) {
      throw const LlmException('模型返回内容为空');
    }
    return content;
  }

  /// 多轮对话（顾问窗口用）：直接把 messages 数组发给模型，返回纯文本。
  ///
  /// 与 [chat] 的区别：不强制 JSON，支持任意轮次的 user/assistant。
  Future<String> chatConversation({
    required List<Map<String, String>> messages,
    double? temperature,
    int? maxTokens,
  }) async {
    final err = config.chatValidationError;
    if (err != null) throw LlmException('模型配置不完整：$err');

    final body = <String, Object?>{
      'model': config.chatModel,
      'messages': messages,
      'temperature': temperature ?? config.temperature,
      'stream': false,
      if (maxTokens != null) 'max_tokens': maxTokens,
    };

    final resp = await _postWithRetry(
      config.chatUri,
      body,
      config.apiKey,
      timeoutSec: config.timeoutSec,
    );

    final content = _extractContent(resp);
    if (content.trim().isEmpty) {
      throw const LlmException('模型返回内容为空');
    }
    return content;
  }

  /// 文本向量化（单条）
  Future<List<double>> embed(String text) async {
    if (!config.embedReady) {
      throw const LlmException('向量接口未启用或配置不完整');
    }
    final body = {
      'model': config.embedModel,
      'input': text,
    };
    final resp = await _postWithRetry(
      config.embeddingUri,
      body,
      config.effectiveEmbedApiKey,
      timeoutSec: config.timeoutSec,
    );
    final data = resp['data'];
    if (data is! List || data.isEmpty) {
      throw const LlmException('向量接口返回结构异常（缺少 data）');
    }
    final first = data.first;
    final emb = (first is Map) ? first['embedding'] : null;
    if (emb is! List) {
      throw const LlmException('向量接口返回结构异常（缺少 embedding）');
    }
    return emb.map((e) => (e as num).toDouble()).toList();
  }

  /// 连通性测试：发一句最短的请求，验证 baseUrl / key / model 是否都对
  Future<String> ping() async {
    final txt = await chat(
      systemPrompt: '你是一个连通性测试助手。',
      userPrompt: '只回复两个字：正常',
      jsonMode: false,
      maxTokens: 16,
      temperature: 0,
    );
    return txt.trim();
  }

  Future<Map<String, dynamic>> _postWithRetry(
    Uri uri,
    Map<String, Object?> body,
    String key, {
    required int timeoutSec,
  }) async {
    Object? lastErr;
    for (var attempt = 0; attempt <= _maxRetry; attempt++) {
      try {
        AppLog.d('LLM', 'POST $uri (attempt ${attempt + 1})');
        final res = await _http
            .post(
              uri,
              headers: _headers(key),
              body: jsonEncode(body),
            )
            .timeout(Duration(seconds: timeoutSec));

        if (res.statusCode >= 200 && res.statusCode < 300) {
          final decoded = jsonDecode(utf8.decode(res.bodyBytes));
          if (decoded is Map<String, dynamic>) return decoded;
          throw const LlmException('接口返回不是 JSON 对象');
        }

        final msg = _errorMessage(res);
        // 4xx（除 429）不重试
        if (res.statusCode != 429 && res.statusCode < 500) {
          throw LlmException(msg, statusCode: res.statusCode);
        }
        lastErr = LlmException(msg, statusCode: res.statusCode);
      } on TimeoutException {
        lastErr = const LlmException('请求超时，请检查网络或调大超时时间');
      } on SocketException catch (e) {
        lastErr = LlmException('网络不可达：${e.message}');
      } on LlmException {
        rethrow;
      } catch (e) {
        lastErr = LlmException('请求失败：$e');
      }

      if (attempt < _maxRetry) {
        // 指数退避：1s、2s
        await Future<void>.delayed(Duration(seconds: 1 << attempt));
      }
    }
    throw lastErr is LlmException
        ? lastErr
        : LlmException('请求失败：$lastErr');
  }

  String _errorMessage(http.Response res) {
    String detail = '';
    try {
      final j = jsonDecode(utf8.decode(res.bodyBytes));
      if (j is Map) {
        final e = j['error'];
        if (e is Map && e['message'] is String) {
          detail = e['message'] as String;
        } else if (j['message'] is String) {
          detail = j['message'] as String;
        }
      }
    } catch (_) {
      detail = res.body.length > 200 ? res.body.substring(0, 200) : res.body;
    }
    final code = res.statusCode;
    final hint = switch (code) {
      401 => '（API Key 无效或已过期）',
      403 => '（无权限，检查 Key 的模型访问范围）',
      404 => '（接口地址不对，Base URL 一般要带 /v1）',
      429 => '（触发限流，稍后重试或降低频率）',
      _ => '',
    };
    return 'HTTP $code$hint ${detail.trim()}'.trim();
  }

  String _extractContent(Map<String, dynamic> resp) {
    final choices = resp['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const LlmException('接口返回缺少 choices');
    }
    final first = choices.first;
    if (first is! Map) throw const LlmException('choices 结构异常');
    final msg = first['message'];
    if (msg is Map) {
      final c = msg['content'];
      if (c is String) return c;
      // 少数推理模型把正文放在 content 数组里
      if (c is List) {
        final sb = StringBuffer();
        for (final part in c) {
          if (part is Map && part['text'] is String) sb.write(part['text']);
        }
        if (sb.isNotEmpty) return sb.toString();
      }
    }
    final text = first['text'];
    if (text is String) return text;
    throw const LlmException('无法从返回中解析出文本');
  }

  void close() => _http.close();
}

/// 从模型返回里抠出 JSON。
///
/// 模型常见的三种"不干净"输出：
///   1. ```json ... ``` 代码块包裹
///   2. 前后带解释性文字
///   3. 尾随逗号 / 注释
/// 这里做 1、2 的容错，3 交给调用方兜底（不过度"修复"以免吞掉真实错误）。
Map<String, dynamic> extractJsonObject(String raw) {
  final text = raw.trim();

  // 1. 直接就是对象
  final direct = _tryDecodeObject(text);
  if (direct != null) return direct;

  // 2. 代码块
  final fence = RegExp(r'```(?:json|JSON)?\s*([\s\S]*?)```').firstMatch(text);
  if (fence != null) {
    final inner = _tryDecodeObject(fence.group(1)!.trim());
    if (inner != null) return inner;
  }

  // 3. 从第一个 { 到配对的 }（按括号深度扫描，忽略字符串内的括号）
  final start = text.indexOf('{');
  if (start >= 0) {
    var depth = 0;
    var inStr = false;
    var escaped = false;
    for (var i = start; i < text.length; i++) {
      final ch = text[i];
      if (inStr) {
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inStr = false;
        }
        continue;
      }
      if (ch == '"') {
        inStr = true;
      } else if (ch == '{') {
        depth++;
      } else if (ch == '}') {
        depth--;
        if (depth == 0) {
          final sub = text.substring(start, i + 1);
          final obj = _tryDecodeObject(sub);
          if (obj != null) return obj;
          break;
        }
      }
    }
  }

  throw LlmException(
      '模型返回的不是合法 JSON，请重试或更换模型。原始内容前 200 字：${raw.length > 200 ? raw.substring(0, 200) : raw}');
}

Map<String, dynamic>? _tryDecodeObject(String s) {
  try {
    final v = jsonDecode(s);
    if (v is Map<String, dynamic>) return v;
    if (v is Map) return Map<String, dynamic>.from(v);
    return null;
  } catch (_) {
    return null;
  }
}
