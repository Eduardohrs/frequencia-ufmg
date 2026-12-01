import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/moodle_inbox_snapshot.dart';
import 'package:frequencia_ufmg/features/notifications/moodle_inbox_page.dart';
import 'package:timezone/data/latest.dart' as tz_data;

import 'helpers/moodle_inbox_fixture.dart';

MoodleInboxSnapshot _snapshot([List<Map<String, Object?>>? conversations]) =>
    MoodleInboxSnapshot.fromFirestore(
      inboxDocument(conversations: conversations),
    );

Finder _semantics(String label) => find.byWidgetPredicate(
  (widget) => widget is Semantics && widget.properties.label == label,
);

void main() {
  setUpAll(tz_data.initializeTimeZones);

  Future<List<Uri>> open(
    WidgetTester tester,
    FakeMoodleInboxRepository repository, {
    Future<bool> Function(Uri uri)? launcher,
  }) async {
    final opened = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        home: MoodleInboxPage(
          repository: repository,
          openExternalUri:
              launcher ??
              (uri) async {
                opened.add(uri);
                return true;
              },
        ),
      ),
    );
    await tester.pumpAndSettle();
    return opened;
  }

  testWidgets('lists conversations newest first with unread and sender', (
    tester,
  ) async {
    final opened = await open(
      tester,
      FakeMoodleInboxRepository([
        _snapshot([
          ...[
            inboxConversation(
              id: 3,
              unread: 2,
              favourite: true,
              text: 'Prova remarcada para sexta',
            ),
            inboxConversation(
              id: 2,
              type: 'group',
              name: 'Grupo de estudos',
              fromMe: true,
              text: 'Combinado',
            ),
            inboxConversation(id: 4, name: null, withMessage: false),
            inboxConversation(id: 5, type: 'group', name: null),
          ],
        ]),
      ]),
    );

    expect(find.text('Mensagens do Moodle'), findsOneWidget);
    expect(find.text('Professora Ana'), findsOneWidget);
    expect(find.text('Prova remarcada para sexta'), findsOneWidget);
    expect(find.text('Você: Combinado'), findsOneWidget);
    expect(find.text('Usuário do Moodle'), findsOneWidget);
    expect(find.text('Sem mensagens'), findsOneWidget);
    expect(find.text('Grupo sem nome'), findsOneWidget);
    expect(find.byKey(const Key('moodle-inbox-unread')), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(_semantics('2 mensagens não lidas'), findsOneWidget);
    expect(find.byKey(const Key('moodle-inbox-favourite')), findsOneWidget);
    // 1789000003 s is 2026-09-09 21:26:43 in São Paulo (UTC-3).
    expect(find.text('09/09/2026 · 21:26'), findsNWidgets(3));
    expect(
      find.text('Moodle · atualizado em 21/09/2026 · 11:13'),
      findsOneWidget,
    );
    final top = tester.getTopLeft(find.byKey(const Key('moodle-inbox-3')));
    final next = tester.getTopLeft(find.byKey(const Key('moodle-inbox-2')));
    expect(top.dy, lessThan(next.dy));

    await tester.tap(find.byKey(const Key('moodle-inbox-open-3')));
    await tester.pumpAndSettle();
    expect(opened, [
      Uri.parse('https://virtual.ufmg.br/20262/message/index.php?convid=3'),
    ]);
  });

  testWidgets('a single unread message has a singular label', (tester) async {
    await open(
      tester,
      FakeMoodleInboxRepository([
        _snapshot([inboxConversation(unread: 1)]),
      ]),
    );
    expect(_semantics('1 mensagem não lida'), findsOneWidget);
  });

  testWidgets('a failed launch shows a message', (tester) async {
    for (final launcher in <Future<bool> Function(Uri)>[
      (_) async => false,
      (_) async => throw StateError('no browser'),
    ]) {
      await open(
        tester,
        FakeMoodleInboxRepository([
          _snapshot([inboxConversation()]),
        ]),
        launcher: launcher,
      );
      await tester.tap(find.byKey(const Key('moodle-inbox-open-1')));
      await tester.pump();
      expect(
        find.text('Não foi possível abrir a conversa no Moodle.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a launch finishing after leaving the page is ignored', (
    tester,
  ) async {
    final launch = Completer<bool>();
    await open(
      tester,
      FakeMoodleInboxRepository([
        _snapshot([inboxConversation()]),
      ]),
      launcher: (_) => launch.future,
    );
    await tester.tap(find.byKey(const Key('moodle-inbox-open-1')));
    await tester.pumpWidget(const SizedBox());
    launch.complete(false);
    await tester.pump();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('shows the empty and not-yet-synced states', (tester) async {
    await open(tester, FakeMoodleInboxRepository([_snapshot([])]));
    expect(find.text('Nenhuma conversa no Moodle'), findsOneWidget);
    expect(find.byKey(const Key('moodle-inbox-captured')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await open(tester, FakeMoodleInboxRepository([null]));
    expect(find.byKey(const Key('moodle-inbox-missing')), findsOneWidget);
    expect(find.textContaining('próxima sincronização'), findsOneWidget);
  });

  testWidgets('a failed read can be retried', (tester) async {
    final pending = Completer<MoodleInboxSnapshot?>();
    final repository = FakeMoodleInboxRepository([
      StateError('offline'),
      pending,
    ]);
    await open(tester, repository);
    expect(find.byKey(const Key('moodle-inbox-error')), findsOneWidget);

    await tester.tap(find.text('Tentar novamente'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    pending.complete(_snapshot([inboxConversation()]));
    await tester.pumpAndSettle();
    expect(find.text('Professora Ana'), findsOneWidget);
    expect(repository.reads, 2);
  });
}
