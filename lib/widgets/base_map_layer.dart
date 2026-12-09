import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_map_vector_tiles/flutter_map_vector_tiles.dart'
    hide Theme;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/map_provider.dart';

/// Identifies the app to tile servers: sent as `flutter_map (<this>)`.
const _userAgentPackageName = 'it.winstriker.zenith';

/// The base map tiles of the style picked in settings (or OpenStreetMap
/// when it isn't available). Place it as the first child of a `FlutterMap`.
class BaseMapLayer extends ConsumerWidget {
  const BaseMapLayer({super.key, this.style});

  /// Draws this style instead of the picked one, with no fallback.
  final MapStyle? style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = this.style;
    final tiles = style == null
        ? ref.watch(mapTilesProvider).value
        : ref.watch(styleTilesProvider(style)).value;
    return switch (tiles) {
      VectorMapTiles(:final vector) => VectorTileLayer(
        tileProviders: vector.providers,
        theme: vector.theme,
        rasterSources: vector.rasterSources,
        sprites: vector.sprites,
        glyphs: vector.glyphs,
        concurrency: 4,
        diskCacheTtl: const Duration(days: 30),
      ),
      // flutter_map's built-in cache honours the servers' caching headers.
      RasterMapTiles(:final style, :final apiKey) => TileLayer(
        urlTemplate: style.url,
        additionalOptions: {'key': ?apiKey},
        // Only servers with @2x tiles: the others would be asked for 4x
        // the tiles, against their usage policies.
        retinaMode:
            style.url.contains('{r}') && RetinaMode.isHighDensity(context),
        maxNativeZoom: style.rasterMaxZoom!,
        userAgentPackageName: _userAgentPackageName,
        tileUpdateTransformer: _currentCameraOnResize(
          MapController.of(context),
        ),
      ),
      null => const Center(child: CircularProgressIndicator()),
    };
  }
}

/// flutter_map emits its first resize event a frame late, carrying the camera
/// from before any move made in `onMapReady` (e.g. fitting a route). The
/// TileLayer then loads and prunes tiles for a view no longer shown, leaving
/// the map grey until the next gesture. Use the camera as it is now instead.
TileUpdateTransformer _currentCameraOnResize(MapController controller) =>
    TileUpdateTransformer.fromHandlers(
      handleData: (event, sink) {
        final e = event.mapEvent;
        if (e is MapEventNonRotatedSizeChange) {
          sink.add(
            TileUpdateEvent(
              mapEvent: MapEventNonRotatedSizeChange(
                source: e.source,
                oldCamera: e.oldCamera,
                camera: controller.camera,
              ),
            ),
          );
        } else if (!event.wasTriggeredByTap()) {
          sink.add(event);
        }
      },
    );
