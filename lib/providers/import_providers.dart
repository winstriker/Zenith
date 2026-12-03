import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../pages/hsyco_import_page.dart';

/// Somewhere flights can be imported from, listed on the Import Data page.
///
/// To add one: subclass this and list it in [importSourcesProvider].
abstract class ImportSource {
  const ImportSource();

  /// Names the source. Never change it.
  String get id;

  /// What the user knows the source as.
  String get label;

  /// One line on what gets imported, under [label].
  String get description;

  IconData get icon;

  /// The page that sets up the source and runs the import.
  Widget buildPage(BuildContext context);
}

/// A club's Hsyco instance: see [HsycoImportPage].
class HsycoImportSource extends ImportSource {
  const HsycoImportSource();

  static const sourceId = 'hsyco';

  @override
  String get id => sourceId;

  @override
  String get label => 'Hsyco';

  @override
  String get description => 'Download flights from a club account';

  @override
  IconData get icon => Icons.cloud_sync_outlined;

  @override
  Widget buildPage(BuildContext context) => const HsycoImportPage();
}

/// The import sources the Import Data page lists, in order.
final importSourcesProvider = Provider<List<ImportSource>>(
  (ref) => const [HsycoImportSource()],
);
