import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart' as logging;

import 'carto_provider.dart';
import 'provider_toggles.dart';
import 'shared_preferences_provider.dart';

final _log = logging.Logger('MapProvider');

/// Who serves a base map. Each can be switched off in the settings, which
/// hides its styles.
enum MapProvider {
  carto('CARTO', '© OpenStreetMap contributors, © CARTO', needsKey: true),
  openFreeMap(
    'OpenFreeMap',
    '© OpenStreetMap contributors, OpenFreeMap © OpenMapTiles',
  ),
  openTopoMap(
    'OpenTopoMap',
    '© OpenStreetMap contributors, SRTM · © OpenTopoMap (CC-BY-SA)',
  ),
  osm('OpenStreetMap', '© OpenStreetMap contributors');

  const MapProvider(this.label, this.attribution, {this.needsKey = false});
  final String label;

  /// Required on the map by the tile licences.
  final String attribution;

  /// Needs the CARTO API key: the only provider that does.
  final bool needsKey;
}

const _cartoGl = 'https://basemaps.cartocdn.com/gl';
const _cartoRaster = 'https://basemaps.cartocdn.com/rastertiles';
const _ofm = 'https://tiles.openfreemap.org/styles';

/// A base map the user can pick: a vector style (a MapLibre `style.json`)
/// or a raster `{z}/{x}/{y}` template. `{key}` is the provider's API key,
/// `{r}` is `@2x` on high density screens.
enum MapStyle {
  cartoVoyager(
    MapProvider.carto,
    'Voyager',
    '$_cartoGl/voyager-gl-style/style.json?key={key}',
  ),
  cartoPositron(
    MapProvider.carto,
    'Positron',
    '$_cartoGl/positron-gl-style/style.json?key={key}',
  ),
  cartoDarkMatter(
    MapProvider.carto,
    'Dark Matter',
    '$_cartoGl/dark-matter-gl-style/style.json?key={key}',
  ),
  cartoVoyagerRaster(
    MapProvider.carto,
    'Voyager Raster',
    '$_cartoRaster/voyager/{z}/{x}/{y}{r}.png?key={key}',
    rasterMaxZoom: 18,
  ),
  cartoLightRaster(
    MapProvider.carto,
    'Light Raster',
    '$_cartoRaster/light_all/{z}/{x}/{y}{r}.png?key={key}',
    rasterMaxZoom: 18,
  ),
  cartoDarkRaster(
    MapProvider.carto,
    'Dark Raster',
    '$_cartoRaster/dark_all/{z}/{x}/{y}{r}.png?key={key}',
    rasterMaxZoom: 18,
  ),
  ofmLiberty(MapProvider.openFreeMap, 'Liberty', '$_ofm/liberty'),
  ofmBright(MapProvider.openFreeMap, 'Bright', '$_ofm/bright'),
  ofmPositron(MapProvider.openFreeMap, 'Positron', '$_ofm/positron'),
  ofmDark(MapProvider.openFreeMap, 'Dark', '$_ofm/dark'),
  ofmFiord(MapProvider.openFreeMap, 'Fiord', '$_ofm/fiord'),
  openTopoMap(
    MapProvider.openTopoMap,
    'Topo',
    'https://tile.opentopomap.org/{z}/{x}/{y}.png',
    rasterMaxZoom: 17,
  ),

  /// OpenStreetMap public tile server. Per the tile usage policy: HTTPS
  /// only, a distinct User-Agent, and no prefetching or offline downloads.
  /// Also the fallback when the picked style can't be drawn.
  osm(
    MapProvider.osm,
    'OpenStreetMap',
    'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    rasterMaxZoom: 19,
  );

  const MapStyle(this.provider, this.label, this.url, {this.rasterMaxZoom});
  final MapProvider provider;
  final String label;
  final String url;

  /// The deepest zoom the raster server has tiles for; null for vector
  /// styles.
  final int? rasterMaxZoom;

  bool get isRaster => rasterMaxZoom != null;
}

class MapStyleNotifier extends Notifier<MapStyle> {
  static const prefsKey = 'map_style';

  /// Older versions only had CARTO Voyager or OpenStreetMap.
  static const _legacyKey = 'map_source';

  @override
  MapStyle build() {
    final prefs = ref.read(sharedPreferencesProvider);
    return MapStyle.values.asNameMap()[prefs.getString(prefsKey)] ??
        (prefs.getString(_legacyKey) == 'osm'
            ? MapStyle.osm
            : MapStyle.ofmLiberty);
  }

  Future<void> set(MapStyle style) async {
    state = style;
    await ref.read(sharedPreferencesProvider).setString(prefsKey, style.name);
  }
}

final mapStyleProvider = NotifierProvider<MapStyleNotifier, MapStyle>(
  MapStyleNotifier.new,
);

/// Map providers (`MapProvider.name`) switched off in the settings. Only
/// OpenFreeMap (the default) and OpenStreetMap (the fallback) start on.
final disabledMapProvidersProvider =
    NotifierProvider<DisabledIdsNotifier, Set<String>>(
      () => DisabledIdsNotifier(disabledMapProvidersKey, {
        MapProvider.carto.name,
        MapProvider.openTopoMap.name,
      }),
    );

/// The style maps use given the saved choice: OpenStreetMap when its
/// provider is switched off or it needs a key there is none of.
final effectiveMapStyleProvider = Provider<MapStyle>((ref) {
  final style = ref.watch(mapStyleProvider);
  final off = ref.watch(disabledMapProvidersProvider);
  final key = ref.watch(cartoApiKeyProvider);
  final usable =
      !off.contains(style.provider.name) &&
      (!style.provider.needsKey || key != null);
  return usable ? style : MapStyle.osm;
});

sealed class MapTiles {
  const MapTiles(this.style);
  final MapStyle style;
}

class VectorMapTiles extends MapTiles {
  const VectorMapTiles(super.style, this.vector);
  final Style vector;
}

class RasterMapTiles extends MapTiles {
  const RasterMapTiles(super.style, {this.apiKey});
  final String? apiKey;
}

/// The tiles of one style, loaded whether or not it is the one picked (the
/// settings previews draw them all). Fails when a vector style can't be
/// loaded; StyleReader keeps loaded ones in a disk cache.
final styleTilesProvider = FutureProvider.family<MapTiles, MapStyle>((
  ref,
  style,
) async {
  final key = style.provider.needsKey ? ref.watch(cartoApiKeyProvider) : null;
  if (style.isRaster) return RasterMapTiles(style, apiKey: key);
  final vector = await StyleReader(
    uri: style.url,
    apiKey: key,
    logger: const Logger.console(),
  ).read();
  return VectorMapTiles(style, vector);
});

/// What the maps draw: the effective style, or OpenStreetMap when that
/// can't be loaded.
final mapTilesProvider = FutureProvider<MapTiles>((ref) async {
  final style = ref.watch(effectiveMapStyleProvider);
  // Until the key is read from the keystore, the style above may be the
  // fallback. If it changes, this provider rebuilds with the real value.
  await ref.read(cartoApiKeyProvider.notifier).loaded;
  if (!ref.mounted) return const RasterMapTiles(MapStyle.osm);
  try {
    return await ref.watch(styleTilesProvider(style).future);
  } catch (e) {
    _log.warning('${style.label} failed to load, using OpenStreetMap: $e');
    return const RasterMapTiles(MapStyle.osm);
  }
});
