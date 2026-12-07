import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../firebase_options.dart';
import 'auth_service.dart';

/// Normalized authentication error returned by [FirebaseRestAuthBackend].
class AuthException implements Exception {
  final String code;
  final String? message;

  const AuthException(this.code, [this.message]);

  @override
  String toString() =>
      message == null ? 'AuthException($code)' : 'AuthException($code: $message)';
}

/// Minimal HTTP response wrapper so REST clients can be unit-tested offline.
class RestHttpResponse {
  final int statusCode;
  final String body;

  const RestHttpResponse(this.statusCode, this.body);
}

abstract class RestHttpClient {
  Future<RestHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    String? body,
  });
}

class DartIoRestHttpClient implements RestHttpClient {
  final Duration connectionTimeout;

  DartIoRestHttpClient({this.connectionTimeout = const Duration(seconds: 30)});

  @override
  Future<RestHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    String? body,
  }) async {
    final client = HttpClient()..connectionTimeout = connectionTimeout;
    try {
      final request = await client.openUrl(method, uri);
      headers?.forEach((k, v) => request.headers.set(k, v));
      if (body != null) {
        final bytes = utf8.encode(body);
        request.headers.contentLength = bytes.length;
        request.add(bytes);
      }
      final response = await request.close();
      final responseBody = await utf8.decoder.bind(response).join();
      return RestHttpResponse(response.statusCode, responseBody);
    } finally {
      client.close(force: false);
    }
  }
}

/// Persisted long-lived Firebase session (no password stored).
class StoredSession {
  final String refreshToken;
  final String email;
  final String uid;

  const StoredSession({
    required this.refreshToken,
    required this.email,
    required this.uid,
  });

  Map<String, dynamic> toJson() => {
        'refreshToken': refreshToken,
        'email': email,
        'uid': uid,
      };

  static StoredSession? fromJson(Map<String, dynamic> json) {
    final refreshToken = json['refreshToken'];
    final email = json['email'];
    final uid = json['uid'];
    if (refreshToken is String &&
        refreshToken.isNotEmpty &&
        email is String &&
        email.isNotEmpty &&
        uid is String &&
        uid.isNotEmpty) {
      return StoredSession(refreshToken: refreshToken, email: email, uid: uid);
    }
    return null;
  }
}

abstract class SessionStore {
  Future<StoredSession?> load();
  Future<void> save(StoredSession session);
  Future<void> clear();
}

/// Stores the Firebase refresh token atomically with owner-only (`0600`)
/// permissions in the OS application support directory.
class FileSessionStore implements SessionStore {
  final Future<Directory> Function() _dirProvider;
  final String fileName;

  FileSessionStore({
    Future<Directory> Function()? dirProvider,
    this.fileName = 'auth_session.json',
  }) : _dirProvider = dirProvider ?? getApplicationSupportDirectory;

  Future<File> _file() async {
    final dir = await _dirProvider();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return File(p.join(dir.path, fileName));
  }

  @override
  Future<StoredSession?> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return StoredSession.fromJson(decoded);
      }
      return null;
    } catch (e) {
      debugPrint('FileSessionStore: Failed to load session: $e');
      return null;
    }
  }

  @override
  Future<void> save(StoredSession session) async {
    final file = await _file();
    final tmp = File('${file.path}.tmp.$pid');
    await tmp.writeAsString(jsonEncode(session.toJson()), flush: true);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', tmp.path]);
      } catch (_) {
        // Best-effort POSIX permission hardening.
      }
    }
    await tmp.rename(file.path);
  }

  @override
  Future<void> clear() async {
    try {
      final file = await _file();
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      debugPrint('FileSessionStore: Failed to clear session: $e');
    }
  }
}

/// Pure-Dart Firebase Auth REST backend (Identity Toolkit + Secure Token API).
class FirebaseRestAuthBackend implements AuthBackend {
  final FirebaseConfig config;
  final SessionStore _store;
  final RestHttpClient _http;
  final DateTime Function() _now;

