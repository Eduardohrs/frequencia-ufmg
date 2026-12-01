// coverage:ignore-file
// Production composition for Firebase SDK boundaries. Behavior is covered by
// repository tests with an in-memory DocumentStore.

import 'package:cloud_firestore/cloud_firestore.dart';

import '../observability/app_logger.dart';
import 'academic_repositories.dart';
import 'course_grade_snapshot.dart';
import 'course_notice_snapshot.dart';
import 'document_store.dart';
import 'firebase_document_store.dart';
import 'moodle_inbox_snapshot.dart';

CourseRepository createFirebaseCourseRepository(
  String userId,
  AppLogger logger,
) => FirestoreCourseRepository(
  userId: userId,
  store: TimeoutDocumentStore(
    FirebaseDocumentStore(FirebaseFirestore.instance),
  ),
  logger: logger,
);

MeetingRepository createFirebaseMeetingRepository(
  String userId,
  AppLogger logger,
) => FirestoreMeetingRepository(
  userId: userId,
  store: TimeoutDocumentStore(
    FirebaseDocumentStore(FirebaseFirestore.instance),
  ),
  logger: logger,
);

SessionRepository createFirebaseSessionRepository(
  String userId,
  AppLogger logger,
) => FirestoreSessionRepository(
  userId: userId,
  store: TimeoutDocumentStore(
    FirebaseDocumentStore(FirebaseFirestore.instance),
  ),
  logger: logger,
);

CourseGradeRepository createFirebaseCourseGradeRepository(
  String userId,
  AppLogger logger,
) => FirestoreCourseGradeRepository(
  userId: userId,
  store: TimeoutDocumentStore(
    FirebaseDocumentStore(FirebaseFirestore.instance),
  ),
  logger: logger,
);

CourseNoticeRepository createFirebaseCourseNoticeRepository(
  String userId,
  AppLogger logger,
) => FirestoreCourseNoticeRepository(
  userId: userId,
  store: TimeoutDocumentStore(
    FirebaseDocumentStore(FirebaseFirestore.instance),
  ),
  logger: logger,
);

MoodleInboxRepository createFirebaseMoodleInboxRepository(
  String userId,
  AppLogger logger,
) => FirestoreMoodleInboxRepository(
  userId: userId,
  store: TimeoutDocumentStore(
    FirebaseDocumentStore(FirebaseFirestore.instance),
  ),
  logger: logger,
);
