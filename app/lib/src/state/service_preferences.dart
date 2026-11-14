import 'package:shared_preferences/shared_preferences.dart';

/// 手动与服务器各自的缓存；服务器沿用旧键，升级后保留已有登录。
class ServicePreferences {
  ServicePreferences(this.preferences, {required this.manual});
  final SharedPreferences preferences;
  final bool manual;
  String _key(String key) =>
      manual &&
          !const {'base', 'theme', 'installation', 'serviceMode'}.contains(key)
      ? 'manual.$key'
      : key;
  String? getString(String key) => preferences.getString(_key(key));
  Future<bool> setString(String key, String value) =>
      preferences.setString(_key(key), value);
  Future<bool> remove(String key) => preferences.remove(_key(key));
}
