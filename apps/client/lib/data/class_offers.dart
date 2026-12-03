import 'dart:convert';

/// Class offers read from the SIGA offer maps, the user's preferences for
/// them, and the clash rules. The backend writes the snapshot
/// (`users/{uid}/classOffers/current`); the app writes the preferences
/// (`users/{uid}/classOffers/preferences`).

const offerDays = ['mon', 'tue', 'wed', 'thu', 'fri', 'sat', 'sun'];

const offerDayLabels = {
  'mon': 'Seg',
  'tue': 'Ter',
  'wed': 'Qua',
  'thu': 'Qui',
  'fri': 'Sex',
  'sat': 'Sáb',
  'sun': 'Dom',
};

/// Most reports the backend reads for one user.
const maxFollowedReports = 8;

enum OfferReportKind { course, department }

enum OfferFollowRole { mine, interest }

enum OfferChangeKind { added, schedule, seats }

final _time = RegExp(r'^([01]\d|2[0-3]):[0-5]\d$');

/// A weekly time slot; [start] and [end] are `HH:MM`.
final class OfferMeeting {
  const OfferMeeting({
    required this.day,
    required this.start,
    required this.end,
  });

  factory OfferMeeting._parse(Object? raw) {
    final json = _map(raw);
    final day = _string(json['day']);
    final start = _string(json['start']);
    final end = _string(json['end']);
    if (!offerDays.contains(day) ||
        !_time.hasMatch(start) ||
        !_time.hasMatch(end)) {
      throw const FormatException('invalid meeting');
    }
    return OfferMeeting(day: day, start: start, end: end);
  }

  final String day;
  final String start;
  final String end;

  bool overlaps(OfferMeeting other) =>
      day == other.day &&
      start.compareTo(other.end) < 0 &&
      other.start.compareTo(end) < 0;

  String get label => '${offerDayLabels[day]} $start–$end';
}

final class ClassOffer {
  const ClassOffer({
    required this.code,
    required this.title,
    required this.turma,
    required this.type,
    required this.meetings,
    this.workload,
    this.seats,
    this.teachers = const [],
  });

  factory ClassOffer._parse(Object? raw) {
    final json = _map(raw);
    return ClassOffer(
      code: _string(json['code']),
      title: _string(json['title']),
      turma: _string(json['turma']),
      type: _string(json['type']),
      workload: _optionalInt(json['workload']),
      seats: _optionalInt(json['seats']),
      meetings: [
        for (final m in _list(json['meetings'])) OfferMeeting._parse(m),
      ],
      teachers: [for (final t in _list(json['teachers'])) _string(t)],
    );
  }

  final String code;
  final String title;
  final String turma;
  final String type;
  final int? workload;
  final int? seats;
  final List<OfferMeeting> meetings;
  final List<String> teachers;

  /// Identifies one turma across refreshes and between followed maps. The
  /// department map has no type column, so the type is not part of it.
  String get key => '$code|$turma';

  /// The same turma listed twice in one map (a second type of class): every
  /// time slot counts for clashes.
  ClassOffer merge(ClassOffer other) => fillFrom(other).withMeetings([
    ...meetings,
    for (final meeting in other.meetings)
      if (!meetings.any((m) => m.label == meeting.label)) meeting,
  ]);

  /// Completes what this reading lacks from [other], keeping this schedule.
  ClassOffer fillFrom(ClassOffer other) => ClassOffer(
    code: code,
    title: title,
    turma: turma,
    type: type.isEmpty ? other.type : type,
    workload: workload ?? other.workload,
    seats: seats ?? other.seats,
    meetings: meetings,
    teachers: {...teachers, ...other.teachers}.toList(),
  );

  ClassOffer withMeetings(List<OfferMeeting> meetings) => ClassOffer(
    code: code,
    title: title,
    turma: turma,
    type: type,
    workload: workload,
    seats: seats,
    meetings: meetings,
    teachers: teachers,
  );

  String get schedule => meetings.isEmpty
      ? 'Sem horário definido'
      : meetings.map((m) => m.label).join(', ');
}

final class OfferReport {
  const OfferReport({
    required this.key,
    required this.name,
    required this.offers,
    this.checkedAt,
    this.failed = false,
  });

  factory OfferReport._parse(Object? raw, String term) {
    final json = _map(raw);
    // A reading from an earlier semester waits for its next refresh.
    final offers = json['term'] == term ? json['offers'] : null;
    return OfferReport(
      key: _string(json['key']),
      name: _string(json['name']),
      checkedAt: _optionalDate(json['checkedAt']),
      failed: json['error'] != null,
      offers: offers == null
          ? null
          : [for (final offer in _list(offers)) ClassOffer._parse(offer)],
    );
  }

  /// `course:10008` or `department:1008`.
  final String key;
  final String name;

  /// Null until the report has been read successfully once.
  final List<ClassOffer>? offers;
  final DateTime? checkedAt;

  /// The last attempt failed; [offers] still holds the previous reading.
  final bool failed;
}

