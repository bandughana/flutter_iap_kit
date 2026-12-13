import 'package:google_cloud_firestore/google_cloud_firestore.dart';

/// Minimal abstraction over `google_cloud_firestore` enabling unit testing
/// without requiring a running Firestore emulator.
abstract interface class FirestoreTx {
  Future<Map<String, Object?>?> getDoc(String collection, String docId);

  void setDoc(String collection, String docId, Map<String, Object?> data);

  void createDoc(String collection, String docId, Map<String, Object?> data);
}

abstract interface class FirestoreDriver {
  Future<Map<String, Object?>?> getDoc(String collection, String docId);

  Future<void> setDoc(
    String collection,
    String docId,
    Map<String, Object?> data,
  );

  /// Atomically creates a document if absent. Returns `false` if it already exists.
  Future<bool> createDoc(
    String collection,
    String docId,
    Map<String, Object?> data,
  );

  Future<List<Map<String, Object?>>> queryEquals(
    String collection,
    String field,
    Object value,
  );

  Future<List<Map<String, Object?>>> queryArrayContainsAny(
    String collection,
    String field,
    List<Object> values, {
    int? limit,
  });

  Future<T> runTransaction<T>(Future<T> Function(FirestoreTx tx) fn);
}

/// Real implementation backed by `package:google_cloud_firestore`.
class GoogleCloudFirestoreDriver implements FirestoreDriver {
  GoogleCloudFirestoreDriver(this._firestore);

  final Firestore _firestore;

  @override
  Future<Map<String, Object?>?> getDoc(String collection, String docId) async {
    final snap = await _firestore.collection(collection).doc(docId).get();
    if (!snap.exists) return null;
    return snap.data()?.cast<String, Object?>();
  }

  @override
  Future<void> setDoc(
    String collection,
    String docId,
    Map<String, Object?> data,
  ) async {
    await _firestore
        .collection(collection)
        .doc(docId)
        .set(_serializeForFirestore(data));
  }

  @override
  Future<bool> createDoc(
    String collection,
    String docId,
    Map<String, Object?> data,
  ) async {
    try {
      await _firestore
          .collection(collection)
          .doc(docId)
          .create(_serializeForFirestore(data));
      return true;
    } on FirestoreException catch (e) {
      if (e.errorCode == FirestoreClientErrorCode.alreadyExists) {
        return false;
      }
      rethrow;
    }
  }

  @override
  Future<List<Map<String, Object?>>> queryEquals(
    String collection,
    String field,
    Object value,
  ) async {
    final snap = await _firestore
        .collection(collection)
        .where(field, WhereFilter.equal, value)
        .get();
    return [for (final doc in snap.docs) doc.data().cast<String, Object?>()];
  }

  @override
  Future<List<Map<String, Object?>>> queryArrayContainsAny(
    String collection,
    String field,
    List<Object> values, {
    int? limit,
  }) async {
    if (values.isEmpty) return const [];
    var query = _firestore
        .collection(collection)
        .where(field, WhereFilter.arrayContainsAny, values);
    if (limit != null) {
      query = query.limit(limit);
    }
    final snap = await query.get();
    return [for (final doc in snap.docs) doc.data().cast<String, Object?>()];
  }

  @override
  Future<T> runTransaction<T>(Future<T> Function(FirestoreTx tx) fn) =>
      _firestore.runTransaction((tx) => fn(_GoogleCloudFirestoreTx(_firestore, tx)));
}

class _GoogleCloudFirestoreTx implements FirestoreTx {
  _GoogleCloudFirestoreTx(this._firestore, this._tx);

  final Firestore _firestore;
  final Transaction _tx;

  @override
  Future<Map<String, Object?>?> getDoc(String collection, String docId) async {
    try {
      final snap = await _tx.get(_firestore.collection(collection).doc(docId));
      if (!snap.exists) return null;
      return snap.data()?.cast<String, Object?>();
    } on FirestoreException catch (e) {
      if (e.errorCode == FirestoreClientErrorCode.notFound) return null;
      rethrow;
    }
  }

  @override
  void setDoc(String collection, String docId, Map<String, Object?> data) {
    _tx.set(
      _firestore.collection(collection).doc(docId),
      _serializeForFirestore(data),
    );
  }

  @override
  void createDoc(String collection, String docId, Map<String, Object?> data) {
    _tx.create(
      _firestore.collection(collection).doc(docId),
      _serializeForFirestore(data),
    );
  }
}

Map<String, Object?> _serializeForFirestore(Map<String, Object?> data) => {
  for (final e in data.entries)
    e.key: e.value is DateTime ? Timestamp.fromDate(e.value as DateTime) : e.value,
};
