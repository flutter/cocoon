// Copyright 2020 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:cocoon_common/core_extensions.dart';
import 'package:cocoon_common/task_status.dart';
import 'package:cocoon_server/access_client_provider.dart';
import 'package:cocoon_server/google_auth_provider.dart';
import 'package:github/github.dart';
import 'package:googleapis/firestore/v1.dart';
import 'package:meta/meta.dart';

import '../../cocoon_service.dart';
import '../model/firestore/github_gold_status.dart';

import 'firestore/commit_and_tasks.dart';

export '../model/common/firestore_extensions.dart';

const String kDatabase =
    'projects/${Config.flutterGcpProjectId}/databases/${Config.flutterGcpFirestoreDatabase}';
const String kDocumentParent = '$kDatabase/documents';
const String kFieldFilterOpEqual = 'EQUAL';
const String kFieldFilterOpNotEqual = 'NOT_EQUAL';
const String kFieldFilterOpNotIn = 'NOT_IN';
const String kFieldFilterOpLessThanOrEqual = 'LESS_THAN_OR_EQUAL';
const String kFieldFilterOpLessThan = 'LESS_THAN';
const String kFieldFilterOpGreaterThanOrEqual = 'GREATER_THAN_OR_EQUAL';
const String kFieldFilterOpGreaterThan = 'GREATER_THAN';
const String kFieldFilterOpArrayContains = 'ARRAY_CONTAINS';
const String kCompositeFilterOpAnd = 'AND';
const String kCompositeFilterOpOr = 'OR';
const String kQueryOrderDescending = 'DESCENDING';
const String kQueryOrderAscending = 'ASCENDING';

const int kFilterStringSpaceSplitElements = 2;
const int kFilterStringSpaceSplitOpIndex = 1;

const Map<String, String> kRelationMapping = <String, String>{
  '=': kFieldFilterOpEqual,
  '<=': kFieldFilterOpLessThanOrEqual,
  '<': kFieldFilterOpLessThan,
  '>=': kFieldFilterOpGreaterThanOrEqual,
  '>': kFieldFilterOpGreaterThan,
  '!=': kFieldFilterOpNotEqual,
  '@>': kFieldFilterOpArrayContains,
  'not-in': kFieldFilterOpNotIn,
};

final kFieldMapRegExp = RegExp(
  r'^\s*(\S(?:.*?\S)?)\s+('
  '${kRelationMapping.keys.map(RegExp.escape).join("|")}'
  r')\s*$',
);

