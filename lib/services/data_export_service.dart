import 'dart:convert';
import 'dart:io';

import 'package:intl/intl.dart';
import 'package:logging/logging.dart';

import '../core/app_info.dart';
import '../models/logbook_entry.dart';
import 'database.dart';
import 'file_opener.dart';

/// A machine-readable export of the logbook, for spreadsheets and other
/// apps: unlike a backup, it can't be restored.
enum DataExportFormat {
  csv('csv', 'text/csv'),
  json('json', 'application/json');

  const DataExportFormat(this.extension, this.mimeType);
  final String extension;
  final String mimeType;
}

/// Writes the logbook as CSV (one line per flight, the columns of the EASA
/// logbook first) or JSON (every flight with its details and crew). Both
/// list flights oldest first, with times in UTC (AMC1 FCL.050(i)(2)) and the
/// logbook values as they are in the PDF: the pilot's overrides applied.
class DataExportService {
  DataExportService._();

  static final _log = Logger('Export');

  static const jsonFormat = 'zenith-logbook';
  static const jsonVersion = 1;

  static const _prefix = 'logbook_data_';

  /// The logbook columns of the CSV, after the date, places and times.
  static const _csvTimes = [
    LogbookTimeField.singlePilotSe,
    LogbookTimeField.singlePilotMe,
    LogbookTimeField.multiPilot,
    LogbookTimeField.total,
  ];
  static const _csvFunctionTimes = [
    LogbookTimeField.night,
    LogbookTimeField.ifr,
    LogbookTimeField.pic,
    LogbookTimeField.picus,
    LogbookTimeField.coPilot,
    LogbookTimeField.dual,
    LogbookTimeField.instructor,
  ];

  static const csvHeader = [
    'Date',
    'Departure',
    'Departure time',
    'Arrival',
    'Arrival time',
    'Aircraft type',
    'Registration',
    'Single-pilot SE',
    'Single-pilot ME',
    'Multi-pilot',
    'Total time',
    'PIC name',
    'Day landings',
    'Night landings',
    'Night',
    // Soar stores cloud flying time as IFR time.
    isSoarFlavor ? 'Cloud flying' : 'IFR',
    'PIC',
    'PICUS',
    'Co-pilot',
    'Dual',
    'Instructor',
    'FSTD type',
    'FSTD time',
    'Remarks',
    'Pilot role',
    'Flight rules',
    'Approach',
    'Crew',
    'Launch method',
    'Aerobatic',
    'Sailplane tows',
    'Banner tows',
  ];

  static final _date = DateFormat('yyyy-MM-dd');
  static final _time = DateFormat('HH:mm');

  static List<({FlightWithStats flight, LogbookEntry entry})> _entries(
    List<FlightWithStats> flights,
    Map<int, List<CrewMember>> crewByFlight,
    String selfPicName,
  ) {
    final chronological = [
      ...flights,
    ]..sort((a, b) => a.flight.departureTime.compareTo(b.flight.departureTime));
    return [
      for (final f in chronological)
        (
          flight: f,
          entry: LogbookEntry.of(
            f,
            crew: crewByFlight[f.flight.id] ?? const [],
            selfPicName: selfPicName,
          ),
        ),
    ];
  }

  /// "HH:MM", hours running past 24; empty for no time.
  static String _hhmm(Duration d) => d == Duration.zero
      ? ''
      : '${d.inHours.toString().padLeft(2, '0')}:'
            '${(d.inMinutes % 60).toString().padLeft(2, '0')}';

  static String _crewLine(List<CrewMember> crew) => [
    for (final m in crew) '${m.person.fullName} (${m.role.abbreviation})',
  ].join('; ');

  static String _csvField(String value) => value.contains(RegExp(r'[",\r\n]'))
      ? '"${value.replaceAll('"', '""')}"'
      : value;

  /// RFC 4180 CSV with a header line. PIC time of a PICUS flight goes in
  /// the PICUS column instead of the PIC one, as in the logbook with its
  /// PICUS column.
  static String buildCsv(
    List<FlightWithStats> flights, {
    Map<int, List<CrewMember>> crewByFlight = const {},
    String selfPicName = 'SELF',
  }) {
    final rows = <List<String>>[csvHeader];
    for (final (:flight, :entry) in _entries(
      flights,
      crewByFlight,
      selfPicName,
    )) {
      final f = flight.flight;
      final session = flight.isSimulatorSession;
      final picus = f.pilotRole == CrewRole.picus.name;
      String time(LogbookTimeField field) => switch (field) {
        LogbookTimeField.pic when picus => '',
        LogbookTimeField.picus =>
          picus ? _hhmm(entry.time(LogbookTimeField.pic)) : '',
        _ => _hhmm(entry.time(field)),
      };
      String clock(DateTime? t) =>
          session || t == null ? '' : _time.format(t.toUtc());
      String count(int n) => n > 0 ? '$n' : '';
      rows.add([
        _date.format(f.departureTime.toUtc()),
        flight.departure?.logbookPlace ?? '',
        clock(f.departureTime),
        flight.arrival?.logbookPlace ?? '',
        clock(f.arrivalTime),
        flight.aircraftWithStats?.logbookTypeLine ?? '',
        flight.aircraftWithStats?.tailNumber ?? '',
        for (final field in _csvTimes) time(field),
        entry.picName,
        count(entry.dayLandings),
        count(entry.nightLandings),
        for (final field in _csvFunctionTimes) time(field),
        flight.simulator?.logbookType ?? '',
        time(LogbookTimeField.fstd),
        entry.remarks,
        if (f.pilotRole case final r?)
          CrewRole.fromString(r).abbreviation
        else
          '',
        f.flightRules ?? '',
        f.approachType ?? '',
        _crewLine(crewByFlight[f.id] ?? const []),
        f.launchMethod?.label ?? '',
        f.aerobatic ? 'Yes' : '',
        count(f.sailplaneTows ?? 0),
        count(f.bannerTows ?? 0),
      ]);
    }
    // A byte order mark, for spreadsheets to read it as UTF-8.
    return '﻿${rows.map((r) => r.map(_csvField).join(',')).join('\r\n')}\r\n';
  }

