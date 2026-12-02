// coverage:ignore-file
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import '../../data/user_data_export.dart';

/// Platform file dialogs for the user's own backup file.
abstract interface class BackupFileIo {
  /// Returns false when the person cancels the save dialog.
  Future<bool> save(String fileName, String contents);

  /// Returns null when the person cancels the open dialog.
  Future<String?> open();
}

final class FilePickerBackupFileIo implements BackupFileIo {
  const FilePickerBackupFileIo();

  @override
  Future<bool> save(String fileName, String contents) async {
    final saved = await FilePicker.saveFile(
      fileName: fileName,
      bytes: Uint8List.fromList(utf8.encode(contents)),
      mimeType: 'application/json',
      dialogTitle: 'Salvar backup',
    );
    return saved != null;
  }

  @override
  Future<String?> open() async {
    final file = await FilePicker.pickFile(
      dialogTitle: 'Escolher backup',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    if (file == null) return null;
    final bytes = await file.xFile.readAsBytes();
    if (bytes.length > maxBackupBytes) {
      throw const FormatException('O arquivo é grande demais para um backup.');
    }
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw const FormatException('O arquivo está incompleto ou corrompido.');
    }
  }
}
