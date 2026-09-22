import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_flutter/core/disk_space.dart';

void main() {
  group('evaluateDiskSpace', () {
    test('blocks below the configured floor', () {
      expect(
        evaluateDiskSpace(0.5, minFreeGb: 1.0),
        DiskSpaceStatus.critical,
      );
      expect(
        evaluateDiskSpace(0.99, minFreeGb: 1.0),
        DiskSpaceStatus.critical,
      );
    });

    test('warns between 1x and 5x the floor', () {
      expect(evaluateDiskSpace(1.0, minFreeGb: 1.0), DiskSpaceStatus.low);
      expect(evaluateDiskSpace(4.99, minFreeGb: 1.0), DiskSpaceStatus.low);
    });

    test('ok at or above 5x the floor', () {
      expect(evaluateDiskSpace(5.0, minFreeGb: 1.0), DiskSpaceStatus.ok);
      expect(evaluateDiskSpace(500, minFreeGb: 1.0), DiskSpaceStatus.ok);
    });

    test('a failed probe (null) never blocks recording', () {
      expect(evaluateDiskSpace(null, minFreeGb: 1.0), DiskSpaceStatus.ok);
    });

    test('respects a custom threshold', () {
      expect(evaluateDiskSpace(9.0, minFreeGb: 10.0), DiskSpaceStatus.critical);
      expect(evaluateDiskSpace(20.0, minFreeGb: 10.0), DiskSpaceStatus.low);
      expect(evaluateDiskSpace(50.0, minFreeGb: 10.0), DiskSpaceStatus.ok);
    });
  });

  group('parseDfAvailableKb', () {
    test('reads the Available column of POSIX df output (Linux)', () {
      const output = '''
Filesystem            1024-blocks      Used Available Capacity Mounted on
/dev/mapper/data-root   470289720 320878756 125448136      72% /
''';
      expect(parseDfAvailableKb(output), 125448136);
    });

    test('reads the Available column of POSIX df output (macOS)', () {
      const output = '''
Filesystem 1024-blocks      Used Available Capacity Mounted on
/dev/disk3s5  971350180 484021628 480145024      51% /System/Volumes/Data
''';
      expect(parseDfAvailableKb(output), 480145024);
    });

    test('tolerates a mount point containing spaces', () {
      const output = '''
Filesystem 1024-blocks    Used Available Capacity Mounted on
/dev/disk4s1   19531250 1000000  18531250       6% /Volumes/Packing Station
''';
      expect(parseDfAvailableKb(output), 18531250);
    });

    test('returns null for unexpected output', () {
      expect(parseDfAvailableKb(''), isNull);
      expect(parseDfAvailableKb('df: /nope: No such file or directory'), isNull);
      expect(parseDfAvailableKb('header only\nshort line'), isNull);
    });
  });

  group('getFreeSpaceGb', () {
    test(
      'probes a real volume on macOS/Linux',
      () {
        final free = getFreeSpaceGb(Directory.current.path);
        expect(free, isNotNull);
        expect(free, greaterThan(0));
      },
      skip: (!Platform.isMacOS && !Platform.isLinux) ? 'POSIX df path' : false,
    );

    test(
      'falls back to an existing ancestor for a not-yet-created path',
      () {
        final free = getFreeSpaceGb(
          p.join(Directory.current.path, 'does_not_exist_yet', 'videos'),
        );
        expect(free, isNotNull);
        expect(free, greaterThan(0));
      },
      skip: (!Platform.isMacOS && !Platform.isLinux) ? 'POSIX df path' : false,
    );

    test('probes a real volume on Windows', () {
      if (!Platform.isWindows) return;
      final free = getFreeSpaceGb(Directory.current.path);
      expect(free, isNotNull);
      expect(free, greaterThan(0));
    });

    test('falls back to the volume root for a not-yet-created path', () {
      if (!Platform.isWindows) return;
      final free = getFreeSpaceGb(
        '${Directory.current.path}\\does_not_exist_yet\\videos',
      );
      expect(free, isNotNull);
      expect(free, greaterThan(0));
    });
  });
}