@visibleForTesting
mixin FirestoreQueries {
  /// Wrapper to simplify Firestore query.
  ///
  /// The [filterMap] follows format:
  ///   {
  ///     'fieldInt =': 1,
  ///     'fieldString =': 'string',
  ///     'fieldBool =': true,
  ///   }
  /// Note
  ///   1. the space in the key, which will be used to retrieve the field name and operator.
  ///   2. the value could be any type, like int, string, bool, etc.
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  });

  static Map<String, Object> _filterByTimeRange(
    String fieldName,
    TimeRange range,
  ) {
    return switch (range) {
      IndefiniteTimeRange() => const {},
      SpecificTimeRange(:final start, :final end, :final exclusive) => {
        if (start != null)
          '$fieldName ${exclusive ? '>' : '>='}': start.millisecondsSinceEpoch,
        if (end != null)
          '$fieldName ${exclusive ? '<' : '<='}': end.millisecondsSinceEpoch,
      },
    };
  }

  /// Queries for recent commits.
  ///
  /// If [limit] is `null`, all commits are returned.
  ///
  /// The returned commits will be ordered by most recent
  /// [Commit.createTimestamp].
  Future<List<Commit>> queryRecentCommits({
    required int? limit,
    required RepositorySlug slug,
    TimeRange? created,
    String? branch,
  }) async {
    created ??= TimeRange.indefinite;
    final filterMap = <String, Object>{
      '${Commit.fieldRepositoryPath} =': slug.fullName,
      '${Commit.fieldBranch} =': ?branch,
      ..._filterByTimeRange(Commit.fieldCreateTimestamp, created),
    };
    final orderMap = <String, String>{
      Commit.fieldCreateTimestamp: kQueryOrderDescending,
    };
    final documents = await query(
      Commit.collectionId,
      filterMap,
      orderMap: orderMap,
      limit: limit,
    );
    return [...documents.map(Commit.fromDocument)];
  }

  /// Queries for a commit by its [sha] and [slug].
  ///
  /// Returns `null` if no matching commit is found.
  Future<Commit?> queryCommit({
    required String sha,
    required RepositorySlug slug,
  }) async {
    final filterMap = <String, Object>{
      '${Commit.fieldRepositoryPath} =': slug.fullName,
      '${Commit.fieldSha} =': sha,
    };
    final documents = await query(Commit.collectionId, filterMap, limit: 1);
    return documents.isEmpty ? null : Commit.fromDocument(documents.first);
  }

  Future<List<Task>> _queryTasks({
    required int? limit,
    String? name,
    TaskStatus? status,
    String? commitSha,
    Transaction? transaction,
  }) async {
    final filterMap = {
      '${Task.fieldName} =': ?name,
      '${Task.fieldStatus} =': ?status?.value,
      '${Task.fieldCommitSha} =': ?commitSha,
    };

    // Avoid a full table-scan.
    // TODO(matanlurey): Debatably this should be in the root query method.
    if (limit == null && filterMap.isEmpty) {
      throw ArgumentError.value(
        limit,
        'limit',
        'Cannot set limit to "null" without other fields',
      );
    }

    // For tasks, there is no reason to _not_ order this way.
    final orderMap = {Task.fieldCreateTimestamp: kQueryOrderDescending};
    final documents = await query(
      kTaskCollectionId,
      filterMap,
      orderMap: orderMap,
      limit: limit,
      transaction: transaction,
    );
    return [...documents.map(Task.fromDocument)];
  }

  /// Queries for recent [Task]s.
  ///
  /// If other named arguments are provided, they are used as a query filter.
  Future<List<Task>> queryRecentTasks({
    int limit = 100,
    String? name,
    TaskStatus? status,
    String? commitSha,
  }) async {
    return await _queryTasks(
      limit: limit,
      name: name,
      status: status,
      commitSha: commitSha,
    );
  }

  /// Returns _all_ tasks running against the specified [commitSha].
  Future<List<Task>> queryAllTasksForCommit({
    required String commitSha,
    TaskStatus? status,
    String? name,
    Transaction? transaction,
  }) async {
    return await _queryTasks(
      limit: null,
      commitSha: commitSha,
      status: status,
      name: name,
      transaction: transaction,
    );
  }

  /// Returns the tasks that were written after [since], oldest write first.
  ///
  /// The write time is [Task.fieldUpdateTimestamp], which Firestore sets on
  /// every task write made through [FirestoreService]. A task without that
  /// field (one that has not been written since the field was introduced)
  /// is not returned.
  Future<List<Task>> queryTasksWrittenAfter(DateTime since) async {
    final documents = await query(
      kTaskCollectionId,
      {'${Task.fieldUpdateTimestamp} >': since},
      orderMap: {Task.fieldUpdateTimestamp: kQueryOrderAscending},
    );
    return [...documents.map(Task.fromDocument)];
  }

  /// Queries the last [commitLimit] commits, and returns the commit and tasks.
  ///
  /// For tasks with multiple attempts, only the most recent task is returned.
  ///
  /// If [status] is provided, only tasks matching the status are returned.
  Future<List<CommitAndTasks>> queryRecentCommitsAndTasks(
    RepositorySlug slug, {
    required int commitLimit,
    TaskStatus? status,
    String? branch,
  }) async {
    final commits = await queryRecentCommits(
      slug: slug,
      limit: commitLimit,
      branch: branch,
    );

    final tasksFutures = commits.map(
      (commit) => queryAllTasksForCommit(commitSha: commit.sha, status: status),
    );
    final tasksResults = await Future.wait(tasksFutures);

    return [
      for (final (index, commit) in commits.indexed)
        CommitAndTasks(
          commit.toRef(),
          tasksResults[index],
        ).withMostRecentTaskOnly(),
    ];
  }

  /// Queries the last updated Gold status for the [slug] and [prNumber].
  ///
  /// If not existing, returns a fresh new Gold status.
  Future<GithubGoldStatus> queryLastGoldStatus(
    RepositorySlug slug,
    int prNumber,
  ) async {
    final filterMap = <String, Object>{
      '$kGithubGoldStatusPrNumberField =': prNumber,
      '$kGithubGoldStatusRepositoryField =': slug.fullName,
    };
    final documents = await query(kGithubGoldStatusCollectionId, filterMap);
    final githubGoldStatuses = [
      ...documents.map(GithubGoldStatus.fromDocument),
    ];
    if (githubGoldStatuses.isEmpty) {
      return GithubGoldStatus(
        prNumber: prNumber,
        head: '',
        status: '',
        description: '',
        updates: 0,
        repository: slug.fullName,
      );
    } else {
      if (githubGoldStatuses.length > 1) {
        throw StateError(
          'GithubGoldStatusUpdate should have no more than one entry on '
          'repository ${slug.fullName}, pr $prNumber.',
        );
      }
      return githubGoldStatuses.single;
    }
  }

  /// Returns the latest [Task] for [commitSha] and [builderName].
  ///
  /// If no task exists, `null` is returned.
  Future<Task?> queryLatestTask({
    required String commitSha,
    required String builderName,
  }) async {
    final tasks = await query(
      kTaskCollectionId,
      {
        '${Task.fieldCommitSha} =': commitSha,
        '${Task.fieldName} =': builderName,
      },
      // Assumes the invariant where the newest task has the highest attempt #.
      orderMap: {Task.fieldCreateTimestamp: kQueryOrderDescending},
      limit: 1,
    );
    return tasks.isEmpty ? null : Task.fromDocument(tasks.first);
  }
}

