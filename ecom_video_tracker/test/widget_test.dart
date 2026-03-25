// Smoke test — verifies the app entry point renders without crashing.
//
// Full service initialisation is required by [main()]; we test the
// root widget in isolation here using a minimal ProviderScope override
// backed by an in-memory SQLite database.

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:ecom_video_tracker/app.dart';
import 'package:ecom_video_tracker/core/database/app_database.dart';

void main() {
  testWidgets('App renders placeholder home screen', (tester) async {
    // Use an in-memory database so no file I/O occurs during tests.
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
        ],
        child: const EcomVideoTrackerApp(),
      ),
    );

    // The placeholder home screen renders.
    expect(find.text('Ecom Video Tracker'), findsAny);
  });
}
