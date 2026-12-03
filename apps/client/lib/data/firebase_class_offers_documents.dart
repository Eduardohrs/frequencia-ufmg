// coverage:ignore-file
// Thin boundary around the Firebase SDK. ClassOffersSource and the pages are
// tested with fakes; the document rules are covered by the emulator suite.

import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'class_offers_source.dart';

final class FirebaseClassOffersDocuments implements ClassOffersDocuments {
  FirebaseClassOffersDocuments(this._firestore, this._userId);

  static const _timeout = Duration(seconds: 15);

  final FirebaseFirestore _firestore;
  final String _userId;

  DocumentReference<Map<String, dynamic>> _document(String id) =>
      _firestore.doc('users/$_userId/classOffers/$id');

  @override
  Future<String?> readSnapshotJson() => _read('current', 'snapshotJson');

  @override
  Future<String?> readPreferencesJson() =>
      _read('preferences', 'preferencesJson');

  Future<String?> _read(String id, String field) async {
    // The default source falls back to the device cache when offline.
    final snapshot = await _document(id).get().timeout(_timeout);
    final value = snapshot.data()?[field];
    return value is String ? value : null;
  }

  @override
  Future<void> writePreferencesJson(String json) => _document('preferences')
      .set({
        'schemaVersion': 1,
        'updatedAt': FieldValue.serverTimestamp(),
        'preferencesJson': json,
      })
      // Offline writes stay queued and the backend reads them once synced, so a
      // slow acknowledgement is not a failure; rejected writes still throw.
      .timeout(_timeout, onTimeout: () {});
}
