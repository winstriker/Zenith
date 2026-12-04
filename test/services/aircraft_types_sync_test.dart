import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/repositories/aircraft_repository.dart';
import 'package:zenith/services/aircraft_types_service.dart';
import 'package:zenith/services/database.dart';

IcaoAircraftsCompanion _type(
  String designator, {
  String model = 'Model',
  int engines = 1,
  bool user = false,
}) => IcaoAircraftsCompanion.insert(
  modelFullName: '$model $designator',
  designator: designator,
  wakeTurbolenceCategory: WakeTurbulenceCategory.L,
  wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
  manufacturer: 'ACME',
  description: AircraftDescription.landplane,
  engineCount: engines,
  engineType: EngineType.piston,
  userInserted: Value(user),
);

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late LogbookDatabase db;
  setUp(() => db = LogbookDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<int> idOf(String designator) async => (await (db.select(
    db.icaoAircrafts,
  )..where((t) => t.designator.equals(designator))).getSingle()).id;

  Future<int> addSimulator(int? typeId) => db
      .into(db.simulators)
      .insert(
        SimulatorsCompanion.insert(
          kind: SimulatorKind.ffs,
          icaoAircraft: Value(typeId),
        ),
      );

  Future<int> addAircraft(int typeId) => db
      .into(db.aircrafts)
      .insert(
        AircraftsCompanion.insert(icaoAircraft: typeId, tailNumber: 'I-TEST'),
      );

  test('reload keeps ids, so aircraft keep their type', () async {
    await AircraftTypesService.syncTypes(db, [_type('C172'), _type('PA28')]);
    final c172 = await idOf('C172');
    final aircraft = await addAircraft(c172);

    // A second download with changed details and a new type.
    await AircraftTypesService.syncTypes(db, [
      _type('PA28'),
      _type('C172', engines: 2),
      _type('SR22'),
    ]);

    expect(await idOf('C172'), c172);
    final listed = await db.select(db.aircraftWithIcaos).get();
    expect(listed.single.id, aircraft);
    expect(listed.single.designator, 'C172');
    expect(listed.single.engineCount, 2);
    expect(await db.select(db.icaoAircrafts).get(), hasLength(3));
  });

  test('types that left the list go, unless something uses them', () async {
    await AircraftTypesService.syncTypes(db, [
      _type('C172'),
      _type('OLD1'),
      _type('OLD2'),
      _type('OLD3'),
    ]);
    await addAircraft(await idOf('OLD1'));
    await addSimulator(await idOf('OLD3'));
    // A generic device, with no type.
    await addSimulator(null);

    await AircraftTypesService.syncTypes(db, [_type('C172')]);

    final designators = (await db.select(db.icaoAircrafts).get()).map(
      (t) => t.designator,
    );
    expect(designators, unorderedEquals(['C172', 'OLD1', 'OLD3']));
  });

  test('user-inserted types are never touched', () async {
    await db.into(db.icaoAircrafts).insert(_type('MINE', user: true));
    await AircraftTypesService.syncTypes(db, [_type('C172')]);
    await AircraftTypesService.syncTypes(db, [_type('PA28')]);
    final mine = await (db.select(
      db.icaoAircrafts,
    )..where((t) => t.designator.equals('MINE'))).getSingle();
    expect(mine.userInserted, isTrue);
  });

  test('duplicate entries in the download are kept apart', () async {
    await AircraftTypesService.syncTypes(db, [_type('DUP'), _type('DUP')]);
    final first = await db.select(db.icaoAircrafts).get();
    await AircraftTypesService.syncTypes(db, [_type('DUP'), _type('DUP')]);
    final second = await db.select(db.icaoAircrafts).get();
    expect(second.map((t) => t.id), first.map((t) => t.id));
  });

  test('aircraft orphaned by old reloads become visible again', () async {
    await addAircraft(999);
    await addSimulator(998);
    await addSimulator(null);
    expect(await db.select(db.aircraftWithIcaos).get(), isEmpty);

    expect(await AircraftTypesService.repairOrphanedAircraft(db), 2);
    final placeholder = await (db.select(
      db.icaoAircrafts,
    )..where((t) => t.id.equals(998))).getSingle();
    expect(placeholder.modelFullName, 'Unknown type');
    final listed = await db.select(db.aircraftWithIcaos).get();
    expect(listed.single.modelFullName, 'Unknown type');

    // Idempotent, and the placeholder survives a sync.
    expect(await AircraftTypesService.repairOrphanedAircraft(db), 0);
    await AircraftTypesService.syncTypes(db, [_type('C172')]);
    expect(await db.select(db.aircraftWithIcaos).get(), hasLength(1));
  });

  test('only unused custom types can be deleted', () async {
    final repo = AircraftRepository(db);
    final stock = await db.into(db.icaoAircrafts).insert(_type('C172'));
    final custom = await db
        .into(db.icaoAircrafts)
        .insert(_type('HOME', user: true));
    final used = await db
        .into(db.icaoAircrafts)
        .insert(_type('USED', user: true));
    await addAircraft(used);

    expect(await repo.deleteIcaoAircraft(stock), isFalse);
    expect(await repo.countTypeUsage(used), 1);
    expect(await repo.deleteIcaoAircraft(used), isFalse);
    expect(await repo.deleteIcaoAircraft(custom), isTrue);
    final left = await db.select(db.icaoAircrafts).get();
    expect(left.map((t) => t.designator), unorderedEquals(['C172', 'USED']));
  });

  group('download', () {
    String download(String designator) =>
        '[{"ModelFullName": "Model", "Designator": "$designator", '
        '"WTC": "L", "WTG": "Z", "ManufacturerCode": "ACME", '
        '"AircraftDescription": "LandPlane", "EngineCount": "1", '
        '"EngineType": "Piston"}]';

    Future<IcaoAircraft> typeOf(String designator) => (db.select(
      db.icaoAircrafts,
    )..where((t) => t.designator.equals(designator))).getSingle();

    test('adds the generic glider types, kept across reloads', () async {
      expect(await AircraftTypesService.parseAndSync(db, download('C172')), 3);
      final glid = await typeOf('GLID');
      expect(glid.description, AircraftDescription.glider);
      expect(glid.engineCount, 0);
      expect(glid.engineType, EngineType.none);
      expect(glid.userInserted, isFalse);
      final glim = await typeOf('GLIM');
      expect(glim.description, AircraftDescription.motorglider);
      expect(glim.engineCount, 1);
      expect(glim.engineType, EngineType.piston);

      await AircraftTypesService.parseAndSync(db, download('PA28'));
      expect((await typeOf('GLID')).id, glid.id);
      expect((await typeOf('GLIM')).id, glim.id);
      final designators = (await db.select(db.icaoAircrafts).get()).map(
        (t) => t.designator,
      );
      expect(designators, unorderedEquals(['PA28', 'GLID', 'GLIM']));
    });

    test('an empty download never wipes the list', () async {
      await AircraftTypesService.parseAndSync(db, download('C172'));
      await expectLater(
        AircraftTypesService.parseAndSync(db, '[]'),
        throwsStateError,
      );
      expect(await db.select(db.icaoAircrafts).get(), hasLength(3));
    });

    test('Soar reads its own list of sailplanes and motorgliders', () async {
      const soarList =
          '[{"id": 1, "name": "ASK 21", "manufacturer": "Alexander Schleicher",'
          ' "kind": "GL", "sc_class": "CL", "double_seater": true},'
          '{"id": 2, "name": "SF 25 C 2000", "kind": "MG"},'
          '{"id": 3, "name": "Discus 2cFES 18m", "kind": "FG"},'
          '{"id": 4, "name": "Odd one", "kind": "XX"}]';
      // Three types, the unknown kind skipped, plus GLID and GLIM.
      expect(
        await AircraftTypesService.parseAndSync(db, soarList, soar: true),
        5,
      );
      Future<IcaoAircraft> named(String name) => (db.select(
        db.icaoAircrafts,
      )..where((t) => t.modelFullName.equals(name))).getSingle();
      final ask = await named('ASK 21');
      expect(ask.designator, 'GLID');
      expect(ask.description, AircraftDescription.glider);
      expect(ask.engineType, EngineType.none);
      expect(ask.manufacturer, 'Alexander Schleicher');
      expect(ask.seats, 2);
      final falke = await named('SF 25 C 2000');
      expect(falke.designator, 'GLIM');
      // No manufacturer or seats in the entry: the kind, unknown seats.
      expect(falke.manufacturer, 'Motorglider');
      expect(falke.seats, isNull);
      expect(falke.description, AircraftDescription.motorglider);
      expect(falke.engineType, EngineType.piston);
      expect((await named('Discus 2cFES 18m')).engineType, EngineType.electric);
    });

    test('Soar gives its TMGs their ICAO designator', () async {
      const soarList =
          '[{"id": 328, "name": "SF 25 C 2000", "kind": "MG"},'
          '{"id": 443, "name": "Stemme S10", "kind": "MG"},'
          '{"id": 245, "name": "Piccolo", "kind": "MG"},'
          '{"id": 313, "name": "IS 28 M", "kind": "GL"}]';
      expect(
        await AircraftTypesService.parseAndSync(db, soarList, soar: true),
        6,
      );
      Future<IcaoAircraft> named(String name) => (db.select(
        db.icaoAircrafts,
      )..where((t) => t.modelFullName.equals(name))).getSingle();
      final falke = await named('SF 25 C 2000');
      expect(falke.designator, 'SF25');
      expect(falke.manufacturer, 'SCHEIBE');
      expect(falke.description, AircraftDescription.landplane);
      expect(falke.engineCount, 1);
      expect(falke.engineType, EngineType.piston);
      expect(falke.wakeTurbolenceCategory, WakeTurbulenceCategory.L);
      // Retractable propeller: a powered sailplane.
      final stemme = await named('Stemme S10');
      expect(stemme.designator, 'GLIM');
      expect(stemme.description, AircraftDescription.motorglider);
      // No Doc 8643 designator: TMG.
      final piccolo = await named('Piccolo');
      expect(piccolo.designator, 'TMG');
      expect(piccolo.manufacturer, 'TECHNOFLUG');
      expect(piccolo.description, AircraftDescription.landplane);
      // A TMG even though the list calls it a glider.
      final lark = await named('IS 28 M');
      expect(lark.designator, 'IS28');
      expect(lark.description, AircraftDescription.landplane);
    });

    test('a Soar list without TMGs or seats downloads again', () async {
      await AircraftTypesService.parseAndSync(
        db,
        '[{"id": 1, "name": "ASK 21", "kind": "GL"}]',
        soar: true,
      );
      expect(await AircraftTypesService.isPopulated(db, soar: true), isFalse);
      expect(await AircraftTypesService.isPopulated(db, soar: false), isTrue);

      await AircraftTypesService.parseAndSync(
        db,
        '[{"id": 1, "name": "ASK 21", "kind": "GL"},'
        '{"id": 325, "name": "G 109", "kind": "MG"}]',
        soar: true,
      );
      expect(await AircraftTypesService.isPopulated(db, soar: true), isFalse);

      await AircraftTypesService.parseAndSync(
        db,
        '[{"id": 1, "name": "ASK 21", "kind": "GL"},'
        '{"id": 325, "name": "G 109", "kind": "MG", "double_seater": true}]',
        soar: true,
      );
      expect(await AircraftTypesService.isPopulated(db, soar: true), isTrue);
    });

    test('Soar downloads again over an ICAO list, Zenith does not', () async {
      Future<bool> populated({required bool soar}) async =>
          await (db.select(db.icaoAircrafts)
                ..where(
                  (t) =>
                      AircraftTypesService.downloadedTypeFilter(t, soar: soar),
                )
                ..limit(1))
              .getSingleOrNull() !=
          null;

      // The generic types alone are no download.
      await AircraftTypesService.addMissingGenericTypes(db);
      expect(await populated(soar: false), isFalse);
      expect(await populated(soar: true), isFalse);

      await AircraftTypesService.parseAndSync(db, download('C172'));
      expect(await populated(soar: false), isTrue);
      expect(await populated(soar: true), isFalse);
    });

    test('a list downloaded before them gets the generic types', () async {
      await db.into(db.icaoAircrafts).insert(_type('C172'));
      await AircraftTypesService.addMissingGenericTypes(db);
      final glim = await typeOf('GLIM');
      // Run again: nothing duplicated, and the next sync matches them.
      await AircraftTypesService.addMissingGenericTypes(db);
      await AircraftTypesService.parseAndSync(db, download('C172'));
      expect((await typeOf('GLIM')).id, glim.id);
      expect(await db.select(db.icaoAircrafts).get(), hasLength(3));
    });
  });

  test('editing leaves downloaded types alone', () async {
    final repo = AircraftRepository(db);
    final stock = await db.into(db.icaoAircrafts).insert(_type('C172'));
    final custom = await db
        .into(db.icaoAircrafts)
        .insert(_type('HOME', user: true));
    for (final id in [stock, custom]) {
      await repo.updateIcaoAircraft(
        id,
        modelFullName: 'Renamed',
        manufacturer: 'Me',
        designator: 'NEWD',
        wakeTurbolenceCategory: WakeTurbulenceCategory.L,
        wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
        description: AircraftDescription.landplane,
        engineCount: 2,
        engineType: EngineType.piston,
      );
    }
    final rows = await db.select(db.icaoAircrafts).get();
    expect(rows.firstWhere((t) => t.id == stock).designator, 'C172');
    expect(rows.firstWhere((t) => t.id == custom).designator, 'NEWD');
  });
}
