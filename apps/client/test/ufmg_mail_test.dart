import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:timezone/data/latest.dart' as tz_data;

import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/data/ufmg_mail.dart';
import 'package:frequencia_ufmg/features/notifications/ufmg_mail_page.dart';

const _idA = '0123456789ABCDEF0123456789ABCDEF';
const _idB = 'FEDCBA9876543210FEDCBA9876543210';

void main() {
  setUpAll(tz_data.initializeTimeZones);
  _transportTests();
  _readerTests();
  _pageTests();
}

void _transportTests() {
  PythonBackendTransport transport(
    List<Object> answers,
    List<http.Request> seen,
  ) => PythonBackendTransport(
    endpoint: Uri.parse('https://backend.example'),
    tokens: _Tokens(),
    client: MockClient((request) async {
      seen.add(request);
      final answer = answers.removeAt(0);
      return answer is http.Response
          ? answer
          : http.Response.bytes(
              utf8.encode(jsonEncode(answer)),
              200,
              headers: {"content-type": "application/json; charset=utf-8"},
            );
    }),
  );

  Map<String, Object?> message({String id = _idA, Object? receivedAt}) => {
    'id': id,
    'sender': 'DRCA',
    'subject': 'Matrícula',
    'received_at': receivedAt,
    'unread': true,
  };

  test('reads the inbox and validates the answer', () async {
    final seen = <http.Request>[];
    final backend = transport([
      {
        'messages': [
          message(receivedAt: '2026-12-07T13:00:00Z'),
          message(id: _idB),
        ],
        'unread_count': 4,
      },
      {'messages': [], 'unread_count': -1},
      {
        'messages': [message(id: 'not-an-id')],
        'unread_count': 0,
      },
      {'messages': List.filled(101, message()), 'unread_count': 0},
      'not a map',
    ], seen);

    final inbox = await backend.readUfmgMailInbox();
    expect(seen.single.url.path, '/v1/ufmg/mail');
    expect(seen.single.method, 'GET');
    expect(inbox.unreadCount, 4);
    expect(inbox.messages.first.receivedAt, DateTime.utc(2026, 12, 7, 13));
    expect(inbox.messages.first.subject, 'Matrícula');
    expect(inbox.messages.first.sender, 'DRCA');
    expect(inbox.messages.first.unread, isTrue);
    expect(inbox.messages.last.id, _idB);
    expect(inbox.messages.last.receivedAt, isNull);
    for (var i = 0; i < 4; i++) {
      await expectLater(
        backend.readUfmgMailInbox(),
        throwsA(isA<PythonBackendException>()),
      );
    }
  });

  test('reads one message by its id', () async {
    final seen = <http.Request>[];
    final backend = transport([
      {'text': 'Olá'},
      {'html': 'x'},
    ], seen);

    expect(await backend.readUfmgMailMessage(_idA), 'Olá');
    expect(seen.single.url.path, '/v1/ufmg/mail/messages/$_idA');
    await expectLater(
      backend.readUfmgMailMessage(_idA),
      throwsA(isA<PythonBackendException>()),
    );
    await expectLater(
      backend.readUfmgMailMessage('../secret'),
      throwsA(isA<PythonBackendException>()),
    );
    expect(seen, hasLength(2));
  });
}

