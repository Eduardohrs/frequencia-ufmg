// coverage:ignore-file
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

import 'android_material_file_cache.dart';
import 'io_material_file_cache.dart';
import 'material_batch_report.dart';
import 'material_file_cache.dart';

MaterialFileCache createPlatformMaterialFileCache(String? userId) {
  if (!Platform.isAndroid || userId == null || userId.isEmpty) {
    return const DisabledMaterialFileCache();
  }
  final namespace = materialNamespace(userId);
  final delegate = IoMaterialFileCache(
    rootDirectory: () async {
      final support = await getApplicationSupportDirectory();
      return Directory(
        '${support.path}${Platform.pathSeparator}moodle_materials'
        '${Platform.pathSeparator}$namespace',
      );
    },
    client: http.Client(),
    openFile: (path, mimeType) async {
      final result = await OpenFilex.open(path, type: mimeType);
      return result.type == ResultType.done;
    },
  );
  return AndroidMaterialFileCache(delegate: delegate, namespace: namespace);
}
