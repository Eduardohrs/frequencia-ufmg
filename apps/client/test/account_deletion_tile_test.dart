import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/backend/python_backend_transport.dart';
import 'package:frequencia_ufmg/auth/auth_gateway.dart';
import 'package:frequencia_ufmg/features/settings/account_deletion_tile.dart';

void main() {
  Future<void> pump(WidgetTester tester, Future<void> Function() onDelete) =>
      tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: AccountDeletionTile(onDelete: onDelete)),
        ),
      );

  FilledButton confirmButton(WidgetTester tester) =>
      tester.widget(find.byKey(const Key('delete-account-confirm')));

  testWidgets('needs the typed word and can be cancelled', (tester) async {
    var calls = 0;
    await pump(tester, () async => calls++);
    await tester.tap(find.byKey(const Key('settings-delete-account')));
    await tester.pumpAndSettle();
    expect(confirmButton(tester).onPressed, isNull);
    await tester.enterText(
      find.byKey(const Key('delete-account-confirmation')),
      'excluir',
    );
    await tester.pump();
    expect(confirmButton(tester).onPressed, isNotNull);
    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets('shows progress while erasing and closes it on success', (
    tester,
  ) async {
    final gate = Completer<void>();
    await pump(tester, () => gate.future);
    await tester.tap(find.byKey(const Key('settings-delete-account')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirmation')),
      'EXCLUIR',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pump();
    await tester.pump();
    expect(
      find.text('Confirmando sua conta e excluindo seus dados…'),
      findsOneWidget,
    );
    gate.complete();
    await tester.pump();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('explains a failure and lets the person retry', (tester) async {
    await pump(tester, () async => throw StateError('offline'));
    await tester.tap(find.byKey(const Key('settings-delete-account')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirmation')),
      ' excluir ',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pumpAndSettle();
    expect(
      find.text('Confirmando sua conta e excluindo seus dados…'),
      findsNothing,
    );
    expect(
      find.textContaining('Não foi possível concluir a exclusão'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('settings-delete-account')), findsOneWidget);
  });

  testWidgets('asks to wait while a UFMG sync is running', (tester) async {
    await pump(
      tester,
      () async =>
          throw const PythonBackendException(PythonBackendError.syncRunning),
    );
    await tester.tap(find.byKey(const Key('settings-delete-account')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirmation')),
      'EXCLUIR',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('sincronização com a UFMG ainda está em andamento'),
      findsOneWidget,
    );
  });

  testWidgets('says nothing was erased when the account is not confirmed', (
    tester,
  ) async {
    await pump(tester, () async => throw IdentityNotConfirmed());
    await tester.tap(find.byKey(const Key('settings-delete-account')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirmation')),
      'EXCLUIR',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pumpAndSettle();
    expect(
      find.text('Confirme sua conta Google para excluir. Nada foi apagado.'),
      findsOneWidget,
    );
  });
}
