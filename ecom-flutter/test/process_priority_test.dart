import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:ecom_flutter/core/process_priority.dart';

void main() {
  test('priority flag map matches ecom-py PRIORITY_FLAGS', () {
    expect(priorityClassFlags['low'], 0x00000040);
    expect(priorityClassFlags['below_normal'], 0x00004000);
    expect(priorityClassFlags['normal'], 0x00000020);
  });

  test(
    'setProcessPriority round-trips on a real process (self)',
    () {
      final selfPid = pid;
      final originalFlag = queryProcessPriorityClass(selfPid);
      expect(originalFlag, isNotNull);

      try {
        expect(setProcessPriority(selfPid, 'below_normal'), isTrue);
        expect(queryProcessPriorityClass(selfPid), 0x00004000);

        expect(setProcessPriority(selfPid, 'normal'), isTrue);
        expect(queryProcessPriorityClass(selfPid), 0x00000020);

        // Unknown priority string falls back to below_normal (ecom-py
        // parity).
        expect(setProcessPriority(selfPid, 'bogus'), isTrue);
        expect(queryProcessPriorityClass(selfPid), 0x00004000);
      } finally {
        // Restore whatever the test runner started with.
        final restore = originalFlag == 0x00000040
            ? 'low'
            : originalFlag == 0x00004000
                ? 'below_normal'
                : 'normal';
        setProcessPriority(selfPid, restore);
      }
    },
    skip: !Platform.isWindows ? 'Windows-only kernel32 FFI' : false,
  );

  test(
    'setProcessPriority returns false for a nonexistent pid',
    () {
      // PIDs are multiples of 4 on Windows; an absurdly large one will not
      // exist.
      expect(setProcessPriority(0x7FFFFFFC, 'below_normal'), isFalse);
    },
    skip: !Platform.isWindows ? 'Windows-only kernel32 FFI' : false,
  );

  // --- POSIX (macOS/Linux) nice-value path --------------------------------

  test('nice values mirror the Windows priority classes', () {
    // low is the most-deprioritized, normal is the OS default, and
    // below_normal sits between them - the ordering COMP-04 depends on.
    expect(priorityNiceValues['normal'], 0);
    expect(
      priorityNiceValues['below_normal']!,
      greaterThan(priorityNiceValues['normal']!),
    );
    expect(
      priorityNiceValues['low']!,
      greaterThan(priorityNiceValues['below_normal']!),
    );
  });

  test(
    'setProcessPriority renices a real child process',
    () async {
      // A child that outlives the renice calls but cannot hang the suite.
      final child = await Process.start('sleep', ['30']);
      addTearDown(() => child.kill());

      expect(queryProcessNiceValue(child.pid), 0,
          reason: 'a freshly spawned child starts at the default nice value');

      expect(setProcessPriority(child.pid, 'below_normal'), isTrue);
      expect(
        queryProcessNiceValue(child.pid),
        priorityNiceValues['below_normal'],
      );

      // Unknown priority strings fall back to below_normal (ecom-py
      // parity); raising niceness further must still work.
      expect(setProcessPriority(child.pid, 'low'), isTrue);
      expect(queryProcessNiceValue(child.pid), priorityNiceValues['low']);

      // A non-root user can only ever RAISE niceness, so walking back down
      // is refused rather than silently ignored.
      expect(setProcessPriority(child.pid, 'normal'), isFalse);
      expect(queryProcessNiceValue(child.pid), priorityNiceValues['low']);
    },
    skip: (!Platform.isMacOS && !Platform.isLinux)
        ? 'POSIX renice path'
        : false,
  );

  test(
    'an unknown priority string falls back to below_normal (POSIX)',
    () async {
      // ecom-py parity: an unrecognized settings value must still lower the
      // child instead of leaving it at full speed.
      final child = await Process.start('sleep', ['30']);
      addTearDown(() => child.kill());

      expect(setProcessPriority(child.pid, 'bogus'), isTrue);
      expect(
        queryProcessNiceValue(child.pid),
        priorityNiceValues['below_normal'],
      );
    },
    skip: (!Platform.isMacOS && !Platform.isLinux)
        ? 'POSIX renice path'
        : false,
  );

  test(
    'setProcessPriority returns false for a nonexistent pid (POSIX)',
    () {
      expect(setProcessPriority(0x7FFFFFF0, 'below_normal'), isFalse);
      expect(queryProcessNiceValue(0x7FFFFFF0), isNull);
    },
    skip: (!Platform.isMacOS && !Platform.isLinux)
        ? 'POSIX renice path'
        : false,
  );
}
