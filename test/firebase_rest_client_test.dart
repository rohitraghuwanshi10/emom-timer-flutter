import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:emom_timer_flutter/firebase_options.dart';
import 'package:emom_timer_flutter/services/firebase_rest_client.dart';

class RecordedRequest {
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;

  RecordedRequest(this.method, this.uri, this.headers, this.body);
}

class FakeRestHttpClient implements RestHttpClient {
  final List<RecordedRequest> requests = [];
  final Future<RestHttpResponse> Function(RecordedRequest req) handler;

  FakeRestHttpClient(this.handler);

  @override
  Future<RestHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    String? body,
  }) async {
    final req = RecordedRequest(method, uri, headers ?? const {}, body);
    requests.add(req);
    return handler(req);
  }
}

class MemorySessionStore implements SessionStore {
  StoredSession? stored;
  int saveCalls = 0;
  int clearCalls = 0;

  MemorySessionStore([this.stored]);

  @override
  Future<StoredSession?> load() async => stored;

  @override
  Future<void> save(StoredSession session) async {
    saveCalls++;
    stored = session;
  }

  @override
  Future<void> clear() async {
    clearCalls++;
    stored = null;
  }
}

const _testConfig = FirebaseConfig(
  apiKey: 'test-api-key',
  projectId: 'test-project',
  iosBundleId: 'com.example.test',
);

