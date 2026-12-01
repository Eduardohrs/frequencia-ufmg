import 'dart:convert';

/// Invented values shaped like the backend snapshot (no real student data).
Map<String, Object?> studyPlanActivityJson({
  String code = 'DCC001',
  String? grade = '85,0',
  String? attendance = 'S',
  String? status = 'Aprovado',
  int? period = 1,
  List<String> prerequisites = const ['DCC000 - INTRODUCAO'],
  String? subject,
  String? notes,
  String? additional,
  Map<String, Object?> workload = const {'min': 60, 'max': null},
}) => {
  'code': code,
  'title': 'ALGORITMOS I',
  'subject': subject,
  'referencePeriod': period,
  'prerequisites': prerequisites,
  'additionalPrerequisite': additional,
  'group': 'Obrigatórias / Núcleo Específico',
  'workload': workload,
  'grade': grade,
  'attendance': attendance,
  'status': status,
  'notes': notes,
};

Map<String, Object?> studyPlanJson({
  String kind = 'vigente',
  String? createdAt,
  List<Map<String, Object?>>? semesters,
  List<Map<String, Object?>>? warnings,
}) => {
  'kind': kind,
  'createdAt': createdAt,
  'semesters':
      semesters ??
      [
        {
          'term': '2025-1',
          'workload': {'min': 360, 'max': null},
          'globalGrade': '80,50',
          'activities': [studyPlanActivityJson()],
        },
        {
          'term': '2026-2',
          'workload': {'min': 360, 'max': 420},
          'globalGrade': null,
          'activities': [
            studyPlanActivityJson(
              code: 'DCC002',
              grade: null,
              attendance: null,
              status: 'Não cursada',
              period: null,
              prerequisites: const [],
            ),
          ],
        },
      ],
  'warnings':
      warnings ??
      [
        {
          'term': '2026-2',
          'description': 'Pré-requisito não cumprido',
          'detectedAt': '01/12/2026 10:00',
        },
      ],
};

Map<String, Object?> studyPlanDocument({
  Map<String, Object?> json = const {},
  List<Map<String, Object?>>? plans,
  Map<String, Object?>? enrollment,
}) => {
  'schemaVersion': 1,
  'capturedAt': DateTime.utc(2026, 12, 1, 15),
  'planJson': jsonEncode({
    'schemaVersion': 1,
    'source': 'siga',
    'capturedAt': '2026-12-01T15:00:00Z',
    'enrollment':
        enrollment ??
        {
          'term': '2026-2',
          'courses': [
            {'code': 'DCC001', 'name': 'Algoritmos', 'workload': 60},
          ],
        },
    'plans':
        plans ??
        [
          studyPlanJson(),
          studyPlanJson(
            kind: 'simulado',
            createdAt: '25/11/26 14:23',
            warnings: const [],
          ),
        ],
    ...json,
  }),
};
