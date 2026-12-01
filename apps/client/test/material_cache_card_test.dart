import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frequencia_ufmg/data/material_file_cache.dart';
import 'package:frequencia_ufmg/features/ufmg/material_cache_card.dart';

void main() {
  testWidgets('shows actionable native states without stale history', (
    tester,
  ) async {
    MaterialDownloadProgress? retried;
    MaterialDownloadProgress? dismissed;
    final downloads = [
      for (final state in MaterialDownloadState.values)
        MaterialDownloadProgress(
          id: state.name,
          name: '${state.name}.pdf',
          state: state,
          downloaded: state == MaterialDownloadState.running ? 25 : 0,
          total: state == MaterialDownloadState.running ? 100 : 0,
          failureCode: state == MaterialDownloadState.failed ? 'timeout' : '',
        ),
      const MaterialDownloadProgress(
        id: 'upstream',
        name: 'upstream.pdf',
        state: MaterialDownloadState.failed,
        downloaded: 0,
        total: 10,
        failureCode: 'upstream_503',
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MaterialCacheCard(
            files: const [],
            downloads: downloads,
            onOpen: (_) {},
            onRemove: (_) {},
            onRetry: (download) => retried = download,
            onDismiss: (download) => dismissed = download,
            onClear: () {},
          ),
        ),
      ),
    );

    expect(find.text('2 em andamento'), findsOneWidget);
    expect(find.text('Na fila'), findsOneWidget);
    expect(find.text('Baixando'), findsOneWidget);
    expect(find.text('Concluído'), findsNothing);
    expect(
      find.text('Falhou: o Moodle demorou para responder'),
      findsOneWidget,
    );
    expect(find.text('Cancelado'), findsNothing);
    expect(find.text('Falhou: resposta HTTP 503'), findsOneWidget);
    await tester.tap(find.byKey(const Key('material-download-retry-failed')));
    expect(retried?.id, 'failed');
    await tester.tap(find.byKey(const Key('material-download-dismiss-failed')));
    expect(dismissed?.id, 'failed');
  });

  testWidgets('labels each failure by what the user can do about it', (
    tester,
  ) async {
    MaterialDownloadProgress failed(String code) => MaterialDownloadProgress(
      id: code,
      name: '$code.pdf',
      state: MaterialDownloadState.failed,
      downloaded: 0,
      total: 0,
      failureCode: code,
    );
    final retried = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MaterialCacheCard(
              files: const [],
              downloads: [
                failed('unavailable'),
                failed('incomplete_body'),
                failed('moodleAuthorizationRequired'),
                failed('upstream_403'),
                failed('upstream_404'),
                failed('StateError'),
              ],
              onOpen: (_) {},
              onRemove: (_) {},
              onRetry: (download) => retried.add(download.id),
              onDismiss: (_) {},
              onClear: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('Falhou: sem conexão com a UFMG'), findsOneWidget);
    expect(find.text('Falhou: conexão interrompida'), findsOneWidget);
    expect(find.text('Falhou: reconecte a conta UFMG'), findsNWidgets(2));
    expect(find.text('Não está mais no Moodle'), findsOneWidget);
    expect(find.text('Falhou: motivo indisponível'), findsOneWidget);
    // Expected absence: dismiss only, no retry that cannot succeed.
    expect(
      find.byKey(const Key('material-download-retry-upstream_404')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('material-download-dismiss-upstream_404')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const Key('material-download-retry-upstream_403')),
    );
    expect(retried, ['upstream_403']);
  });

  testWidgets('offers one "Tentar todos" for two or more retryable failures', (
    tester,
  ) async {
    MaterialDownloadProgress failure(String id, String code) =>
        MaterialDownloadProgress(
          id: id,
          name: '$id.pdf',
          state: MaterialDownloadState.failed,
          downloaded: 0,
          total: 0,
          failureCode: code,
        );
    var retriedAll = 0;
    Future<void> pump(List<MaterialDownloadProgress> downloads) =>
        tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MaterialCacheCard(
                files: const [],
                downloads: downloads,
                onOpen: (_) {},
                onRemove: (_) {},
                onRetry: (_) {},
                onRetryAll: () => retriedAll++,
                onDismiss: (_) {},
                onClear: () {},
              ),
            ),
          ),
        );

    await pump([
      failure('a', 'credentialsUnavailable'),
      failure('b', 'timeout'),
      failure('gone', 'upstream_404'),
    ]);
    // No credential offline reads as the connection, not an unknown cause.
    expect(find.text('Falhou: sem conexão com a UFMG'), findsOneWidget);
    // A file no longer in Moodle is not counted: retrying cannot help.
    expect(find.text('Tentar todos (2)'), findsOneWidget);
    await tester.tap(find.byKey(const Key('material-download-retry-all')));
    expect(retriedAll, 1);

    await pump([failure('a', 'unavailable'), failure('gone', 'upstream_404')]);
    expect(find.byKey(const Key('material-download-retry-all')), findsNothing);
  });
}