class FirestoreService with FirestoreQueries {
  /// Creates a [FirestoreService] using Google API authentication.
  static Future<FirestoreService> from(GoogleAuthProvider authProvider) async {
    final client = await authProvider.createClient(
      scopes: const [FirestoreApi.datastoreScope],
      baseClient: FirestoreBaseClient(
        projectId: Config.flutterGcpProjectId,
        databaseId: Config.flutterGcpFirestoreDatabase,
      ),
    );
    return FirestoreService._(FirestoreApi(client));
  }

  const FirestoreService._(this._api);

  @visibleForTesting
  const FirestoreService.forTesting(this._api);

  final FirestoreApi _api;

  /// Gets a document based on name.
  Future<Document> getDocument(String name, {Transaction? transaction}) async {
    return _api.projects.databases.documents.get(
      name,
      transaction: transaction?.identifier,
    );
  }

  /// Batch gets documents by [names].
  ///
  /// Unlike [getDocument], Firestore returns 200 OK even if documents are missing.
  Future<BatchGetDocumentsResponse> batchGetDocuments(
    List<String> names, {
    Transaction? transaction,
  }) async {
    final request = BatchGetDocumentsRequest(
      documents: names,
      transaction: transaction?.identifier,
    );
    return _api.projects.databases.documents.batchGet(request, kDatabase);
  }

  /// Gets a document based on [name], or returns `null` if the document does not exist.
  ///
  /// Uses [batchGetDocuments] so that non-existent documents do not produce 404
  /// errors in Firestore / GCP monitoring logs.
  Future<Document?> getDocumentOrNull(
    String name, {
    Transaction? transaction,
  }) async {
    final response = await batchGetDocuments([name], transaction: transaction);
    return response.firstOrNull?.found;
  }