  StoredSession? _session;
  String? _idToken;
  DateTime? _idTokenExpiresAt;
  Future<String>? _inFlightRefresh;
  final _controller = StreamController<AuthUser?>.broadcast();

  FirebaseRestAuthBackend({
    FirebaseConfig? config,
    SessionStore? store,
    RestHttpClient? http,
    DateTime Function()? now,
  })  : config = config ?? DefaultFirebaseOptions.currentPlatform,
        _store = store ?? FileSessionStore(),
        _http = http ?? DartIoRestHttpClient(),
        _now = now ?? DateTime.now;

  @override
  AuthUser? get currentUser {
    final s = _session;
    if (s == null) return null;
    return AuthUser(isAnonymous: false, email: s.email);
  }

  @override
  Stream<AuthUser?> authStateChanges() => _controller.stream;

  @override
  Future<void> init() async {
    _session = await _store.load();
    _controller.add(currentUser);
  }

  Map<String, String> _baseHeaders(String contentType) => {
        'Content-Type': contentType,
        'X-Ios-Bundle-Identifier': config.iosBundleId,
      };

  @override
  Future<void> signInWithEmailAndPassword(String email, String password) async {
    final uri = Uri.https(
      'identitytoolkit.googleapis.com',
      '/v1/accounts:signInWithPassword',
      {'key': config.apiKey},
    );

    final RestHttpResponse res;
    try {
      res = await _http.send(
        'POST',
        uri,
        headers: _baseHeaders('application/json'),
        body: jsonEncode({
          'email': email,
          'password': password,
          'returnSecureToken': true,
        }),
      );
    } on SocketException catch (e) {
      throw AuthException('network-request-failed', e.message);
    } on HandshakeException catch (e) {
      throw AuthException('network-request-failed', e.message);
    } on HttpException catch (e) {
      throw AuthException('network-request-failed', e.message);
    }

    final decoded = _tryDecodeMap(res.body);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final rawMsg = _extractErrorMessage(decoded) ?? 'HTTP_${res.statusCode}';
      throw AuthException(normalizeRestAuthError(rawMsg), rawMsg);
    }

    final idToken = decoded?['idToken'] as String?;
    final refreshToken = decoded?['refreshToken'] as String?;
    final uid = decoded?['localId'] as String?;
    final resolvedEmail = (decoded?['email'] as String?) ?? email;
    final expiresInSec =
        int.tryParse((decoded?['expiresIn'] ?? '3600').toString()) ?? 3600;

    if (idToken == null || refreshToken == null || uid == null) {
      throw const AuthException('internal-error', 'Incomplete auth response');
    }

