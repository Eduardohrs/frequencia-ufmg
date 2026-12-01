import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/course_diario_snapshot.dart';
import 'package:frequencia_ufmg/data/course_grade_snapshot.dart';
import 'package:frequencia_ufmg/data/document_store.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

final captured = DateTime.utc(2026, 9, 21, 14, 13);
final itemsCaptured = DateTime.utc(2026, 9, 20, 10);

Map<String, Object?> item({
  int id = 7,
  String type = 'mod',
  String? module = 'assign',
  int? cmid = 900,
  String? name = 'Lista 1',
  String? grade = '8,00',
}) => {
  'id': id,
  'type': type,
  'module': module,
  'cmid': cmid,
  'name': name,
  'grade': grade,
  'range': '0,00–10,00',
  'percentage': '80,00 %',
  'feedback': 'Bom trabalho',
  'graded_at': 1789000000,
};

Map<String, Object?> firestoreSnapshot({bool withItems = true}) => {
  'schemaVersion': 1,
  'term': '2026-2',
  'totals': [
    {'moodleCourseId': 101, 'origin': 'canonical', 'grade': '8,50'},
    {'moodleCourseId': 301, 'origin': 'metaturma', 'grade': null},
  ],
  'capturedAt': Timestamp.fromDate(captured),
  if (withItems) ...{
    'itemsJson': jsonEncode({
      'courses': [
        {
          'moodle_course_id': 101,
          'origin': 'canonical',
          'items': [
            item(id: 1, type: 'course', module: null, cmid: null, name: null),
            item(),
            item(id: 8, module: 'forum', cmid: 901, grade: null),
          ],
        },
        {'moodle_course_id': 301, 'origin': 'metaturma', 'items': []},
      ],
    }),
    'itemsHash': 'a' * 64,
    'itemsCapturedAt': Timestamp.fromDate(itemsCaptured),
  },
};

Map<String, Object?> assessmentJson({
  Object? order = 1,
  Object? name = 'Prova 1',
  Object? dateIso = '2026-11-20T14:00:00',
  Object? maxValue = 100,
  Object? weight = 2,
  Object? type = 'Prova',
  Object? grade = 85,
  Object? isPublic = true,
}) => {
  'order': order,
  'name': name,
  'date_iso': dateIso,
  'max_value': maxValue,
  'weight': weight,
  'type': type,
  'grade': grade,
  'public': isPublic,
};

Map<String, Object?> firestoreDiario({
  List<Map<String, Object?>>? assessments,
  Object? finalSituationCode = '1',
  Object? finalSituationDescription = 'APROVADO',
  Object? totalFaltas = 4,
  Object? absenceFraction = 0.25,
  String term = '2026-2',
}) => {
  'schemaVersion': 1,
  'term': term,
  'capturedAt': Timestamp.fromDate(captured),
  'assessmentsJson': jsonEncode({
    'assessments':
        assessments ??
        [
          assessmentJson(),
          assessmentJson(name: 'Prova 2', grade: null, dateIso: null),
        ],
  }),
  'assessmentsHash': 'a' * 64,
  'finalSituationCode': finalSituationCode,
  'finalSituationDescription': finalSituationDescription,
  'totalFaltas': totalFaltas,
  'absenceFraction': absenceFraction,
};

