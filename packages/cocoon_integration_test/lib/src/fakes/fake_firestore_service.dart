// Copyright 2024 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:cocoon_service/src/model/firestore/base.dart';
import 'package:cocoon_service/src/service/config.dart';
import 'package:cocoon_service/src/service/firestore.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../model/firestore_matcher.dart';

export '../model/firestore_matcher.dart';

final queryKeyValidator = RegExp(r'(^[a-zA-Z_][a-zA-Z_0-9]*)$');

abstract base class _FakeInMemoryFirestoreService
    with FirestoreQueries
    implements FirestoreService {
  /// Every document currently stored in the fake.
  Iterable<Document> get documents => _documents.values;
  final _documents = <String, Document>{};

  void reset() {
    _documents.clear();
    _transactions.clear();
    _failOnWriteDocument.clear();
    _failOnWriteCollection.clear();
    _failOnTransactionCommit = false;
    _clearAfterTransactionFailure = false;
    rollbacks.clear();
    now = DateTime.now;
  }

  @protected
  String get expectedProjectId => Config.flutterGcpProjectId;

  @protected
  String get expectedDatabaseId => Config.flutterGcpFirestoreDatabase;

  void _checkDatabaseName(String database) {
    final parts = p.posix.split(database);
    if (parts.length < 4) {
      throw StateError(
        'Unexpected database: "$database" '
        '(missing components)',
      );
    }
    final [pLiteral, pName, dLiteral, dName, ...] = parts;
    if (pLiteral != 'projects' || dLiteral != 'databases') {
      throw StateError(
        'Unexpected database: "$database" '
        '(expected projects/.../databases/...)',
      );
    }
    if (pName != expectedProjectId || dName != expectedDatabaseId) {
      throw StateError(
        'Unexpected database: "$database" '
        '(expected projects/$expectedProjectId/databases/$expectedDatabaseId)',
      );
    }
  }

  static final _alphabet =
      ('ABCDEFGHIJKLMNOPQRSTUVWXYZ'
                  'abcdefghijklmnopqrstuvwxyz'
                  '0123456789' *
              32)
          .split('');

  String _generateDocumentId() {
    final result = (_alphabet..shuffle()).take(20).join('');

    if (_documents.containsKey(result)) {
      return _generateDocumentId();
    }

    return result;
  }

  /// The clock of this fake. [reset] restores [DateTime.now].
  ///
  /// A write uses one reading of it for the create and update times of the
  /// document and for every field that the write sets to the time of the
  /// request. All writes of a transaction share one reading. It is also the
  /// read time that [batchGetDocuments] reports.
  DateTime Function() now = DateTime.now;

  DateTime _now() => now();

  Document _clone(Document other) {
    return Document(
      name: other.name,
      fields: {...?other.fields},
      createTime: other.createTime,
      updateTime: other.updateTime,
    );
  }

  /// Resolves a full path (a [Document.name]) by a collection and document ID.
  String resolveDocumentName(String collectionId, String documentId) {
    return p.posix.join(
      'projects',
      expectedProjectId,
      'databases',
      expectedDatabaseId,
      'documents',
      collectionId,
      documentId,
    );
  }

  /// Returns the document specified by [documentName].
  ///
  /// If the document does not exist, returns `null`.
  Document? tryPeekDocumentByName(String documentName) {
    _checkDatabaseName(documentName);
    final document = _documents[documentName];
    return document == null ? null : _clone(document);
  }

  /// Returns the document specified by [collectionId]/[documentId].
  ///
  /// If the document does not exist, returns `null`.
  Document? tryPeekDocumentByPath(String collectionId, String documentId) {
    final documentName = resolveDocumentName(collectionId, documentId);
    _checkDatabaseName(documentName);
    return tryPeekDocumentByName(documentName);
  }

  /// Returns the document specified by [documentName].
  ///
  /// The document must exist.
  Document peekDocumentByName(String documentName) {
    _checkDatabaseName(documentName);
    final document = _documents[documentName];
    if (document == null) {
      throw StateError('No document "$documentName" found');
    }
    return _clone(document);
  }

  /// Returns the document specified by [collectionId]/[documentId].
  ///
  /// The document must exist.
  Document peekDocumentByPath(String collectionId, String documentId) {
    final documentName = resolveDocumentName(collectionId, documentId);
    return peekDocumentByName(documentName);
  }

  /// Stores a [document].
  ///
  /// Note that this method bypasses normal database conventions, and is
  /// intended to represent changes to the database that happen _before_ a test
  /// runs, or as a side-effect not covered in a test.
  ///
  /// [Document.name] must be set, or this method fails.
  ///
  /// If [created] is set, it is used, otherwise [DateTime.now] is used for
  /// a new document, and the _previous_ [Document.createTime] is used for a
  /// pre-existing document.
  ///
  /// If [updated] is set, it is used, otherwise [DateTime.now] is used. It is
  /// also the value of every field that [updateTransforms] sets to the time
  /// of the request.
  ///
  /// Returns a clone of the newly inserted document.
  Document putDocument(
    Document document, {
    DateTime? created,
    DateTime? updated,
    List<String>? fieldMask,
    List<FieldTransform>? updateTransforms,
  }) {
    final name = document.name;
    if (name == null) {
      throw ArgumentError.value(document, 'document', 'name must be set');
    }
    if (_failOnWriteDocument[name] case final exception?) {
      throw exception;
    }

    final collection = p.basename(p.dirname(name));
    if (_failOnWriteCollection[collection] case final exception?) {
      throw exception;
    }
    final existing = tryPeekDocumentByName(name);
    final Map<String, Value> fields;
    if (fieldMask == null) {
      fields = {...?document.fields};
    } else if (existing == null) {
      throw ArgumentError.value(
        document,
        'document',
        'not found, cannot patch',
      );
    } else {
      fields = {...?existing.fields};
      for (final fieldName in fieldMask) {
        fields[fieldName] = document.fields![fieldName]!;
      }
    }

    final writeTime = (updated ?? _now()).toUtc().toIso8601String();
    for (final transform in _applyRequestTimes(
      fields,
      updateTransforms,
      writeTime,
    )) {
      final field = fields[transform.fieldPath];
      if (field == null) {
        if (transform.appendMissingElements != null) {
          // firestore: Append the given elements in order if they are not
          // already present in the current field value. If the field is not an
          // array, or if the field does not yet exist, it is first set to the
          // empty array.
          // https://firebase.google.com/docs/firestore/reference/rest/v1beta1/Write#FieldTransform
          fields[transform.fieldPath!] = Value(
            arrayValue: transform.appendMissingElements!,
          );
          continue;
        }
        // this is most certainly wrong as the real firestore probably(?) updates
        // the field. We're not using it that way in the tests, so if you find
        // yourself getting this error - congrats and welcome to the team.
        throw ArgumentError.value(
          transform.fieldPath,
          'field',
          'not found, cannot patch',
        );
      }
      // The following are "union" members; only one operation per transform.
      if (transform.appendMissingElements?.values case final elements?) {
        if (field.arrayValue?.values case final fieldArray?) {
          for (final element in elements) {
            if (fieldArray.contains(element)) continue;
            fieldArray.add(element);
          }
        }
      }
    }

    _checkDatabaseName(name);
    _documents[name] = Document(
      name: name,
      fields: fields,
      createTime:
          created?.toUtc().toIso8601String() ??
          existing?.createTime ??
          _now().toUtc().toIso8601String(),
      updateTime: writeTime,
    );
    return _clone(_documents[name]!);
  }

  /// Applies the [transforms] that set a field to the time of the request:
  /// each of those fields is set to [writeTime] in [fields]. Returns the
  /// other transforms.
  static List<FieldTransform> _applyRequestTimes(
    Map<String, Value> fields,
    List<FieldTransform>? transforms,
    String writeTime,
  ) {
    final others = <FieldTransform>[];
    for (final transform in transforms ?? const <FieldTransform>[]) {
      if (transform.setToServerValue != 'REQUEST_TIME') {
        others.add(transform);
        continue;
      }
      final path = transform.fieldPath;
      if (path == null || path.isEmpty) {
        throw ArgumentError.value(path, 'fieldPath', 'must be non-empty');
      }
      fields[path] = Value(timestampValue: writeTime);
    }
    return others;
  }

  /// Stores multiple [documents].
  ///
  /// Note that this method bypasses normal database conventions, and is
  /// intended to represent changes to the database that happen _before_ a test
  /// runs, or as a side-effect not covered in a test.
  ///
  /// [Document.name] must be set, or this method fails.
  ///
  /// If [created] is set, it is used, otherwise [DateTime.now] is used for
  /// a new document, and the _previous_ [Document.createTime] is used for a
  /// pre-existing document.
  ///
  /// If [updated] is set, it is used, otherwise [DateTime.now] is used.
  ///
  /// Returns a clone of the newly inserted documents.
  List<Document> putDocuments(
    Iterable<Document> documents, {
    DateTime? created,
    DateTime? updated,
    List<String>? fieldMask,
  }) {
    return [
      for (final d in documents)
        putDocument(
          d,
          created: created,
          updated: updated,
          fieldMask: fieldMask,
        ),
    ];
  }

  final _failOnWriteDocument = <String, Exception>{};

  /// Instructs the fake to throw an exception if [document] is written.
  void failOnWriteDocument(
    Document document, [
    DetailedApiRequestError? exception,
  ]) {
    if (document.name == null) {
      fail('Missing "name" field');
    }
    _failOnWriteDocument[document.name!] =
        exception ??
        DetailedApiRequestError(
          500,
          'Used failOnWriteDocument(${document.name})',
        );
  }

  final _failOnWriteCollection = <String, Exception>{};

  /// Instructs the fake to throw an exception if [collection] is written.
  void failOnWriteCollection(
    String collection, [
    DetailedApiRequestError? exception,
  ]) {
    _failOnWriteCollection[collection] =
        exception ??
        DetailedApiRequestError(500, 'Used failOnWriteCollection($collection)');
  }

  @override
  Future<BatchWriteResponse> batchWriteDocuments(
    BatchWriteRequest request,
    String database,
  ) async {
    _checkDatabaseName(database);
    // Stricter check than other calls to _checkDatabaseName
    if (p.split(database).length != 4) {
      throw StateError('Unexpected database: $database');
    }
    return BatchWriteResponse(
      status: _batchWriteSync(request.writes ?? const []),
    );
  }

  /// Same as [batchWriteDocuments], but does not yield the microtask loop.
  ///
  /// If [updated] is set, it is the time of every write, as in a
  /// transaction. Otherwise each write reads the clock for itself.
  List<Status> _batchWriteSync(List<Write> writes, {DateTime? updated}) {
    final response = <Status>[];
    // As the real service does before it sends them.
    for (final write in FirestoreService.withTaskWriteTimes(writes)) {
      final document = write.update;
      if (document == null) {
        response.add(Status(code: 3, message: 'Missing "update" field'));
        continue;
      }

      final name = document.name;
      if (name == null) {
        response.add(Status(code: 3, message: 'Missing "name" field'));
        continue;
      }

      switch (write.currentDocument) {
        // Must find an existing document to update.
        case final p? when p.exists == true:
          final existing = tryPeekDocumentByName(name);
          if (existing == null) {
            response.add(Status(code: 9, message: '"$name" does not exist'));
            continue;
          }

        // Must not find an existing document and insert.
        case final p? when p.exists == false:
          final name = document.name ?? _generateDocumentId();
          if (tryPeekDocumentByName(name) != null) {
            response.add(Status(code: 9, message: '"$name" already exists'));
            continue;
          }

        // Upsert: update if existing and insert if missing.
        default:
          break;
      }
      putDocument(
        document,
        updated: updated,
        fieldMask: write.updateMask?.fieldPaths,
        updateTransforms: write.updateTransforms,
      );
      response.add(Status(code: 0));
    }
    return response;
  }

  @override
  Future<Document> getDocument(String name, {Transaction? transaction}) async {
    final result = tryPeekDocumentByName(name);
    if (result == null) {
      throw DetailedApiRequestError(
        HttpStatus.notFound,
        'Document "$name" not found',
      );
    }
    return result;
  }

  @override
  Future<BatchGetDocumentsResponse> batchGetDocuments(
    List<String> names, {
    Transaction? transaction,
  }) async {
    final response = <BatchGetDocumentsResponseElement>[];
    for (final name in names) {
      final doc = tryPeekDocumentByName(name);
      if (doc != null) {
        response.add(
          BatchGetDocumentsResponseElement(
            found: doc,
            readTime: _now().toIso8601String(),
          ),
        );
      } else {
        response.add(
          BatchGetDocumentsResponseElement(
            missing: name,
            readTime: _now().toIso8601String(),
          ),
        );
      }
    }
    return response;
  }

  @override
  Future<Document?> getDocumentOrNull(
    String name, {
    Transaction? transaction,
  }) async {
    final response = await batchGetDocuments([name], transaction: transaction);
    return response.firstOrNull?.found;
  }

  @override
  Future<Document> createDocument(
    Document document, {
    required String collectionId,
    String? documentId,
  }) async {
    FirestoreService.validateCreateCollection(collectionId);
    final Document? exists;
    if (documentId != null) {
      exists = tryPeekDocumentByPath(collectionId, documentId);
    } else if (document.name case final name?) {
      exists = tryPeekDocumentByName(name);
      documentId = p.split(name).last;
    } else {
      exists = null;
    }
    if (exists != null) {
      throw DetailedApiRequestError(
        HttpStatus.conflict,
        'Document "${document.name ?? documentId}" already exists',
      );
    }
    return putDocument(
      _clone(document)
        ..name = resolveDocumentName(
          collectionId,
          documentId ?? _generateDocumentId(),
        ),
    );
  }

  @override
  Future<CommitResponse> writeViaTransaction(List<Write> writes) async {
    // Poor man's write-only transaction:
    //
    // 1. Store a copy of the existing documents.
    // 2. Attempt to make writes
    // 3. If any write would fail (non-0 status), restore.
    //
    // We have to make some assumptions here to make this easier to reason
    // about compared to prod code, namely we assume each Write uniquely
    // writes to a document, i.e. there are not multiple writes each writing
    // to the same document.
    final beforeTransaction = _documents.map((k, v) => MapEntry(k, _clone(v)));
    // All writes of a transaction have the same time.
    final commitTime = _now();
    final result = _batchWriteSync(writes, updated: commitTime);
    if (_failOnTransactionCommit || result.any((r) => r.code != 0)) {
      _documents
        ..clear()
        ..addAll(beforeTransaction);
      if (_failOnTransactionCommit) {
        if (_clearAfterTransactionFailure) _failOnTransactionCommit = false;
        throw DetailedApiRequestError(
          500,
          'The transaction was aborted: failOnTransactionCommit() was used to '
          'simulate a backend failure.',
        );
      }
      final statusCode = result.any((r) => r.code == 9)
          ? HttpStatus.conflict
          : 500;
      throw DetailedApiRequestError(
        statusCode,
        'The transaction was aborted:\n'
        '${result.where((r) => r.code != 0).map((r) => r.message).join('\n')}',
      );
    }

    final updated = commitTime.toUtc().toIso8601String();
    return CommitResponse(
      commitTime: updated,
      writeResults: List.generate(
        writes.length,
        (_) => WriteResult(updateTime: updated),
      ),
    );
  }

  // A transaction is a temporary copy of the database.
  final _transactions = <String, Map<String, Document>>{};

  String _generateTransactionId() {
    final result = (_alphabet..shuffle()).take(20).join('');

    if (_transactions.containsKey(result)) {
      return _generateTransactionId();
    }

    return result;
  }

  var _failOnTransactionCommit = false;
  var _clearAfterTransactionFailure = false;

  void failOnTransactionCommit({bool clearAfter = false}) {
    _failOnTransactionCommit = true;
    _clearAfterTransactionFailure = clearAfter;
  }

  @override
  Future<Transaction> beginTransaction() async {
    final id = _generateTransactionId();
    _transactions[id] = {..._documents};
    return Transaction.fromIdentifier(id);
  }

  @override
  Future<CommitResponse> commit(
    Transaction transaction,
    List<Write> writes,
  ) async {
    final response = await writeViaTransaction(writes);
    _transactions.remove(transaction.identifier);
    return response;
  }

  final List<Transaction> rollbacks = [];

  @override
  Future<void> rollback(Transaction transaction) async {
    rollbacks.add(transaction);
    _transactions.remove(transaction.identifier);
  }

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    // TODO(matanlurey): Consider implementing read transactions.
    Transaction? transaction,
  }) async {
    _validateFilterMap(filterMap);
    var results = documents.where((document) {
      // Manual parsing of the collection ID from the document name.
      // Expected format: projects/.../databases/.../documents/<collectionId>/<documentId>
      final parts = document.name!.split('/');
      if (parts.length < 2) return false;
      final collection = parts[parts.length - 2];
      return collectionId == collection;
    });

    if (compositeFilterOp == kCompositeFilterOpAnd) {
      results = results.where((document) {
        return _matchesFilter(document.fields!, filterMap);
      });
    } else if (compositeFilterOp == kCompositeFilterOpOr) {
      final listFilters = [
        for (final filter in filterMap.entries) {filter.key: filter.value},
      ];
      results = results.where((document) {
        return listFilters.any(
          (filter) => _matchesFilter(document.fields!, filter),
        );
      });
    } else {
      throw UnimplementedError('compositeFilterOp: $compositeFilterOp');
    }

    var sorted = [...results];

    if (orderMap != null) {
      if (orderMap.values.any(
        (v) => v != kQueryOrderDescending && v != kQueryOrderAscending,
      )) {
        throw UnimplementedError('orderMap: ${[...orderMap.values]}');
      }

      for (var key in orderMap.keys) {
        if (!queryKeyValidator.hasMatch(key)) {
          throw ArgumentError.value(
            key,
            'orderMap',
            'key does not match firestore regex',
          );
        }
      }

      // Assume all sorts are either ASCENDING or DESCENDING.
      sorted.sort((a, b) {
        for (final MapEntry(key: fieldName, value: order) in orderMap.entries) {
          final aField = a.fields?[fieldName];
          final bField = b.fields?[fieldName];
          if (aField == null) {
            return order == kQueryOrderDescending ? 1 : -1;
          }
          if (bField == null) {
            return order == kQueryOrderDescending ? -1 : 1;
          }

          final result = order == kQueryOrderDescending
              ? _compareValues(bField, aField)
              : _compareValues(aField, bField);
          if (result != 0) {
            return result;
          }
        }

        return 0;
      });
    }

    if (limit != null) {
      sorted = [...sorted.take(limit)];
    }

    return sorted;
  }

  static void _validateFilterMap(Map<String, Object> filters) {
    for (final MapEntry(key: fieldAndOp, value: value) in filters.entries) {
      final (_, operator) = FirestoreService.parseFilterString(fieldAndOp);
      if (operator == 'not-in') {
        FirestoreService.validateNotInValue(value, fieldAndOp);
      }
    }
  }

  static bool _matchesFilter(
    Map<String, Value> fields,
    Map<String, Object> filters,
  ) {
    for (final MapEntry(key: fieldAndOp, value: value) in filters.entries) {
      final (fieldName, operator) = FirestoreService.parseFilterString(
        fieldAndOp,
      );
      final fieldValue = fields[fieldName];

      // bool can be == or !=, but not compared.
      switch (operator) {
        case '=':
          if (!_equals(fieldValue, value)) {
            return false;
          }
          continue;
        case '!=':
          if (_equals(fieldValue, value)) {
            return false;
          }
          continue;
        case 'not-in':
          if (!_matchesNotIn(fieldValue, value as List)) {
            return false;
          }
          continue;
        case '@>':
          // ARRAY_CONTAINS check
          final array = fieldValue?.arrayValue?.values;
          if (array == null || !array.any((test) => _equals(test, value))) {
            return false;
          }
          continue;
      }

      if (fieldValue == null) {
        return false;
      }

      final result = _compare(fieldValue, value);
      if (result == null) {
        return false;
      }
      final matched = switch (operator) {
        '<' => result < 0,
        '<=' => result <= 0,
        '>' => result > 0,
        '>=' => result >= 0,
        _ => throw UnimplementedError('"$operator" operator'),
      };

      if (!matched) {
        return false;
      }
    }

    return true;
  }

  static bool _matchesNotIn(Value? fieldValue, List<Object?> excluded) {
    if (!_hasNonNullScalarValue(fieldValue)) {
      return false;
    }
    return !excluded.any(
      (Object? item) => item != null && _equals(fieldValue, item),
    );
  }

  static bool _hasNonNullScalarValue(Value? fieldValue) {
    if (fieldValue == null) {
      return false;
    }
    return fieldValue.stringValue != null ||
        fieldValue.integerValue != null ||
        fieldValue.booleanValue != null ||
        fieldValue.timestampValue != null;
  }

  static bool _equals(Value? fieldValue, Object rawValue) {
    return switch (rawValue) {
      final String v => v == fieldValue?.stringValue,
      final int v => v == int.tryParse(fieldValue?.integerValue ?? ''),
      final bool v => v == fieldValue?.booleanValue,
      final DateTime v => _timeOf(fieldValue)?.isAtSameMomentAs(v) ?? false,
      _ => false,
    };
  }

  static int? _compare(Value fieldValue, Object rawValue) {
    return switch (rawValue) {
      final String v => fieldValue.stringValue?.compareTo(v),
      final int v => int.tryParse(fieldValue.integerValue ?? '')?.compareTo(v),
      final DateTime v => _timeOf(fieldValue)?.compareTo(v),
      _ => throw UnimplementedError('"${rawValue.runtimeType}" filter'),
    };
  }

  static DateTime? _timeOf(Value? fieldValue) {
    return DateTime.tryParse(fieldValue?.timestampValue ?? '');
  }

  static int _compareValues(Value a, Value b) {
    if (a.stringValue case final string?) {
      return string.compareTo(b.stringValue!);
    }
    if (a.integerValue case final integer?) {
      return int.parse(integer).compareTo(int.parse(b.integerValue!));
    }
    if (a.timestampValue case final timestamp?) {
      return DateTime.parse(
        timestamp,
      ).compareTo(DateTime.parse(b.timestampValue!));
    }
    throw UnimplementedError('${a.toJson()}');
  }
}