void _readerTests() {
  const inbox = PythonUfmgMailInbox(
    messages: [
      PythonUfmgMailMessage(
        id: _idA,
        sender: 'DRCA',
        subject: 'Matrícula',
        receivedAt: null,
        unread: true,
      ),
    ],
    unreadCount: 3,
  );
  const expired = PythonBackendException(
    PythonBackendError.ufmgReauthenticationRequired,
  );

  test('maps the inbox', () async {
    final result = await BackendUfmgMailReader(_Gateway([inbox])).readInbox();
    final mailbox = (result as UfmgMailLoaded).mailbox;
    expect(mailbox.unreadCount, 3);
    expect(mailbox.messages.single.id, _idA);
    expect(mailbox.messages.single.sender, 'DRCA');
    expect(mailbox.messages.single.subject, 'Matrícula');
    expect(mailbox.messages.single.receivedAt, isNull);
    expect(mailbox.messages.single.unread, isTrue);
  });

  test('an expired session is renewed once with the saved password', () async {
    var renewals = 0;
    final gateway = _Gateway([expired, inbox]);
    final result = await BackendUfmgMailReader(
      gateway,
      reconnect: () async {
        renewals++;
        return true;
      },
    ).readInbox();
    expect(result, isA<UfmgMailLoaded>());
    expect(renewals, 1);
  });

  test('without a renewal the account must be connected', () async {
    for (final reconnect in <Future<bool> Function()?>[
      null,
      () async => false,
    ]) {
      final result = await BackendUfmgMailReader(
        _Gateway([expired]),
        reconnect: reconnect,
      ).readInbox();
      expect((result as UfmgMailFailed).problem, UfmgMailProblem.notConnected);
    }
  });

  test('other failures are unavailable and never renew', () async {
    var renewals = 0;
    for (final failure in <Object>[
      const PythonBackendException(PythonBackendError.unavailable),
      StateError('offline'),
    ]) {
      final result = await BackendUfmgMailReader(
        _Gateway([failure]),
        reconnect: () async {
          renewals++;
          return true;
        },
      ).readInbox();
      expect((result as UfmgMailFailed).problem, UfmgMailProblem.unavailable);
    }
    expect(renewals, 0);
  });

  test('a body read renews an expired session once', () async {
    var renewals = 0;
    final gateway = _Gateway([], bodies: {_idA: 'Texto'})
      ..bodyFailures.add(expired);
    final reader = BackendUfmgMailReader(
      gateway,
      reconnect: () async {
        renewals++;
        return true;
      },
    );
    expect(await reader.readBody(_idA), 'Texto');
    expect(renewals, 1);
  });

  test('reads a body or reports null', () async {
    final gateway = _Gateway([], bodies: {_idA: 'Texto'});
    final reader = BackendUfmgMailReader(gateway);
    expect(await reader.readBody(_idA), 'Texto');
    expect(await reader.readBody(_idB), isNull);
  });
}

