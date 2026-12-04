import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/app_page_route.dart';
import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../providers/import_providers.dart';
import '../widgets/page_title.dart';

/// Where flights are imported from: every source in [importSourcesProvider].
class ImportPage extends ConsumerWidget {
  const ImportPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sources = ref.watch(importSourcesProvider);
    return Scaffold(
      floatingActionButtonLocation: closeFabLocation,
      floatingActionButton: FloatingActionButton(
        heroTag: closeFabHeroTag,
        tooltip: 'Close',
        onPressed: () => Navigator.pop(context),
        child: const Icon(Icons.close),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        children: [
          const PageTitle(
            'Import Data',
            belowCloseButton: true,
            horizontalPadding: 0,
          ),
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (final (i, source) in sources.indexed) ...[
                  if (i > 0) const Divider(height: 1, indent: 72),
                  ListTile(
                    leading: Icon(
                      source.icon,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    title: Text(source.label),
                    subtitle: Text(source.description),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.push(
                      context,
                      AppPageRoute<void>(builder: source.buildPage),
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