  /// Creates a document.
  ///
  /// A document name is automatically generated if [documentId] is omitted.
  ///
  /// If the document already exists, a 409 [DetailedApiRequestError] is thrown.
  ///
  /// Tasks cannot be created with this method; see
  /// [validateCreateCollection].
  Future<Document> createDocument(
    Document document, {
    required String collectionId,
    String? documentId,
  }) async {
    validateCreateCollection(collectionId);
    return _api.projects.databases.documents.createDocument(
      document,
      '$kDatabase/documents',
      collectionId,
      documentId: documentId,
    );
  }

  /// Throws an [ArgumentError] if documents of [collectionId] must not be
  /// created with [createDocument].
  ///
  /// That is the case for tasks: a `createDocument` request cannot carry the
  /// field transform that sets [Task.fieldUpdateTimestamp] (see
  /// [withTaskWriteTimes]). Create tasks with [batchWriteDocuments],
  /// [commit] or [writeViaTransaction] instead.
  static void validateCreateCollection(String collectionId) {
    if (collectionId == kTaskCollectionId) {
      throw ArgumentError.value(
        collectionId,
        'collectionId',
        'Tasks cannot be created with createDocument, which cannot set '
            '${Task.fieldUpdateTimestamp}',
      );
    }
  }

  /// Returns [writes] with every write to a task changed so that Firestore
  /// sets [Task.fieldUpdateTimestamp] to its server time as part of the
  /// write.
  ///
  /// Every method of this class that sends writes passes them through this
  /// method, so that Firestore can be queried for the tasks written since a
  /// given time. The [Write] objects that are passed in are not modified.
  static List<Write> withTaskWriteTimes(List<Write>? writes) {
    return [
      for (final write in writes ?? const <Write>[]) _withTaskWriteTime(write),
    ];
  }

  /// Returns [write] unchanged unless it writes to a task; see
  /// [withTaskWriteTimes].
  static Write _withTaskWriteTime(Write write) {
    if (write.update case final task? when _isTask(task.name)) {
      return Write(
        currentDocument: write.currentDocument,
        // The value always comes from Firestore: a value that the document
        // was read with is not written back.
        update: Document(
          name: task.name,
          fields: {...?task.fields}..remove(Task.fieldUpdateTimestamp),
        ),
        // A mask stays a mask even when it becomes empty: a write without
        // a mask replaces the whole document.
        updateMask: switch (write.updateMask) {
          null => null,
          final mask => DocumentMask(
            fieldPaths: [
              for (final path in mask.fieldPaths ?? const <String>[])
                if (!_isUpdateTimestamp(path)) path,
            ],
          ),
        },
        updateTransforms: _withUpdateTimestamp(write.updateTransforms),
      );
    }
    // A write that only transforms fields changes the task as well.
    if (write.transform case final transform?
        when _isTask(transform.document)) {
      return Write(
        currentDocument: write.currentDocument,
        transform: DocumentTransform(
          document: transform.document,
          fieldTransforms: _withUpdateTimestamp(transform.fieldTransforms),
        ),
      );
    }
    return write;
  }

  /// Returns [transforms] followed by the transform that sets
  /// [Task.fieldUpdateTimestamp] to the time of the request. A transform of
  /// that field that is already in [transforms] is dropped.
  static List<FieldTransform> _withUpdateTimestamp(
    List<FieldTransform>? transforms,
  ) {
    return [
      for (final transform in transforms ?? const <FieldTransform>[])
        if (!_isUpdateTimestamp(transform.fieldPath)) transform,
      FieldTransform(
        fieldPath: Task.fieldUpdateTimestamp,
        setToServerValue: 'REQUEST_TIME',
      ),
    ];
  }

  /// Whether [fieldPath] is [Task.fieldUpdateTimestamp], as it is or quoted
  /// with backticks, which Firestore accepts as well.
  static bool _isUpdateTimestamp(String? fieldPath) {
    return fieldPath == Task.fieldUpdateTimestamp ||
        fieldPath == '`${Task.fieldUpdateTimestamp}`';
  }

