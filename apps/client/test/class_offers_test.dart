import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/class_offers.dart';
import 'package:frequencia_ufmg/data/class_offers_source.dart';
import 'package:frequencia_ufmg/data/study_plan.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'helpers/class_offers_fixture.dart';
import 'helpers/study_plan_fixture.dart';

const _reauth = PythonBackendException(
  PythonBackendError.ufmgReauthenticationRequired,
);

void main() {
  test('parses the snapshot and merges a turma listed by two maps', () {
    final snapshot = ClassOffersSnapshot.fromJson(
      snapshotJson(
        reports: [
          reportJson(offers: [offerJson(seats: null)]),
          reportJson(
            key: 'department:1008',
            offers: [
              offerJson(
                type: '',
                meetings: [
                  ['mon', '19:00', '20:40'],
                  ['wed', '07:30', '09:10'],
                ],
                teachers: ['FULANA'],
              ),
            ],
          ),
          reportJson(key: 'course:02001', read: false, error: 'timeout'),
          reportJson(key: 'course:09000', term: '2026/2'),
        ],
        changes: [
          changeJson(),
          changeJson(id: 'c2', kind: 'schedule', meetings: const []),
          changeJson(id: 'c3', kind: 'seats', seats: null),
          changeJson(id: 'c4', kind: 'later-kind'),
        ],
      ),
    );

    final offer = snapshot.offersByKey['DCC002|TA']!;
    expect(offer.type, 'Teó.');
    expect(offer.seats, 40);
    expect(offer.workload, 60);
    expect(offer.teachers, ['FULANA']);
    expect(offer.schedule, 'Seg 19:00–20:40, Qua 07:30–09:10');
    expect(snapshot.reports[2].offers, isNull);
    expect(snapshot.reports[2].failed, isTrue);
    // A reading from an earlier semester is not shown as current.
    expect(snapshot.reports[3].offers, isNull);
    expect(snapshot.catalog.map((e) => e.key), [
      'course:10008',
      'course:02001',
      'department:1008',
    ]);
    expect(snapshot.changes.map((c) => c.summary), [
      'Turma nova: Seg 19:00–20:40',
      'Horário mudou: sem horário definido',
      'Vagas mudaram: não informado',
    ]);
    expect(
      ClassOffer(
        code: 'A',
        title: 't',
        turma: 'x',
        type: '',
        meetings: const [],
      ).schedule,
      'Sem horário definido',
    );
  });

  test('ignores the schedule of a map that failed to refresh', () {
    final stale = {
      ...reportJson(
        key: 'department:1008',
        offers: [
          offerJson(
            teachers: ['FULANA'],
            meetings: [
              ['mon', '19:00', '20:40'],
            ],
          ),
        ],
      ),
      'error': 'timeout',
    };
    final fresh = reportJson(
      offers: [
        offerJson(
          meetings: [
            ['tue', '19:00', '20:40'],
          ],
        ),
        offerJson(
          type: 'Prát.',
          meetings: [
            ['thu', '19:00', '20:40'],
          ],
        ),
      ],
    );

    final offer = ClassOffersSnapshot.fromJson(
      snapshotJson(reports: [stale, fresh]),
    ).offersByKey.values.single;

    expect(offer.schedule, 'Ter 19:00–20:40, Qui 19:00–20:40');
    expect(offer.teachers, ['FULANA']);
  });

  test('rejects unknown or malformed documents', () {
    for (final raw in [
      '[]',
      jsonEncode({'schemaVersion': 2}),
      snapshotJson(
        reports: [
          reportJson(
            offers: [
              offerJson(
                meetings: [
                  ['someday', '19:00', '20:40'],
                ],
              ),
            ],
          ),
        ],
      ),
      snapshotJson(
        reports: [
          reportJson(
            offers: [
              {...offerJson(), 'seats': 'x'},
            ],
          ),
        ],
      ),
      snapshotJson(
        reports: [
          {...reportJson(), 'name': 1},
        ],
      ),
      snapshotJson(
        reports: [
          {...reportJson(), 'offers': 'x'},
        ],
      ),
    ]) {
      expect(() => ClassOffersSnapshot.fromJson(raw), throwsFormatException);
    }
    expect(
      () => OfferPreferences.fromJson(jsonEncode({'schemaVersion': 9})),
      throwsFormatException,
    );
  });

  test('keeps preferences and filters the changes the user wants', () {
    final preferences = OfferPreferences.fromJson(
      preferencesJson(
        follows: [
          {'kind': 'department', 'code': '1008', 'name': 'D', 'role': 'x'},
          {'kind': 'course', 'code': '10008', 'name': 'E', 'role': 'mine'},
        ],
        alerts: ['added', 'unknown'],
        avoid: [
          {
            'days': ['wed', 'mon'],
            'start': '07:00',
            'end': '17:00',
          },
        ],
        choices: ['DCC002|TA'],
      ),
    );
    final seen = preferences.copyWith(seenAt: DateTime.utc(2026, 12, 3, 10));
    final restored = OfferPreferences.fromJson(seen.toJson());
    final snapshot = ClassOffersSnapshot.fromJson(
      snapshotJson(
        changes: [
          changeJson(id: 'later', at: '2026-12-04T10:00:00Z'),
          changeJson(),
          changeJson(id: 'kind', kind: 'seats', at: '2026-12-04T10:00:00Z'),
          changeJson(
            id: 'other',
            report: 'course:02001',
            at: '2026-12-04T10:00:00Z',
          ),
        ],
      ),
    );

    expect(restored.follows.map((f) => f.role), [
      OfferFollowRole.interest,
      OfferFollowRole.mine,
    ]);
    expect(restored.alerts, {OfferChangeKind.added});
    expect(restored.notifications, isTrue);
    expect(restored.avoid.single.label, 'Seg, Qua 07:00–17:00');
    expect(restored.choices, {'DCC002|TA'});
    expect(preferences.unseen(snapshot).map((c) => c.id), ['later', 'c1']);
    expect(restored.unseen(snapshot).map((c) => c.id), ['later']);
  });

  test('flags overlapping chosen turmas and times to avoid', () {
    OfferMeeting at(String start, String end) =>
        OfferMeeting(day: 'mon', start: start, end: end);
    ClassOffer offer(String code, OfferMeeting meeting, [String turma = 'T']) =>
        ClassOffer(
          code: code,
          title: code,
          turma: turma,
          type: '',
          meetings: [meeting],
        );
    final chosen = offer('AAA100', at('19:00', '20:40'));
    final sameActivity = offer('BBB200', at('19:00', '20:40'), 'U');
    final candidate = offer('BBB200', at('20:00', '21:40'));
    final preferences = OfferPreferences(
      choices: {chosen.key, sameActivity.key, 'GONE|T'},
      avoid: const [
        AvoidWindow(days: {'mon'}, start: '21:00', end: '23:00'),
      ],
    );
    final offers = {chosen.key: chosen, sameActivity.key: sameActivity};

    expect(preferences.clashes(candidate, offers), [
      'Choque com AAA100 T',
      'Em horário a evitar (Seg 21:00–23:00)',
    ]);
    expect(
      preferences.clashes(offer('CCC300', at('20:40', '21:00')), offers),
      isEmpty,
    );
  });

  test('searches without case or accents', () {
    expect(normalizeOfferSearch(' Computação '), 'computacao');
  });

  group('source', () {
    ClassOffersSource source(
      FakeOffersGateway gateway, {
      FakeOfferDocuments? documents,
      Future<bool> Function()? reconnect,
      StudyPlanSource? studyPlan,
    }) => ClassOffersSource(
      documents: documents ?? FakeOfferDocuments(),
      gateway: gateway,
      logger: SilentLogger(),
      reconnect: reconnect,
      studyPlan: studyPlan,
    );

    test('loads defaults and saves preferences', () async {
      final documents = FakeOfferDocuments();
      final offers = source(FakeOffersGateway(), documents: documents);

      final empty = await offers.load();
      expect(empty.snapshot, isNull);
      expect(empty.preferences.follows, isEmpty);

      await offers.save(empty.preferences.copyWith(notifications: false));
      documents.snapshot = snapshotJson();
      final loaded = await offers.load();
      expect(loaded.preferences.notifications, isFalse);
      expect(loaded.snapshot!.term, '2027/1');
    });

    test('calls again while reports are pending', () async {
      final gateway = FakeOffersGateway([2, 1, 0]);

      expect(
        await source(gateway).refresh(force: true),
        OffersRefreshOutcome.updated,
      );
      expect(gateway.forced, [true, true, true]);
    });

    test('reads every followed report even one per call', () async {
      final gateway = FakeOffersGateway([_reauth, 7, 6, 5, 4, 3, 2, 1, 0]);

      await source(gateway, reconnect: () async => true).refresh();

      expect(gateway.answers, isEmpty);
    });

    test('logs in again once with the saved password', () async {
      var logins = 0;
      Future<bool> reconnect() async {
        logins += 1;
        return true;
      }

      expect(
        await source(
          FakeOffersGateway([_reauth, 0]),
          reconnect: reconnect,
        ).refresh(),
        OffersRefreshOutcome.updated,
      );
      expect(
        await source(
          FakeOffersGateway([_reauth, _reauth]),
          reconnect: reconnect,
        ).refresh(),
        OffersRefreshOutcome.needsUfmgLogin,
      );
      expect(logins, 2);
      expect(
        await source(FakeOffersGateway([_reauth])).refresh(),
        OffersRefreshOutcome.needsUfmgLogin,
      );
      expect(
        await source(
          FakeOffersGateway([_reauth]),
          reconnect: () async => false,
        ).refresh(),
        OffersRefreshOutcome.needsUfmgLogin,
      );
    });

    test('reports other failures', () async {
      for (final failure in <Object>[
        const PythonBackendException(PythonBackendError.unavailable),
        StateError('x'),
      ]) {
        expect(
          await source(FakeOffersGateway([failure])).refresh(),
          OffersRefreshOutcome.failed,
        );
      }
    });

    test('reads the activities planned for the offered term', () async {
      final plan = StudyPlanSource(
        _Reader(
          studyPlanDocument(
            plans: [
              studyPlanJson(
                semesters: [
                  {
                    'term': '2027-1',
                    'workload': {'min': 60, 'max': null},
                    'globalGrade': null,
                    'activities': [studyPlanActivityJson(code: 'DIG-DCC002')],
                  },
                ],
              ),
            ],
          ),
        ),
      );
      final offers = source(FakeOffersGateway(), studyPlan: plan);

      expect(await offers.plannedActivities('2027/1'), {
        'DCC002': 'ALGORITMOS I',
      });
      expect(await offers.plannedActivities('2027/2'), isEmpty);
      expect(
        await source(FakeOffersGateway()).plannedActivities('2027/1'),
        isEmpty,
      );
      expect(
        await source(
          FakeOffersGateway(),
          studyPlan: StudyPlanSource(_Reader(const {'schemaVersion': 9})),
        ).plannedActivities('2027/1'),
        isEmpty,
      );
    });
  });

  test('asks the backend to refresh and validates the answer', () async {
    final bodies = [
      jsonEncode({'status': 'refreshed', 'pending': 2}),
      jsonEncode({'status': 'other', 'pending': 0}),
      jsonEncode({'status': 'fresh', 'pending': -1}),
      'not json',
    ];
    final requests = <http.Request>[];
    final transport = PythonBackendTransport(
      endpoint: Uri.parse('https://backend.example'),
      tokens: _Tokens(),
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(bodies.removeAt(0), 200);
      }),
    );

    expect(await transport.refreshClassOffers(force: true), 2);
    expect(requests.single.url.path, '/v1/offers/refresh');
    expect(requests.single.body, '{"force":true}');
    for (var i = 0; i < 3; i++) {
      await expectLater(
        transport.refreshClassOffers(),
        throwsA(isA<PythonBackendException>()),
      );
    }
  });
}

final class _Reader implements StudyPlanDocumentReader {
  _Reader(this.data);

  final Map<String, Object?> data;

  @override
  Future<StudyPlanDocument?> read({required bool cacheOnly}) async =>
      StudyPlanDocument(data, fromCache: false);
}

final class _Tokens implements PythonBackendTokens {
  @override
  Future<String> firebaseIdToken({required bool forceRefresh}) async => 'id';

  @override
  Future<String> appCheckToken({required bool limitedUse}) async => 'check';
}
