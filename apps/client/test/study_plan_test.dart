import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/study_plan.dart';

import 'helpers/study_plan_fixture.dart';

void main() {
  test('parses the snapshot saved by the backend', () {
    final snapshot = StudyPlanSnapshot.fromDocument(studyPlanDocument());

    expect(snapshot.capturedAt, DateTime.utc(2026, 12, 1, 15));
    expect(snapshot.enrollment.term, '2026-2');
    expect(snapshot.enrollment.courses.single.code, 'DCC001');
    expect(snapshot.enrollment.courses.single.workload, 60);
    final current = snapshot.plans.single;
    expect(current.createdAt, '25/11/26 14:23');
    expect(current.warnings.single.term, '2026-2');
    final past = current.semesters.first;
    expect(past.globalGrade, '80,50');
    expect(past.situacao, 'Integralizado');
    expect(past.workload.label, '360 h');
    final activity = past.activities.single;
    expect(activity.group, 'Obrigatórias / Núcleo Específico');
    expect(activity.grade, '85,0');
    expect(activity.conceito, isNull);
  });

  test('parses the optional conceito and semester situação', () {
    final snapshot = StudyPlanSnapshot.fromDocument(
      studyPlanDocument(
        plans: [
          studyPlanJson(
            semesters: [
              {
                'term': '2026-2',
                'workload': {'min': 60, 'max': null},
                'globalGrade': null,
                'situacao': 'Em curso',
                'activities': [
                  studyPlanActivityJson(conceito: 'A', status: 'Aprovado'),
                ],
              },
            ],
          ),
        ],
      ),
    );
    final semester = snapshot.plans.first.semesters.single;
    expect(semester.situacao, 'Em curso');
    expect(semester.activities.single.conceito, 'A');
  });

  test('workload label shows ranges only when they differ', () {
    expect(const StudyPlanWorkload(min: 60, max: 60).label, '60 h');
    expect(const StudyPlanWorkload(min: 60, max: 90).label, '60–90 h');
  });

  for (final (name, document) in <(String, Map<String, Object?>)>[
    ('version', {...studyPlanDocument(), 'schemaVersion': 2}),
    ('timestamp', {...studyPlanDocument(), 'capturedAt': '2026-12-01'}),
    ('json type', {...studyPlanDocument(), 'planJson': 3}),
    ('json root', {...studyPlanDocument(), 'planJson': '[]'}),
    ('json version', studyPlanDocument(json: {'schemaVersion': 2})),
    ('source', studyPlanDocument(json: {'source': 'moodle'})),
    ('object', studyPlanDocument(json: {'enrollment': []})),
    ('list', studyPlanDocument(json: {'plans': {}})),
    (
      'text',
      studyPlanDocument(
        json: {
          'enrollment': {'term': '', 'courses': <Object?>[]},
        },
      ),
    ),
    (
      'number',
      studyPlanDocument(
        json: {
          'enrollment': {
            'term': null,
            'courses': [
              {'code': 'X', 'name': 'Y', 'workload': -1},
            ],
          },
        },
      ),
    ),
  ]) {
    test('rejects invalid $name', () {
      expect(
        () => StudyPlanSnapshot.fromDocument(document),
        throwsFormatException,
      );
    });
  }

  test('source falls back to the device cache when the server fails', () async {
    final reader = _Reader(
      server: StateError('offline'),
      cache: StudyPlanDocument(studyPlanDocument(), fromCache: true),
    );

    final load = await StudyPlanSource(reader).load();

    expect(reader.calls, [false, true]);
    expect(load.fromCache, isTrue);
    expect(load.snapshot!.plans, hasLength(1));
  });

  test('source reports a missing snapshot', () async {
    final load = await StudyPlanSource(_Reader()).load();
    expect(load.snapshot, isNull);
    expect(load.fromCache, isFalse);
  });

  test('source reads the server copy first', () async {
    final reader = _Reader(
      server: StudyPlanDocument(studyPlanDocument(), fromCache: false),
    );
    final load = await StudyPlanSource(reader).load();
    expect(reader.calls, [false]);
    expect(load.fromCache, isFalse);
  });

  test('finds the SIGA result of a course in the current plan', () {
    final snapshot = StudyPlanSnapshot.fromDocument(studyPlanDocument());
    final result = snapshot.resultFor(code: 'dcc 001', term: '2025-1')!;
    expect(result.grade, '85,0');
    expect(result.attendanceLabel, 'Frequência suficiente');
    expect(result.statusLabel, 'Aprovado');
    expect(result.capturedAt, DateTime.utc(2026, 12, 1, 15));
    // "Não cursada" is not a final result and there is no grade.
    expect(snapshot.resultFor(code: 'DCC002', term: '2026-2'), isNull);
    expect(snapshot.resultFor(code: 'DCC001', term: '2026-2'), isNull);
  });

  test('matches SIGA codes that carry a curriculum prefix', () {
    // Real SIGA plans list "DIG-UNI001" / "PGG-ENG219"; disciplines use "UNI001".
    final snapshot = StudyPlanSnapshot.fromDocument(
      studyPlanDocument(
        plans: [
          studyPlanJson(
            semesters: [
              {
                'term': '2026-2',
                'workload': {'min': 60, 'max': null},
                'globalGrade': null,
                'activities': [
                  studyPlanActivityJson(code: 'DIG-UNI001', status: 'APROVADA'),
                  studyPlanActivityJson(
                    code: 'PGG-ENG219',
                    grade: null,
                    status: 'APROVADA',
                  ),
                ],
              },
            ],
          ),
        ],
      ),
    );
    expect(snapshot.resultFor(code: 'UNI001', term: '2026-2')!.grade, '85,0');
    expect(snapshot.resultFor(code: 'dig-uni001', term: '2026-2'), isNotNull);
    expect(
      snapshot.resultFor(code: 'ENG219', term: '2026-2')!.statusLabel,
      'Aprovada',
    );
    // A different code is never matched just because the prefix is dropped.
    expect(snapshot.resultFor(code: 'UNI002', term: '2026-2'), isNull);
  });

  test('spells out SIGA attendance however SIGA writes it', () {
    String? label(String? value) => SigaCourseResult(
      attendance: value,
      capturedAt: DateTime.utc(2026),
    ).attendanceLabel;
    expect(label('SUFICIENTE'), 'Frequência suficiente');
    expect(label('Insuficiente'), 'Frequência insuficiente');
    expect(label('I'), 'Frequência insuficiente');
    expect(label('PARCIAL'), 'Frequência parcial');
  });

  test('a grade without a final status keeps the grade only', () {
    final snapshot = StudyPlanSnapshot.fromDocument(
      studyPlanDocument(
        plans: [
          studyPlanJson(
            semesters: [
              {
                'term': '2026-2',
                'workload': {'min': 60, 'max': null},
                'globalGrade': null,
                'activities': [
                  studyPlanActivityJson(
                    grade: '70,0',
                    attendance: 'Parcial',
                    status: 'EM CURSO',
                  ),
                ],
              },
            ],
          ),
        ],
      ),
    );
    final result = snapshot.resultFor(code: 'DCC001', term: '2026-2')!;
    expect(result.grade, '70,0');
    expect(result.status, isNull);
    expect(result.statusLabel, isNull);
    expect(result.attendanceLabel, 'Frequência parcial');
    expect(
      SigaCourseResult(capturedAt: DateTime.utc(2026)).attendanceLabel,
      isNull,
    );
  });

  test('fixture JSON is what the backend writes', () {
    final json = jsonDecode(studyPlanDocument()['planJson']! as String);
    expect((json as Map)['source'], 'siga');
  });
}

final class _Reader implements StudyPlanDocumentReader {
  _Reader({this.server, this.cache});

  final Object? server;
  final StudyPlanDocument? cache;
  final calls = <bool>[];

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async {
    calls.add(cacheOnly);
    if (cacheOnly) return cache;
    final value = server;
    if (value is Error) throw value;
    return value as StudyPlanDocument?;
  }
}
