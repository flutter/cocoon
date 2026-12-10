// Copyright 2026 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:dummy_ci/dummy_ci.dart';
import 'package:dummy_ci/testing.dart';
import 'package:google_cloud_firestore/google_cloud_firestore.dart'
    as firestore;
import 'package:test/test.dart';

void main() {
  group('FirestoreTaskStore', () {
    late HttpServer server;
    late List<({String method, String path, Map<String, Object?> body})>
    requests;
    late Future<void> Function(
      HttpRequest request,
      Map<String, Object?> decodedBody,
    )
    handler;
    late FirestoreTaskStore store;

    setUp(() async {
      requests = <({String method, String path, Map<String, Object?> body})>[];
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.notFound
          ..write('{}');
        await req.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        final rawBody = await utf8.decoder.bind(req).join();
        final decodedBody = rawBody.isEmpty
            ? <String, Object?>{}
            : jsonDecode(rawBody) as Map<String, Object?>;
        requests.add((
          method: req.method,
          path: req.uri.path,
          body: decodedBody,
        ));
        await handler(req, decodedBody);
      });

      final db = firestore.Firestore(
        settings: firestore.Settings(
          projectId: 'test-project',
          databaseId: 'dummy-ci',
          environmentOverride: <String, String>{
            'FIRESTORE_EMULATOR_HOST': '127.0.0.1:${server.port}',
          },
        ),
      );
      store = FirestoreTaskStore(firestore: db, collectionName: 'task');
    });

    tearDown(() async {
      await store.close();
      await server.close(force: true);
    });

    TaskRecord makeTask({String uid = 'task-1'}) {
      final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
      return TaskRecord.initialFromWebhook(
        WebhookPayload(
          uid: uid,
          slug: 'flutter/flutter',
          branch: 'main',
          pr: 42,
          sha: '0123456789abcdef',
        ),
        now: now,
        logUrlBuilder: (String u, String s) => 'https://dummy.ci/logs/$u/$s',
      );
    }

    test(
      'rejects invalid and traversal uids before hitting Firestore',
      () async {
        for (final badUid in const <String>[
          '',
          'a/b/c',
          '.',
          '..',
          ' task-1 ',
          '__reserved__',
        ]) {
          await expectLater(store.get(badUid), throwsArgumentError);
          await expectLater(
            store.markTaskScheduled(
              badUid,
              updatedAt: DateTime.utc(2026, 12, 3),
            ),
            throwsArgumentError,
          );
          await expectLater(
            store.createIfAbsent(
              TaskRecord(
                uid: badUid,
                slug: 'flutter/flutter',
                branch: 'main',
                pr: 1,
                sha: 'abc',
                status: TaskStatus.inProgress,
                message: null,
                details: const <TaskDetail>[],
                taskScheduled: false,
                callbackDelivered: false,
                createdAt: DateTime.utc(2026, 12, 3),
                updatedAt: DateTime.utc(2026, 12, 3),
                completedAt: null,
              ),
            ),
            throwsArgumentError,
          );
        }
        expect(requests, isEmpty);
      },
    );

    test('createIfAbsent returns true on commit success', () async {
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode(<String, Object?>{
              'writeResults': <Map<String, Object?>>[
                <String, Object?>{'updateTime': '2026-12-03T12:00:00Z'},
              ],
              'commitTime': '2026-12-03T12:00:00Z',
            }),
          );
        await req.response.close();
      };

      final created = await store.createIfAbsent(makeTask());
      expect(created, isTrue);
      expect(requests, hasLength(1));
      expect(
        requests.single.path,
        '/v1/projects/test-project/databases/dummy-ci/documents:commit',
      );
      final writes = requests.single.body['writes'] as List<Object?>;
      final write = writes.single as Map<String, Object?>;
      expect(write['currentDocument'], <String, Object?>{'exists': false});
      final update = write['update'] as Map<String, Object?>;
      expect(
        update['name'],
        'projects/test-project/databases/dummy-ci/documents/task/task-1',
      );
    });

    test('createIfAbsent returns false on ALREADY_EXISTS', () async {
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.conflict
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode(<String, Object?>{
              'error': <String, Object?>{
                'code': 409,
                'message': 'Document already exists',
                'status': 'ALREADY_EXISTS',
              },
            }),
          );
        await req.response.close();
      };

      final created = await store.createIfAbsent(makeTask());
      expect(created, isFalse);
      expect(requests, hasLength(1));
    });

    test(
      'createIfAbsent rethrows non-ALREADY_EXISTS FirestoreException',
      () async {
        handler = (HttpRequest req, Map<String, Object?> body) async {
          req.response
            ..statusCode = HttpStatus.forbidden
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(<String, Object?>{
                'error': <String, Object?>{
                  'code': 403,
                  'message': 'Permission denied',
                  'status': 'PERMISSION_DENIED',
                },
              }),
            );
          await req.response.close();
        };

        await expectLater(
          store.createIfAbsent(makeTask()),
          throwsA(
            isA<firestore.FirestoreException>().having(
              (firestore.FirestoreException e) => e.errorCode,
              'errorCode',
              firestore.FirestoreClientErrorCode.permissionDenied,
            ),
          ),
        );
      },
    );

    test('get returns null when document is missing', () async {
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'missing':
                    'projects/test-project/databases/dummy-ci/documents/task/missing-1',
              },
            ]),
          );
        await req.response.close();
      };

      expect(await store.get('missing-1'), isNull);
      expect(
        requests.single.path,
        '/v1/projects/test-project/databases/dummy-ci/documents:batchGet',
      );
    });

    test(
      'get decodes an existing TaskRecord from Firestore document',
      () async {
        final expected = makeTask(uid: 'task-existing');
        handler = (HttpRequest req, Map<String, Object?> body) async {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'found': <String, Object?>{
                    'name':
                        'projects/test-project/databases/dummy-ci/documents/'
                        'task/task-existing',
                    'fields': <String, Object?>{
                      'uid': <String, Object?>{'stringValue': expected.uid},
                      'slug': <String, Object?>{'stringValue': expected.slug},
                      'branch': <String, Object?>{
                        'stringValue': expected.branch,
                      },
                      'pr': <String, Object?>{'integerValue': '${expected.pr}'},
                      'sha': <String, Object?>{'stringValue': expected.sha},
                      'status': <String, Object?>{
                        'stringValue': expected.status.wireValue,
                      },
                      'message': const <String, Object?>{'nullValue': null},
                      'details': <String, Object?>{
                        'arrayValue': <String, Object?>{
                          'values': <Map<String, Object?>>[
                            for (final detail in expected.details)
                              <String, Object?>{
                                'mapValue': <String, Object?>{
                                  'fields': <String, Object?>{
                                    'name': <String, Object?>{
                                      'stringValue': detail.name,
                                    },
                                    'status': <String, Object?>{
                                      'stringValue': detail.status.wireValue,
                                    },
                                    'url': <String, Object?>{
                                      'stringValue': detail.url,
                                    },
                                  },
                                },
                              },
                          ],
                        },
                      },
                      'task_scheduled': <String, Object?>{
                        'booleanValue': false,
                      },
                      'callback_delivered': <String, Object?>{
                        'booleanValue': false,
                      },
                      'created_at': <String, Object?>{
                        'timestampValue': '2026-12-03T12:00:00Z',
                      },
                      'updated_at': <String, Object?>{
                        'timestampValue': '2026-12-03T12:00:00Z',
                      },
                      'completed_at': const <String, Object?>{
                        'nullValue': null,
                      },
                    },
                    'createTime': '2026-12-03T12:00:00Z',
                    'updateTime': '2026-12-03T12:00:00Z',
                  },
                  'readTime': '2026-12-03T12:00:01Z',
                },
              ]),
            );
          await req.response.close();
        };

        final fetched = await store.get('task-existing');
        expect(fetched, expected);
      },
    );

    test('markTaskScheduled commits task_scheduled and updated_at', () async {
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode(<String, Object?>{
              'writeResults': <Map<String, Object?>>[
                <String, Object?>{'updateTime': '2026-12-03T12:01:00Z'},
              ],
              'commitTime': '2026-12-03T12:01:00Z',
            }),
          );
        await req.response.close();
      };

      await store.markTaskScheduled(
        'task-1',
        updatedAt: DateTime.utc(2026, 12, 3, 12, 1, 0),
      );
      expect(requests, hasLength(1));
      expect(
        requests.single.path,
        '/v1/projects/test-project/databases/dummy-ci/documents:commit',
      );
      final writes = requests.single.body['writes'] as List<Object?>;
      final write = writes.single as Map<String, Object?>;
      expect(write['currentDocument'], <String, Object?>{'exists': true});
      final update = write['update'] as Map<String, Object?>;
      final fields = update['fields'] as Map<String, Object?>;
      expect(fields['task_scheduled'], <String, Object?>{'booleanValue': true});
      expect(fields['updated_at'], <String, Object?>{
        'timestampValue': '2026-12-03T12:01:00Z',
      });
    });

    Map<String, Object?> firestoreDocumentFor(TaskRecord record) {
      return <String, Object?>{
        'name':
            'projects/test-project/databases/dummy-ci/documents/'
            'task/${record.uid}',
        'fields': <String, Object?>{
          'uid': <String, Object?>{'stringValue': record.uid},
          'slug': <String, Object?>{'stringValue': record.slug},
          'branch': <String, Object?>{'stringValue': record.branch},
          'pr': <String, Object?>{'integerValue': '${record.pr}'},
          'sha': <String, Object?>{'stringValue': record.sha},
          'status': <String, Object?>{'stringValue': record.status.wireValue},
          'message': record.message == null
              ? const <String, Object?>{'nullValue': null}
              : <String, Object?>{'stringValue': record.message},
          'details': <String, Object?>{
            'arrayValue': <String, Object?>{
              'values': <Map<String, Object?>>[
                for (final detail in record.details)
                  <String, Object?>{
                    'mapValue': <String, Object?>{
                      'fields': <String, Object?>{
                        'name': <String, Object?>{'stringValue': detail.name},
                        'status': <String, Object?>{
                          'stringValue': detail.status.wireValue,
                        },
                        'url': <String, Object?>{'stringValue': detail.url},
                      },
                    },
                  },
              ],
            },
          },
          'task_scheduled': <String, Object?>{
            'booleanValue': record.taskScheduled,
          },
          'callback_delivered': <String, Object?>{
            'booleanValue': record.callbackDelivered,
          },
          'created_at': <String, Object?>{
            'timestampValue': record.createdAt.toUtc().toIso8601String(),
          },
          'updated_at': <String, Object?>{
            'timestampValue': record.updatedAt.toUtc().toIso8601String(),
          },
          'completed_at': record.completedAt == null
              ? const <String, Object?>{'nullValue': null}
              : <String, Object?>{
                  'timestampValue': record.completedAt!
                      .toUtc()
                      .toIso8601String(),
                },
        },
        'createTime': record.createdAt.toUtc().toIso8601String(),
        'updateTime': record.updatedAt.toUtc().toIso8601String(),
      };
    }

    test('saveTerminalOutcome runs inside a Firestore transaction and persists '
        'when in_progress', () async {
      final existing = makeTask(uid: 'task-tx-1');
      final completedAt = DateTime.utc(2026, 12, 3, 12, 5, 0);
      final terminalDetails = <TaskDetail>[
        for (final d in existing.details)
          TaskDetail(name: d.name, status: TaskStatus.failed, url: d.url),
      ];

      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json;
        if (req.uri.path.endsWith(':beginTransaction')) {
          req.response.write(
            jsonEncode(<String, Object?>{'transaction': 'dHgx'}),
          );
        } else if (req.uri.path.endsWith(':batchGet')) {
          req.response.write(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'transaction': 'dHgx',
                'found': firestoreDocumentFor(existing),
                'readTime': '2026-12-03T12:05:00Z',
              },
            ]),
          );
        } else if (req.uri.path.endsWith(':commit')) {
          req.response.write(
            jsonEncode(<String, Object?>{
              'writeResults': <Map<String, Object?>>[
                <String, Object?>{'updateTime': '2026-12-03T12:05:00Z'},
              ],
              'commitTime': '2026-12-03T12:05:00Z',
            }),
          );
        }
        await req.response.close();
      };

      final saved = await store.saveTerminalOutcome(
        'task-tx-1',
        status: TaskStatus.failed,
        message: 'Simulated failure.',
        details: terminalDetails,
        completedAt: completedAt,
        updatedAt: completedAt,
      );

      expect(saved, isNotNull);
      expect(saved!.status, TaskStatus.failed);
      expect(saved.message, 'Simulated failure.');
      expect(saved.details, terminalDetails);
      expect(saved.completedAt, completedAt);

      final batchGetReq = requests.singleWhere(
        (r) => r.path.endsWith(':batchGet'),
      );
      expect(batchGetReq.body['newTransaction'], isNotNull);

      final commitReq = requests.singleWhere((r) => r.path.endsWith(':commit'));
      expect(commitReq.body['transaction'], 'dHgx');
      final writes = commitReq.body['writes'] as List<Object?>;
      final write = writes.single as Map<String, Object?>;
      final fields =
          (write['update'] as Map<String, Object?>)['fields']
              as Map<String, Object?>;
      expect(fields['status'], <String, Object?>{'stringValue': 'failed'});
      expect(fields['message'], <String, Object?>{
        'stringValue': 'Simulated failure.',
      });
      expect(fields['completed_at'], <String, Object?>{
        'timestampValue': '2026-12-03T12:05:00Z',
      });
      expect(fields['updated_at'], <String, Object?>{
        'timestampValue': '2026-12-03T12:05:00Z',
      });

      // Round-trip validation through TaskRecord.fromFirestoreMap.
      final parsed = TaskRecord.fromFirestoreMap(<String, Object?>{
        ...existing.toFirestoreMap(),
        'status': TaskStatus.failed.wireValue,
        'message': 'Simulated failure.',
        'details': <Map<String, Object>>[
          for (final d in terminalDetails) d.toJson(),
        ],
        'completed_at': completedAt,
        'updated_at': completedAt,
        'callback_delivered': true,
      });
      expect(parsed.status, TaskStatus.failed);
      expect(parsed.completedAt, completedAt);
      expect(parsed.callbackDelivered, isTrue);

      // Clearing a previously non-null message to null clears it on the
      // returned TaskRecord (not just in the Firestore update map).
      final withExistingMessage = makeTask(
        uid: 'task-tx-clear',
      ).copyWith(message: 'temporary in-progress note');
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json;
        if (req.uri.path.endsWith(':batchGet')) {
          req.response.write(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'transaction': 'dHgz',
                'found': firestoreDocumentFor(withExistingMessage),
                'readTime': '2026-12-03T12:05:00Z',
              },
            ]),
          );
        } else if (req.uri.path.endsWith(':commit')) {
          req.response.write(
            jsonEncode(<String, Object?>{
              'writeResults': <Map<String, Object?>>[
                <String, Object?>{'updateTime': '2026-12-03T12:05:00Z'},
              ],
              'commitTime': '2026-12-03T12:05:00Z',
            }),
          );
        }
        await req.response.close();
      };
      final cleared = await store.saveTerminalOutcome(
        'task-tx-clear',
        status: TaskStatus.succeeded,
        message: null,
        details: terminalDetails,
        completedAt: completedAt,
        updatedAt: completedAt,
      );
      expect(cleared, isNotNull);
      expect(cleared!.message, isNull);
    });

    test('saveTerminalOutcome returns existing terminal record untouched and '
        'returns null when document is missing', () async {
      final alreadyTerminal = makeTask(uid: 'task-done').copyWith(
        status: TaskStatus.succeeded,
        message: 'Already won.',
        completedAt: DateTime.utc(2026, 12, 3, 12, 4, 0),
        updatedAt: DateTime.utc(2026, 12, 3, 12, 4, 0),
      );

      var returnMissing = false;
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json;
        if (req.uri.path.endsWith(':beginTransaction')) {
          req.response.write(
            jsonEncode(<String, Object?>{'transaction': 'dHgy'}),
          );
        } else if (req.uri.path.endsWith(':batchGet')) {
          if (returnMissing) {
            req.response.write(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'transaction': 'dHgy',
                  'missing':
                      'projects/test-project/databases/dummy-ci/documents/'
                      'task/task-missing',
                },
              ]),
            );
          } else {
            req.response.write(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'transaction': 'dHgy',
                  'found': firestoreDocumentFor(alreadyTerminal),
                  'readTime': '2026-12-03T12:05:00Z',
                },
              ]),
            );
          }
        } else if (req.uri.path.endsWith(':commit')) {
          req.response.write(
            jsonEncode(<String, Object?>{
              'writeResults': const <Object?>[],
              'commitTime': '2026-12-03T12:05:00Z',
            }),
          );
        } else if (req.uri.path.endsWith(':rollback')) {
          req.response.write('{}');
        }
        await req.response.close();
      };

      final winning = await store.saveTerminalOutcome(
        'task-done',
        status: TaskStatus.infraFailure,
        message: 'Should not overwrite.',
        details: const <TaskDetail>[],
        completedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
        updatedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
      );
      expect(winning, alreadyTerminal);
      for (final req in requests.where((r) => r.path.endsWith(':commit'))) {
        expect(req.body['writes'], anyOf(isNull, isEmpty));
      }

      returnMissing = true;
      final missing = await store.saveTerminalOutcome(
        'task-missing',
        status: TaskStatus.succeeded,
        message: 'Done.',
        details: const <TaskDetail>[],
        completedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
        updatedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
      );
      expect(missing, isNull);

      await expectLater(
        store.saveTerminalOutcome(
          'task-done',
          status: TaskStatus.inProgress,
          message: null,
          details: const <TaskDetail>[],
          completedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
          updatedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
        ),
        throwsArgumentError,
      );
      await expectLater(
        store.saveTerminalOutcome(
          '../bad',
          status: TaskStatus.succeeded,
          message: null,
          details: const <TaskDetail>[],
          completedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
          updatedAt: DateTime.utc(2026, 12, 3, 12, 5, 0),
        ),
        throwsArgumentError,
      );
    });

    test(
      'markCallbackDelivered commits callback_delivered and updated_at',
      () async {
        handler = (HttpRequest req, Map<String, Object?> body) async {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(<String, Object?>{
                'writeResults': <Map<String, Object?>>[
                  <String, Object?>{'updateTime': '2026-12-03T12:06:00Z'},
                ],
                'commitTime': '2026-12-03T12:06:00Z',
              }),
            );
          await req.response.close();
        };

        await store.markCallbackDelivered(
          'task-1',
          updatedAt: DateTime.utc(2026, 12, 3, 12, 6, 0),
        );
        expect(requests, hasLength(1));
        final writes = requests.single.body['writes'] as List<Object?>;
        final write = writes.single as Map<String, Object?>;
        expect(write['currentDocument'], <String, Object?>{'exists': true});
        final fields =
            (write['update'] as Map<String, Object?>)['fields']
                as Map<String, Object?>;
        expect(fields['callback_delivered'], <String, Object?>{
          'booleanValue': true,
        });
        expect(fields['updated_at'], <String, Object?>{
          'timestampValue': '2026-12-03T12:06:00Z',
        });

        await expectLater(
          store.markCallbackDelivered(
            '../bad',
            updatedAt: DateTime.utc(2026, 12, 3, 12, 6, 0),
          ),
          throwsArgumentError,
        );
      },
    );

    test('fromConfig creates a store targeting configured database', () async {
      handler = (HttpRequest req, Map<String, Object?> body) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'missing':
                    'projects/custom-project/databases/custom-db/documents/custom-tasks/task-9',
              },
            ]),
          );
        await req.response.close();
      };
      final config = DummyCiConfig(
        projectId: 'custom-project',
        firestoreDatabaseId: 'custom-db',
        firestoreTaskCollection: 'custom-tasks',
        serviceBaseUrl: 'https://dummy-ci.example.run.app',
        cocoonJwksUrl: 'https://cocoon.example.com/api/v1/jwks',
        cocoonCallbackUrl: 'https://cocoon.example.com/api/v1/partner/callback',
      );
      final configured = FirestoreTaskStore.fromConfig(
        config,
        environmentOverride: <String, String>{
          'FIRESTORE_EMULATOR_HOST': '127.0.0.1:${server.port}',
        },
      );
      addTearDown(configured.close);

      expect(await configured.get('task-9'), isNull);
      expect(
        requests.single.path,
        '/v1/projects/custom-project/databases/custom-db/documents:batchGet',
      );
      expect(requests.single.body['documents'], <String>[
        'projects/custom-project/databases/custom-db/documents/custom-tasks/task-9',
      ]);
      await expectLater(configured.get('../bad'), throwsArgumentError);
    });
  });

  group('FakeTaskStore', () {
    test(
      'supports initialRecords, put, clear, error injection, and close',
      () async {
        final now = DateTime.utc(2026, 12, 3, 12, 0, 0);
        final record = TaskRecord.initialFromWebhook(
          const WebhookPayload(
            uid: 'fake-1',
            slug: 'flutter/flutter',
            branch: 'main',
            pr: 1,
            sha: 'abc',
          ),
          now: now,
          logUrlBuilder: (String u, String s) => 'https://x/$u/$s',
        );
        final fake = FakeTaskStore(initialRecords: <TaskRecord>[record]);
        expect(fake.records.keys, <String>['fake-1']);

        fake.put(record.copyWith(taskScheduled: true));
        expect((await fake.get('fake-1'))!.taskScheduled, isTrue);

        await expectLater(
          fake.markTaskScheduled('missing', updatedAt: now),
          throwsStateError,
        );

        fake.createError = StateError('create boom');
        await expectLater(fake.createIfAbsent(record), throwsStateError);
        fake.createError = null;

        fake.getError = StateError('get boom');
        await expectLater(fake.get('fake-1'), throwsStateError);
        fake.getError = null;

        fake.updateError = StateError('update boom');
        await expectLater(
          fake.markTaskScheduled('fake-1', updatedAt: now),
          throwsStateError,
        );
        fake.updateError = null;

        await expectLater(
          fake.saveTerminalOutcome(
            'fake-1',
            status: TaskStatus.inProgress,
            message: null,
            details: const <TaskDetail>[],
            completedAt: now,
            updatedAt: now,
          ),
          throwsArgumentError,
        );
        expect(
          await fake.saveTerminalOutcome(
            'missing',
            status: TaskStatus.succeeded,
            message: 'ok',
            details: const <TaskDetail>[],
            completedAt: now,
            updatedAt: now,
          ),
          isNull,
        );
        final saved = await fake.saveTerminalOutcome(
          'fake-1',
          status: TaskStatus.succeeded,
          message: 'ok',
          details: const <TaskDetail>[],
          completedAt: now,
          updatedAt: now,
        );
        expect(saved!.status, TaskStatus.succeeded);

        // Passing message: null clears any prior non-null message.
        fake.put(
          TaskRecord.initialFromWebhook(
            const WebhookPayload(
              uid: 'fake-clear',
              slug: 'flutter/flutter',
              branch: 'main',
              pr: 1,
              sha: 'abc',
            ),
            now: now,
            logUrlBuilder: (String u, String s) => 'https://x/$u/$s',
          ).copyWith(message: 'in progress note'),
        );
        final clearedFake = await fake.saveTerminalOutcome(
          'fake-clear',
          status: TaskStatus.succeeded,
          message: null,
          details: const <TaskDetail>[],
          completedAt: now,
          updatedAt: now,
        );
        expect(clearedFake!.message, isNull);
        expect((await fake.get('fake-clear'))!.message, isNull);
        final second = await fake.saveTerminalOutcome(
          'fake-1',
          status: TaskStatus.failed,
          message: 'should not overwrite',
          details: const <TaskDetail>[],
          completedAt: now,
          updatedAt: now,
        );
        expect(second!.status, TaskStatus.succeeded);

        await expectLater(
          fake.markCallbackDelivered('missing', updatedAt: now),
          throwsStateError,
        );
        await fake.markCallbackDelivered('fake-1', updatedAt: now);
        expect((await fake.get('fake-1'))!.callbackDelivered, isTrue);

        fake.clear();
        expect(fake.records, isEmpty);
        await fake.close();
      },
    );
  });
}