  /// Whether [name] is the name of a task document in this database.
  static bool _isTask(String? name) {
    return switch (name?.split('/')) {
      [
        'projects',
        Config.flutterGcpProjectId,
        'databases',
        Config.flutterGcpFirestoreDatabase,
        'documents',
        kTaskCollectionId,
        final id,
      ]
          when id.isNotEmpty =>
        true,
      _ => false,
    };
  }

  /// Batch writes documents to Firestore.
  ///
  /// It does not apply the write operations atomically and can apply them out of order.
  /// Each write succeeds or fails independently.
  ///
  /// https://firebase.google.com/docs/firestore/reference/rest/v1/projects.databases.documents/batchWrite
  Future<BatchWriteResponse> batchWriteDocuments(
    BatchWriteRequest request,
    String database,
  ) async {
    return _api.projects.databases.documents.batchWrite(
      BatchWriteRequest(
        labels: request.labels,
        writes: withTaskWriteTimes(request.writes),
      ),
      database,
    );
  }

  /// Begins a read-write transaction.
  Future<Transaction> beginTransaction() async {
    final request = BeginTransactionRequest(
      options: TransactionOptions(readWrite: ReadWrite()),
    );
    final response = await _api.projects.databases.documents.beginTransaction(
      request,
      kDatabase,
    );
    return Transaction._unwrap(response);
  }

  /// Commits a transaction.
  Future<CommitResponse> commit(
    Transaction transaction,
    List<Write> writes,
  ) async {
    final request = CommitRequest(
      transaction: transaction.identifier,
      writes: withTaskWriteTimes(writes),
    );
    return await _api.projects.databases.documents.commit(request, kDatabase);
  }

  /// Rolls back a transaction.
  Future<void> rollback(Transaction transaction) async {
    final request = RollbackRequest(transaction: transaction.identifier);
    await _api.projects.databases.documents.rollback(request, kDatabase);
  }

  /// Writes [writes] to Firestore within a transaction.
  ///
  /// This is an atomic operation: either all writes succeed or all writes fail.
  Future<CommitResponse> writeViaTransaction(List<Write> writes) async {
    final beginTransactionRequest = BeginTransactionRequest(
      options: TransactionOptions(readWrite: ReadWrite()),
    );
    final beginTransactionResponse = await _api.projects.databases.documents
        .beginTransaction(beginTransactionRequest, kDatabase);
    final commitRequest = CommitRequest(
      transaction: beginTransactionResponse.transaction,
      writes: withTaskWriteTimes(writes),
    );
    return _api.projects.databases.documents.commit(commitRequest, kDatabase);
  }

  /// Returns Firestore [Value] based on corresponding object type.
  Value _getValueFromFilter(Object comparisonOject) {
    if (comparisonOject is int) {
      return comparisonOject.toValue();
    } else if (comparisonOject is bool) {
      return comparisonOject.toValue();
    } else if (comparisonOject is List) {
      return comparisonOject.toValue();
    } else if (comparisonOject is DateTime) {
      return Value(timestampValue: comparisonOject.toUtc().toIso8601String());
    }
    return (comparisonOject as String).toValue();
  }

  /// Validates Cloud Firestore's `NOT_IN` query limit: [value] must be a
  /// non-empty [List] of at most 10 comparison values.
  static void validateNotInValue(Object? value, [String? filterString]) {
    if (value is! List || value.isEmpty || value.length > 10) {
      throw ArgumentError.value(
        value,
        filterString ?? kFieldFilterOpNotIn,
        'not-in requires a non-empty List of at most 10 elements.',
      );
    }
  }

  /// Parses a filter key (e.g. `'Dashboard Checks ='`) into `(fieldName, operator)`.
  ///
  /// Throws [ArgumentError] if [filterString] does not match [kFieldMapRegExp]
  /// or uses an unrecognized operator.
  static (String fieldName, String operator) parseFilterString(
    String filterString,
  ) {
    final match = kFieldMapRegExp.firstMatch(filterString);
    if (match == null) {
      throw ArgumentError("Invalid filter string '$filterString'.");
    }
    final [name!, comparison!] = match.groups([1, 2]);
    if (!kRelationMapping.containsKey(comparison)) {
      throw ArgumentError("Invalid filter comparison in '$filterString'.");
    }
    return (name, comparison);
  }