final class OfferChange {
  const OfferChange({
    required this.id,
    required this.at,
    required this.report,
    required this.kind,
    required this.code,
    required this.title,
    required this.turma,
    required this.meetings,
    this.seats,
  });

  static OfferChange? _parse(Object? raw) {
    final json = _map(raw);
    final kind = switch (json['kind']) {
      'new' => OfferChangeKind.added,
      'schedule' => OfferChangeKind.schedule,
      'seats' => OfferChangeKind.seats,
      _ => null,
    };
    if (kind == null) return null;
    return OfferChange(
      id: _string(json['id']),
      at: _date(json['at']),
      report: _string(json['report']),
      kind: kind,
      code: _string(json['code']),
      title: _string(json['title']),
      turma: _string(json['turma']),
      seats: _optionalInt(json['seats']),
      meetings: [
        for (final m in _list(json['meetings'])) OfferMeeting._parse(m),
      ],
    );
  }

  final String id;
  final DateTime at;
  final String report;
  final OfferChangeKind kind;
  final String code;
  final String title;
  final String turma;
  final int? seats;
  final List<OfferMeeting> meetings;

  String get summary {
    final times = meetings.isEmpty
        ? 'sem horário definido'
        : meetings.map((m) => m.label).join(', ');
    return switch (kind) {
      OfferChangeKind.added => 'Turma nova: $times',
      OfferChangeKind.schedule => 'Horário mudou: $times',
      OfferChangeKind.seats => 'Vagas mudaram: ${seats ?? 'não informado'}',
    };
  }
}

final class OfferCatalogEntry {
  const OfferCatalogEntry({
    required this.kind,
    required this.code,
    required this.name,
  });

  final OfferReportKind kind;
  final String code;
  final String name;

  String get key => '${kind.name}:$code';
}

final class ClassOffersSnapshot {
  const ClassOffersSnapshot({
    required this.term,
    required this.catalog,
    required this.reports,
    required this.changes,
  });

  /// Parses the stored `snapshotJson`; unknown versions are rejected.
  factory ClassOffersSnapshot.fromJson(String raw) {
    final json = _map(jsonDecode(raw));
    if (json['schemaVersion'] != 1) {
      throw const FormatException('unknown class offers version');
    }
    final catalog = _map(json['catalog']);
    return ClassOffersSnapshot(
      term: _string(json['term']),
      catalog: [
        for (final entry in _list(catalog['courses']))
          _entry(OfferReportKind.course, entry),
        for (final entry in _list(catalog['departments']))
          _entry(OfferReportKind.department, entry),
      ],
      reports: [
        for (final r in _list(json['reports']))
          OfferReport._parse(r, _string(json['term'])),
      ],
      changes: [for (final c in _list(json['changes'])) ?OfferChange._parse(c)],
    );
  }

  /// `2027/1`: the newest semester SIGA offers maps for.
  final String term;
  final List<OfferCatalogEntry> catalog;
  final List<OfferReport> reports;

  /// Newest first.
  final List<OfferChange> changes;

  /// Every offered turma once, even when two followed maps list it.
  /// One offer per turma. A map that failed to refresh may be outdated, so it
  /// only completes what the current maps list.
  Map<String, ClassOffer> get offersByKey {
    final offers = <String, ClassOffer>{};
    for (final outdated in [false, true]) {
      for (final report in reports.where((r) => r.failed == outdated)) {
        final own = <String, ClassOffer>{};
        for (final offer in report.offers ?? const <ClassOffer>[]) {
          own[offer.key] = own[offer.key]?.merge(offer) ?? offer;
        }
        for (final MapEntry(:key, :value) in own.entries) {
          offers[key] = switch (offers[key]) {
            null => value,
            final listed when outdated => listed.fillFrom(value),
            final listed => listed.merge(value),
          };
        }
      }
    }
    return offers;
  }

  static OfferCatalogEntry _entry(OfferReportKind kind, Object? raw) {
    final json = _map(raw);
    return OfferCatalogEntry(
      kind: kind,
      code: _string(json['code']),
      name: _string(json['name']),
    );
  }
}

final class OfferFollow {
  const OfferFollow({
    required this.kind,
    required this.code,
    required this.name,
    this.role = OfferFollowRole.interest,
  });

  final OfferReportKind kind;
  final String code;
  final String name;
  final OfferFollowRole role;

  String get key => '${kind.name}:$code';

  OfferFollow withRole(OfferFollowRole value) =>
      OfferFollow(kind: kind, code: code, name: name, role: value);
}

/// A time the user does not want classes in.
final class AvoidWindow {
  const AvoidWindow({
    required this.days,
    required this.start,
    required this.end,
  });

  final Set<String> days;
  final String start;
  final String end;

  bool covers(OfferMeeting meeting) =>
      days.contains(meeting.day) &&
      meeting.start.compareTo(end) < 0 &&
      start.compareTo(meeting.end) < 0;

  String get label {
    final ordered = offerDays.where(days.contains);
    return '${ordered.map((d) => offerDayLabels[d]).join(', ')} $start–$end';
  }
}

