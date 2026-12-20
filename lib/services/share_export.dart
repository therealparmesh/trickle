import 'dart:io';
import 'dart:ui' show Rect;

import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

/// Exports can contain private subscription URLs. Give each share its own
/// source file and remove it when the platform finishes or cancels the share.
Future<T?> shareExport<T extends Object>({
  required String filename,
  required String mimeType,
  required String subject,
  required Future<T> Function(File destination) write,
  Rect? sharePositionOrigin,
}) async {
  final directory = await Directory.systemTemp.createTemp('trickle-export-');
  try {
    final file = File(p.join(directory.path, filename));
    final result = await write(file);
    final share = await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: mimeType)],
        subject: subject,
        sharePositionOrigin: sharePositionOrigin,
      ),
    );
    return share.status == ShareResultStatus.dismissed ? null : result;
  } finally {
    try {
      await directory.delete(recursive: true);
    } on PathNotFoundException {
      // The OS can reclaim temporary files while the share sheet is open.
    }
  }
}
