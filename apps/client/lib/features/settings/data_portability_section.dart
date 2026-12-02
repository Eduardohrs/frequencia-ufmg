import 'package:flutter/material.dart';

import '../../data/user_data_export.dart';
import 'backup_file_io.dart';

/// "Seus dados" in Ajustes: export a portable backup and restore it after a
/// preview. Nothing is written before the person confirms the preview.
class DataPortabilitySection extends StatefulWidget {
  const DataPortabilitySection({
    required this.portability,
    required this.files,
    this.onRestored,
    super.key,
  });

  final UserDataPortability portability;
  final BackupFileIo files;
  final VoidCallback? onRestored;

  @override
  State<DataPortabilitySection> createState() => _DataPortabilitySectionState();
}

class _DataPortabilitySectionState extends State<DataPortabilitySection> {
  bool _busy = false;

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _guard(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export() => _guard(() async {
    try {
      final backup = await widget.portability.export();
      final day = backup.exportedAt.toIso8601String().substring(0, 10);
      final text = backup.encode();
      // Never hand over a file that this app could not restore.
      UserDataExport.decode(text);
      final saved = await widget.files.save(
        'frequencia-ufmg-backup-$day.json',
        text,
      );
      if (saved) {
        _message(
          'Backup salvo: ${backup.courses.length} disciplinas e '
          '${backup.sessionCount} aulas.',
        );
      }
    } catch (_) {
      _message('Não foi possível exportar seus dados.');
    }
  });

  Future<void> _restore() async {
    UserDataExport? backup;
    RestorePreview? preview;
    await _guard(() async {
      backup = await _read();
      if (backup case final loaded?) {
        try {
          preview = await widget.portability.preview(loaded);
        } catch (_) {
          _message(
            'Não foi possível comparar o backup com sua conta. Verifique a '
            'conexão e tente de novo.',
          );
        }
      }
    });
    if (backup == null || preview == null || !mounted) return;
    final confirmed = await _confirm(backup!, preview!);
    if (confirmed != true) return;
    await _guard(() async {
      try {
        await widget.portability.restore(backup!);
        _message('Backup restaurado.');
        widget.onRestored?.call();
      } on RestoreConflictException {
        _message(
          'Algumas aulas do backup coincidem com aulas da sua conta. Nada '
          'foi gravado.',
        );
      } catch (_) {
        _message(
          'A restauração parou no meio. Tente de novo: ela pode ser repetida '
          'com segurança.',
        );
      }
    });
  }

  Future<UserDataExport?> _read() async {
    try {
      final text = await widget.files.open();
      return text == null ? null : UserDataExport.decode(text);
    } on FormatException catch (error) {
      _message(error.message);
    } catch (_) {
      _message('Não foi possível ler o backup.');
    }
    return null;
  }

  Future<bool?> _confirm(UserDataExport backup, RestorePreview preview) =>
      showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Restaurar backup?'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Backup de ${_date(backup.exportedAt)}.'),
              const SizedBox(height: 12),
              Text('${preview.newCourses} disciplinas novas'),
              Text('${preview.updatedCourses} disciplinas atualizadas'),
              Text('${preview.unchangedCourses} disciplinas sem mudança'),
              Text(
                '${preview.meetings} horários e ${preview.sessions} aulas '
                'regravados',
              ),
              if (preview.conflicts.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  key: const Key('restore-conflicts'),
                  _conflictMessage(preview.conflicts),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              if (preview.duplicateCodes.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  key: const Key('restore-duplicate-codes'),
                  'Sua conta já tem outra disciplina com o código '
                  '${preview.duplicateCodes.join(', ')}. Exclua ou altere '
                  'essa disciplina antes de restaurar.',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              if (preview.expiredCourses > 0) ...[
                const SizedBox(height: 12),
                Text(
                  key: const Key('restore-expired'),
                  '${preview.expiredCourses} disciplina(s) de semestres '
                  'encerrados ficam só no arquivo: o app apaga semestres '
                  'encerrados há mais de 30 dias.',
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                'Disciplinas que não estão no backup continuam na sua conta.',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              key: const Key('restore-confirm'),
              onPressed: !preview.blocked
                  ? () => Navigator.of(context).pop(true)
                  : null,
              child: const Text('Restaurar'),
            ),
          ],
        ),
      );

  static String _moment(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${_date(value)} ${two(local.hour)}:${two(local.minute)}';
  }

  static String _date(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(local.day)}/${two(local.month)}/${local.year}';
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(
          'Seus dados',
          style: Theme.of(context).textTheme.titleSmall,
        ),
      ),
      ListTile(
        key: const Key('settings-export'),
        leading: const Icon(Icons.download_outlined),
        title: const Text('Exportar meus dados'),
        subtitle: const Text(
          'Disciplinas, horários e frequências em um arquivo',
        ),
        trailing: _busy
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
        enabled: !_busy,
        onTap: _export,
      ),
      ListTile(
        key: const Key('settings-restore'),
        leading: const Icon(Icons.restore_outlined),
        title: const Text('Restaurar de um backup'),
        subtitle: const Text('Mostra o que muda antes de gravar'),
        enabled: !_busy,
        onTap: _restore,
      ),
    ],
  );
}

String _conflictMessage(List<RestoreConflict> conflicts) {
  final account = conflicts.where((c) => !c.otherFromBackup).toList();
  if (account.isNotEmpty) {
    return '${account.length} aula(s) do backup coincidem com aulas que só '
        'existem na sua conta, como ${_DataPortabilitySectionState._moment(account.first.other.startsAt)}. '
        'Remova ou ajuste essas aulas antes de restaurar.';
  }
  return 'O backup tem ${conflicts.length} par(es) de aulas no mesmo '
      'horário, como ${_DataPortabilitySectionState._moment(conflicts.first.restored.startsAt)}. Ajuste '
      'essas aulas na conta de origem e exporte um novo backup.';
}
