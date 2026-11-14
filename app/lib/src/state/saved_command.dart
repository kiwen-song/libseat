import 'dart:convert';

import '../api/api_client.dart';
import '../api/models.dart';

/// 已经确认的用户意图。先持久化，再发请求；断网重试沿用参数和幂等键。
/// 这里只保存预约操作与任务参数，不保存密码或验证码答案。
class SavedCommand {
  SavedCommand({
    required this.path,
    Json? body,
    Json? metadata,
    String? idem,
    this.operationId,
  }) : body = jsonDecode(jsonEncode(body ?? <String, dynamic>{})) as Json,
       metadata =
           jsonDecode(jsonEncode(metadata ?? <String, dynamic>{})) as Json,
       idem = idem ?? 'cmd-${uuid()}';

  final String path, idem;
  final Json body, metadata;
  String? operationId;

  String encode() => jsonEncode({
    'path': path,
    'idem': idem,
    'body': body,
    'metadata': metadata,
    'operation_id': operationId,
  });

  static SavedCommand? decode(String? value) {
    if (value == null) return null;
    try {
      final j = jsonDecode(value) as Json;
      if (j['path'] is! String || j['idem'] is! String) return null;
      return SavedCommand(
        path: j['path'] as String,
        idem: j['idem'] as String,
        body: (j['body'] as Map).cast<String, dynamic>(),
        metadata: (j['metadata'] as Map).cast<String, dynamic>(),
        operationId: j['operation_id'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}
