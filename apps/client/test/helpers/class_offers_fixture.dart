import 'dart:convert';

import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/class_offers_source.dart';
import 'package:frequencia_ufmg/observability/app_logger.dart';

/// Invented offers shaped like the backend snapshot.
Map<String, Object?> offerJson({
  String code = 'DCC002',
  String turma = 'TA',
  String type = 'Teó.',
  int? seats = 40,
  List<List<String>> meetings = const [
    ['mon', '19:00', '20:40'],
  ],
  List<String> teachers = const [],
}) => {
  'code': code,
  'title': 'ALGORITMOS INVENTADOS',
  'turma': turma,
  'type': type,
  'workload': 60,
  'seats': seats,
  'meetings': [
    for (final m in meetings) {'day': m[0], 'start': m[1], 'end': m[2]},
  ],
  'teachers': teachers,
};

Map<String, Object?> changeJson({
  String id = 'c1',
  String kind = 'new',
  String report = 'course:10008',
  String at = '2026-12-03T10:00:00Z',
  int? seats = 40,
  List<List<String>> meetings = const [
    ['mon', '19:00', '20:40'],
  ],
}) => {
  'id': id,
  'at': at,
  'term': '2027/1',
  'report': report,
  'kind': kind,
  'code': 'DCC002',
  'title': 'ALGORITMOS INVENTADOS',
  'turma': 'TA',
  'seats': seats,
  'meetings': [
    for (final m in meetings) {'day': m[0], 'start': m[1], 'end': m[2]},
  ],
};

Map<String, Object?> reportJson({
  String key = 'course:10008',
  String name = 'ENGENHARIA INVENTADA',
  String term = '2027/1',
  List<Map<String, Object?>>? offers,
  String? error,
  bool read = true,
}) => {
  'key': key,
  'name': name,
  if (read) 'term': term,
  if (read) 'checkedAt': '2026-12-03T10:00:00Z',
  if (read) 'offers': offers ?? [offerJson()],
  'error': ?error,
};

String snapshotJson({
  List<Map<String, Object?>>? reports,
  List<Map<String, Object?>> changes = const [],
}) => jsonEncode({
  'schemaVersion': 1,
  'term': '2027/1',
  'catalog': {
    'terms': ['2027/1'],
    'courses': [
      {'code': '10008', 'name': 'ENGENHARIA INVENTADA'},
      {'code': '02001', 'name': 'COMPUTAÇÃO INVENTADA'},
    ],
    'departments': [
      {'code': '1008', 'name': 'DEPARTAMENTO INVENTADO'},
    ],
  },
  'reports': reports ?? [reportJson()],
  'changes': changes,
});

String preferencesJson({
  List<Map<String, Object?>>? follows,
  List<String> alerts = const ['added', 'schedule'],
  List<Map<String, Object?>> avoid = const [],
  List<String> choices = const [],
}) => jsonEncode({
  'schemaVersion': 1,
  'follows':
      follows ??
      [
        {
          'kind': 'course',
          'code': '10008',
          'name': 'ENGENHARIA INVENTADA',
          'role': 'mine',
        },
      ],
  'alerts': alerts,
  'notifications': true,
  'avoid': avoid,
  'choices': choices,
});

final class FakeOfferDocuments implements ClassOffersDocuments {
  FakeOfferDocuments({this.snapshot, this.preferences});

  String? snapshot;
  String? preferences;
  final written = <String>[];
  Object? readFailure;
  Object? writeFailure;
  Future<void>? writeGate;

  @override
  Future<String?> readSnapshotJson() async {
    if (readFailure case final failure?) throw failure;
    return snapshot;
  }

  @override
  Future<String?> readPreferencesJson() async => preferences;

  @override
  Future<void> writePreferencesJson(String json) async {
    final failure = writeFailure;
    await writeGate;
    if (failure != null) throw failure;
    written.add(json);
    preferences = json;
  }
}

/// Answers each call with the next value: a pending count or a failure.
final class FakeOffersGateway implements BackendClassOffersGateway {
  FakeOffersGateway([List<Object>? answers]) : answers = answers ?? [];

  final List<Object> answers;
  final forced = <bool>[];

  @override
  Future<int> refreshClassOffers({bool force = false}) async {
    forced.add(force);
    final answer = answers.isEmpty ? 0 : answers.removeAt(0);
    if (answer is int) return answer;
    if (answer is Future<int>) return answer;
    throw answer;
  }
}

final class SilentLogger implements AppLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}
