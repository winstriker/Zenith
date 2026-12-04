import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../core/app_info.dart';
import '../models/sync_progress.dart';
import 'database.dart';
import 'network.dart';

class AircraftTypesService {
  AircraftTypesService(this.database);
  final logger = Logger("Aircraft Types Service");
  final LogbookDatabase database;

  /// Zenith downloads the ICAO list, Zenith Soar its own list of sailplanes
  /// and motorgliders (see [parseAndSync]).
  final String typesUrl = isSoarFlavor
      ? const String.fromEnvironment("SOAR_TYPES_URL")
      : const String.fromEnvironment("ICAO_TYPES_URL");

  // Share of the progress bar given to the download; saving gets the rest.
  static const _downloadEnd = 0.8;

  /// Live progress of the ICAO types download.
  final progress = ValueNotifier<SyncProgress>(
    const SyncProgress(SyncPhase.idle),
  );

  bool get isBusy => progress.value.isRunning;

  void dispose() => progress.dispose();

  void _setProgress(
    SyncPhase phase, {
    double? fraction,
    String message = '',
    Object? error,
  }) {
    progress.value = SyncProgress(
      phase,
      fraction: fraction,
      message: message,
      error: error,
    );
  }

  /// Downloads the ICAO types, unless already there and not [forceDownload].
  /// Failures end in [SyncPhase.error] rather than throwing.
  Future<void> loadData({bool forceDownload = false}) async {
    if (isBusy) return;
    // Mark as running synchronously so concurrent calls bail out above.
    _setProgress(
      SyncPhase.downloading,
      fraction: 0,
      message: 'Preparing download…',
    );
    try {
      await repairOrphanedAircraft(database);
      await addMissingGenericTypes(database);
      if (!forceDownload && await isPopulated(database, soar: isSoarFlavor)) {
        logger.info("Types Database is already populated, not downloading.");
        _setProgress(SyncPhase.idle);
        return;
      }
      final json = await _download();
      _setProgress(
        SyncPhase.saving,
        fraction: _downloadEnd,
        message: 'Saving aircraft types…',
      );
      // Decoding and mapping run in the background isolate too: the list
      // is large and runs at startup, while the UI is animating.
      final count = await database.computeWithDatabase(
        computation: (db) => parseAndSync(db, json),
        connect: LogbookDatabase.new,
      );
      logger.info("Successfully synced $count aircraft types.");
      _setProgress(
        SyncPhase.done,
        fraction: 1,
        message: 'Aircraft types updated',
      );
    } catch (e, st) {
      logger.severe("Error while loading aircraft types", e, st);
      _setProgress(
        SyncPhase.error,
        message: 'Could not download aircraft types',
        error: e,
      );
    }
  }

