import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite/sqflite.dart';

import '../../core/constants.dart';
import '../db/app_database.dart';

/// 设置仓储。
/// - 普通配置（base url / 模型名 / 开关）落在 SQLite 的 app_settings 表；
/// - API Key 落在系统安全存储（Android Keystore / iOS Keychain），
///   既不进 SQLite 也不进备份 JSON，避免导出备份时泄露密钥。
class SettingsRepository {
  final FlutterSecureStorage _secure = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  Future<Database> get _db => AppDatabase.instance.db;

  // ---------------- 普通设置 ----------------

  Future<String?> get(String key) async {
    final d = await _db;
    final rows = await d.query(T.settings, where: 'key = ?', whereArgs: [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> put(String key, String? value) async {
    final d = await _db;
    await d.insert(
      T.settings,
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<String> getOrDefault(String key, String fallback) async =>
      (await get(key)) ?? fallback;

  Future<void> putInt(String key, int v) => put(key, v.toString());

  Future<int> getInt(String key, int fallback) async {
    final v = await get(key);
    return int.tryParse(v ?? '') ?? fallback;
  }

  Future<void> putBool(String key, bool v) => put(key, v ? '1' : '0');

  Future<bool> getBool(String key, {bool fallback = false}) async {
    final v = await get(key);
    if (v == null) return fallback;
    return v == '1';
  }

  // ---------------- 密钥 ----------------

  Future<String?> readApiKey() => _secure.read(key: SecureKey.apiKey);

  Future<void> writeApiKey(String? v) async {
    if (v == null || v.isEmpty) {
      await _secure.delete(key: SecureKey.apiKey);
    } else {
      await _secure.write(key: SecureKey.apiKey, value: v);
    }
  }

  Future<String?> readEmbedApiKey() => _secure.read(key: SecureKey.embedApiKey);

  Future<void> writeEmbedApiKey(String? v) async {
    if (v == null || v.isEmpty) {
      await _secure.delete(key: SecureKey.embedApiKey);
    } else {
      await _secure.write(key: SecureKey.embedApiKey, value: v);
    }
  }

  /// 清空全部设置（"抹除本机数据"用）
  Future<void> clearAll() async {
    final d = await _db;
    await d.delete(T.settings);
    await _secure.delete(key: SecureKey.apiKey);
    await _secure.delete(key: SecureKey.embedApiKey);
  }
}