    final session = StoredSession(
      refreshToken: refreshToken,
      email: resolvedEmail,
      uid: uid,
    );
    await _store.save(session);
    _session = session;
    _idToken = idToken;
    _idTokenExpiresAt = _now().add(Duration(seconds: expiresInSec - 60));
    _controller.add(currentUser);
  }

  @override
  Future<String> getValidIdToken({bool forceRefresh = false}) async {
    final session = _session;
    if (session == null) {
      throw const AuthException('not-signed-in', 'No active session');
    }

    if (!forceRefresh &&
        _idToken != null &&
        _idTokenExpiresAt != null &&
        _now().isBefore(_idTokenExpiresAt!)) {
      return _idToken!;
    }

    // Deduplicate concurrent refreshes.
    final existing = _inFlightRefresh;
    if (existing != null) return existing;

    final future = _refreshIdToken(session);
    _inFlightRefresh = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightRefresh, future)) {
        _inFlightRefresh = null;
      }
    }
  }

  Future<String> _refreshIdToken(StoredSession session) async {
    final uri = Uri.https(
      'securetoken.googleapis.com',
      '/v1/token',
      {'key': config.apiKey},
    );

    final RestHttpResponse res;
    try {
      res = await _http.send(
        'POST',
        uri,
        headers: _baseHeaders('application/x-www-form-urlencoded'),
        body:
            'grant_type=refresh_token&refresh_token=${Uri.encodeQueryComponent(session.refreshToken)}',
      );
    } on SocketException catch (e) {
      throw AuthException('network-request-failed', e.message);
    } on HandshakeException catch (e) {
      throw AuthException('network-request-failed', e.message);
    } on HttpException catch (e) {
      throw AuthException('network-request-failed', e.message);
    }

    final decoded = _tryDecodeMap(res.body);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final rawMsg = _extractErrorMessage(decoded) ?? 'HTTP_${res.statusCode}';
      if (_isRevocationError(rawMsg)) {
        debugPrint(
          'FirebaseRestAuthBackend: Session revoked ($rawMsg); clearing stored token.',
        );
        await signOut();
      }
      throw AuthException(normalizeRestAuthError(rawMsg), rawMsg);
    }

    final newIdToken = decoded?['id_token'] as String?;
    final newRefreshToken =
        (decoded?['refresh_token'] as String?) ?? session.refreshToken;
    final expiresInSec =
        int.tryParse((decoded?['expires_in'] ?? '3600').toString()) ?? 3600;

    if (newIdToken == null || newIdToken.isEmpty) {
      throw const AuthException('internal-error', 'Missing id_token on refresh');
    }

    _idToken = newIdToken;
    _idTokenExpiresAt = _now().add(Duration(seconds: expiresInSec - 60));

    if (newRefreshToken != session.refreshToken) {
      final updated = StoredSession(
        refreshToken: newRefreshToken,
        email: session.email,
        uid: session.uid,
      );
      _session = updated;
      await _store.save(updated);
    }

    return newIdToken;
  }

  @override
  Future<void> signOut() async {
    _session = null;
    _idToken = null;
    _idTokenExpiresAt = null;
    await _store.clear();
    _controller.add(null);
  }

  static bool _isRevocationError(String rawMsg) {
    final upper = rawMsg.toUpperCase();
    return upper.contains('INVALID_REFRESH_TOKEN') ||
        upper.contains('TOKEN_EXPIRED') ||
        upper.contains('USER_DISABLED') ||
        upper.contains('USER_NOT_FOUND');
  }

  @visibleForTesting
  static String normalizeRestAuthError(String rawMsg) {
    final token = rawMsg.split(':').first.trim().toUpperCase();
    switch (token) {
      case 'INVALID_LOGIN_CREDENTIALS':
        return 'invalid-credential';
      case 'INVALID_PASSWORD':
        return 'wrong-password';
      case 'EMAIL_NOT_FOUND':
      case 'USER_NOT_FOUND':
        return 'user-not-found';
      case 'INVALID_EMAIL':
        return 'invalid-email';
      case 'TOO_MANY_ATTEMPTS_TRY_LATER':
        return 'too-many-requests';
      case 'USER_DISABLED':
        return 'user-disabled';
      case 'OPERATION_NOT_ALLOWED':
        return 'operation-not-allowed';
      case 'TOKEN_EXPIRED':
      case 'INVALID_REFRESH_TOKEN':
        return 'session-expired';
      default:
        return token.toLowerCase().replaceAll('_', '-');
    }
  }
}

/// Decoded Firestore document returned by [FirestoreStore].
class RemoteDoc {
  final String id;
  final Map<String, dynamic> data;

  const RemoteDoc(this.id, this.data);
}

/// Thin abstraction over Firestore operations used by [SyncService].
abstract class FirestoreStore {
  Future<List<RemoteDoc>> listCollection(String collection);
  Future<void> setDocument(
    String collection,
    String docId,
    Map<String, dynamic> data, {
    bool merge = false,
  });
  Future<void> updateDocument(
    String collection,
    String docId,
    Map<String, dynamic> fields,
  );
  Future<void> deleteDocument(String collection, String docId);
}

