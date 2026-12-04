import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/services/database.dart';
import 'package:zenith/services/flight_service.dart';

/// Columns of [table] by name, as SQLite describes them (type, not null,
/// default): order differs between a migrated and a fresh database.
Future<Map<String, String>> _columns(LogbookDatabase db, String table) async {
  final rows = await db.customSelect('PRAGMA table_info($table)').get();
  return {
    for (final r in rows)
      r.read<String>('name'):
          '${r.read<String>('type')} '
          '${r.read<int>('notnull')} '
          '${r.readNullable<String>('dflt_value')}',
  };
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('zenith_db'));
  tearDown(() => dir.delete(recursive: true));

  /// What each schema version added, to strip from today's to get it back.
  const added = {
    2: [
      'ALTER TABLE flights DROP COLUMN launch_method',
      'ALTER TABLE flights DROP COLUMN aerobatic',
      'ALTER TABLE flights DROP COLUMN sailplane_tows',
      'ALTER TABLE flights DROP COLUMN banner_tows',
      'ALTER TABLE licence_ratings DROP COLUMN launch_method',
    ],
    3: ['ALTER TABLE flights DROP COLUMN revalidation_flight'],
    4: [
      // The view selects seats, which SQLite won't drop under it.
      'DROP VIEW aircraft_with_statss',
      'ALTER TABLE icao_aircrafts DROP COLUMN seats',
    ],
  };

  for (final from in [1, 2, 3]) {
    test('schema $from upgrades to today\'s, flights kept', () async {
      final file = File('${dir.path}/logbook.sqlite');

      // A schema [from] database: today's, without what came after it.
      final db = LogbookDatabase(NativeDatabase(file));
      await FlightService(db).addFlight(
        departureId: null,
        arrivalId: null,
        title: 'LIMC → LIML',
        departureTime: DateTime.utc(2025, 6, 1, 10),
      );
      for (final version in added.keys.where((v) => v > from)) {
        for (final statement in added[version]!) {
          await db.customStatement(statement);
        }
      }
      await db.customStatement('PRAGMA user_version = $from');
      await db.close();
      await _expectUpgraded(file);
    });
  }
}

/// Opens [file], which migrates it, and checks it now has today's columns
/// and still its flight, with the new columns at their defaults.
Future<void> _expectUpgraded(File file) async {
  final db = LogbookDatabase(NativeDatabase(file));
  final fresh = LogbookDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  addTearDown(fresh.close);

  for (final table in ['flights', 'licence_ratings', 'icao_aircrafts']) {
    expect(
      await _columns(db, table),
      await _columns(fresh, table),
      reason: table,
    );
  }
  final flight = await db.select(db.flights).getSingle();
  expect(flight.title, 'LIMC → LIML');
  expect(flight.aerobatic, isFalse);
  expect(flight.launchMethod, isNull);
  expect(flight.sailplaneTows, isNull);
  expect(flight.bannerTows, isNull);
  expect(flight.revalidationFlight, isFalse);
  // The recreated view reads the new column.
  await db.select(db.aircraftWithStatss).get();
}