final class OfferPreferences {
  const OfferPreferences({
    this.follows = const [],
    this.alerts = const {OfferChangeKind.added, OfferChangeKind.schedule},
    this.notifications = true,
    this.avoid = const [],
    this.choices = const {},
    this.seenAt,
  });

  factory OfferPreferences.fromJson(String raw) {
    final json = _map(jsonDecode(raw));
    if (json['schemaVersion'] != 1) {
      throw const FormatException('unknown offer preferences version');
    }
    return OfferPreferences(
      follows: [
        for (final item in _list(json['follows']).map(_map))
          OfferFollow(
            kind: OfferReportKind.values.byName(_string(item['kind'])),
            code: _string(item['code']),
            name: _string(item['name']),
            role: item['role'] == OfferFollowRole.mine.name
                ? OfferFollowRole.mine
                : OfferFollowRole.interest,
          ),
      ],
      alerts: {
        for (final name in _list(json['alerts']))
          ...OfferChangeKind.values.where((kind) => kind.name == name),
      },
      notifications: json['notifications'] != false,
      avoid: [
        for (final item in _list(json['avoid']).map(_map))
          AvoidWindow(
            days: {for (final day in _list(item['days'])) _string(day)},
            start: _string(item['start']),
            end: _string(item['end']),
          ),
      ],
      choices: {for (final choice in _list(json['choices'])) _string(choice)},
      seenAt: _optionalDate(json['seenAt']),
    );
  }

  final List<OfferFollow> follows;

  /// Which kinds of change the user wants to hear about.
  final Set<OfferChangeKind> alerts;

  /// Device notifications for those changes.
  final bool notifications;
  final List<AvoidWindow> avoid;

  /// [ClassOffer.key] of the turmas the user is considering.
  final Set<String> choices;

  /// Changes up to this instant were marked as seen.
  final DateTime? seenAt;

  String toJson() => jsonEncode({
    'schemaVersion': 1,
    'follows': [
      for (final follow in follows)
        {
          'kind': follow.kind.name,
          'code': follow.code,
          'name': follow.name,
          'role': follow.role.name,
        },
    ],
    'alerts': [for (final kind in alerts) kind.name],
    'notifications': notifications,
    'avoid': [
      for (final window in avoid)
        {
          'days': window.days.toList(),
          'start': window.start,
          'end': window.end,
        },
    ],
    'choices': choices.toList(),
    if (seenAt case final value?) 'seenAt': value.toUtc().toIso8601String(),
  });

  OfferPreferences copyWith({
    List<OfferFollow>? follows,
    Set<OfferChangeKind>? alerts,
    bool? notifications,
    List<AvoidWindow>? avoid,
    Set<String>? choices,
    DateTime? seenAt,
  }) => OfferPreferences(
    follows: follows ?? this.follows,
    alerts: alerts ?? this.alerts,
    notifications: notifications ?? this.notifications,
    avoid: avoid ?? this.avoid,
    choices: choices ?? this.choices,
    seenAt: seenAt ?? this.seenAt,
  );

  /// Whether the periodic check has anything to do.
  bool get wantsNotifications => notifications && follows.isNotEmpty;

  /// Changes of the wanted kinds, from followed maps, not yet marked as seen.
  List<OfferChange> unseen(ClassOffersSnapshot snapshot) {
    final followed = {for (final follow in follows) follow.key};
    return [
      for (final change in snapshot.changes)
        if (alerts.contains(change.kind) &&
            followed.contains(change.report) &&
            (seenAt == null || change.at.isAfter(seenAt!)))
          change,
    ];
  }

  /// Why [offer] would clash: other chosen turmas of different activities
  /// that overlap it, and times to avoid that it falls in.
  List<String> clashes(ClassOffer offer, Map<String, ClassOffer> offers) => [
    for (final key in choices)
      if (offers[key] case final other?
          when other.code != offer.code &&
              offer.meetings.any((a) => other.meetings.any(a.overlaps)))
        'Choque com ${other.code} ${other.turma}',
    for (final window in avoid)
      if (offer.meetings.any(window.covers))
        'Em horário a evitar (${window.label})',
  ];
}

/// Case- and accent-insensitive search text.
String normalizeOfferSearch(String value) {
  const accents = 'áàâãäéèêëíìîïóòôõöúùûüç';
  const plain = 'aaaaaeeeeiiiiooooouuuuc';
  return value.trim().toLowerCase().split('').map((character) {
    final index = accents.indexOf(character);
    return index < 0 ? character : plain[index];
  }).join();
}

Map<String, Object?> _map(Object? value) {
  if (value is Map<String, Object?>) return value;
  throw const FormatException('expected an object');
}

List<Object?> _list(Object? value) {
  if (value is List<Object?>) return value;
  throw const FormatException('expected a list');
}

String _string(Object? value) {
  if (value is String) return value;
  throw const FormatException('expected a string');
}

int? _optionalInt(Object? value) {
  if (value == null || value is int) return value as int?;
  throw const FormatException('expected an integer');
}

DateTime _date(Object? value) => DateTime.parse(_string(value)).toUtc();

DateTime? _optionalDate(Object? value) => value == null ? null : _date(value);
