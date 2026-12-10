import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ApiClient {
  static const _syncReceiveTimeout = Duration(seconds: 90);

  static const baseUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: 'https://salon-board.onrender.com',
  );

  ApiClient({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                baseUrl: baseUrl,
                connectTimeout: const Duration(seconds: 12),
                receiveTimeout: const Duration(seconds: 20),
                headers: const {'Content-Type': 'application/json'},
              ),
            ) {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final cookie = await _loadCookie();
          if (cookie != null && cookie.isNotEmpty) {
            options.headers['Cookie'] = cookie;
          }
          handler.next(options);
        },
        onResponse: (response, handler) async {
          final setCookie = response.headers.value('set-cookie');
          if (response.requestOptions.path != '/api/mobile/session' &&
              setCookie != null &&
              setCookie.isNotEmpty) {
            await _saveSessionCookie(setCookie);
          }
          handler.next(response);
        },
      ),
    );
  }

  final Dio _dio;

  Future<Map<String, dynamic>> login(
      {required String password, int? masterId}) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/api/login',
      data: {
        'password': password,
        if (masterId != null) 'master_id': masterId,
      },
    );
    return response.data ?? <String, dynamic>{};
  }

  Future<Map<String, dynamic>> openMobileSession(
      {int? expectedMasterId}) async {
    // Render may need to start the server after an idle period.
    final response = await _dio.post<Map<String, dynamic>>(
      '/api/mobile/session',
      options: Options(receiveTimeout: _syncReceiveTimeout),
    );
    final payload = response.data ?? <String, dynamic>{};
    final masterId = int.tryParse(payload['master_id']?.toString() ?? '');
    if (payload['role'] != 'master' ||
        masterId == null ||
        (expectedMasterId != null && masterId != expectedMasterId)) {
      throw StateError(
          'Хмара повернула інший профіль. Локальні записи не змінено.');
    }
    final cookie = response.headers.value('set-cookie');
    if (cookie != null && cookie.isNotEmpty) await _saveSessionCookie(cookie);
    return payload;
  }

  Future<List<dynamic>> masters() async {
    final response = await _dio.get<List<dynamic>>('/api/masters');
    return response.data ?? const [];
  }

  Future<Map<String, dynamic>> currentUser() async {
    final response = await _dio.get<Map<String, dynamic>>('/api/me');
    return response.data ?? <String, dynamic>{};
  }

  Future<Map<String, dynamic>> bootstrap() async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/api/sync/bootstrap',
      options: Options(receiveTimeout: _syncReceiveTimeout),
    );
    return response.data ?? <String, dynamic>{};
  }

  Future<Map<String, dynamic>> pull(String since,
      {List<int> conflictIds = const []}) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/api/sync/pull',
      queryParameters: {
        'since': since,
        if (conflictIds.isNotEmpty) 'conflict_ids': conflictIds.join(',')
      },
      options: Options(receiveTimeout: _syncReceiveTimeout),
    );
    return response.data ?? <String, dynamic>{};
  }

  Future<Map<String, dynamic>> push(List<Map<String, Object?>> pending) async {
    final payload = <String, List<Map<String, Object?>>>{
      'clients': [],
      'appointments': [],
      'breaks': [],
    };
    for (final item in pending) {
      final type = item['entity_type']?.toString();
      if (type == null || !payload.containsKey(type)) continue;
      final data = jsonDecode(item['data_json']?.toString() ?? '{}');
      payload[type]!.add({
        'local_id': item['local_id'],
        'server_id': item['server_id'],
        'action': item['action'],
        'mutation_id': item['mutation_id'],
        'data': data is Map ? data : <String, Object?>{},
      });
    }
    final response = await _dio.post<Map<String, dynamic>>(
      '/api/sync/push',
      data: payload,
      options: Options(receiveTimeout: _syncReceiveTimeout),
    );
    return response.data ?? <String, dynamic>{};
  }

  Future<bool> hasSession() async {
    final cookie = await _loadCookie();
    return cookie != null && cookie.isNotEmpty;
  }

  /// Return the mobile session cookie for the embedded PWA.
  Future<String?> sessionCookie() => _loadCookie();

  Future<void> logout() async {
    final cookie = await _loadCookie();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_sessionCookieKey);
    if (cookie != null && cookie.isNotEmpty) {
      unawaited(
        _dio
            .post<void>('/api/logout',
                options: Options(headers: {'Cookie': cookie}))
            .then<void>((_) {}, onError: (Object _) {}),
      );
    }
  }

  Future<String?> _loadCookie() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_sessionCookieKey);
  }

  Future<void> _saveSessionCookie(String rawCookie) async {
    final token = rawCookie
        .split(',')
        .map((part) => part.trim())
        .firstWhere((part) => part.startsWith('token='), orElse: () => '');
    if (token.isEmpty) return;

    final cookieValue = token.split(';').first;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_sessionCookieKey, cookieValue);
  }

  static const _sessionCookieKey = 'session_cookie';
}
