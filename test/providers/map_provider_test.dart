import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zenith/providers/carto_provider.dart';
import 'package:zenith/providers/map_provider.dart';
import 'package:zenith/providers/shared_preferences_provider.dart';
import 'package:zenith/services/secret_store.dart';

Future<ProviderContainer> _container(
  Map<String, Object> prefs, {
  String? cartoKey,
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWithValue(
        await SharedPreferences.getInstance(),
      ),
      secretStoreProvider.overrideWithValue(
        MemorySecretStore({'carto_api_key': ?cartoKey}),
      ),
    ],
  );
  addTearDown(container.dispose);
  container.read(cartoApiKeyProvider);
  await container.read(cartoApiKeyProvider.notifier).loaded;
  return container;
}

void main() {
  test('the old OpenStreetMap choice carries over', () async {
    final c = await _container({'map_source': 'osm'});
    expect(c.read(mapStyleProvider), MapStyle.osm);
  });

  test('OpenFreeMap Liberty by default, CARTO and OpenTopoMap off', () async {
    final c = await _container({});
    expect(c.read(effectiveMapStyleProvider), MapStyle.ofmLiberty);
    expect(c.read(disabledMapProvidersProvider), {'carto', 'openTopoMap'});
  });

  test('CARTO without a key falls back to OpenStreetMap', () async {
    final c = await _container({
      'map_style': 'cartoPositron',
      'map_disabled_providers': <String>[],
    });
    expect(c.read(effectiveMapStyleProvider), MapStyle.osm);
  });

  test('CARTO with a key is used, unless switched off', () async {
    final c = await _container({
      'map_style': 'cartoPositron',
      'map_disabled_providers': <String>[],
    }, cartoKey: 'k');
    expect(c.read(effectiveMapStyleProvider), MapStyle.cartoPositron);
    await c
        .read(disabledMapProvidersProvider.notifier)
        .setEnabled(MapProvider.carto.name, enabled: false);
    expect(c.read(effectiveMapStyleProvider), MapStyle.osm);
  });

  test('keyless styles need no key', () async {
    final c = await _container({'map_style': 'ofmLiberty'});
    expect(c.read(effectiveMapStyleProvider), MapStyle.ofmLiberty);
  });
}
