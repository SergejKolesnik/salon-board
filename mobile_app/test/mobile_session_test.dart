import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:salon_board_mobile/core/api/api_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SessionAdapter implements HttpClientAdapter {
  _SessionAdapter(this.masterId);

  final int masterId;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      ResponseBody.fromString(
        jsonEncode({'role': 'master', 'master_id': masterId}),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          'set-cookie': ['token=test-new; HttpOnly'],
        },
      );

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({
        'session_cookie': 'token=test-original',
      }));

  ApiClient client(int serverMasterId) => ApiClient(
        dio: Dio(BaseOptions(baseUrl: 'https://example.test'))
          ..httpClientAdapter = _SessionAdapter(serverMasterId),
      );

  test('refresh for another profile never persists the returned session',
      () async {
    final api = client(8);
    await expectLater(
        api.openMobileSession(expectedMasterId: 7), throwsStateError);
    expect(await api.sessionCookie(), 'token=test-original');
  });

  test('refresh for the pinned profile persists the session', () async {
    final api = client(7);
    await api.openMobileSession(expectedMasterId: 7);
    expect(await api.sessionCookie(), 'token=test-new');
  });
}
