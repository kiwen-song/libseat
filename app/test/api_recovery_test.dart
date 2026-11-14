import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zuoyue/src/api/api_client.dart';

import 'support.dart';

http.Response ok(Object? data) => http.Response(
  jsonEncode({'ok': true, 'data': data}),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);
http.Response expired() => http.Response(
  jsonEncode({
    'ok': false,
    'error': {'code': 'APP_SESSION_EXPIRED', 'message': 'expired'},
  }),
  401,
);

class EventsApi extends ApiClient {
  EventsApi({this.blockFirst = false}) : super(MemoryVault());
  final bool blockFirst;
  final firstOpened = Completer<void>(), releaseFirst = Completer<void>();
  final channel = StreamController<List<int>>();
  int calls = 0;

  @override
  Future<http.StreamedResponse> openEvents(
    http.Client client,
    String? lastEventId,
  ) async {
    calls++;
    if (calls == 1) {
      firstOpened.complete();
      if (blockFirst) {
        await releaseFirst.future;
        throw ApiError('SESSION_CHANGED', 'changed');
      }
    }
    return http.StreamedResponse(channel.stream, 200);
  }
}

void main() {
  test(
    'an old failed SSE connection cannot stop the new session stream',
    () async {
      final api = EventsApi(blockFirst: true);
      final received = Completer<String>();
      final events = EventStream(
        api,
        onEvent: (type, _) {
          if (!received.isCompleted) received.complete(type);
        },
      );
      events.start();
      await api.firstOpened.future;
      events.reset();
      events.start();
      api.releaseFirst.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      api.channel.add(
        utf8.encode(
          'id: fresh\nevent: task.succeeded\ndata: {"event_id":"fresh"}\n\n',
        ),
      );
      expect(
        await received.future.timeout(const Duration(seconds: 1)),
        'task.succeeded',
      );
      expect(events.running, isTrue);
      events.stop();
      await api.channel.close();
      api.dispose();
    },
  );

  test('SSE reset discards the old persistent event cursor', () async {
    final api = EventsApi();
    final received = Completer<void>();
    final cursors = <String>[];
    final events = EventStream(
      api,
      onLastId: cursors.add,
      onEvent: (type, _) {
        if (type == 'events.reset_required') received.complete();
      },
    )..lastEventId = 'old';
    events.start();
    await api.firstOpened.future;
    api.channel.add(
      utf8.encode('id: reset\nevent: events.reset_required\ndata: {}\n\n'),
    );
    await received.future.timeout(const Duration(seconds: 1));
    expect(events.lastEventId, isNull);
    expect(cursors, ['']);
    events.stop();
    await api.channel.close();
    api.dispose();
  });
  test('late 401 responses reuse the already refreshed access token', () async {
    var refreshes = 0;
    final api = ApiClient(
      MemoryVault(),
      client: MockClient((request) async {
        if (request.url.path.endsWith('/auth/refresh')) {
          refreshes++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return ok(testTokens('fresh'));
        }
        if (request.headers['Authorization'] == 'Bearer access-old') {
          if (request.url.query == 'slow=true') {
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          return expired();
        }
        return ok({'authorized': true});
      }),
    )..base = 'http://127.0.0.1:7790';
    addTearDown(api.dispose);
    await api.adoptTokens(testTokens('old'));
    final results = await Future.wait([
      api.get('/me'),
      api.get('/me', query: {'slow': 'true'}),
    ]);
    expect(results.every((r) => (r as Map)['authorized'] == true), isTrue);
    expect(refreshes, 1);
  });

  test('logout during refresh cannot restore the old session', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final vault = MemoryVault();
    final api = ApiClient(
      vault,
      client: MockClient((request) async {
        entered.complete();
        await release.future;
        return ok(testTokens('rotated'));
      }),
    )..base = 'http://127.0.0.1:7790';
    addTearDown(api.dispose);
    await api.adoptTokens(testTokens('old'));
    var tokenCallbacks = 0;
    api.onTokens = (_) => tokenCallbacks++;
    final refreshing = api.refreshSession();
    await entered.future;
    await api.clearSession();
    final rejected = expectLater(
      refreshing,
      throwsA(isA<ApiError>().having((e) => e.code, 'code', 'SESSION_CHANGED')),
    );
    release.complete();
    await rejected;
    expect(api.hasSession, isFalse);
    expect(vault.refresh, isNull);
    expect(tokenCallbacks, 0);
  });

  test('an old rejected refresh cannot clear a newer login', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final api = ApiClient(
      MemoryVault(),
      client: MockClient((request) async {
        entered.complete();
        await release.future;
        return http.Response(
          jsonEncode({
            'ok': false,
            'error': {'code': 'REFRESH_TOKEN_REUSED', 'message': 'reused'},
          }),
          401,
        );
      }),
    )..base = 'http://127.0.0.1:7790';
    addTearDown(api.dispose);
    await api.adoptTokens(testTokens('old'));
    var lost = false;
    api.onSessionLost = (_) => lost = true;
    final refreshing = api.refreshSession();
    await entered.future;
    await api.adoptTokens(testTokens('new'));
    final rejected = expectLater(refreshing, throwsA(isA<ApiError>()));
    release.complete();
    await rejected;
    expect(api.accessToken, 'access-new');
    expect(api.hasSession, isTrue);
    expect(lost, isFalse);
  });

  test('server addresses reject invalid URLs and enforce release HTTPS', () {
    for (final value in [
      'ftp://example.com',
      'https://',
      'https://user:password@example.com',
      'https://example.com?token=x',
      'https://example.com#fragment',
      'https://not a host',
      'http://localhost:70000',
    ]) {
      expect(
        () => normalizeBase(value),
        throwsA(isA<ApiError>()),
        reason: value,
      );
    }
    expect(
      () => validateBase('http://10.0.2.2:7790', allowHttp: false),
      throwsA(isA<ApiError>().having((e) => e.code, 'code', 'HTTPS_REQUIRED')),
    );
    expect(
      validateBase('api.example.com/api/v1/', allowHttp: false),
      'https://api.example.com',
    );
    expect(
      normalizeBase('https://example.com/prefix/api/v1'),
      'https://example.com/prefix',
    );
  });
}