void main() {
  group('FileSessionStore', () {
    test('saves atomically with 0600 permissions, reloads, and clears',
        () async {
      final tmpDir = await Directory.systemTemp.createTemp('cp_session_test_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final store = FileSessionStore(dirProvider: () async => tmpDir);
      expect(await store.load(), isNull);

      const session = StoredSession(
        refreshToken: 'ref-123',
        email: 'home@example.com',
        uid: 'uid-abc',
      );
      await store.save(session);

      final loaded = await store.load();
      expect(loaded?.refreshToken, 'ref-123');
      expect(loaded?.email, 'home@example.com');
      expect(loaded?.uid, 'uid-abc');

      if (!Platform.isWindows) {
        final stat = await File('${tmpDir.path}/auth_session.json').stat();
        expect(stat.mode & 0x1FF, 0x180); // 0600
      }

      await store.clear();
      expect(await store.load(), isNull);
    });

    test('returns null on corrupted JSON instead of throwing', () async {
      final tmpDir = await Directory.systemTemp.createTemp('cp_corrupt_test_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      await File('${tmpDir.path}/auth_session.json').writeAsString('{broken');
      final store = FileSessionStore(dirProvider: () async => tmpDir);
      expect(await store.load(), isNull);
    });
  });

  group('FirebaseRestAuthBackend', () {
    test('sign-in caches ID token and persists refresh token', () async {
      var now = DateTime.utc(2026, 12, 6, 12, 0, 0);
      final store = MemorySessionStore();
      final http = FakeRestHttpClient((req) async {
        expect(req.uri.host, 'identitytoolkit.googleapis.com');
        expect(req.headers['X-Ios-Bundle-Identifier'], 'com.example.test');
        return RestHttpResponse(
          200,
          jsonEncode({
            'idToken': 'id-1',
            'refreshToken': 'refresh-1',
            'expiresIn': '3600',
            'localId': 'uid-1',
            'email': 'home@example.com',
          }),
        );
      });

      final backend = FirebaseRestAuthBackend(
        config: _testConfig,
        store: store,
        http: http,
        now: () => now,
      );
      await backend.init();
      expect(backend.currentUser, isNull);

      await backend.signInWithEmailAndPassword('home@example.com', 'secret');
      expect(backend.currentUser?.email, 'home@example.com');
      expect(store.stored?.refreshToken, 'refresh-1');

      // Token is cached within its 1-hour lifetime (no extra HTTP call).
      expect(await backend.getValidIdToken(), 'id-1');
      expect(http.requests.length, 1);
    });

    test('refreshes expired ID token and persists rotated refresh token',
        () async {
      var now = DateTime.utc(2026, 12, 6, 12, 0, 0);
      final store = MemorySessionStore(
        const StoredSession(
          refreshToken: 'refresh-old',
          email: 'home@example.com',
          uid: 'uid-1',
        ),
      );
      var refreshCalls = 0;
      final http = FakeRestHttpClient((req) async {
        refreshCalls++;
        expect(req.uri.host, 'securetoken.googleapis.com');
        if (refreshCalls == 1) {
          expect(req.body, 'grant_type=refresh_token&refresh_token=refresh-old');
        } else {
          expect(
            req.body,
            'grant_type=refresh_token&refresh_token=refresh-rotated',
          );
        }
        return RestHttpResponse(
          200,
          jsonEncode({
            'id_token': 'id-fresh-$refreshCalls',
            'refresh_token': 'refresh-rotated',
            'expires_in': '3600',
            'user_id': 'uid-1',
          }),
        );
      });

      final backend = FirebaseRestAuthBackend(
        config: _testConfig,
        store: store,
        http: http,
        now: () => now,
      );
      await backend.init();
      expect(backend.currentUser?.email, 'home@example.com');

      // Concurrent callers deduplicate into a single refresh request.
      final results = await Future.wait([
        backend.getValidIdToken(),
        backend.getValidIdToken(),
      ]);
      expect(results, ['id-fresh-1', 'id-fresh-1']);
      expect(http.requests.length, 1);
      expect(store.stored?.refreshToken, 'refresh-rotated');

      // Advance past expiry -> triggers next refresh using the rotated token.
      now = now.add(const Duration(hours: 2));
      expect(await backend.getValidIdToken(), 'id-fresh-2');
      expect(http.requests.length, 2);
    });

    test('transient network error on refresh preserves stored session',
        () async {
      final store = MemorySessionStore(
        const StoredSession(
          refreshToken: 'refresh-keep',
          email: 'home@example.com',
          uid: 'uid-1',
        ),
      );
      final http = FakeRestHttpClient((_) async {
        throw const SocketException('offline');
      });

      final backend = FirebaseRestAuthBackend(
        config: _testConfig,
        store: store,
        http: http,
      );
      await backend.init();

      await expectLater(
        backend.getValidIdToken(),
        throwsA(
          isA<AuthException>()
              .having((e) => e.code, 'code', 'network-request-failed'),
        ),
      );
      expect(store.clearCalls, 0);
      expect(store.stored?.refreshToken, 'refresh-keep');
      expect(backend.currentUser?.email, 'home@example.com');
    });

    test('revoked refresh token clears session and signs out', () async {
      final store = MemorySessionStore(
        const StoredSession(
          refreshToken: 'refresh-revoked',
          email: 'home@example.com',
          uid: 'uid-1',
        ),
      );
      final http = FakeRestHttpClient((_) async {
        return RestHttpResponse(
          400,
          jsonEncode({
            'error': {'message': 'INVALID_REFRESH_TOKEN'},
          }),
        );
      });

      final backend = FirebaseRestAuthBackend(
        config: _testConfig,
        store: store,
        http: http,
      );
      await backend.init();

      await expectLater(
        backend.getValidIdToken(),
        throwsA(
          isA<AuthException>()
              .having((e) => e.code, 'code', 'session-expired'),
        ),
      );
      expect(store.clearCalls, 1);
      expect(store.stored, isNull);
      expect(backend.currentUser, isNull);
    });
  });

  group('FirestoreCodec', () {
    test('round-trips ChronoPulse workout fields including hr_details', () {
      final original = <String, dynamic>{
        'profile_name': 'Rohit',
        'total_rounds_completed': 15,
        'weight_moved': 36.5,
        'is_enabled': true,
        'notes': null,
        'empty_list': <dynamic>[],
        'hr_details': [
          {
            'capture_time': '2026-12-06T18:23:06.000',
            'bpm': 152,
            'zone': 4,
            'is_recovery': 0,
          },
          {
            'capture_time': '2026-12-06T18:24:06.000',
            'bpm': 118,
            'zone': 2,
            'is_recovery': 1,
          },
        ],
      };

      final encoded = FirestoreCodec.encodeFields(original);
      expect(encoded['total_rounds_completed'], {'integerValue': '15'});
      expect(encoded['weight_moved'], {'doubleValue': 36.5});
      expect(encoded['notes'], {'nullValue': null});

      final decoded = FirestoreCodec.decodeFields(encoded);
      expect(decoded, original);
      expect(decoded['total_rounds_completed'], isA<int>());
      expect(decoded['weight_moved'], isA<double>());
    });
  });

  group('FirestoreRestClient', () {
    test('listCollection paginates across nextPageToken', () async {
      final http = FakeRestHttpClient((req) async {
        expect(req.headers['Authorization'], 'Bearer tok-1');
        if (req.uri.queryParameters['pageToken'] == null) {
          return RestHttpResponse(
            200,
            jsonEncode({
              'documents': [
                {
                  'name':
                      'projects/test-project/databases/(default)/documents/workouts/Rohit_1',
                  'fields': {
                    'reps_completed': {'integerValue': '10'},
                  },
                },
              ],
              'nextPageToken': 'page-2',
            }),
          );
        }
        return RestHttpResponse(
          200,
          jsonEncode({
            'documents': [
              {
                'name':
                    'projects/test-project/databases/(default)/documents/workouts/Rohit_2',
                'fields': {
                  'reps_completed': {'integerValue': '20'},
                },
              },
            ],
          }),
        );
      });

      final client = FirestoreRestClient(
        config: _testConfig,
        getIdToken: ({bool forceRefresh = false}) async => 'tok-1',
        http: http,
      );

      final docs = await client.listCollection('workouts');
      expect(docs.length, 2);
      expect(docs[0].id, 'Rohit_1');
      expect(docs[0].data['reps_completed'], 10);
      expect(docs[1].id, 'Rohit_2');
      expect(docs[1].data['reps_completed'], 20);
      expect(http.requests.length, 2);
    });

    test('setDocument(merge: true) and updateDocument send updateMask and encode doc IDs',
        () async {
      final http = FakeRestHttpClient((_) async => const RestHttpResponse(200, '{}'));
      final client = FirestoreRestClient(
        config: _testConfig,
        getIdToken: ({bool forceRefresh = false}) async => 'tok-1',
        http: http,
      );

      await client.setDocument(
        'templates',
        'Rohit_ABC Double 18kg',
        {'rounds': 15, 'work_speed': 4.0},
        merge: true,
      );
      expect(http.requests[0].method, 'PATCH');
      expect(
        http.requests[0].uri.path,
        '/v1/projects/test-project/databases/(default)/documents/templates/Rohit_ABC%20Double%2018kg',
      );
      expect(
        http.requests[0].uri.queryParametersAll['updateMask.fieldPaths'],
        ['rounds', 'work_speed'],
      );
      expect(
        http.requests[0].uri.queryParameters['currentDocument.exists'],
        isNull,
      );

      await client.updateDocument(
        'workouts',
        'Rohit_2026-12-06T18:23:06.000',
        {'hrr_1min': 28},
      );
      expect(
        http.requests[1].uri.queryParameters['currentDocument.exists'],
        'true',
      );
      expect(
        http.requests[1].uri.queryParametersAll['updateMask.fieldPaths'],
        ['hrr_1min'],
      );
    });

    test('retries once with forceRefresh on HTTP 401 and ignores 404 on delete',
        () async {
      var tokenCalls = 0;
      var forceRefreshed = false;
      final http = FakeRestHttpClient((req) async {
        if (req.method == 'DELETE') {
          return const RestHttpResponse(404, '{"error":{"message":"NOT_FOUND"}}');
        }
        if (req.headers['Authorization'] == 'Bearer stale') {
          return const RestHttpResponse(401, '{"error":{"message":"UNAUTHENTICATED"}}');
        }
        return const RestHttpResponse(200, '{}');
      });

      final client = FirestoreRestClient(
        config: _testConfig,
        getIdToken: ({bool forceRefresh = false}) async {
          tokenCalls++;
          if (forceRefresh) {
            forceRefreshed = true;
            return 'fresh';
          }
          return 'stale';
        },
        http: http,
      );

      final docs = await client.listCollection('profiles');
      expect(docs, isEmpty);
      expect(tokenCalls, 2);
      expect(forceRefreshed, isTrue);

      await client.deleteDocument('templates', 'missing_doc');
    });
  });
}
