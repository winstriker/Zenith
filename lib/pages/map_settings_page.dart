import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';

import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../providers/carto_provider.dart';
import '../providers/map_provider.dart';
import '../widgets/base_map_layer.dart';
import '../widgets/map_attribution.dart';
import '../widgets/page_title.dart';
import '../widgets/secret_status.dart';
import '../widgets/section_header.dart';

/// Previews shown over the same spot, with water, towns and relief.
const _previewCenter = LatLng(45.95, 9.25);

/// Which base map the app draws, which providers it may come from, and the
/// CARTO API key.
class MapSettingsPage extends ConsumerWidget {
  const MapSettingsPage({super.key});

  /// Whether a key is saved once the dialog closes.
  static Future<bool> _editApiKey(
    BuildContext context,
    WidgetRef ref, {
    required bool isSet,
  }) async {
    final result = await showDialog<_ApiKeyResult>(
      context: context,
      builder: (_) => _ApiKeyDialog(isSet: isSet),
    );
    final notifier = ref.read(cartoApiKeyProvider.notifier);
    switch (result) {
      case null:
        return isSet;
      case _ApiKeyRemove():
        await notifier.clearKey();
        return false;
      case _ApiKeySave(:final key):
        await notifier.setKey(key);
        return true;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cartoKey = ref.watch(cartoApiKeyProvider);
    final picked = ref.watch(mapStyleProvider);
    final style = ref.watch(effectiveMapStyleProvider);
    final off = ref.watch(disabledMapProvidersProvider);
    final styles = [
      for (final s in MapStyle.values)
        if (!off.contains(s.provider.name)) s,
    ];
    // A style is usable, but the maps fell back to OpenStreetMap.
    final failed =
        style != MapStyle.osm &&
        ref.watch(mapTilesProvider).value?.style == MapStyle.osm;

    Future<void> pick(MapStyle s) async {
      if (s.provider.needsKey && cartoKey == null) {
        if (!await _editApiKey(context, ref, isSet: false)) return;
      }
      await ref.read(mapStyleProvider.notifier).set(s);
    }

    void setProvider(MapProvider p, bool on) => ref
        .read(disabledMapProvidersProvider.notifier)
        .setEnabled(p.name, enabled: on);

    return Scaffold(
      floatingActionButtonLocation: closeFabLocation,
      floatingActionButton: FloatingActionButton(
        heroTag: closeFabHeroTag,
        tooltip: 'Close',
        onPressed: () => Navigator.pop(context),
        child: const Icon(Icons.close),
      ),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          0,
          16,
          8 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          const PageTitle('Map', belowCloseButton: true, horizontalPadding: 0),
          SizedBox(
            height: 196,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: styles.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) => _StylePreview(
                style: styles[i],
                // The saved pick stays highlighted while it falls back, so
                // the user sees what they chose.
                selected: styles[i] == picked,
                locked: styles[i].provider.needsKey && cartoKey == null,
                onTap: () => pick(styles[i]),
              ),
            ),
          ),
          if (style != picked || failed)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Text(
                failed
                    ? "${style.label} couldn't be loaded, so OpenStreetMap is "
                          'shown instead. Check the API key and your '
                          'connection.'
                    : '${picked.label} is not available, so OpenStreetMap '
                          'is shown instead.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          const SizedBox(height: 8),
          const SectionHeader(title: 'Providers', uppercase: true),
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (final (i, p) in MapProvider.values.indexed) ...[
                  if (i > 0) const Divider(height: 1, indent: 16),
                  SwitchListTile(
                    value: !off.contains(p.name),
                    // The fallback: always there.
                    onChanged: p == MapProvider.osm
                        ? null
                        : (on) => setProvider(p, on),
                    title: Text(p.label),
                    subtitle: Text(switch (p) {
                      MapProvider.carto => 'Vector and raster · needs a key',
                      MapProvider.openFreeMap => 'Vector · no key needed',
                      MapProvider.openTopoMap =>
                        'Raster topographic · no key needed',
                      MapProvider.osm => 'Raster · used when others fail',
                    }),
                  ),
                  if (p.needsKey && !off.contains(p.name))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Row(
                        children: [
                          Icon(
                            Icons.vpn_key_outlined,
                            size: 20,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'API key',
                                  style: theme.textTheme.labelMedium,
                                ),
                                SecretStatus(isSet: cartoKey != null),
                              ],
                            ),
                          ),
                          FilledButton.tonal(
                            onPressed: () => _editApiKey(
                              context,
                              ref,
                              isSet: cartoKey != null,
                            ),
                            child: Text(cartoKey != null ? 'Change' : 'Add'),
                          ),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A live, still miniature of [style] at [_previewCenter], selectable like
/// the theme previews.
class _StylePreview extends ConsumerWidget {
  const _StylePreview({
    required this.style,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final MapStyle style;
  final bool selected;

  /// Needs a key there is none of: no tiles loaded, a tap asks for it.
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final failed = !locked && ref.watch(styleTilesProvider(style)).hasError;
    final placeholder = locked || failed;

    return Semantics(
      button: true,
      selected: selected,
      label: '${style.provider.label} ${style.label} map',
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: Column(
          children: [
            Container(
              width: 120,
              height: 152,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(18),
              ),
              // Painted over the content: no layout shift when selected.
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: selected ? cs.primary : cs.outlineVariant,
                  width: selected ? 3 : 1,
                ),
              ),
              child: placeholder
                  ? Icon(
                      locked ? Icons.lock_outline : Icons.cloud_off,
                      color: cs.onSurfaceVariant,
                    )
                  : IgnorePointer(
                      child: FlutterMap(
                        options: const MapOptions(
                          initialCenter: _previewCenter,
                          initialZoom: 9,
                          interactionOptions: InteractionOptions(
                            flags: InteractiveFlag.none,
                          ),
                        ),
                        children: [
                          BaseMapLayer(style: style),
                          // Required by the tile licences on every map;
                          // release only, as MapAttribution.
                          if (kReleaseMode)
                            Align(
                              alignment: Alignment.bottomLeft,
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                                child: Text(
                                  style.provider.attribution,
                                  style: mapCreditStyle(
                                    context,
                                  ).copyWith(fontSize: 7),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
            const SizedBox(height: 8),
            Text(
              style.label,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: selected ? cs.primary : null,
              ),
            ),
            Text(
              style.provider.label,
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

sealed class _ApiKeyResult {
  const _ApiKeyResult();
}

class _ApiKeySave extends _ApiKeyResult {
  const _ApiKeySave(this.key);
  final String key;
}

class _ApiKeyRemove extends _ApiKeyResult {
  const _ApiKeyRemove();
}

class _ApiKeyDialog extends StatefulWidget {
  const _ApiKeyDialog({required this.isSet});

  /// Whether a key is saved already. It is never shown: a new one
  /// replaces it.
  final bool isSet;

  @override
  State<_ApiKeyDialog> createState() => _ApiKeyDialogState();
}

class _ApiKeyDialogState extends State<_ApiKeyDialog> {
  final _controller = TextEditingController();
  bool _show = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final key = _controller.text.trim();
    if (key.isEmpty) {
      setState(() => _error = 'Paste your API key');
      return;
    }
    Navigator.pop(context, _ApiKeySave(key));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.isSet ? 'Change CARTO API Key' : 'CARTO API Key'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        obscureText: !_show,
        decoration: InputDecoration(
          hintText: widget.isSet
              ? 'Paste a new key to replace the saved one'
              : 'Paste your API key',
          border: const OutlineInputBorder(),
          errorText: _error,
          suffixIcon: IconButton(
            tooltip: _show ? 'Hide' : 'Show',
            icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
            onPressed: () => setState(() => _show = !_show),
          ),
        ),
        onSubmitted: (_) => _save(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (widget.isSet)
          TextButton(
            onPressed: () => Navigator.pop(context, const _ApiKeyRemove()),
            child: const Text('Remove'),
          ),
        FilledButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
