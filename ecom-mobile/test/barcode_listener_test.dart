import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ecom_mobile/core/barcode_listener.dart';

/// Builds a synthetic [KeyDownEvent] for [key], optionally with a
/// [character] (as a real scanner keystroke would produce).
KeyDownEvent _keyDown(LogicalKeyboardKey key, {String? character}) {
  return KeyDownEvent(
    physicalKey: PhysicalKeyboardKey.keyA,
    logicalKey: key,
    character: character,
    timeStamp: Duration.zero,
  );
}

KeyUpEvent _keyUp(LogicalKeyboardKey key) {
  return KeyUpEvent(
    physicalKey: PhysicalKeyboardKey.keyA,
    logicalKey: key,
    timeStamp: Duration.zero,
  );
}

KeyRepeatEvent _keyRepeat(LogicalKeyboardKey key, {String? character}) {
  return KeyRepeatEvent(
    physicalKey: PhysicalKeyboardKey.keyA,
    logicalKey: key,
    character: character,
    timeStamp: Duration.zero,
  );
}

LogicalKeyboardKey _charKey(String c) =>
    LogicalKeyboardKey(c.codeUnitAt(0));

void main() {
  suppressionTests();

  group('GlobalBarcodeListener', () {
    late DateTime now;
    late GlobalBarcodeListener listener;
    late List<String> scanned;

    DateTime clock() => now;

    void advance(Duration d) => now = now.add(d);

    setUp(() {
      now = DateTime(2026, 1, 1, 12, 0, 0);
      listener = GlobalBarcodeListener(clock: clock);
      scanned = [];
      listener.onBarcodeScanned = scanned.add;
    });

    test('A, B, C then Enter fires onBarcodeScanned exactly once with "ABC"', () {
      listener.handleKeyEvent(_keyDown(_charKey('A'), character: 'A'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('B'), character: 'B'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('C'), character: 'C'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));

      expect(scanned, ['ABC']);
    });

    test('after Enter the buffer is empty: subsequent X + Enter yields "X"', () {
      listener.handleKeyEvent(_keyDown(_charKey('A'), character: 'A'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('B'), character: 'B'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('C'), character: 'C'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));

      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('X'), character: 'X'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));

      expect(scanned, ['ABC', 'X']);
    });

    test('gap exceeding 100ms resets the buffer before appending the new char', () {
      listener.handleKeyEvent(_keyDown(_charKey('A'), character: 'A'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('B'), character: 'B'));

      // Stale gap - simulates a paused/interrupted scan.
      advance(const Duration(milliseconds: 150));
      listener.handleKeyEvent(_keyDown(_charKey('C'), character: 'C'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));

      // Buffer should have been reset before 'C' was appended, so only "C"
      // is flushed - not "ABC".
      expect(scanned, ['C']);
    });

    test('Enter with an empty buffer does NOT fire the callback', () {
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));
      expect(scanned, isEmpty);
    });

    test('_handleKey returns true for the flushing Enter, false for character keys', () {
      final charResult = listener.handleKeyEvent(
        _keyDown(_charKey('A'), character: 'A'),
      );
      expect(charResult, isFalse);

      advance(const Duration(milliseconds: 10));
      final enterResult = listener.handleKeyEvent(
        _keyDown(LogicalKeyboardKey.enter),
      );
      expect(enterResult, isTrue);
    });

    test('only KeyDownEvent is processed - KeyUp is ignored', () {
      listener.handleKeyEvent(_keyDown(_charKey('A'), character: 'A'));
      advance(const Duration(milliseconds: 10));
      // A KeyUp for the same char must not be appended to the buffer nor
      // reset timing state in a way that breaks the subsequent flush.
      final upResult = listener.handleKeyEvent(_keyUp(_charKey('A')));
      expect(upResult, isFalse);

      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(_charKey('B'), character: 'B'));
      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));

      expect(scanned, ['AB']);
    });

    test('only KeyDownEvent is processed - KeyRepeat is ignored', () {
      listener.handleKeyEvent(_keyDown(_charKey('A'), character: 'A'));
      advance(const Duration(milliseconds: 10));
      final repeatResult = listener.handleKeyEvent(
        _keyRepeat(_charKey('A'), character: 'A'),
      );
      expect(repeatResult, isFalse);

      advance(const Duration(milliseconds: 10));
      listener.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));

      // Repeat must not have been appended - only the single 'A' from the
      // initial KeyDownEvent should be in the flushed barcode.
      expect(scanned, ['A']);
    });
  });
}

KeyDownEvent _charDown(String c) =>
    _keyDown(_charKey(c), character: c);

KeyDownEvent _enterDown() => _keyDown(LogicalKeyboardKey.enter);

void suppressionTests() {
  group('suppression (field owns input)', () {
    test('a suppressed listener neither buffers nor flushes', () {
      final listener = GlobalBarcodeListener();
      var scans = 0;
      listener.onBarcodeScanned = (_) => scans++;
      listener.suppressWhen = () => true;

      for (final ch in ['A', 'B', '1']) {
        listener.handleKeyEvent(_charDown(ch));
      }
      final consumed = listener.handleKeyEvent(_enterDown());

      expect(scans, 0, reason: 'the focused field delivers this scan');
      expect(consumed, isFalse,
          reason: "Enter must reach the field's onSubmitted");
    });

    test('a scan interrupted by suppression does not prepend to the next',
        () {
      final listener = GlobalBarcodeListener();
      final seen = <String>[];
      listener.onBarcodeScanned = seen.add;
      var suppressed = false;
      listener.suppressWhen = () => suppressed;

      // Half a scan arrives, then the field takes focus mid-scan.
      listener.handleKeyEvent(_charDown('A'));
      listener.handleKeyEvent(_charDown('B'));
      suppressed = true;
      listener.handleKeyEvent(_charDown('C'));
      suppressed = false;

      // A fresh scan after focus is released must be clean.
      listener.handleKeyEvent(_charDown('9'));
      listener.handleKeyEvent(_charDown('9'));
      listener.handleKeyEvent(_enterDown());

      expect(seen, ['99'], reason: 'no leftover AB from the aborted scan');
    });

    test('unsuppressed behaviour is unchanged', () {
      final listener = GlobalBarcodeListener();
      final seen = <String>[];
      listener.onBarcodeScanned = seen.add;
      listener.suppressWhen = () => false;

      listener.handleKeyEvent(_charDown('X'));
      listener.handleKeyEvent(_charDown('7'));
      final consumed = listener.handleKeyEvent(_enterDown());

      expect(seen, ['X7']);
      expect(consumed, isTrue);
    });

    test('isSuppressed reports the predicate, and defaults to false', () {
      expect(GlobalBarcodeListener().isSuppressed, isFalse);
      final listener = GlobalBarcodeListener()..suppressWhen = () => true;
      expect(listener.isSuppressed, isTrue);
    });
  });
}