void main() {
  setUp(
    () => SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty(),
  );

  test('decodes the Diário per-assessment snapshot without faking grades', () {
    final snapshot = DiarioGradeSnapshot.fromFirestore(firestoreDiario());

    expect(snapshot.term, '2026-2');
    expect(snapshot.capturedAt, captured);
    expect(snapshot.assessments, hasLength(2));
    expect(snapshot.graded.map((a) => a.name), ['Prova 1']);
    expect(snapshot.ungraded.map((a) => a.name), ['Prova 2']);
    final first = snapshot.graded.first;
    expect(first.grade, 85.0);
    expect(first.maxValue, 100.0);
    expect(first.weight, 2.0);
    expect(first.type, 'Prova');
    expect(first.isPublic, isTrue);
    expect(first.date, DateTime(2026, 11, 20, 14));
    expect(snapshot.ungraded.first.date, isNull);
    expect(snapshot.finalSituationCode, '1');
    expect(snapshot.finalSituationDescription, 'APROVADO');
    expect(snapshot.totalFaltas, 4);
    expect(snapshot.absenceFraction, 0.25);

    final roundTrip = DiarioGradeSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(jsonEncode(snapshot)) as Map),
    );
    expect(jsonEncode(roundTrip), jsonEncode(snapshot));
  });

  test('accepts a Diário snapshot with every optional field null', () {
    final snapshot = DiarioGradeSnapshot.fromFirestore(
      firestoreDiario(
        assessments: [assessmentJson(maxValue: null, weight: null, type: null)],
        finalSituationCode: null,
        finalSituationDescription: null,
        totalFaltas: null,
        absenceFraction: null,
      ),
    );
    expect(snapshot.finalSituationCode, isNull);
    expect(snapshot.finalSituationDescription, isNull);
    expect(snapshot.totalFaltas, isNull);
    expect(snapshot.absenceFraction, isNull);
    final assessment = snapshot.assessments.single;
    expect(assessment.maxValue, isNull);
    expect(assessment.weight, isNull);
    expect(assessment.type, isNull);
    expect(
      DiarioGradeSnapshot.fromJson(
        Map<String, Object?>.from(jsonDecode(jsonEncode(snapshot)) as Map),
      ).assessments,
      hasLength(1),
    );
  });

  test('rejects Diário values outside the contract', () {
    final invalid = <Map<String, Object?>>[
      {...firestoreDiario(), 'schemaVersion': 2},
      {...firestoreDiario(), 'term': '2026-3'},
      {...firestoreDiario(), 'capturedAt': '2026-09-21'},
      {...firestoreDiario(), 'assessmentsJson': 7},
      {...firestoreDiario(), 'totalFaltas': '4'},
      {...firestoreDiario(), 'absenceFraction': '0.25'},
      {...firestoreDiario(), 'finalSituationCode': ''},
      {
        ...firestoreDiario(),
        'assessmentsJson': jsonEncode({'assessments': 'nope'}),
      },
      for (final bad in [
        assessmentJson(order: '1'),
        assessmentJson(name: 7),
        assessmentJson(name: ''),
        assessmentJson(grade: 'x'),
        assessmentJson(maxValue: 'x'),
        assessmentJson(weight: 'x'),
        assessmentJson(isPublic: 'yes'),
        assessmentJson(dateIso: ''),
      ])
        {
          ...firestoreDiario(),
          'assessmentsJson': jsonEncode({
            'assessments': [bad],
          }),
        },
    ];
    for (final data in invalid) {
      expect(
        () => DiarioGradeSnapshot.fromFirestore(data),
        throwsFormatException,
        reason: '$data',
      );
    }
  });

  group('diário repository', () {
    late _Store store;
    late _Logger logger;
    late FirestoreCourseGradeRepository repository;

    setUp(() {
      store = _Store();
      logger = _Logger();
      repository = FirestoreCourseGradeRepository(
        userId: 'owner',
        store: store,
        logger: logger,
      );
    });

    test(
      'reads the Diário source document and caches it per account',
      () async {
        store.documents = [
          StoredDocument(id: 'moodle', data: firestoreSnapshot()),
          StoredDocument(id: 'diario', data: firestoreDiario()),
        ];

        final snapshot = await repository.readDiarioGrades('poo');

        expect(store.listed, ['users/owner/courses/poo/gradeSnapshots']);
        expect(snapshot!.graded.first.grade, 85.0);
        expect(logger.events, ['course_grades_read_succeeded']);
        final cached = await CourseDiarioSnapshotCache().read('owner', 'poo');
        expect(cached!.graded.first.grade, 85.0);
        expect(await CourseDiarioSnapshotCache().read('other', 'poo'), isNull);
      },
    );

    test('offline reading falls back to the saved Diário copy', () async {
      store.documents = [StoredDocument(id: 'diario', data: firestoreDiario())];
      await repository.readDiarioGrades('poo');
      store.error = StateError('offline');

      final snapshot = await repository.readDiarioGrades('poo');

      expect(snapshot!.capturedAt, captured);
      expect(logger.errors, ['course_grades_read']);
    });

    test('without a saved Diário copy the failure propagates', () async {
      store.error = StateError('offline');
      await expectLater(repository.readDiarioGrades('poo'), throwsStateError);
    });

    test('a removed Diário snapshot clears the saved copy', () async {
      store.documents = [StoredDocument(id: 'diario', data: firestoreDiario())];
      await repository.readDiarioGrades('poo');
      store.documents = [];

      expect(await repository.readDiarioGrades('poo'), isNull);
      expect(await CourseDiarioSnapshotCache().read('owner', 'poo'), isNull);
    });

    test('a Diário cache write failure does not hide the grades', () async {
      store.documents = [StoredDocument(id: 'diario', data: firestoreDiario())];
      final failing = FirestoreCourseGradeRepository(
        userId: 'owner',
        store: store,
        logger: logger,
        diarioCache: CourseDiarioSnapshotCache(
          preferences: _FailingPreferences(),
        ),
      );

      expect(
        (await failing.readDiarioGrades('poo'))!.assessments,
        hasLength(2),
      );
      expect(logger.errors, ['course_grades_cache_write']);
      store.error = StateError('offline');
      await expectLater(failing.readDiarioGrades('poo'), throwsStateError);
    });
  });

  test('decodes totals and items without turning missing grades into zero', () {
    final snapshot = MoodleGradeSnapshot.fromFirestore(firestoreSnapshot());

    expect(snapshot.term, '2026-2');
    expect(snapshot.capturedAt, captured);
    expect(snapshot.itemsCapturedAt, itemsCaptured);
    expect(snapshot.totals.map((total) => total.grade), ['8,50', null]);
    expect(snapshot.totals.last.isMetaturma, isTrue);
    final items = snapshot.itemsFor(101);
    // The course total is shown from totals, never twice.
    expect(items.map((value) => value.id), [7, 8]);
    expect(items.first.activityId, '900');
    expect(
      items.last.activityId,
      isNull,
      reason: 'forums are not workspace activities',
    );
    expect(items.last.grade, isNull);
    expect(items.first.gradedAt, DateTime.utc(2026, 9, 10, 0, 26, 40));
    expect(snapshot.itemsFor(301), isEmpty);
    expect(snapshot.itemsFor(999), isEmpty);

    final roundTrip = MoodleGradeSnapshot.fromJson(
      Map<String, Object?>.from(jsonDecode(jsonEncode(snapshot)) as Map),
    );
    expect(jsonEncode(roundTrip), jsonEncode(snapshot));

    final totalsOnly = MoodleGradeSnapshot.fromFirestore(
      firestoreSnapshot(withItems: false),
    );
    expect(totalsOnly.itemsCapturedAt, isNull);
    expect(totalsOnly.courses, isEmpty);
    expect(
      MoodleGradeSnapshot.fromJson(
        Map<String, Object?>.from(jsonDecode(jsonEncode(totalsOnly)) as Map),
      ).itemsCapturedAt,
      isNull,
    );
  });

  test('rejects stored values outside the contract', () {
    final invalid = <Map<String, Object?>>[
      {...firestoreSnapshot(), 'schemaVersion': 2},
      {...firestoreSnapshot(), 'term': '2026-3'},
      {...firestoreSnapshot(), 'totals': []},
      {...firestoreSnapshot(), 'capturedAt': '2026-09-21'},
      {
        ...firestoreSnapshot(),
        'totals': [
          {'moodleCourseId': 0, 'origin': 'canonical', 'grade': '8'},
        ],
      },
      {
        ...firestoreSnapshot(),
        'totals': [
          {'moodleCourseId': 1, 'origin': 'diario', 'grade': '8'},
        ],
      },
      {
        ...firestoreSnapshot(),
        'totals': [
          {'moodleCourseId': 1, 'origin': 'canonical', 'grade': ''},
        ],
      },
      for (final course in [
        {'moodle_course_id': '1', 'origin': 'canonical', 'items': []},
        {'moodle_course_id': 1, 'origin': 'x', 'items': []},
        {'moodle_course_id': 1, 'origin': 'canonical', 'items': {}},
        {
          'moodle_course_id': 1,
          'origin': 'canonical',
          'items': [
            {...item(), 'id': 0},
          ],
        },
        {
          'moodle_course_id': 1,
          'origin': 'canonical',
          'items': [
            {...item(), 'type': ''},
          ],
        },
        {
          'moodle_course_id': 1,
          'origin': 'canonical',
          'items': [
            {...item(), 'cmid': 0},
          ],
        },
        {
          'moodle_course_id': 1,
          'origin': 'canonical',
          'items': [
            {...item(), 'graded_at': 0},
          ],
        },
        {
          'moodle_course_id': 1,
          'origin': 'canonical',
          'items': [
            {...item(), 'name': ''},
          ],
        },
      ])
        {
          ...firestoreSnapshot(),
          'itemsJson': jsonEncode({
            'courses': [course],
          }),
        },
    ];
    for (final data in invalid) {
      expect(
        () => MoodleGradeSnapshot.fromFirestore(data),
        throwsFormatException,
        reason: '$data',
      );
    }
  });

  group('repository', () {
    late _Store store;
    late _Logger logger;
    late FirestoreCourseGradeRepository repository;

    setUp(() {
      store = _Store();
      logger = _Logger();
      repository = FirestoreCourseGradeRepository(
        userId: 'owner',
        store: store,
        logger: logger,
      );
    });

    test(
      'reads the Moodle source document and caches it per account',
      () async {
        store.documents = [
          StoredDocument(id: 'diario', data: const {'schemaVersion': 9}),
          StoredDocument(id: 'moodle', data: firestoreSnapshot()),
        ];

        final snapshot = await repository.readMoodleGrades('poo');

        expect(store.listed, ['users/owner/courses/poo/gradeSnapshots']);
        expect(snapshot!.totals.first.grade, '8,50');
        expect(logger.events, ['course_grades_read_succeeded']);
        final cached = await CourseGradeSnapshotCache().read('owner', 'poo');
        expect(cached!.totals.first.grade, '8,50');
        expect(await CourseGradeSnapshotCache().read('other', 'poo'), isNull);
      },
    );

    test('offline reading falls back to the saved copy', () async {
      store.documents = [
        StoredDocument(id: 'moodle', data: firestoreSnapshot()),
      ];
      await repository.readMoodleGrades('poo');
      store.error = StateError('offline');

      final snapshot = await repository.readMoodleGrades('poo');

      expect(snapshot!.capturedAt, captured);
      expect(logger.errors, ['course_grades_read']);
    });

    test('without a saved copy the failure propagates', () async {
      store.error = StateError('offline');
      await expectLater(repository.readMoodleGrades('poo'), throwsStateError);
      store.error = null;
      store.documents = [
        StoredDocument(id: 'moodle', data: const {'schemaVersion': 2}),
      ];
      await expectLater(
        repository.readMoodleGrades('poo'),
        throwsFormatException,
      );
    });

    test('a removed snapshot clears the saved copy', () async {
      store.documents = [
        StoredDocument(id: 'moodle', data: firestoreSnapshot()),
      ];
      await repository.readMoodleGrades('poo');
      store.documents = [];

      expect(await repository.readMoodleGrades('poo'), isNull);
      expect(await CourseGradeSnapshotCache().read('owner', 'poo'), isNull);
    });

    test('a cache write failure does not hide the remote grades', () async {
      store.documents = [
        StoredDocument(id: 'moodle', data: firestoreSnapshot()),
      ];
      final failing = FirestoreCourseGradeRepository(
        userId: 'owner',
        store: store,
        logger: logger,
        cache: CourseGradeSnapshotCache(preferences: _FailingPreferences()),
      );

      expect((await failing.readMoodleGrades('poo'))!.totals, hasLength(2));
      expect(logger.errors, ['course_grades_cache_write']);
      store.error = StateError('offline');
      await expectLater(failing.readMoodleGrades('poo'), throwsStateError);
    });
  });
}

final class _Store implements DocumentStore {
  List<StoredDocument> documents = [];
  Object? error;
  final listed = <String>[];

  @override
  Future<List<StoredDocument>> list(String collectionPath) async {
    listed.add(collectionPath);
    if (error case final failure?) throw failure;
    return documents;
  }

  @override
  Future<void> set(String documentPath, Map<String, Object?> data) =>
      throw UnimplementedError();

  @override
  Future<void> update(String documentPath, Map<String, Object?> data) =>
      throw UnimplementedError();

  @override
  Future<void> deleteAll(Iterable<String> documentPaths) =>
      throw UnimplementedError();
}

final class _Logger implements AppLogger {
  final events = <String>[];
  final errors = <String>[];

  @override
  Future<void> logEvent(String name, {Map<String, Object>? parameters}) async =>
      events.add(name);

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String context,
    bool fatal = false,
    Map<String, Object>? parameters,
  }) async => errors.add(context);
}

final class _FailingPreferences implements SharedPreferencesAsync {
  @override
  Future<String?> getString(String key) async =>
      throw StateError('storage unavailable');

  @override
  Future<void> setString(String key, String value) async =>
      throw StateError('storage unavailable');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
