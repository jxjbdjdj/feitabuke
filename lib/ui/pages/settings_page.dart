import 'package:flutter/material.dart';

import '../../core/constants.dart';
import '../../data/repositories/settings_repository.dart';
import '../../services/llm/llm_client.dart';
import '../../services/llm/llm_config.dart';
import '../../services/ocr/ocr_service.dart';
import 'diagnostics_page.dart';

/// 设置页：模型接口、向量检索、个人昵称、OCR 引擎状态。
/// 所有配置都保存在本机；API Key 走系统安全存储。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final _repo = SettingsRepository();
  final _ocr = OcrService();

  final _baseUrl = TextEditingController();
  final _apiKey = TextEditingController();
  final _model = TextEditingController();
  final _timeout = TextEditingController();
  final _nickname = TextEditingController();

  final _embedBaseUrl = TextEditingController();
  final _embedModel = TextEditingController();
  final _embedKey = TextEditingController();

  double _temperature = 0.7;
  String _engine = 'local'; // local = 本地规则引擎 | api = 调模型接口
  bool _embedEnabled = false;
  bool _obscureKey = true;
  bool _loading = true;

  bool _ocrReady = false;
  bool _testing = false;
  String? _testResult;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in [
      _baseUrl,
      _apiKey,
      _model,
      _timeout,
      _nickname,
      _embedBaseUrl,
      _embedModel,
      _embedKey,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    final cfg = await LlmConfig.load(_repo);
    final nickname = await _repo.getOrDefault(SK.myNickname, '我');
    final engine = await _repo.getOrDefault(SK.engine, 'local');
    final timeout = await _repo.getInt(SK.timeoutSec, 60);
    final ready = await _ocr.isReady();
    if (!mounted) return;
    setState(() {
      _baseUrl.text = cfg.baseUrl;
      _apiKey.text = cfg.apiKey;
      _model.text = cfg.chatModel;
      _timeout.text = timeout.toString();
      _nickname.text = nickname;
      _engine = engine;
      _embedBaseUrl.text = cfg.embedBaseUrl;
      _embedModel.text = cfg.embedModel;
      _embedKey.text = cfg.embedApiKey;
      _embedEnabled = cfg.embedEnabled;
      _temperature = cfg.temperature;
      _ocrReady = ready;
      _loading = false;
    });
  }

  Future<void> _save() async {
    await _repo.put(SK.baseUrl, _baseUrl.text.trim());
    await _repo.writeApiKey(_apiKey.text.trim());
    await _repo.put(SK.chatModel, _model.text.trim());
    await _repo.putInt(SK.temperature, (_temperature * 100).round());
    await _repo.putInt(
        SK.timeoutSec, int.tryParse(_timeout.text.trim()) ?? 60);
    await _repo.put(SK.myNickname, _nickname.text.trim());
    await _repo.put(SK.engine, _engine);
    await _repo.put(SK.embedBaseUrl, _embedBaseUrl.text.trim());
    await _repo.put(SK.embedModel, _embedModel.text.trim());
    await _repo.writeEmbedApiKey(_embedKey.text.trim());
    await _repo.putBool(SK.embedEnabled, _embedEnabled);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已保存到本机')));
  }

  Future<void> _testConnection() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      // 用当前输入框里的值临时构造配置，不必先保存
      final cfg = LlmConfig(
        baseUrl: _baseUrl.text.trim(),
        apiKey: _apiKey.text.trim(),
        chatModel: _model.text.trim(),
        timeoutSec: int.tryParse(_timeout.text.trim()) ?? 60,
      );
      final client = LlmClient(config: cfg);
      final r = await client.ping();
      client.close();
      if (!mounted) return;
      setState(() => _testResult = '连接成功，模型回复：$r');
    } catch (e) {
      if (!mounted) return;
      setState(() => _testResult = '连接失败：$e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
        actions: [
          TextButton(onPressed: _save, child: const Text('保存')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
        children: [
          _section('分析引擎', scheme),
          _hint('默认走本地规则：完全离线、不花钱、聊天内容不出手机；'
              '需要更细的判断再切到 API 引擎（要填下面的接口信息）。'
              '随时可切回，历史结果都留在本机。'),
          const SizedBox(height: 8),
          _engineTile(
            scheme: scheme,
            value: 'local',
            title: '本地规则引擎（默认）',
            subtitle: '关键词 + 句式 + 统计，不联网、零费用、零上传。'
                '判断较粗，置信度最高只到 0.6，适合日常快速兜底。',
            icon: Icons.phone_android,
          ),
          _engineTile(
            scheme: scheme,
            value: 'api',
            title: 'API 引擎（大模型）',
            subtitle: '需要 Base URL / API Key / 模型名；判断更细、建议更像人话，'
                '按调用量计费，聊天片段会发到你配的接口。',
            icon: Icons.cloud_outlined,
          ),

          const SizedBox(height: 22),
          _section('大模型接口（OpenAI 兼容协议）', scheme),
          _hint('支持 OpenAI / DeepSeek / 火山方舟 / 通义 / 自建网关等任意兼容实现。'
              'Base URL 一般以 /v1 结尾，App 会自行拼接 /chat/completions。'),
          const SizedBox(height: 12),
          TextField(
            controller: _baseUrl,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: 'Base URL',
              hintText: 'https://api.openai.com/v1',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _apiKey,
            obscureText: _obscureKey,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'API Key',
              hintText: 'sk-...',
              helperText: '存在系统安全存储（Keystore / Keychain），不会被导出到备份',
              helperMaxLines: 2,
              suffixIcon: IconButton(
                icon: Icon(
                    _obscureKey ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _obscureKey = !_obscureKey),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _model,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: '模型名',
              hintText: 'gpt-4o-mini / deepseek-chat / doubao-…',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _timeout,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: '超时（秒）',
              hintText: '60',
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Text('温度 ${_temperature.toStringAsFixed(1)}',
                  style: TextStyle(fontSize: 13, color: scheme.outline)),
              Expanded(
                child: Slider(
                  value: _temperature,
                  min: 0,
                  max: 1.5,
                  divisions: 30,
                  label: _temperature.toStringAsFixed(1),
                  onChanged: (v) => setState(() => _temperature = v),
                ),
              ),
            ],
          ),
          _hint('分析意图建议 0.3~0.6（更稳定）；写回复建议 0.7~0.9（更自然）。'),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _testing ? null : _testConnection,
            icon: _testing
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.wifi_tethering, size: 18),
            label: Text(_testing ? '测试中…' : '测试连接'),
          ),
          if (_testResult != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceVariant.withOpacity(0.4),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(_testResult!,
                  style: const TextStyle(fontSize: 12.5, height: 1.5)),
            ),
          ],

          const SizedBox(height: 26),
          _section('向量检索（可选，增强上下文）', scheme),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _embedEnabled,
            onChanged: (v) => setState(() => _embedEnabled = v),
            title: const Text('启用语义召回', style: TextStyle(fontSize: 14)),
            subtitle: const Text(
              '开启后，分析时会从历史对话里找语义相近的片段做参考。'
              '需要额外调用 Embedding 接口（按条计费）。',
              style: TextStyle(fontSize: 11.5),
            ),
          ),
          if (_embedEnabled) ...[
            TextField(
              controller: _embedBaseUrl,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Embedding Base URL（留空复用上面）',
                hintText: 'https://api.openai.com/v1',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _embedModel,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Embedding 模型名',
                hintText: 'text-embedding-3-small',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _embedKey,
              obscureText: true,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Embedding API Key（留空复用上面）',
              ),
            ),
            const SizedBox(height: 8),
            _hint('启用后需要在会话页菜单里点一次「建立语义索引」，才会产生向量。'
                '注意：语义召回必须联网，本地规则引擎下会自动跳过。'),
          ],

          const SizedBox(height: 26),
          _section('对话与身份', scheme),
          TextField(
            controller: _nickname,
            decoration: const InputDecoration(
              labelText: '你在这段对话里的称呼',
              hintText: '我',
              helperText: '用于提示词中区分「我」和「对方」，一般填"我"即可',
            ),
          ),

          const SizedBox(height: 26),
          _section('OCR 引擎', scheme),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceVariant.withOpacity(0.35),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                Icon(
                  _ocrReady ? Icons.check_circle_outline : Icons.error_outline,
                  size: 18,
                  color: _ocrReady ? const Color(0xFF2E7D52) : scheme.error,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _ocrReady
                        ? 'ML Kit 中文识别已就绪（模型随包，离线）'
                        : 'OCR 不可用，请重装 App',
                    style: const TextStyle(fontSize: 12.5, height: 1.5),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 26),
          _section('数据与隐私', scheme),
          const ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: Icon(Icons.lock_outline, size: 18),
            title: Text('所有聊天数据只在本机 SQLite 里', style: TextStyle(fontSize: 13)),
          ),
          const ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: Icon(Icons.cloud_off_outlined, size: 18),
            title: Text('本 App 没有服务器，不收集任何统计', style: TextStyle(fontSize: 13)),
          ),
          const ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: Icon(Icons.backup_outlined, size: 18),
            title: Text('备份在首页右上角「备份与数据」里导出/导入', style: TextStyle(fontSize: 13)),
          ),

          const SizedBox(height: 26),
          _section('排障', scheme),
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            leading: const Icon(Icons.bug_report_outlined, size: 18),
            title: const Text('运行日志与诊断', style: TextStyle(fontSize: 13.5)),
            subtitle: const Text('看日志、填问卷、导出诊断包发给我',
                style: TextStyle(fontSize: 11.5)),
            trailing: const Icon(Icons.chevron_right, size: 18),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const DiagnosticsPage()),
            ),
          ),
        ],
      ),
    );
  }

  Widget _engineTile({
    required ColorScheme scheme,
    required String value,
    required String title,
    required String subtitle,
    required IconData icon,
  }) {
    final on = _engine == value;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => setState(() => _engine = value),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: on ? scheme.primary : scheme.outlineVariant,
              width: on ? 1.4 : 1,
            ),
            color: on ? scheme.primary.withOpacity(0.06) : null,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: on ? scheme.primary : scheme.outline),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title,
                        style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: on ? scheme.primary : null)),
                    const SizedBox(height: 3),
                    Text(subtitle,
                        style: TextStyle(
                            fontSize: 11.5,
                            height: 1.5,
                            color: scheme.outline)),
                  ],
                ),
              ),
              Icon(
                on ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 18,
                color: on ? scheme.primary : scheme.outline,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _section(String title, ColorScheme scheme) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(
          title,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: scheme.primary,
          ),
        ),
      );

  Widget _hint(String text) => Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 2),
        child: Text(
          text,
          style: TextStyle(
              fontSize: 11.5,
              height: 1.55,
              color: Theme.of(context).colorScheme.outline),
        ),
      );
}
