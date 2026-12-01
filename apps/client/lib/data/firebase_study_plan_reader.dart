// coverage:ignore-file
// Thin boundary around the Firebase SDK. StudyPlanSource and the page are
// tested with fakes; the document rules are covered by the emulator suite.

import 'package:cloud_firestore/cloud_firestore.dart';

import 'study_plan.dart';

final class FirebaseStudyPlanReader implements StudyPlanDocumentReader {
  FirebaseStudyPlanReader(this._firestore, this._userId);

  final FirebaseFirestore _firestore;
  final String _userId;

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async {
    final snapshot = await _firestore
        .doc('users/$_userId/studyPlan/current')
        .get(GetOptions(source: cacheOnly ? Source.cache : Source.server));
    final data = snapshot.data();
    if (!snapshot.exists || data == null) return null;
    return StudyPlanDocument({
      ...data,
      'capturedAt': switch (data['capturedAt']) {
        final Timestamp value => value.toDate(),
        final other => other,
      },
    }, fromCache: snapshot.metadata.isFromCache);
  }
}
