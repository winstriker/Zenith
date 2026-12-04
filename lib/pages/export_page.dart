import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:share_plus/share_plus.dart';

import '../core/app_info.dart';
import '../core/app_page_route.dart';
import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../providers/database_provider.dart';
import '../providers/user_provider.dart';
import '../repositories/flight_repository.dart';
import '../services/data_export_service.dart';
import '../widgets/page_title.dart';
import 'pdf_export_settings_page.dart';

class ExportPage extends ConsumerStatefulWidget {
  const ExportPage({super.key});

  @override
  ConsumerState<ExportPage> createState() => _ExportPageState();
}

class _ExportPageState extends ConsumerState<ExportPage> {
  static final _log = Logger('Export');

  /// The format being exported, if any: one at a time.
  DataExportFormat? _exporting;

  Future<void> _export(DataExportFormat format) async {
    setState(() => _exporting = format);
    try {
      final flights = await ref
          .read(flightRepositoryProvider)
          .allRecordedFlights();
      if (flights.isEmpty) {
        _showSnack('No flights to export');
        return;
      }
      final crew = await ref
          .read(databaseProvider)
          .getCrewForFlights(flights.map((f) => f.flight.id));
      final selfPicName = ref.read(picNameModeProvider) == PicNameMode.self
          ? 'SELF'
          : (ref.read(userSignatureNameProvider) ?? '');
      final content = switch (format) {
        DataExportFormat.csv => DataExportService.buildCsv(
          flights,
          crewByFlight: crew,
          selfPicName: selfPicName,
        ),
        DataExportFormat.json => DataExportService.buildJson(
          flights,
          crewByFlight: crew,
          selfPicName: selfPicName,
        ),
      };
      final file = await DataExportService.write(content, format);
      _log.info('Logbook ${format.name} written to ${file.path}');
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: format.mimeType)],
          subject: 'Logbook export',
        ),
      );
    } catch (e, st) {
      _log.severe('${format.name} export failed', e, st);
      _showSnack('Export failed: $e');
    } finally {
      if (mounted) setState(() => _exporting = null);
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Widget _dataTile({
    required DataExportFormat format,
    required IconData icon,
    required String title,
    required String? subtitle,
  }) {
    final busy = _exporting == format;
    return Card(
      child: ListTile(
        enabled: _exporting == null,
        leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
        title: Text(title),
        subtitle: subtitle == null ? null : Text(subtitle),
        trailing: busy
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.ios_share),
        onTap: () => _export(format),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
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
            'Export Data',
            belowCloseButton: true,
            horizontalPadding: 0,
          ),
          Card(
            child: ListTile(
              leading: Icon(
                Icons.picture_as_pdf_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: const Text('PDF'),
              subtitle: const Text(
                isSoarFlavor
                    ? '2026 EASA Part-SFCL compliant'
                    : '2026 EASA Part-FCL compliant',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                AppPageRoute<void>(
                  builder: (_) => const PdfExportSettingsPage(),
                ),
              ),
            ),
          ),
          _dataTile(
            format: DataExportFormat.csv,
            icon: Icons.table_chart_outlined,
            title: 'CSV',
            subtitle: null,
          ),
          _dataTile(
            format: DataExportFormat.json,
            icon: Icons.data_object,
            title: 'JSON',
            subtitle: null,
          ),
        ],
      ),
    );
  }
}
