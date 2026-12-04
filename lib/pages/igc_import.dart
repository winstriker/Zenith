import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_page_route.dart';
import '../models/flight_track.dart';
import '../providers/adsb_providers.dart';
import '../providers/backup_providers.dart';
import '../providers/shared_preferences_provider.dart';
import '../repositories/flight_repository.dart';
import '../services/adsb_flight_importer.dart';
import '../services/adsb_track_source.dart';
import '../services/database.dart';
import '../services/igc_parser.dart';
import '../utils/duration_formatter.dart';
import 'adsb_settings_page.dart';
import 'flight_form_page.dart';

// Importing IGC files, Zenith Soar's flight logs: as a new flight, or as the
// track of a logged one. Either way the file can go on to WeGlide.

/// Remembers the WeGlide switch of the last import.
const _uploadPreference = 'igc_upload_to_weglide';

/// A picked IGC file, read, and whether the user wants it on WeGlide.
class _IgcPick {
  const _IgcPick(this.bytes, this.igc, {required this.upload});
  final Uint8List bytes;
  final IgcFile igc;
  final bool upload;

  String get fileName =>
      '${DateFormat('yyyy-MM-dd').format(igc.date)}-zenith.igc';

  /// The flight the file holds, as the ADS-B import knows flights.
  AdsbFlight get flight => AdsbFlight(
    provider: AdsbProvider.igcFile,
    icao24: '',
    start: igc.takeoff,
    end: igc.landing,
    points: igc.points,
    registration: igc.registration,
    aircraftType: igc.gliderType,
  );
}

/// Picks an IGC file, logs the flight it holds through the flight form, and
/// uploads it to WeGlide when the user asks to.
Future<void> importIgcFlight(BuildContext context, WidgetRef ref) async {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  final upload = ref.read(weglideUploaderProvider);
  final pick = await _pick(context, ref);
  if (pick == null || !context.mounted) return;

  AdsbImportDraft draft;
  try {
    final importer = await ref.read(adsbFlightImporterProvider.future);
    draft = await importer.prepare(pick.flight);
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text('Could not import the flight ($e).')),
    );
    return;
  }
  final saved = await navigator.push<bool>(
    AppPageRoute(builder: (_) => FlightFormPage(adsbImport: draft)),
  );
  if (saved != true) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(const SnackBar(content: Text('Flight imported')));
  if (pick.upload) await _upload(upload, pick, messenger, navigator);
}

/// Picks an IGC file and saves its track as that of [flight], replacing
/// the one it has. Uploads the file to WeGlide when the user asks to.
Future<void> importIgcTrack(
  BuildContext context,
  WidgetRef ref,
  FlightWithStats flight,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  final upload = ref.read(weglideUploaderProvider);
  final repository = ref.read(flightRepositoryProvider);
  final pick = await _pick(context, ref);
  if (pick == null || !context.mounted) return;

  if (flight.dataPoints.isNotEmpty) {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Replace Track'),
        content: const Text(
          'This flight already has a track. The one of the IGC file '
          'replaces it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Replace'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
  }

  try {
    final saved = await repository.replaceTrack(
      flight.flight.id,
      TrackTools.fillAltitudes(pick.igc.points),
      source: AdsbProvider.igcFile.id,
    );
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          'Track saved · ${NumberFormat.decimalPattern().format(saved)} '
          'positions',
        ),
      ),
    );
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text('Could not save the track ($e).')),
    );
    return;
  }
  if (pick.upload) await _upload(upload, pick, messenger, navigator);
}

