// Copyright 2024 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:io';

import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_integration_test/testing.dart';
import 'package:cocoon_server_test/test_logging.dart';
import 'package:cocoon_service/src/model/firestore/task.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:googleapis/firestore/v1.dart' as g;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Matches an [ArgumentError] about the argument [name] whose message
/// contains [message].
Matcher _throwsArgumentError(String name, String message) {
  return throwsA(
    isA<ArgumentError>()
        .having((e) => e.name, 'name', name)
        .having((e) => '${e.message}', 'message', contains(message)),
  );
}

void main() {
  useTestLoggerPerTest();

  late FakeFirestoreService firestore;

  setUp(() {
    firestore = FakeFirestoreService();
  });

  group('tryPeekDocument', () {
    test('returns null if the document does not exist', () {
      expect(
        firestore.tryPeekDocumentByPath('messages', 'does-not-exist'),
        isNull,
      );
    });

    test('returns a clone of a matching document', () {
      final newDoc = firestore.putDocument(
        g.Document(
          fields: {'Hello': 'World'.toValue()},
          name: firestore.resolveDocumentName('messages', 'greeting'),
        ),
      );

      expect(
        firestore.tryPeekDocumentByName(newDoc.name!),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );

      newDoc.fields!['Hello'] = 'Changed'.toValue();
      final peeked = firestore.tryPeekDocumentByName(newDoc.name!)!;
      peeked.fields!['Hello'] = 'Changed'.toValue();

      expect(
        firestore.tryPeekDocumentByName(newDoc.name!),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
        reason: 'Should have returned a clone that is not changed',
      );
    });
  });

  test('failOnWrite forces a 500 error', () {
    final blockDoc = g.Document(
      fields: {'Hello': 'World'.toValue()},
      name: firestore.resolveDocumentName('messages', 'greeting'),
    );

    firestore.failOnWriteDocument(blockDoc);

    expect(
      () => firestore.putDocument(blockDoc),
      throwsA(
        isA<g.DetailedApiRequestError>().having((e) => e.status, 'status', 500),
      ),
    );
  });

  test('reset clears failOnTransactionCommit', () async {
    firestore.failOnTransactionCommit();
    firestore.reset();

    final name = firestore.resolveDocumentName('messages', 'greeting');
    await firestore.writeViaTransaction([
      g.Write(
        update: g.Document(name: name, fields: {'Hello': 'World'.toValue()}),
      ),
    ]);

    expect(firestore.tryPeekDocumentByName(name), isNotNull);
  });

  group('createDocument', () {
    test('generates a default document name if none is provided', () async {
      final document = await firestore.createDocument(
        g.Document(),
        collectionId: 'collection-id',
      );
      expect(document.name, isNotEmpty);
    });

    test('fails if Document.name is set but it is not valid', () async {
      await expectLater(
        () => firestore.createDocument(
          g.Document()..name = 'document-name',
          collectionId: 'collection-id',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Unexpected database'),
          ),
        ),
      );
    });

    test('succeeds if Document.name is set and it does not exist', () async {
      final document = await firestore.createDocument(
        g.Document()
          ..name = p.join(
            'projects',
            'flutter-dashboard',
            'databases',
            'cocoon',
            'documents',
            'collection-id',
            'document-name',
          ),
        collectionId: 'collection-id',
      );
      expect(document.name, endsWith('/document-name'));
    });

    test('fails if Document.name is set and it already exists', () async {
      await firestore.createDocument(
        g.Document()
          ..name = p.join(
            'projects',
            'flutter-dashboard',
            'databases',
            'cocoon',
            'documents',
            'collection-id',
            'document-name',
          ),
        collectionId: 'collection-id',
      );

      await expectLater(
        () => firestore.createDocument(
          g.Document()
            ..name = p.join(
              'projects',
              'flutter-dashboard',
              'databases',
              'cocoon',
              'documents',
              'collection-id',
              'document-name',
            ),
          collectionId: 'collection-id',
        ),
        throwsA(
          isA<g.DetailedApiRequestError>().having(
            (e) => e.message,
            'message',
            contains('already exists'),
          ),
        ),
      );
    });

    test('succeeds if documentId is provided and does not exist', () async {
      final document = await firestore.createDocument(
        g.Document(),
        collectionId: 'collection-id',
        documentId: 'document-id',
      );
      expect(document.name, endsWith('/document-id'));
    });

    test('fails if documentId is provided and it already exists', () async {
      await firestore.createDocument(
        g.Document(),
        collectionId: 'collection-id',
        documentId: 'document-id',
      );

      await expectLater(
        () => firestore.createDocument(
          g.Document(),
          collectionId: 'collection-id',
          documentId: 'document-id',
        ),
        throwsA(
          isA<g.DetailedApiRequestError>().having(
            (e) => e.message,
            'message',
            contains('already exists'),
          ),
        ),
      );
    });
  });

  group('batchWriteDocuments', () {
    const expectedDatabase = 'projects/flutter-dashboard/databases/cocoon';

    group('must match expected database', () {
      test('bad projectId', () async {
        await expectLater(
          firestore.batchWriteDocuments(
            g.BatchWriteRequest(),
            'projects/unexpected-project-id/databases/cocoon',
          ),
          throwsA(isStateError),
        );
      });

      test('bad databaseId', () async {
        await expectLater(
          firestore.batchWriteDocuments(
            g.BatchWriteRequest(),
            'projects/flutter-dashboard/databases/unexpected-database-id',
          ),
          throwsA(isStateError),
        );
      });

      test('bad overall format', () async {
        await expectLater(
          firestore.batchWriteDocuments(
            g.BatchWriteRequest(),
            'projectZ/flutter-dashboard/databaseS/cocoon',
          ),
          throwsA(isStateError),
        );
      });
    });

    test('requires "update"', () async {
      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: [g.Write()]),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code != 0)),
      );
    });

    test('requires "name"', () async {
      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: [g.Write(update: g.Document())]),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code != 0)),
      );
    });

    test('updates an existing document if it exists', () async {
      final existingDoc = g.Document(
        name: firestore.resolveDocumentName('collection-id', 'document-id'),
      );
      firestore.putDocument(existingDoc);

      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(
          writes: [
            g.Write(
              currentDocument: g.Precondition(exists: true),
              update: g.Document(
                name: existingDoc.name,
                fields: {'Hello': 'World'.toValue()},
              ),
            ),
          ],
        ),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code == 0)),
      );

      expect(
        firestore.tryPeekDocumentByName(existingDoc.name!),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );
    });

    test('fails to update a document that does not exist', () async {
      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(
          writes: [
            g.Write(
              currentDocument: g.Precondition(exists: true),
              update: g.Document(
                name: firestore.resolveDocumentName(
                  'collection-id',
                  'document-id',
                ),
                fields: {'Hello': 'World'.toValue()},
              ),
            ),
          ],
        ),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code != 0)),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'document-id'),
        ),
        isNull,
      );
    });

    test('inserts a new document if it does not exist', () async {
      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(
          writes: [
            g.Write(
              currentDocument: g.Precondition(exists: false),
              update: g.Document(
                name: firestore.resolveDocumentName(
                  'collection-id',
                  'document-id',
                ),
                fields: {'Hello': 'World'.toValue()},
              ),
            ),
          ],
        ),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code == 0)),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'document-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );
    });

    test('fails to insert a new document if already exists', () async {
      final existingDoc = g.Document(
        name: firestore.resolveDocumentName('collection-id', 'document-id'),
      );
      firestore.putDocument(existingDoc);

      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(
          writes: [
            g.Write(
              currentDocument: g.Precondition(exists: false),
              update: g.Document(
                name: firestore.resolveDocumentName(
                  'collection-id',
                  'document-id',
                ),
                fields: {'Hello': 'World'.toValue()},
              ),
            ),
          ],
        ),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code != 0)),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'document-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          isNull,
        ),
      );
    });

    test('updates existing document and inserts a new document', () async {
      final existingDoc = g.Document(
        name: firestore.resolveDocumentName('collection-id', 'existing-id'),
      );
      firestore.putDocument(existingDoc);

      final response = await firestore.batchWriteDocuments(
        g.BatchWriteRequest(
          writes: [
            g.Write(
              update: g.Document(
                name: firestore.resolveDocumentName(
                  'collection-id',
                  'existing-id',
                ),
                fields: {'Hello': 'World'.toValue()},
              ),
            ),
            g.Write(
              update: g.Document(
                name: firestore.resolveDocumentName('collection-id', 'new-id'),
                fields: {'Hello': 'World'.toValue()},
              ),
            ),
          ],
        ),
        expectedDatabase,
      );

      expect(
        response.status,
        allOf(isNotEmpty, everyElement((g.Status status) => status.code == 0)),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'existing-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'new-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );
    });
  });

  group('writeViaTransaction', () {
    test('writes successfully', () async {
      final existingDoc = g.Document(
        name: firestore.resolveDocumentName('collection-id', 'existing-id'),
      );
      firestore.putDocument(existingDoc);

      await firestore.writeViaTransaction([
        g.Write(
          update: g.Document(
            name: firestore.resolveDocumentName('collection-id', 'existing-id'),
            fields: {'Hello': 'World'.toValue()},
          ),
        ),
        g.Write(
          update: g.Document(
            name: firestore.resolveDocumentName('collection-id', 'new-id'),
            fields: {'Hello': 'World'.toValue()},
          ),
        ),
      ]);

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'existing-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'new-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          'World',
        ),
      );
    });

    test('aborts and does not apply writes', () async {
      final existingDoc = g.Document(
        name: firestore.resolveDocumentName('collection-id', 'existing-id'),
      );
      firestore.putDocument(existingDoc);

      await expectLater(
        firestore.writeViaTransaction([
          g.Write(
            // This will fail
            currentDocument: g.Precondition(exists: false),
            update: g.Document(
              name: firestore.resolveDocumentName(
                'collection-id',
                'existing-id',
              ),
              fields: {'Hello': 'World'.toValue()},
            ),
          ),
          g.Write(
            update: g.Document(
              name: firestore.resolveDocumentName('collection-id', 'new-id'),
              fields: {'Hello': 'World'.toValue()},
            ),
          ),
        ]),
        throwsA(
          isA<g.DetailedApiRequestError>().having(
            (e) => e.status,
            'status',
            HttpStatus.conflict,
          ),
        ),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'existing-id'),
        ),
        isA<g.Document>().having(
          (d) => d.fields?['Hello']?.stringValue,
          "['Hello']?.stringValue",
          isNull,
        ),
      );

      expect(
        firestore.tryPeekDocumentByName(
          firestore.resolveDocumentName('collection-id', 'new-id'),
        ),
        isNull,
      );
    });
  });

  group('query', () {
    group('filter', () {
      group('bool', () {
        setUp(() {
          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '1'),
              fields: {'is_flaky': true.toValue()},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '2'),
              fields: {'is_flaky': false.toValue()},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '3'),
              fields: {'is_flaky': g.Value(booleanValue: null)},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '4'),
              fields: {},
            ),
          );
        });

        test('== true', () async {
          final query = await firestore.query('items', {'is_flaky =': true});
          expect(query.map((q) => q.name), [endsWith('1')]);
        });

        test('!= true', () async {
          final query = await firestore.query('items', {'is_flaky !=': true});
          expect(query.map((q) => q.name), [
            endsWith('2'),
            endsWith('3'),
            endsWith('4'),
          ]);
        });

        test('== false', () async {
          final query = await firestore.query('items', {'is_flaky =': false});
          expect(query.map((q) => q.name), [endsWith('2')]);
        });

        test('!= false', () async {
          final query = await firestore.query('items', {'is_flaky !=': false});
          expect(query.map((q) => q.name), [
            endsWith('1'),
            endsWith('3'),
            endsWith('4'),
          ]);
        });
      });

      group('string', () {
        setUp(() {
          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '1'),
              fields: {'task': 'Eat'.toValue()},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '2'),
              fields: {'task': 'Sleep'.toValue()},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '3'),
              fields: {'task': g.Value(stringValue: null)},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '4'),
              fields: {},
            ),
          );
        });

        test('== "Eat"', () async {
          final query = await firestore.query('items', {'task =': 'Eat'});
          expect(query.map((q) => q.name), [endsWith('1')]);
        });

        test('!= Eat', () async {
          final query = await firestore.query('items', {'task !=': 'Eat'});
          expect(query.map((q) => q.name), [
            endsWith('2'),
            endsWith('3'),
            endsWith('4'),
          ]);
        });

        test('> Eat', () async {
          final query = await firestore.query('items', {'task >': 'Eat'});
          expect(query.map((q) => q.name), [endsWith('2')]);
        });

        test('>= Eat', () async {
          final query = await firestore.query('items', {'task >=': 'Eat'});
          expect(query.map((q) => q.name), [endsWith('1'), endsWith('2')]);
        });
      });

      group('int', () {
        setUp(() {
          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '1'),
              fields: {'calories': 200.toValue()},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '2'),
              fields: {'calories': 500.toValue()},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '3'),
              fields: {'calories': g.Value(integerValue: null)},
            ),
          );

          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '4'),
              fields: {},
            ),
          );
        });

        test('== 200', () async {
          final query = await firestore.query('items', {'calories =': 200});
          expect(query.map((q) => q.name), [endsWith('1')]);
        });

        test('!= 200', () async {
          final query = await firestore.query('items', {'calories !=': 200});
          expect(query.map((q) => q.name), [
            endsWith('2'),
            endsWith('3'),
            endsWith('4'),
          ]);
        });

        test('> 200', () async {
          final query = await firestore.query('items', {'calories >': 200});
          expect(query.map((q) => q.name), [endsWith('2')]);
        });

        test('>= 200', () async {
          final query = await firestore.query('items', {'calories >=': 200});
          expect(query.map((q) => q.name), [endsWith('1'), endsWith('2')]);
        });
      });

      test('multiple filters', () async {
        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {'is_spicy': true.toValue(), 'calories': 200.toValue()},
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {'is_spicy': false.toValue(), 'calories': 500.toValue()},
          ),
        );

        final query = await firestore.query('items', {
          'calories >=': 200,
          'is_spicy =': true,
        });
        expect(query.map((q) => q.name), [endsWith('1')]);
      });

      test('multiple filters with OR', () async {
        firestore.putDocuments([
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {'is_spicy': true.toValue(), 'calories': 200.toValue()},
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {'is_spicy': false.toValue(), 'calories': 500.toValue()},
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '3'),
            fields: {'is_spicy': false.toValue(), 'calories': 100.toValue()},
          ),
        ]);

        final query = await firestore.query('items', {
          'calories >=': 200,
          'is_spicy =': true,
        }, compositeFilterOp: kCompositeFilterOpOr);
        expect(query.map((q) => q.name), [endsWith('1'), endsWith('2')]);
      });

      test('array_contains', () async {
        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {
              'an_array': [1, 2, 3].toValue(),
            },
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {
              'an_array': ['a', 'b', 'c'].toValue(),
            },
          ),
        );

        final query = await firestore.query('items', {'an_array @>': 1});
        expect(query.map((q) => q.name), [endsWith('1')]);
      });

      test('not-in excludes matching values and missing/null fields', () async {
        firestore.putDocuments([
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {'slug': 'flutter/flutter'.toValue()},
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {'slug': 'flutter/cocoon'.toValue()},
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '3'),
            fields: {'slug': 'flutter/packages'.toValue()},
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '4'),
            fields: {'slug': g.Value(stringValue: null)},
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '5'),
            fields: {},
          ),
        ]);

        final query = await firestore.query('items', {
          'slug not-in': ['flutter/cocoon'],
        });
        expect(query.map((q) => q.name), [endsWith('1'), endsWith('3')]);
      });

      test('not-in rejects empty or >10 element lists', () async {
        expect(
          () => firestore.query('items', {'slug not-in': <String>[]}),
          throwsArgumentError,
        );
        expect(
          () => firestore.query('items', {
            'slug not-in': List.generate(11, (i) => 'repo/$i'),
          }),
          throwsArgumentError,
        );
      });

      test('supports field names with spaces and punctuation', () async {
        firestore.putDocuments([
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {
              'Dashboard Checks': '147060260820'.toValue(),
              'ci.yaml validation': '100'.toValue(),
              'this is my field': 'value'.toValue(),
            },
          ),
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {
              'Dashboard Checks': '999'.toValue(),
              'ci.yaml validation': '100'.toValue(),
              'this is my field': 'other'.toValue(),
            },
          ),
        ]);

        final query = await firestore.query('items', {
          'Dashboard Checks =': '147060260820',
          'ci.yaml validation =': '100',
          'this is my field      !=': 'other',
        });
        expect(query.map((q) => q.name), [endsWith('1')]);
      });

      test('rejects malformed filter strings', () async {
        for (final invalid in const [
          '',
          '   =',
          'field',
          'field=',
          'field ==',
          'field = extra',
        ]) {
          expect(
            () => firestore.query('items', {invalid: 'val'}),
            throwsArgumentError,
            reason: 'Expected "$invalid" to be rejected',
          );
        }
      });
    });

    group('limit', () {
      setUp(() {
        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {'number': 1.toValue()},
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {'number': 2.toValue()},
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '3'),
            fields: {'number': 3.toValue()},
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '4'),
            fields: {'number': 4.toValue()},
          ),
        );
      });

      test('unspecified', () async {
        final query = await firestore.query('items', {'number >=': 1});
        expect(query.map((q) => q.name), [
          endsWith('1'),
          endsWith('2'),
          endsWith('3'),
          endsWith('4'),
        ]);
      });

      test('> total items', () async {
        final query = await firestore.query('items', {
          'number >=': 1,
        }, limit: 100);
        expect(query.map((q) => q.name), [
          endsWith('1'),
          endsWith('2'),
          endsWith('3'),
          endsWith('4'),
        ]);
      });

      test('< total items', () async {
        final query = await firestore.query('items', {
          'number >=': 1,
        }, limit: 2);
        expect(query.map((q) => q.name), [endsWith('1'), endsWith('2')]);
      });

      // Regression test: If a filter is applied, and the limit is 1, the query
      // should return the first item that matches the filter, not the first
      // item in the collection and then apply the filter.
      test('should apply last', () async {
        final query = await firestore.query(
          'items',
          {'number >=': 1},
          limit: 1,
          orderMap: {'number': kQueryOrderDescending},
        );
        expect(query.map((q) => q.name), [endsWith('4')]);
      });
    });

    group('order', () {
      test('unordered', () async {
        for (var i = 4; i >= 1; i--) {
          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '$i'),
              fields: {'alpha': i.toValue()},
            ),
          );
        }

        final query = await firestore.query('items', {}, orderMap: {});

        expect(query.map((q) => q.name), [
          endsWith('4'),
          endsWith('3'),
          endsWith('2'),
          endsWith('1'),
        ]);
      });

      test('1 field', () async {
        for (var i = 1; i <= 4; i++) {
          firestore.putDocument(
            g.Document(
              name: firestore.resolveDocumentName('items', '$i'),
              fields: {'alpha': i.toValue()},
            ),
          );
        }

        final query = await firestore.query(
          'items',
          {},
          orderMap: {'alpha': kQueryOrderDescending},
        );

        expect(query.map((q) => q.name), [
          endsWith('4'),
          endsWith('3'),
          endsWith('2'),
          endsWith('1'),
        ]);
      });

      test('2 fields', () async {
        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '1'),
            fields: {'alpha': 1.toValue(), 'beta': 1.toValue()},
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '2'),
            fields: {'alpha': 1.toValue(), 'beta': 2.toValue()},
          ),
        );

        firestore.putDocument(
          g.Document(
            name: firestore.resolveDocumentName('items', '3'),
            fields: {'alpha': 2.toValue(), 'beta': 3.toValue()},
          ),
        );

        final query = await firestore.query(
          'items',
          {},
          orderMap: {
            'alpha': kQueryOrderDescending,
            'beta': kQueryOrderDescending,
          },
        );

        expect(query.map((q) => q.name), [
          endsWith('3'),
          endsWith('2'),
          endsWith('1'),
        ]);
      });

      test('rejects a key that is not a valid field name', () async {
        await expectLater(
          firestore.query(
            'items',
            {},
            orderMap: {'not a field': kQueryOrderAscending},
          ),
          throwsA(
            isA<ArgumentError>()
                .having((e) => e.name, 'name', 'orderMap')
                .having((e) => e.invalidValue, 'invalidValue', 'not a field'),
          ),
        );
      });
    });
  });

  group('batchGetDocuments', () {
    test('returns found documents and missing documents', () async {
      final doc1 = firestore.putDocument(
        g.Document(
          name: firestore.resolveDocumentName('messages', 'doc1'),
          fields: {'text': 'hello'.toValue()},
        ),
      );

      final missingPath = firestore.resolveDocumentName('messages', 'doc2');
      final response = await firestore.batchGetDocuments([
        doc1.name!,
        missingPath,
      ]);

      expect(response, hasLength(2));
      expect(response[0].found?.name, doc1.name);
      expect(response[0].found?.fields?['text']?.stringValue, 'hello');
      expect(response[0].missing, isNull);
      expect(response[1].found, isNull);
      expect(response[1].missing, missingPath);
    });
  });

  group('getDocumentOrNull', () {
    test('returns document if it exists', () async {
      final doc = firestore.putDocument(
        g.Document(
          name: firestore.resolveDocumentName('messages', 'doc1'),
          fields: {'text': 'hello'.toValue()},
        ),
      );

      final result = await firestore.getDocumentOrNull(doc.name!);
      expect(result?.name, doc.name);
      expect(result?.fields?['text']?.stringValue, 'hello');
    });

    test('returns null if document does not exist', () async {
      final result = await firestore.getDocumentOrNull(
        firestore.resolveDocumentName('messages', 'nonexistent'),
      );
      expect(result, isNull);
    });
  });

  group('updateTimestamp of tasks', () {
    final task = generateFirestoreTask(1, commitSha: 'abc123');
    final commit = generateFirestoreCommit(1, sha: 'abc123');
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 17, 8);
      firestore.now = () => now;
    });

    String? updateTimestampOf(g.Document document) {
      return firestore
          .peekDocumentByName(document.name!)
          .fields![Task.fieldUpdateTimestamp]
          ?.timestampValue;
    }

    test('is set by a batch write, with each kind of precondition', () async {
      // The document must not exist.
      await firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: documentsToWrites([task], exists: false)),
        kDatabase,
      );
      expect(updateTimestampOf(task), '2026-12-17T08:00:00.000Z');

      // The document must exist.
      now = now.add(const Duration(minutes: 1));
      await firestore.batchWriteDocuments(
        g.BatchWriteRequest(
          writes: [
            Task.patchStatus(
              TaskId.parse(task.name!.split('/').last),
              TaskStatus.inProgress,
            ),
          ],
        ),
        kDatabase,
      );
      expect(updateTimestampOf(task), '2026-12-17T08:01:00.000Z');
      expect(
        Task.fromDocument(firestore.peekDocumentByName(task.name!)).status,
        TaskStatus.inProgress,
      );

      // No precondition.
      now = now.add(const Duration(minutes: 1));
      await firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: documentsToWrites([task])),
        kDatabase,
      );
      expect(updateTimestampOf(task), '2026-12-17T08:02:00.000Z');
    });

    test('is set by writeViaTransaction and by commit', () async {
      await firestore.writeViaTransaction(
        documentsToWrites([task], exists: false),
      );
      expect(updateTimestampOf(task), '2026-12-17T08:00:00.000Z');

      now = now.add(const Duration(minutes: 1));
      await firestore.commit(
        await firestore.beginTransaction(),
        documentsToWrites([task]),
      );
      expect(updateTimestampOf(task), '2026-12-17T08:01:00.000Z');
    });

    test('is not set on other documents, or on a task stored with '
        'putDocument', () async {
      await firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: documentsToWrites([commit], exists: false)),
        kDatabase,
      );
      firestore.putDocument(task);

      expect(updateTimestampOf(commit), isNull);
      expect(updateTimestampOf(task), isNull);
    });

    test('is the same for all writes of a transaction, and equal to their '
        'update time', () async {
      // A clock that advances every time it is read.
      firestore.now = () => now = now.add(const Duration(seconds: 1));
      final other = generateFirestoreTask(2, commitSha: 'abc123');

      final response = await firestore.writeViaTransaction(
        documentsToWrites([task, other], exists: false),
      );

      expect(response.commitTime, isNotNull);
      for (final document in [task, other]) {
        expect(updateTimestampOf(document), response.commitTime);
        expect(
          firestore.peekDocumentByName(document.name!).updateTime,
          response.commitTime,
        );
      }
      expect(
        [for (final result in response.writeResults!) result.updateTime],
        [response.commitTime, response.commitTime],
      );
    });

    test('is equal to the update time of the document in a batch '
        'write', () async {
      firestore.now = () => now = now.add(const Duration(seconds: 1));

      await firestore.batchWriteDocuments(
        g.BatchWriteRequest(writes: documentsToWrites([task], exists: false)),
        kDatabase,
      );

      expect(updateTimestampOf(task), isNotNull);
      expect(
        updateTimestampOf(task),
        firestore.peekDocumentByName(task.name!).updateTime,
      );
    });

    test('is the time given to putDocument, when one is given', () {
      final document = firestore.putDocument(
        task,
        updated: DateTime.utc(2026, 12, 1),
        updateTransforms: [
          g.FieldTransform(
            fieldPath: Task.fieldUpdateTimestamp,
            setToServerValue: 'REQUEST_TIME',
          ),
        ],
      );

      expect(document.updateTime, '2026-12-01T00:00:00.000Z');
      expect(updateTimestampOf(task), '2026-12-01T00:00:00.000Z');
    });

    test('is set together with the other transforms of the write', () {
      firestore.putDocument(
        task,
        updateTransforms: [
          g.FieldTransform(
            fieldPath: 'labels',
            appendMissingElements: g.ArrayValue(values: ['a'.toValue()]),
          ),
          g.FieldTransform(
            fieldPath: Task.fieldUpdateTimestamp,
            setToServerValue: 'REQUEST_TIME',
          ),
        ],
      );

      final labels = firestore.peekDocumentByName(task.name!).fields!['labels'];
      expect(labels?.arrayValue?.values?.single.stringValue, 'a');
      expect(updateTimestampOf(task), '2026-12-17T08:00:00.000Z');
    });

    test('createDocument rejects tasks', () async {
      await expectLater(
        firestore.createDocument(task, collectionId: kTaskCollectionId),
        _throwsArgumentError('collectionId', 'createDocument'),
      );
      expect(firestore.tryPeekDocumentByName(task.name!), isNull);
    });

    test('rejects a REQUEST_TIME transform that names no field', () {
      for (final fieldPath in [null, '']) {
        expect(
          () => firestore.putDocument(
            task,
            updateTransforms: [
              g.FieldTransform(
                fieldPath: fieldPath,
                setToServerValue: 'REQUEST_TIME',
              ),
            ],
          ),
          _throwsArgumentError('fieldPath', 'must be non-empty'),
          reason: 'fieldPath: $fieldPath',
        );
      }
      expect(firestore.tryPeekDocumentByName(task.name!), isNull);
    });
  });

  test('reset restores the clock', () {
    final document = g.Document(
      name: firestore.resolveDocumentName('messages', 'doc1'),
    );
    firestore.now = () => DateTime.utc(2001);
    expect(
      firestore.putDocument(document).updateTime,
      '2001-01-01T00:00:00.000Z',
    );

    firestore.reset();

    final before = DateTime.now();
    final updateTime = DateTime.parse(
      firestore.putDocument(document).updateTime!,
    );
    expect(updateTime.isBefore(before), isFalse);
  });
}
