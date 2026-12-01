/// Watermark Font - unpacks the bundled drawtext font to a real file.
///
/// FFmpeg's drawtext filter needs a font FILE path. Android has one at
/// /system/fonts; iOS keeps its system fonts where a sandboxed app cannot
/// rely on reading them, so the app ships DejaVu Sans as an asset and
/// copies it out once at startup (assets live inside the app bundle's
/// asset archive, not as plain files FFmpeg could open).
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'logger.dart';

/// Asset key of the bundled watermark font.
const String kWatermarkFontAsset = 'assets/fonts/DejaVuSans.ttf';

/// Writes the bundled font under [supportDir]/fonts (pass the application
/// support dir - app-internal, not shown in the Files app) and returns its
/// path, or
/// null if it could not be unpacked (the watermark pass then reports "no
/// usable font" exactly as it does on a phone without system fonts).
///
/// The file is rewritten when missing or a different size, so an app
/// update that ships a new font replaces the old copy. [bundle] is
/// overridable for tests.
Future<String?> unpackWatermarkFont(
  String supportDir,
  Logger logger, {
  AssetBundle? bundle,
}) async {
  try {
    final data = await (bundle ?? rootBundle).load(kWatermarkFontAsset);
    final file = File(
      p.join(supportDir, 'fonts', p.basename(kWatermarkFontAsset)),
    );
    if (!file.existsSync() || file.lengthSync() != data.lengthInBytes) {
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        flush: true,
      );
    }
    return file.path;
  } catch (e) {
    logger.error('Error unpacking watermark font: $e');
    return null;
  }
}
