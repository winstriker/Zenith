import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:zenith/providers/database_provider.dart';
import 'package:zenith/services/database.dart';
import 'package:zenith/widgets/aircraft_type_list_scaffold.dart';
import 'package:zenith/widgets/model_card.dart';

IcaoAircraftsCompanion _type(
  String designator, {
  required String model,
  required String manufacturer,
  required AircraftDescription description,
  required int engines,
  required EngineType engineType,
}) => IcaoAircraftsCompanion.insert(
  modelFullName: model,
  designator: designator,
  wakeTurbolenceCategory: WakeTurbulenceCategory.Z,
  wakeTurbolenceGroup: WakeTurbulenceGroup.Z,
  manufacturer: manufacturer,
  description: description,
  engineCount: engines,
  engineType: engineType,
  userInserted: const Value(false),
);

void main() {
  late LogbookDatabase db;
  late ProviderContainer container;

  setUp(() async {
    db = LogbookDatabase(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    await db.batch((batch) {
      batch.insertAll(db.icaoAircrafts, [
        _type(
          'ASK1',
          model: 'Schleicher ASK 21',
          manufacturer: 'Schleicher',
          description: AircraftDescription.glider,
          engines: 0,
          engineType: EngineType.none,
        ),
        _type(
          'GLIM',
          model: 'DG Motorglider',
          manufacturer: 'DG',
          description: AircraftDescription.motorglider,
          engines: 1,
          engineType: EngineType.piston,
        ),
        _type(
          'C172',
          model: 'Cessna 172',
          manufacturer: 'Cessna',
          description: AircraftDescription.landplane,
          engines: 1,
          engineType: EngineType.piston,
        ),
        _type(
          'DR40',
          model: 'Robin DR400',
          manufacturer: 'Robin',
          description: AircraftDescription.landplane,
          engines: 1,
          engineType: EngineType.piston,
        ),
        _type(
          'E195',
          model: 'Embraer E195',
          manufacturer: 'Embraer',
          description: AircraftDescription.landplane,
          engines: 2,
          engineType: EngineType.jet,
        ),
      ]);
    });
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  Widget pump({bool soar = false}) => UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      home: Scaffold(
        body: AircraftTypeListScaffold(
          title: 'Aircraft Types',
          soar: soar,
          onTap: (_) {},
        ),
      ),
    ),
  );

  // The list is lazy: make the view tall enough to build every card.
  void tallView(WidgetTester tester) {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('Soar lists only gliders, motorgliders and TMG candidates', (
    tester,
  ) async {
    tallView(tester);
    await tester.pumpWidget(pump(soar: true));
    await tester.pumpAndSettle();

    // Plus the generic GLID and GLIM the service adds on load.
    expect(find.byType(ModelCard), findsNWidgets(6));
    expect(find.text('ASK1'), findsOneWidget);
    expect(find.text('GLID'), findsOneWidget);
    expect(find.text('GLIM'), findsNWidgets(2));
    expect(find.text('C172'), findsOneWidget);
    expect(find.text('DR40'), findsOneWidget);
    // A twin jet is not a TMG candidate: ICAO doesn't flag TMGs, so this is
    // the closest approximation; single piston/electric landplanes stay.
    expect(find.text('E195'), findsNothing);
  });

  testWidgets('Zenith lists everything downloaded', (tester) async {
    tallView(tester);
    await tester.pumpWidget(pump());
    await tester.pumpAndSettle();

    expect(find.byType(ModelCard), findsNWidgets(7));
    expect(find.text('E195'), findsOneWidget);
  });
}
