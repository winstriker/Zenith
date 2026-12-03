import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/services/data_export_service.dart';
import 'package:zenith/services/database.dart';
import 'package:zenith/utils/csv_parser.dart';

final _dep = DateTime.utc(2026, 11, 13, 8);

FlightWithStats _flight(
  int id, {
  String role = 'pic',
  String? remarks,
  int days = 0,
  bool revalidation = false,
}) => FlightWithStats(
  flight: Flight(
    syncId: 'sync-$id',
    id: id,
    title: 'A → B',
    departureTime: _dep.add(Duration(days: days)),
    arrivalTime: _dep.add(Duration(days: days, minutes: 90)),
    isRecording: false,
    proficiencyCheck: false,
    aerobatic: false,
    revalidationFlight: revalidation,
    pilotRole: role,
    dayLandings: 2,
    remarks: remarks,
  ),
  dataPoints: const [],
);

const _instructor = CrewMember(
  person: Person(id: 1, syncId: 'p1', name: 'Anna', surname: 'Rossi'),
  role: CrewRole.ins,
);

List<List<String>> _rows(String csv) {
  expect(csv, startsWith('﻿'));
  return parseCsv(csv.substring(1));
}

void main() {
  group('CSV', () {
    test('one line per flight, oldest first, under the header', () {
      final rows = _rows(
        DataExportService.buildCsv([_flight(1, days: 2), _flight(2)]),
      );
      expect(rows.first, DataExportService.csvHeader);
      expect(rows, hasLength(3));
      final col = DataExportService.csvHeader.indexOf;
      expect(rows[1][col('Date')], '2026-11-13');
      expect(rows[2][col('Date')], '2026-11-15');
      expect(rows[1][col('Departure time')], '08:00');
      expect(rows[1][col('Arrival time')], '09:30');
      expect(rows[1][col('Total time')], '01:30');
      expect(rows[1][col('Single-pilot SE')], '01:30');
      expect(rows[1][col('PIC')], '01:30');
      expect(rows[1][col('PIC name')], 'SELF');
      expect(rows[1][col('Day landings')], '2');
      expect(rows[1][col('Night landings')], '');
      expect(rows.every((r) => r.length == rows.first.length), isTrue);
    });

    test('quotes remarks with commas, quotes and line breaks', () {
      const remarks = 'Circuits, "touch and go"\nwindy';
      final rows = _rows(
        DataExportService.buildCsv([_flight(1, remarks: remarks)]),
      );
      final col = DataExportService.csvHeader.indexOf;
      expect(rows[1][col('Remarks')], remarks);
    });

    test('PICUS time goes in its own column, with crew and remarks', () {
      final rows = _rows(
        DataExportService.buildCsv(
          [_flight(1, role: 'dual', revalidation: true)],
          crewByFlight: {
            1: [_instructor],
          },
        ),
      );
      final col = DataExportService.csvHeader.indexOf;
      expect(rows[1][col('Dual')], '01:30');
      expect(rows[1][col('PIC')], '');
      expect(rows[1][col('Remarks')], 'Instructor Anna Rossi');
      expect(rows[1][col('Crew')], startsWith('Anna Rossi ('));

      final picus = _rows(
        DataExportService.buildCsv([_flight(2, role: 'picus')]),
      );
      expect(picus[1][col('PIC')], '');
      expect(picus[1][col('PICUS')], '01:30');
    });
  });

  group('JSON', () {
    test('has the flights, their crew and logbook line', () {
      final at = DateTime.utc(2026, 12, 2);
      final doc =
          jsonDecode(
                DataExportService.buildJson(
                  [
                    _flight(
                      1,
                      role: 'dual',
                      remarks: 'Stalls',
                      revalidation: true,
                    ),
                  ],
                  crewByFlight: {
                    1: [_instructor],
                  },
                  exportedAt: at,
                ),
              )
              as Map<String, dynamic>;
      expect(doc['format'], DataExportService.jsonFormat);
      expect(doc['version'], DataExportService.jsonVersion);
      expect(doc['exportedAt'], at.toIso8601String());
      final flight = (doc['flights'] as List).single as Map<String, dynamic>;
      expect(flight['id'], 'sync-1');
      expect(flight['departureTime'], '2026-11-13T08:00:00.000Z');
      expect(flight['remarks'], 'Stalls');
      expect(flight['revalidationFlight'], isTrue);
      expect(flight.containsKey('aircraft'), isFalse);
      expect(flight['crew'], [
        {'name': 'Anna', 'surname': 'Rossi', 'role': CrewRole.ins.abbreviation},
      ]);
      expect(flight['logbook'], {
        'total': 90,
        'singlePilotSe': 90,
        'dual': 90,
        'picName': 'Rossi',
        'remarks': 'Instructor Anna Rossi. Stalls',
      });
    });
  });

  test('flights have their launch method and aerobatic flag', () {
    final glide = FlightWithStats(
      flight: _flight(1).flight.copyWith(
        launchMethod: const Value(LaunchMethod.car),
        aerobatic: true,
      ),
      dataPoints: const [],
    );
    final rows = _rows(
      DataExportService.buildCsv([glide, _flight(2, days: 1)]),
    );
    final col = DataExportService.csvHeader.indexOf;
    expect(rows[1][col('Launch method')], 'Car launch');
    expect(rows[1][col('Aerobatic')], 'Yes');
    expect(rows[2][col('Launch method')], '');
    expect(rows[2][col('Aerobatic')], '');

    final flights =
        (jsonDecode(DataExportService.buildJson([glide, _flight(2, days: 1)]))
                as Map<String, dynamic>)['flights']
            as List;
    final [soar, plain] = flights.cast<Map<String, dynamic>>();
    expect(soar['launchMethod'], 'car');
    expect(soar['aerobatic'], isTrue);
    expect((soar['logbook'] as Map)['aerobatic'], 90);
    expect(plain.containsKey('launchMethod'), isFalse);
    expect(plain['aerobatic'], isFalse);
  });

  test('flights have their tows', () {
    final tow = FlightWithStats(
      flight: _flight(1).flight.copyWith(
        sailplaneTows: const Value(3),
        bannerTows: const Value(1),
      ),
      dataPoints: const [],
    );
    final rows = _rows(DataExportService.buildCsv([tow, _flight(2, days: 1)]));
    final col = DataExportService.csvHeader.indexOf;
    expect(rows[1][col('Sailplane tows')], '3');
    expect(rows[1][col('Banner tows')], '1');
    expect(rows[1][col('Remarks')], '3 sailplane tows. 1 banner tow');
    expect(rows[2][col('Sailplane tows')], '');

    final flights =
        (jsonDecode(DataExportService.buildJson([tow, _flight(2, days: 1)]))
                as Map<String, dynamic>)['flights']
            as List;
    final [towed, plain] = flights.cast<Map<String, dynamic>>();
    expect(towed['sailplaneTows'], 3);
    expect(towed['bannerTows'], 1);
    expect(plain.containsKey('sailplaneTows'), isFalse);
  });
}