  /// Downloads the types list, reporting byte-level progress.
  Future<String> _download() async {
    if (typesUrl.isEmpty) {
      throw StateError(
        'No aircraft types URL: build with '
        '--dart-define=${isSoarFlavor ? 'SOAR' : 'ICAO'}_TYPES_URL=...',
      );
    }
    final client = http.Client();
    try {
      final uri = Uri.parse(typesUrl);
      final response = await client
          .send(http.Request('GET', uri))
          .withTimeout();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw http.ClientException(
          'Aircraft types download failed (${response.statusCode})',
          uri,
        );
      }
      final total = response.contentLength;
      final bytes = BytesBuilder(copy: false);
      final throttle = Stopwatch()..start();
      await for (final chunk in response.stream.withIdleTimeout()) {
        bytes.add(chunk);
        if (throttle.elapsedMilliseconds < 100) continue;
        throttle.reset();
        final received = bytes.length;
        _setProgress(
          SyncPhase.downloading,
          // Unknown size: an indeterminate bar.
          fraction: total == null || total == 0
              ? null
              : (received / total).clamp(0, 1) * _downloadEnd,
          message:
              'Downloading aircraft types — ${_mb(received)}'
              '${total == null ? '' : ' / ${_mb(total)}'} MB',
        );
      }
      return utf8.decode(bytes.takeBytes());
    } finally {
      client.close();
    }
  }

  static String _mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);

  /// Manufacturer of the generic GLID and GLIM types.
  static const _generic = 'Generic';

  /// The types that come from a download: not the pilot's own, nor the
  /// generic ones that are always there. In Soar, only sailplanes and
  /// motorgliders: a Soar install that downloaded the ICAO list before Soar
  /// had its own list downloads again (see also [isPopulated]).
  @visibleForTesting
  static Expression<bool> downloadedTypeFilter(
    $IcaoAircraftsTable t, {
    required bool soar,
  }) {
    final downloaded =
        t.userInserted.equals(false) & t.manufacturer.equals(_generic).not();
    return soar
        ? downloaded &
              t.description.isInValues(const [
                AircraftDescription.glider,
                AircraftDescription.motorglider,
              ])
        : downloaded;
  }

  /// Whether the list was already downloaded, so [loadData] can skip it. In
  /// Soar the TMGs must be there too, with their seats: a Soar list synced
  /// before either downloads again.
  @visibleForTesting
  static Future<bool> isPopulated(
    LogbookDatabase db, {
    required bool soar,
  }) async {
    Future<bool> any(Expression<bool> Function($IcaoAircraftsTable) where) =>
        (db.select(db.icaoAircrafts)
              ..where(where)
              ..limit(1))
            .getSingleOrNull()
            .then((row) => row != null);
    if (!await any((t) => downloadedTypeFilter(t, soar: soar))) return false;
    if (!soar) return true;
    return any(
      (t) =>
          t.userInserted.equals(false) &
          t.description.equalsValue(AircraftDescription.landplane) &
          t.designator.isIn(_soarTmgs.values.map((tmg) => tmg.$1)) &
          t.seats.isNotNull(),
    );
  }

  /// Runs in a background isolate: decodes the downloaded list (Soar's in
  /// Soar, else ICAO's) and merges it into the table, with the generic glider
  /// types. Returns how many types were synced.
  @visibleForTesting
  static Future<int> parseAndSync(
    LogbookDatabase db,
    String json, {
    bool soar = isSoarFlavor,
  }) async {
    final List<dynamic> downloaded = jsonDecode(json) as List<dynamic>;
    // Checked before adding the generic types, which are always there.
    if (downloaded.isEmpty) {
      // Never wipe the local list because of an empty response.
      throw StateError('Types download returned no aircraft types');
    }
    final companions = [
      if (soar)
        ...downloaded.map(_soarType).nonNulls
      else
        ...downloaded.map(_icaoType),
      ..._genericTypes(),
    ];

    await syncTypes(db, companions);
    return companions.length;
  }

  /// One entry of the ICAO list.
  static IcaoAircraftsCompanion _icaoType(
    dynamic val,
  ) => IcaoAircraftsCompanion.insert(
    modelFullName: val["ModelFullName"] as String,
    designator: val["Designator"] as String,
    wakeTurbolenceCategory: _mapWakeTurbulenceCategory(val['WTC'] as String?),
    wakeTurbolenceGroup: _mapWakeTurbulenceGroup(val['WTG'] as String?),
    manufacturer: val["ManufacturerCode"] as String,
    description: _mapAircraftDescription(val['AircraftDescription'] as String?),
    engineCount: int.tryParse(val["EngineCount"] as String) ?? 0,
    engineType: _mapEngineType(val["EngineType"] as String?),
    userInserted: const Value(false),
  );

  /// The TMGs in Soar's list, by its id, with their ICAO Doc 8643
  /// designator and manufacturer. Soar's list calls them MG like every other
  /// motorglider (the IS 28 M even GL); these have a fixed engine and
  /// propeller, so they are TMGs, which Doc 8643 lists as single piston
  /// landplanes (L1P, WTC L). Those Doc 8643 has no designator for get
  /// [_tmgDesignator]. A propeller that only folds or feathers counts as
  /// fixed: it doesn't retract into the airframe.
  ///
  /// shortcut: hand-made from Soar's list; a TMG added to it later is a GLIM
  /// until listed here. The Stemmes stay GLIM: their propeller retracts and
  /// Doc 8643 has no designator for them.
  static const _soarTmgs = {
    223: ('AS14', 'SCHLEICHER'), // ASK 14
    310: ('AS16', 'SCHLEICHER'), // ASK 16
    330: ('AV68', 'ALPLA'), // Samburo AVo68-R
    174: (_tmgDesignator, 'AMS-FLIGHT'), // Carat
    324: ('DIMO', 'HOFFMANN'), // Dimona
    326: ('DIMO', 'HOFFMANN'), // H36 Dimona
    327: ('DIMO', 'DIAMOND'), // HK36 Super Dimona
    760: (_tmgDesignator, 'EEL'), // ULF-2
    325: ('G109', 'GROB'), // G 109
    321: ('G109', 'GROB'), // G 109 B
    630: (_tmgDesignator, 'HFL'), // Stratos 300
    // Doc 8643 has the IS-28M2 only; the M1 has no designator of its own.
    313: ('IS28', 'ICA'), // IS 28 M
    685: ('L13S', 'AEROTECHNIK'), // L-13SE Vivat
    245: (_tmgDesignator, 'TECHNOFLUG'), // Piccolo
    306: ('PISI', 'PIPISTREL'), // Pipistrel Sinus
    243: ('RF4', 'SPORTAVIA-PUTZER'), // RF 4
    319: ('RF5', 'SPORTAVIA-PUTZER'), // RF-5
    308: ('RF5', 'SPORTAVIA-PUTZER'), // RF-5B
    572: ('RF5', 'SPORTAVIA-PUTZER'), // RF 5 B
    307: ('RF10', 'FOURNIER'), // RF-10
    696: ('RF10', 'AEROMOT'), // AMT-200 Super Ximango
    717: ('SF25', 'SCHEIBE'), // SF 25A Falke
    331: ('SF25', 'SCHEIBE'), // SF 25B Falke
    329: ('SF25', 'SCHEIBE'), // SF 25C-S Falke 76
    328: ('SF25', 'SCHEIBE'), // SF 25 C 2000
    320: ('SF25', 'SCHEIBE'), // SF 25 E
    309: ('SF28', 'SCHEIBE'), // SF 28 A
    228: ('SF31', 'SPORTAVIA-PUTZER'), // SFS 31
    533: ('SF36', 'SCHEIBE'), // SF 36
    645: ('UF13', 'DISTAR'), // SunDancer DF-13
    644: ('UF13', 'DISTAR'), // SunDancer DF-15
    316: ('SZ45', 'SZD'), // SZD-45 Ogar
    323: ('TFUN', 'VALENTIN'), // Taifun 17e
    598: ('U15', 'PHOENIX AIR'), // Phoenix
    227: ('UF13', 'URBAN'), // Lambada UFM-13
    217: ('UF13', 'URBAN'), // Lambada UFM-15
    687: ('XNOS', 'SONEX'), // Sonex Xenos
  };

  /// Designator of a [_soarTmgs] TMG that has none in ICAO Doc 8643.
  static const _tmgDesignator = 'TMG';

  /// One entry of Soar's list: `{"id": 1, "name": "ASK 21", "manufacturer":
  /// "Alexander Schleicher", "kind": "GL", "double_seater": true, ...}`, kind
  /// GL (glider), MG (motorglider) or FG (glider with an electric sustainer,
  /// FES or RES). Null for an entry that can't be read.
  /// A TMG ([_soarTmgs]) gets its ICAO designator, or TMG; the list has none
  /// for the others, so a sailplane is GLID and a motorglider GLIM (ICAO Doc
  /// 8643 special designators).
  ///
  /// shortcut: non-TMG MG engines are taken to be pistons; switch to the
  /// list's own data if it ever tells them apart.
  static IcaoAircraftsCompanion? _soarType(dynamic val) {
    if (val case {'name': final String name, 'kind': final String kind}) {
      final seats = switch (val['double_seater']) {
        true => 2,
        false => 1,
        _ => null,
      };
      // By id alone: the list's kind isn't always right (the IS 28 M is GL).
      final tmg = _soarTmgs[val['id']];
      if (tmg case (final designator, final manufacturer)) {
        return IcaoAircraftsCompanion.insert(
          modelFullName: name,
          designator: designator,
          wakeTurbolenceCategory: WakeTurbulenceCategory.L,
          wakeTurbolenceGroup: WakeTurbulenceGroup.G,
          manufacturer: manufacturer,
          description: AircraftDescription.landplane,
          engineCount: 1,
          engineType: EngineType.piston,
          userInserted: const Value(false),
          seats: Value(seats),
        );
      }
      final (label, engineType) = switch (kind) {
        'GL' => ('Glider', EngineType.none),
        'MG' => ('Motorglider', EngineType.piston),
        'FG' => ('Electric sustainer', EngineType.electric),
        _ => (null, null),
      };
      if (label == null || engineType == null) return null;
      final glider = engineType == EngineType.none;
      return IcaoAircraftsCompanion.insert(
        modelFullName: name,
        designator: glider ? 'GLID' : 'GLIM',
        wakeTurbolenceCategory: WakeTurbulenceCategory.Z,
        wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
        manufacturer: switch (val['manufacturer']) {
          final String m when m.trim().isNotEmpty => m.trim(),
          // Unnamed: the type cards show the kind instead.
          _ => label,
        },
        description: glider
            ? AircraftDescription.glider
            : AircraftDescription.motorglider,
        engineCount: glider ? 0 : 1,
        engineType: engineType,
        userInserted: const Value(false),
        seats: Value(seats),
      );
    }
    return null;
  }

  /// Adds GLID and GLIM to a list downloaded before they were part of every
  /// sync, which [loadData] doesn't download again.
  @visibleForTesting
  static Future<void> addMissingGenericTypes(LogbookDatabase db) async {
    for (final type in _genericTypes()) {
      final found =
          await (db.select(db.icaoAircrafts)
                ..where(
                  (t) =>
                      t.designator.equals(type.designator.value) &
                      t.manufacturer.equals(_generic) &
                      t.userInserted.equals(false),
                )
                ..limit(1))
              .getSingleOrNull();
      if (found == null) await db.into(db.icaoAircrafts).insert(type);
    }
  }

  /// ICAO Doc 8643 lists no gliders: GLID (glider) and GLIM (motorglider,
  /// retractable engine or folding/retractable propeller) are the generic
  /// designators, so they are added to every sync, in both flavors.
  static List<IcaoAircraftsCompanion> _genericTypes() => [
    IcaoAircraftsCompanion.insert(
      modelFullName: 'Glider',
      designator: 'GLID',
      wakeTurbolenceCategory: WakeTurbulenceCategory.Z,
      wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
      manufacturer: _generic,
      description: AircraftDescription.glider,
      engineCount: 0,
      engineType: EngineType.none,
      userInserted: const Value(false),
    ),
    IcaoAircraftsCompanion.insert(
      modelFullName: 'Motorglider',
      designator: 'GLIM',
      wakeTurbolenceCategory: WakeTurbulenceCategory.Z,
      wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
      manufacturer: _generic,
      description: AircraftDescription.motorglider,
      engineCount: 1,
      engineType: EngineType.piston,
      userInserted: const Value(false),
    ),
  ];

  /// Merges a freshly downloaded ICAO list into the table without changing
  /// the id of any type that is still listed, because aircraft point to
  /// types by id. Types are matched on designator, model and manufacturer:
  /// matches are updated in place, new types are added, and types that left
  /// the list are deleted unless an aircraft or simulator still uses them.
  /// User-inserted types are never touched.
  static Future<void> syncTypes(
    LogbookDatabase db,
    List<IcaoAircraftsCompanion> types,
  ) {
    String key(String designator, String model, String manufacturer) =>
        '$designator\u0000$model\u0000$manufacturer';

    return db.transaction(() async {
      final existing =
          await (db.select(db.icaoAircrafts)
                ..where((t) => t.userInserted.equals(false))
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();
      // A list per key, in case ICAO lists the same type twice.
      final idsByKey = <String, List<int>>{};
      for (final row in existing) {
        idsByKey
            .putIfAbsent(
              key(row.designator, row.modelFullName, row.manufacturer),
              () => [],
            )
            .add(row.id);
      }

      final matched = <int>{};
      final updates = <(int, IcaoAircraftsCompanion)>[];
      final inserts = <IcaoAircraftsCompanion>[];
      for (final type in types) {
        final ids =
            idsByKey[key(
              type.designator.value,
              type.modelFullName.value,
              type.manufacturer.value,
            )];
        if (ids != null && ids.isNotEmpty) {
          final id = ids.removeAt(0);
          matched.add(id);
          updates.add((id, type));
        } else {
          inserts.add(type);
        }
      }

      final used = {
        for (final row in await db.customSelect(_usedTypesSql).get())
          row.read<int>('icao_aircraft'),
      };
      final stale = [
        for (final row in existing)
          if (!matched.contains(row.id) && !used.contains(row.id)) row.id,
      ];

      await db.batch((batch) {
        for (final (id, type) in updates) {
          batch.update(db.icaoAircrafts, type, where: (t) => t.id.equals(id));
        }
        batch.insertAll(db.icaoAircrafts, inserts);
        for (final id in stale) {
          batch.deleteWhere(db.icaoAircrafts, (t) => t.id.equals(id));
        }
      });
    });
  }

  /// Ids of the types an aircraft or simulator points to.
  static const _usedTypesSql =
      'SELECT icao_aircraft FROM aircrafts '
      'UNION SELECT icao_aircraft FROM simulators '
      'WHERE icao_aircraft IS NOT NULL';

  /// Older versions replaced every ICAO type with new ids on reload, leaving
  /// aircraft and simulators pointing at types that no longer exist (and so
  /// hidden from every aircraft list). Gives each such id an "Unknown type"
  /// so they show up again and their type can be picked anew.
  /// Returns how many types were recreated.
  static Future<int> repairOrphanedAircraft(LogbookDatabase db) async {
    final missing = await db
        .customSelect(
          'SELECT icao_aircraft FROM ($_usedTypesSql) '
          'WHERE icao_aircraft NOT IN (SELECT id FROM icao_aircrafts)',
        )
        .get();
    for (final row in missing) {
      await db
          .into(db.icaoAircrafts)
          .insert(
            IcaoAircraftsCompanion.insert(
              id: Value(row.read<int>('icao_aircraft')),
              modelFullName: 'Unknown type',
              designator: 'ZZZZ',
              manufacturer: 'Unknown',
              wakeTurbolenceCategory: WakeTurbulenceCategory.Z,
              wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
              description: AircraftDescription.unsupported,
              engineCount: 0,
              engineType: EngineType.none,
              // Kept out of syncTypes, which only manages downloaded types.
              userInserted: const Value(true),
            ),
          );
    }
    return missing.length;
  }

  static WakeTurbulenceCategory _mapWakeTurbulenceCategory(String? str) {
    switch (str) {
      case "J":
        return WakeTurbulenceCategory.J;
      case "H":
        return WakeTurbulenceCategory.H;
      case "M":
        return WakeTurbulenceCategory.M;
      case "L":
        return WakeTurbulenceCategory.L;
      default:
        return WakeTurbulenceCategory.Z;
    }
  }

  static WakeTurbulenceGroup _mapWakeTurbulenceGroup(String? str) {
    switch (str) {
      case "A":
        return WakeTurbulenceGroup.A;
      case "B":
        return WakeTurbulenceGroup.B;
      case "C":
        return WakeTurbulenceGroup.C;
      case "D":
        return WakeTurbulenceGroup.D;
      case "E":
        return WakeTurbulenceGroup.E;
      case "F":
        return WakeTurbulenceGroup.F;
      case "G":
        return WakeTurbulenceGroup.G;
      default:
        return WakeTurbulenceGroup.Z;
    }
  }

  static AircraftDescription _mapAircraftDescription(String? str) {
    switch (str) {
      case "Amphibian":
        return AircraftDescription.amphibian;
      case "LandPlane":
        return AircraftDescription.landplane;
      case "SeaPlane":
        return AircraftDescription.seaplane;
      case "Helicopter":
        return AircraftDescription.helicopter;
      case "Gyrocopter":
        return AircraftDescription.gyrocopter;
      case "Tiltrotor":
        return AircraftDescription.tiltrotor;
      default:
        return AircraftDescription.unsupported;
    }
  }

  static EngineType _mapEngineType(String? str) {
    switch (str) {
      case 'Jet':
        return EngineType.jet;
      case 'Piston':
        return EngineType.piston;
      case 'Turboprop/Turboshaft':
        return EngineType.turboprop;
      case 'Electric':
        return EngineType.electric;
      case 'Rocket':
        return EngineType.rocket;
      default:
        return EngineType.none;
    }
  }
}