Future<_IgcPick?> _pick(BuildContext context, WidgetRef ref) async {
  final messenger = ScaffoldMessenger.of(context);
  Uint8List? bytes;
  try {
    bytes = await ref.read(localBackupStoreProvider).pickFile();
  } catch (e) {
    messenger.showSnackBar(
      SnackBar(content: Text('Could not open the file ($e).')),
    );
    return null;
  }
  if (bytes == null || !context.mounted) return null;

  final IgcFile igc;
  try {
    igc = IgcFile.parseBytes(bytes);
  } on IgcFormatException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
    return null;
  }

  final file = bytes;
  final upload = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _IgcReviewSheet(igc: igc),
  );
  return upload == null ? null : _IgcPick(file, igc, upload: upload);
}

Future<void> _upload(
  WeGlideUploader upload,
  _IgcPick pick,
  ScaffoldMessengerState messenger,
  NavigatorState navigator,
) async {
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(const SnackBar(content: Text('Uploading to WeGlide…')));
  try {
    final result = await upload(
      pick.bytes,
      fileName: pick.fileName,
      registration: pick.igc.registration,
      gliderType: pick.igc.gliderType,
    );
    final url = result.flightUrl;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: const Text('Uploaded to WeGlide'),
          action: url == null
              ? null
              : SnackBarAction(
                  label: 'Open',
                  onPressed: () =>
                      launchUrl(url, mode: LaunchMode.externalApplication),
                ),
        ),
      );
  } on AdsbException catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('Not uploaded. ${e.message}'),
          action: e.needsSetup && navigator.mounted
              ? SnackBarAction(
                  label: 'Settings',
                  onPressed: () => navigator.push(
                    AppPageRoute<void>(
                      builder: (_) => const AdsbSettingsPage(),
                    ),
                  ),
                )
              : null,
        ),
      );
  } catch (e) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('Not uploaded to WeGlide ($e).')));
  }
}

/// What the file holds, and the WeGlide switch. Pops whether to upload, or
/// null to drop the file.
class _IgcReviewSheet extends ConsumerStatefulWidget {
  const _IgcReviewSheet({required this.igc});
  final IgcFile igc;

  @override
  ConsumerState<_IgcReviewSheet> createState() => _IgcReviewSheetState();
}

class _IgcReviewSheetState extends ConsumerState<_IgcReviewSheet> {
  late bool _upload =
      ref.read(sharedPreferencesProvider).getBool(_uploadPreference) ?? true;

  static final _date = DateFormat('EEE d MMM y');
  static final _time = DateFormat('HH:mm');
  static final _number = NumberFormat.decimalPattern();

  void _setUpload(bool upload) {
    setState(() => _upload = upload);
    ref.read(sharedPreferencesProvider).setBool(_uploadPreference, upload);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final igc = widget.igc;
    final account = ref.watch(weglideUploadAccountProvider);
    final canUpload = account != null;
    final upload = canUpload && _upload;
    final glider = [?igc.gliderType, ?igc.registration].join(' · ');
    final crew = [?igc.pilot, ?igc.copilot].join(' · ');

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('IGC File', style: theme.textTheme.titleLarge),
            const SizedBox(height: 12),
            _Line(Icons.event, _date.format(igc.takeoff)),
            _Line(
              Icons.schedule,
              '${_time.format(igc.takeoff)} – ${_time.format(igc.landing)} '
              'UTC · '
              '${DurationFormatter.descriptive(igc.landing.difference(igc.takeoff))}',
            ),
            if (glider.isNotEmpty) _Line(Icons.airplanemode_active, glider),
            if (crew.isNotEmpty) _Line(Icons.person_outline, crew),
            _Line(
              Icons.route,
              '${_number.format(igc.points.length)} positions'
              '${igc.recorder == null ? '' : ' · ${igc.recorder}'}',
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: upload,
              onChanged: canUpload ? _setUpload : null,
              title: const Text('Upload to WeGlide'),
              subtitle: Text(
                canUpload
                    ? 'Once saved, as a flight of user ${account.userId}'
                    : 'Switch WeGlide on and enter your account in Track '
                          'Providers',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => Navigator.pop(context, upload),
                  child: const Text('Continue'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.icon, this.text);
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(icon, size: 20, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}