/// Encodes and decodes Dart values to/from Firestore v1 REST JSON Value objects.
class FirestoreCodec {
  static Map<String, dynamic> encodeFields(Map<String, dynamic> data) {
    return {
      for (final entry in data.entries) entry.key: encodeValue(entry.value),
    };
  }

  static Map<String, dynamic> encodeValue(dynamic value) {
    if (value == null) return const {'nullValue': null};
    if (value is bool) return {'booleanValue': value};
    if (value is int) return {'integerValue': value.toString()};
    if (value is double) return {'doubleValue': value};
    if (value is String) return {'stringValue': value};
    if (value is List) {
      if (value.isEmpty) return const {'arrayValue': <String, dynamic>{}};
      return {
        'arrayValue': {
          'values': value.map(encodeValue).toList(),
        },
      };
    }
    if (value is Map) {
      return {
        'mapValue': {
          'fields': encodeFields(
            value.map((k, v) => MapEntry(k.toString(), v)),
          ),
        },
      };
    }
    return {'stringValue': value.toString()};
  }

  static Map<String, dynamic> decodeFields(Map<String, dynamic>? fields) {
    if (fields == null) return <String, dynamic>{};
    return {
      for (final entry in fields.entries)
        entry.key: decodeValue(entry.value as Map<String, dynamic>),
    };
  }

  static dynamic decodeValue(Map<String, dynamic> raw) {
    if (raw.containsKey('nullValue')) return null;
    if (raw.containsKey('booleanValue')) return raw['booleanValue'] as bool;
    if (raw.containsKey('integerValue')) {
      return int.parse(raw['integerValue'].toString());
    }
    if (raw.containsKey('doubleValue')) {
      return (raw['doubleValue'] as num).toDouble();
    }
    if (raw.containsKey('stringValue')) return raw['stringValue'] as String;
    if (raw.containsKey('timestampValue')) {
      return raw['timestampValue'] as String;
    }
    if (raw.containsKey('arrayValue')) {
      final arr = raw['arrayValue'] as Map<String, dynamic>;
      final values = arr['values'] as List<dynamic>?;
      if (values == null) return <dynamic>[];
      return values
          .map((e) => decodeValue(e as Map<String, dynamic>))
          .toList();
    }
    if (raw.containsKey('mapValue')) {
      final map = raw['mapValue'] as Map<String, dynamic>;
      return decodeFields(map['fields'] as Map<String, dynamic>?);
    }
    return null;
  }
}

/// Pure-Dart Firestore v1 REST API client authenticated with Firebase ID tokens.
class FirestoreRestClient implements FirestoreStore {
  final FirebaseConfig config;
  final Future<String> Function({bool forceRefresh}) _getIdToken;
  final RestHttpClient _http;

  FirestoreRestClient({
    FirebaseConfig? config,
    Future<String> Function({bool forceRefresh})? getIdToken,
    RestHttpClient? http,
  })  : config = config ?? DefaultFirebaseOptions.currentPlatform,
        _getIdToken = getIdToken ?? AuthService.instance.getValidIdToken,
        _http = http ?? DartIoRestHttpClient();

  Uri _buildUri(
    List<String> extraSegments, {
    Map<String, dynamic>? queryParameters,
  }) {
    return Uri(
      scheme: 'https',
      host: 'firestore.googleapis.com',
      pathSegments: [
        'v1',
        'projects',
        config.projectId,
        'databases',
        '(default)',
        'documents',
        ...extraSegments,
      ],
      queryParameters: queryParameters,
    );
  }

  Future<RestHttpResponse> _authorizedRequest(
    String method,
    Uri uri, {
    String? body,
  }) async {
    Future<RestHttpResponse> run(String token) {
      return _http.send(
        method,
        uri,
        headers: {
          'Authorization': 'Bearer $token',
          if (body != null) 'Content-Type': 'application/json',
        },
        body: body,
      );
    }

    var token = await _getIdToken(forceRefresh: false);
    var res = await run(token);
    if (res.statusCode == 401) {
      // Retry once with a freshly minted ID token (e.g. local clock skew).
      token = await _getIdToken(forceRefresh: true);
      res = await run(token);
    }
    return res;
  }