void _pageTests() {
  final messages = [
    UfmgMailMessage(
      id: _idA,
      sender: 'DRCA',
      subject: 'Matrícula',
      receivedAt: DateTime.utc(2026, 12, 7, 13),
      unread: true,
    ),
    const UfmgMailMessage(
      id: _idB,
      sender: '',
      subject: '',
      receivedAt: null,
      unread: false,
    ),
  ];

  Widget app(UfmgMailReader reader) =>
      MaterialApp(home: UfmgMailPage(reader: reader));

  testWidgets('lists the inbox and opens a message', (tester) async {
    final reader = _FakeReader(
      inbox: UfmgMailLoaded(UfmgMailbox(messages: messages, unreadCount: 1)),
      bodies: {_idA: 'Texto do e-mail'},
    );
    await tester.pumpWidget(app(reader));
    await tester.pumpAndSettle();

    expect(find.text('Matrícula'), findsOneWidget);
    expect(find.text('(sem assunto)'), findsOneWidget);
    expect(find.textContaining('DRCA · '), findsOneWidget);
    expect(find.byIcon(Icons.mark_email_unread_outlined), findsOneWidget);

    await tester.tap(find.byKey(Key('ufmg-mail-$_idA')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-mail-body')), findsOneWidget);
    expect(find.text('Texto do e-mail'), findsOneWidget);
    expect(reader.bodyReads, [_idA]);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const Key('ufmg-mail-list')),
      const Offset(0, 400),
    );
    await tester.pumpAndSettle();
    expect(reader.inboxReads, 2);
  });

  testWidgets('a message that fails to load can be retried', (tester) async {
    final reader = _FakeReader(
      inbox: UfmgMailLoaded(UfmgMailbox(messages: messages, unreadCount: 1)),
    );
    await tester.pumpWidget(app(reader));
    await tester.pumpAndSettle();
    final gate = reader.bodyGate = Completer<void>();
    await tester.tap(find.byKey(Key('ufmg-mail-$_idB')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-mail-body-failed')), findsOneWidget);

    reader.bodies[_idB] = 'Agora foi';
    await tester.tap(find.text('Tentar novamente'));
    await tester.pumpAndSettle();
    expect(find.text('Agora foi'), findsOneWidget);
  });

  testWidgets('an empty inbox says so', (tester) async {
    await tester.pumpWidget(
      app(
        _FakeReader(
          inbox: const UfmgMailLoaded(
            UfmgMailbox(messages: [], unreadCount: 0),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-mail-empty')), findsOneWidget);
  });

  testWidgets('explains each problem; only outages offer a retry', (
    tester,
  ) async {
    for (final problem in UfmgMailProblem.values) {
      final reader = _FakeReader(inbox: UfmgMailFailed(problem));
      await tester.pumpWidget(app(reader));
      await tester.pumpAndSettle();
      expect(find.byKey(Key('ufmg-mail-${problem.name}')), findsOneWidget);
      expect(find.text(ufmgMailProblemText(problem)), findsOneWidget);
      final retry = find.text('Tentar novamente');
      if (problem == UfmgMailProblem.unavailable) {
        reader.inbox = const UfmgMailLoaded(
          UfmgMailbox(messages: [], unreadCount: 0),
        );
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('ufmg-mail-empty')), findsOneWidget);
      } else {
        expect(retry, findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a reader that throws is shown as unavailable', (tester) async {
    final reader = _FakeReader(throwInbox: true);
    await tester.pumpWidget(app(reader));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-mail-unavailable')), findsOneWidget);
    reader
      ..throwInbox = false
      ..inbox = const UfmgMailLoaded(UfmgMailbox(messages: [], unreadCount: 0));
    await tester.tap(find.text('Tentar novamente'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('ufmg-mail-empty')), findsOneWidget);
  });
}

final class _Tokens implements PythonBackendTokens {
  @override
  Future<String> firebaseIdToken({required bool forceRefresh}) async => 'id';

  @override
  Future<String> appCheckToken({required bool limitedUse}) async => 'check';
}

final class _Gateway implements BackendUfmgMailGateway {
  _Gateway(this._answers, {this.bodies = const {}});

  final List<Object> _answers;
  final Map<String, String> bodies;
  final bodyFailures = <Object>[];

  @override
  Future<PythonUfmgMailInbox> readUfmgMailInbox() async {
    final answer = _answers.removeAt(0);
    if (answer is PythonUfmgMailInbox) return answer;
    throw answer;
  }

  @override
  Future<String> readUfmgMailMessage(String id) async {
    if (bodyFailures.isNotEmpty) throw bodyFailures.removeAt(0);
    return bodies[id] ??
        (throw const PythonBackendException(PythonBackendError.unavailable));
  }
}

final class _FakeReader implements UfmgMailReader {
  _FakeReader({
    this.inbox,
    Map<String, String>? bodies,
    this.throwInbox = false,
  }) : bodies = bodies ?? {};

  UfmgMailResult? inbox;
  final Map<String, String> bodies;
  bool throwInbox;
  int inboxReads = 0;
  final bodyReads = <String>[];
  Completer<void>? bodyGate;

  @override
  Future<UfmgMailResult> readInbox() async {
    inboxReads++;
    if (throwInbox) throw StateError('boom');
    return inbox!;
  }

  @override
  Future<String?> readBody(String uid) async {
    bodyReads.add(uid);
    final gate = bodyGate;
    bodyGate = null;
    await gate?.future;
    return bodies[uid];
  }
}
