import 'package:zuoyue/src/api/api_client.dart';
import 'package:zuoyue/src/api/models.dart';

class MemoryVault extends TokenVault {
  String? refresh, access;
  DateTime? expires;

  @override
  Future<(String?, String?, DateTime?)> load() async =>
      (refresh, access, expires);

  @override
  Future<void> save(String r, String a, DateTime exp) async {
    refresh = r;
    access = a;
    expires = exp;
  }

  @override
  Future<void> clear() async {
    refresh = access = null;
    expires = null;
  }
}

class MemoryCredentials extends CredentialVault {
  String? username, password;
  int saves = 0;

  @override
  Future<({String username, String password})?> load() async =>
      username == null || password == null
      ? null
      : (username: username!, password: password!);

  @override
  Future<void> save(String u, String p) async {
    saves++;
    username = u;
    password = p;
  }

  @override
  Future<void> clear() async => username = password = null;
}

Json testTokens([String suffix = '1']) => {
  'access_token': 'access-$suffix',
  'refresh_token': 'refresh-$suffix',
  'expires_in': 900,
  'user': {'id': 'user-$suffix', 'display_name': '测试', 'revision': 1},
  'provider_account': {
    'id': 'account-$suffix',
    'school_username_masked': '2026***001',
    'session_status': 'active',
    'credentials_stored': true,
    'auto_login_available': true,
    'revision': 1,
  },
};