  /// Generates Firestore query filter based on "human" read conditions.
  Filter _generateFilter(
    Map<String, Object> filterMap,
    String compositeFilterOp,
  ) {
    final filters = <Filter>[];
    filterMap.forEach((filterString, comparisonOject) {
      final (name, comparison) = parseFilterString(filterString);
      final op = kRelationMapping[comparison]!;
      if (op == kFieldFilterOpNotIn) {
        validateNotInValue(comparisonOject, filterString);
      }

      final escapedName = name.replaceAll(r'\', r'\\').replaceAll('`', r'\`');
      final value = _getValueFromFilter(comparisonOject);
      filters.add(
        Filter(
          fieldFilter: FieldFilter(
            field: FieldReference(fieldPath: '`$escapedName`'),
            op: op,
            value: value,
          ),
        ),
      );
    });
    return Filter(
      compositeFilter: CompositeFilter(filters: filters, op: compositeFilterOp),
    );
  }

  List<Order>? _generateOrders(Map<String, String>? orderMap) {
    if (orderMap == null || orderMap.isEmpty) {
      return null;
    }
    final orders = <Order>[];
    orderMap.forEach((field, direction) {
      orders.add(
        Order(
          field: FieldReference(fieldPath: field),
          direction: direction,
        ),
      );
    });
    return orders;
  }

  @override
  Future<List<Document>> query(
    String collectionId,
    Map<String, Object> filterMap, {
    int? limit,
    Map<String, String>? orderMap,
    String compositeFilterOp = kCompositeFilterOpAnd,
    Transaction? transaction,
  }) async {
    final from = <CollectionSelector>[
      CollectionSelector(collectionId: collectionId),
    ];
    final filter = _generateFilter(filterMap, compositeFilterOp);
    final orders = _generateOrders(orderMap);
    final runQueryRequest = RunQueryRequest(
      structuredQuery: StructuredQuery(
        from: from,
        where: filter,
        orderBy: orders,
        limit: limit,
      ),
      transaction: transaction?.identifier,
    );
    final runQueryResponseElements = await _api.projects.databases.documents
        .runQuery(runQueryRequest, kDocumentParent);
    return _documentsFromQueryResponse(runQueryResponseElements);
  }

  /// Retrieve documents based on query response.
  List<Document> _documentsFromQueryResponse(
    List<RunQueryResponseElement> runQueryResponseElements,
  ) {
    final documents = <Document>[];
    for (var runQueryResponseElement in runQueryResponseElements) {
      if (runQueryResponseElement.document != null) {
        documents.add(runQueryResponseElement.document!);
      }
    }
    return documents;
  }
}

/// Creates a list of [Write] based on documents.
///
/// Null `exists` means either update when a document exists or insert when a document doesn't.
/// `exists = false` means inserting a new document, assuming a document doesn't exist.
/// `exists = true` means updating an existing document, assuming it exists.
List<Write> documentsToWrites(List<Document> documents, {bool? exists}) {
  return documents
      .map(
        (Document document) => Write(
          update: document,
          currentDocument: Precondition(exists: exists),
        ),
      )
      .toList();
}

/// An opaque object that represents a Firestore transaction.
@immutable
final class Transaction {
  factory Transaction._unwrap(BeginTransactionResponse response) {
    if (response.transaction case final tx?) {
      return Transaction.fromIdentifier(tx);
    }
    throw StateError('Unable to begin transaction');
  }

  @visibleForTesting
  const Transaction.fromIdentifier(this.identifier);

  /// The value that originates from [BeginTransactionResponse.transaction].
  @visibleForTesting
  final String identifier;

  @override
  bool operator ==(Object other) {
    return other is Transaction && identifier == other.identifier;
  }

  @override
  int get hashCode => identifier.hashCode;

  @override
  String toString() {
    return 'Transaction <$identifier>';
  }
}