  static final _simpleFieldName = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  static String _escapeFieldPath(String key) {
    if (_simpleFieldName.hasMatch(key)) return key;
    final escaped = key.replaceAll('\\', '\\\\').replaceAll('`', '\\`');
    return '`$escaped`';
  }

  void _checkOk(RestHttpResponse res, String action) {
    if (res.statusCode >= 200 && res.statusCode < 300) return;
    final decoded = _tryDecodeMap(res.body);
    final msg = _extractErrorMessage(decoded) ?? res.body;
    throw HttpException('Firestore $action failed (${res.statusCode}): $msg');
  }

  @override
  Future<List<RemoteDoc>> listCollection(String collection) async {
    final docs = <RemoteDoc>[];
    String? pageToken;

    do {
      final uri = _buildUri(
        [collection],
        queryParameters: {
          'pageSize': '300',
          'pageToken': ?pageToken,
        },
      );
      final res = await _authorizedRequest('GET', uri);
      _checkOk(res, 'list $collection');

      final decoded = _tryDecodeMap(res.body) ?? const <String, dynamic>{};
      final rawDocs = decoded['documents'] as List<dynamic>?;
      if (rawDocs != null) {
        for (final item in rawDocs) {
          final docMap = item as Map<String, dynamic>;
          final name = docMap['name'] as String;
          final id = name.split('/').last;
          final fields = docMap['fields'] as Map<String, dynamic>?;
          docs.add(RemoteDoc(id, FirestoreCodec.decodeFields(fields)));
        }
      }
      final next = decoded['nextPageToken'] as String?;
      pageToken = (next != null && next.isNotEmpty) ? next : null;
    } while (pageToken != null);

    return docs;
  }

  @override
  Future<void> setDocument(
    String collection,
    String docId,
    Map<String, dynamic> data, {
    bool merge = false,
  }) async {
    if (merge && data.isEmpty) return;
    final query = merge
        ? <String, dynamic>{
            'updateMask.fieldPaths': data.keys.map(_escapeFieldPath).toList(),
          }
        : null;
    final uri = _buildUri([collection, docId], queryParameters: query);
    final body = jsonEncode({'fields': FirestoreCodec.encodeFields(data)});
    final res = await _authorizedRequest('PATCH', uri, body: body);
    _checkOk(res, 'set $collection/$docId');
  }

  @override
  Future<void> updateDocument(
    String collection,
    String docId,
    Map<String, dynamic> fields,
  ) async {
    if (fields.isEmpty) return;
    final uri = _buildUri(
      [collection, docId],
      queryParameters: {
        'currentDocument.exists': 'true',
        'updateMask.fieldPaths': fields.keys.map(_escapeFieldPath).toList(),
      },
    );
    final body = jsonEncode({'fields': FirestoreCodec.encodeFields(fields)});
    final res = await _authorizedRequest('PATCH', uri, body: body);
    _checkOk(res, 'update $collection/$docId');
  }

  @override
  Future<void> deleteDocument(String collection, String docId) async {
    final uri = _buildUri([collection, docId]);
    final res = await _authorizedRequest('DELETE', uri);
    if (res.statusCode == 404) return;
    _checkOk(res, 'delete $collection/$docId');
  }
}

Map<String, dynamic>? _tryDecodeMap(String body) {
  if (body.isEmpty) return null;
  try {
    final decoded = jsonDecode(body);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

String? _extractErrorMessage(Map<String, dynamic>? decoded) {
  final err = decoded?['error'];
  if (err is Map<String, dynamic>) {
    final msg = err['message'];
    if (msg is String && msg.isNotEmpty) return msg;
  }
  return null;
}