/// A fake implementation of [FirestoreService].
final class FakeFirestoreService extends _FakeInMemoryFirestoreService {}

/// Checks that the models described by [metadata] in storage match
/// [matcherOrCollection].
///
/// ## Example
///
/// ```dart
/// expect(
///   fakeFirestoreService,
///   existsInStorage(Task.metadata, hasLength(1)),
/// );
/// ```
Matcher existsInStorage<T extends AppDocument<T>>(
  AppDocumentMetadata<T> metadata,
  Object? matcherOrCollection,
) {
  return _InStorage(metadata, wrapMatcher(matcherOrCollection));
}

final class _InStorage<T extends AppDocument<T>> extends Matcher {
  const _InStorage(this.metadata, this.matcher);
  final AppDocumentMetadata<T> metadata;
  final Matcher matcher;

  @override
  Description describe(Description description) {
    description = description.add('is storing $T instances where ');
    return matcher.describe(description);
  }

  @override
  bool matches(Object? item, _) {
    if (item is! FakeFirestoreService) {
      return false;
    }
    return matcher.matches(
      item.documents.where((d) => isDocumentA(d, metadata)),
      {},
    );
  }

  @override
  Description describeMismatch(
    Object? item,
    Description mismatchDescription,
    _,
    _,
  ) {
    if (item is! FakeFirestoreService) {
      return mismatchDescription
          .add('Expected a FakeFirestoreService, but got a ')
          .addDescriptionOf(item);
    }
    final documentsOfType = [
      ...item.documents
          .where((d) => isDocumentA(d, metadata))
          .map(metadata.fromDocument)
          .map((d) => d.toJsonRaw()),
    ];
    return mismatchDescription.add(
      'Has ${documentsOfType.length} $T: '
      '${const JsonEncoder.withIndent('  ').convert(documentsOfType)}',
    );
  }
}