  static Map<String, Object?> _airport(Airport? a) => a == null
      ? const {}
      : {
          'ident': a.ident,
          'icao': a.icaoCode,
          'iata': a.iataCode,
          'name': a.name,
          'latitude': a.latitudeDeg,
          'longitude': a.longitudeDeg,
          'elevationFt': a.elevationFt,
          'country': a.isoCountry,
        };

  static Map<String, Object?> _withoutNulls(Map<String, Object?> map) => {
    for (final MapEntry(:key, :value) in map.entries) key: ?value,
  };

  /// A JSON document with every flight: its own fields, where it went, in
  /// what, with whom, and its logbook line (times in minutes).
  static String buildJson(
    List<FlightWithStats> flights, {
    Map<int, List<CrewMember>> crewByFlight = const {},
    String selfPicName = 'SELF',
    DateTime? exportedAt,
  }) {
    final out = [
      for (final (:flight, :entry) in _entries(
        flights,
        crewByFlight,
        selfPicName,
      ))
        _flightJson(flight, entry, crewByFlight[flight.flight.id] ?? const []),
    ];
    return const JsonEncoder.withIndent('  ').convert({
      'format': jsonFormat,
      'version': jsonVersion,
      'exportedAt': (exportedAt ?? DateTime.now()).toUtc().toIso8601String(),
      'flights': out,
    });
  }

  static Map<String, Object?> _flightJson(
    FlightWithStats flight,
    LogbookEntry entry,
    List<CrewMember> crew,
  ) {
    final f = flight.flight;
    final aircraft = flight.aircraftWithStats;
    final simulator = flight.simulator;
    return _withoutNulls({
      'id': f.syncId,
      'title': f.title,
      'departureTime': f.departureTime.toUtc().toIso8601String(),
      'arrivalTime': f.arrivalTime?.toUtc().toIso8601String(),
      'departureTimeZone': f.departureIanaLocation,
      'arrivalTimeZone': f.arrivalIanaLocation,
      'departure': flight.departure == null
          ? null
          : _withoutNulls(_airport(flight.departure)),
      'arrival': flight.arrival == null
          ? null
          : _withoutNulls(_airport(flight.arrival)),
      'aircraft': aircraft == null
          ? null
          : _withoutNulls({
              'registration': aircraft.tailNumber,
              'type': aircraft.designator,
              'model': aircraft.modelFullName,
              'manufacturer': aircraft.manufacturer,
              'engines': aircraft.engineCount,
              'class': aircraft.aircraftClass?.label,
              'typeRating': aircraft.typeRating,
            }),
      'simulator': simulator == null
          ? null
          : _withoutNulls({
              'kind': simulator.kind.name.toUpperCase(),
              'level': simulator.simulator.level,
              'represents': simulator.represents,
              'qualificationNumber': simulator.simulator.qualificationNumber,
            }),
      'pilotRole': f.pilotRole == null
          ? null
          : CrewRole.fromString(f.pilotRole!).abbreviation,
      'flightRules': f.flightRules,
      'approachType': f.approachType,
      'dayLandings': f.dayLandings,
      'nightLandings': f.nightLandings,
      'mountainLandings': f.mountainLandings,
      'nightMinutes': f.nightMinutes,
      'instrumentMinutes': f.instrumentMinutes,
      'launchMethod': f.launchMethod?.name,
      'aerobatic': f.aerobatic,
      'sailplaneTows': f.sailplaneTows,
      'bannerTows': f.bannerTows,
      'proficiencyCheck': f.proficiencyCheck,
      'revalidationFlight': f.revalidationFlight,
      'remarks': f.remarks,
      'crew': [
        for (final m in crew)
          {
            'name': m.person.name,
            'surname': m.person.surname,
            'role': m.role.abbreviation,
          },
      ],
      'logbook': {
        for (final field in LogbookTimeField.values)
          if (entry.time(field) case final d when d > Duration.zero)
            field.name: d.inMinutes,
        'picName': entry.picName,
        'remarks': entry.remarks,
      },
    });
  }

  /// Writes [content] into the exports folder, replacing the previous
  /// export of the same [format].
  static Future<File> write(String content, DataExportFormat format) async {
    final directory = await FileOpener.exportsDirectory();
    final stamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
    final file = File('${directory.path}/$_prefix$stamp.${format.extension}');
    await file.writeAsString(content, flush: true);
    // Only after a successful export, so a failure keeps the previous one.
    await for (final entity in directory.list()) {
      final name = entity.uri.pathSegments.last;
      if (entity is File &&
          entity.path != file.path &&
          name.startsWith(_prefix) &&
          name.endsWith('.${format.extension}')) {
        try {
          await entity.delete();
        } catch (e, st) {
          _log.warning('Could not delete old export ${entity.path}', e, st);
        }
      }
    }
    return file;
  }
}
