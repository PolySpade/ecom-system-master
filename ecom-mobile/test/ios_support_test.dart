// iPhone-specific seams: storage root selection and the bundled watermark
// font (iOS has neither a public Movies folder nor a readable system font).
import 'dart:io';

import 'package:ecom_mobile/core/logger.dart';
import 'package:ecom_mobile/core/storage_root.dart';
import 'package:ecom_mobile/core/watermark_font.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('preferredVideoRoot', () {
    const configured = '/storage/emulated/0/Movies/EcomTracker';
    const private = '/container/Documents/videos';

    test('Android keeps the configured path', () {
      expect(preferredVideoRoot(configured, private, isIOS: false), configured);
    });

    test('iOS always uses the app-private root', () {
      expect(preferredVideoRoot(configured, private, isIOS: true), private);
    });
  });

  group('unpackWatermarkFont', () {
    late Directory tempDir;
    late Logger logger;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('font_test');
      logger = Logger('test', p.join(tempDir.path, 'app.log'));
    });

    tearDown(() => tempDir.deleteSync(recursive: true));

    test('writes the bundled font to a real file', () async {
      final path = await unpackWatermarkFont(tempDir.path, logger);

      expect(path, p.join(tempDir.path, 'fonts', 'DejaVuSans.ttf'));
      final asset = await rootBundle.load(kWatermarkFontAsset);
      expect(File(path!).lengthSync(), asset.lengthInBytes);
      // TrueType magic number: a truncated/garbled copy would break drawtext.
      expect(File(path).readAsBytesSync().sublist(0, 4), [0, 1, 0, 0]);
    });

    test('replaces a stale copy of a different size', () async {
      final stale = File(p.join(tempDir.path, 'fonts', 'DejaVuSans.ttf'))
        ..createSync(recursive: true)
        ..writeAsStringSync('old');

      await unpackWatermarkFont(tempDir.path, logger);

      expect(stale.lengthSync(), greaterThan(1000));
    });
  });
}
