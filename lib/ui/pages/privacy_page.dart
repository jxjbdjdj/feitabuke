import 'package:flutter/material.dart';

/// 首次启动的隐私与用途说明页。
/// 内容对应四条合规红线，必须用户主动勾选后才能继续。
class PrivacyPage extends StatefulWidget {
  const PrivacyPage({super.key, required this.onAccepted});

  final VoidCallback onAccepted;

  @override
  State<PrivacyPage> createState() => _PrivacyPageState();
}

class _PrivacyPageState extends State<PrivacyPage> {
  bool _checked = false;

  static const _items = <(IconData, String, String)>[
    (
      Icons.touch_app_outlined,
      '所有屏幕读取都由你亲手触发',
      '只有你在本 App 内选择截图、或主动点击悬浮球的那一刻，才会读取屏幕内容。'
          '没有后台静默采集，不监听通知栏，不常驻抓屏。',
    ),
    (
      Icons.lock_outline,
      '聊天数据只存在这台设备上',
      '导入的对话、分析结果、回复记录全部写入本机 SQLite，不上传任何服务器。'
          '本 App 也没有自己的服务器。',
    ),
    (
      Icons.cloud_outlined,
      '只有你点"分析"时才会联网',
      '联网仅用于调用你自己填写的模型接口（Base URL + API Key）。'
          '发出去的只是本次分析需要的对话文本，不包含通讯录、账号、图片。',
    ),
    (
      Icons.gavel_outlined,
      '只分析你本人能看到的聊天',
      '请仅导入你自己聊天界面中可见的记录。不破解、不逆向第三方 App，'
          '不使用无障碍服务读取他人数据。分析结论只是参考，不能替代你本人的判断。',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 32, 20, 12),
                children: [
                  Icon(Icons.forum_outlined, size: 44, color: scheme.primary),
                  const SizedBox(height: 16),
                  Text('非谈不可',
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          )),
                  const SizedBox(height: 8),
                  Text(
                    '一个完全本地运行的对话理解工具：帮你把对方说的话看明白，把自己的话说明白。',
                    style: TextStyle(color: scheme.outline, height: 1.5),
                  ),
                  const SizedBox(height: 28),
                  ..._items.map((e) => _PrivacyItem(
                        icon: e.$1,
                        title: e.$2,
                        body: e.$3,
                      )),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer.withOpacity(0.35),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '提示：本工具不提供"偷看他人聊天"能力，也不做情感操控建议。'
                      '如果你正处在被骚扰、被威胁的关系里，请优先保护自己并寻求现实帮助。',
                      style: TextStyle(
                          fontSize: 12.5, height: 1.5, color: scheme.onSurface),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              child: Column(
                children: [
                  CheckboxListTile(
                    value: _checked,
                    onChanged: (v) => setState(() => _checked = v ?? false),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('我已阅读并同意以上说明，仅分析本人可见的聊天记录',
                        style: TextStyle(fontSize: 13)),
                  ),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _checked ? widget.onAccepted : null,
                      child: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text('开始使用'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PrivacyItem extends StatelessWidget {
  const _PrivacyItem({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: scheme.primaryContainer.withOpacity(0.5),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, size: 18, color: scheme.primary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(body,
                    style: TextStyle(
                        fontSize: 12.5, height: 1.55, color: scheme.outline)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
