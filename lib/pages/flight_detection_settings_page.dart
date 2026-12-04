import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';

import '../core/app_info.dart';
import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../models/flight_detection.dart';
import '../providers/flight_detection_provider.dart';
import '../providers/licence_providers.dart';
import '../services/database.dart';
import '../widgets/airport_search_dialog.dart';
import '../widgets/page_title.dart';
import '../widgets/section_header.dart';

/// Automatic flight detection: whether it is on, what it is tuned for and
/// which airfields it watches.
class FlightDetectionSettingsPage extends ConsumerStatefulWidget {
  const FlightDetectionSettingsPage({super.key});

  @override
  ConsumerState<FlightDetectionSettingsPage> createState() =>
      _FlightDetectionSettingsPageState();
}

class _FlightDetectionSettingsPageState
    extends ConsumerState<FlightDetectionSettingsPage> {
  // Null until known.
  bool? _alwaysLocation;
  bool? _notifications;
  bool? _batteryUnrestricted;
  bool _running = false;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _refresh();
    // Permissions are granted in the system settings meanwhile.
    _lifecycle = AppLifecycleListener(onResume: _refresh);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final location = await Geolocator.checkPermission();
    final notifications = await ref
        .read(currencyReminderServiceProvider)
        .areEnabled();
    final battery = await FlightDetectionChannel.batteryUnrestricted();
    final running = await FlightDetectionChannel.isRunning();
    if (!mounted) return;
    setState(() {
      _alwaysLocation = location == LocationPermission.always;
      _notifications = notifications;
      _batteryUnrestricted = battery;
      _running = running;
    });
  }

  /// Asks for location all the time: on Android 11+ and iOS, only after
  /// "while in use" has been granted.
  Future<void> _requestLocation() async {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.whileInUse) {
      permission = await Geolocator.requestPermission();
    }
    if (permission != LocationPermission.always) {
      await Geolocator.openAppSettings();
    }
    await _refresh();
  }

  Future<void> _requestNotifications() async {
    final granted = await ref
        .read(currencyReminderServiceProvider)
        .requestPermission();
    if (!granted) await Geolocator.openAppSettings();
    await _refresh();
  }

  Future<void> _requestBattery() async {
    await FlightDetectionChannel.requestBatteryExemption();
    await _refresh();
  }

  Future<void> _setEnabled(bool enabled) async {
    await ref
        .read(flightDetectionSettingsProvider.notifier)
        .setEnabled(enabled);
    if (!enabled) {
      if (_running) await FlightDetectionChannel.stop();
      await _refresh();
      return;
    }
    if (_alwaysLocation != true) await _requestLocation();
    if (_notifications != true) {
      await ref.read(currencyReminderServiceProvider).requestPermission();
    }
    await _refresh();
  }

  Future<void> _startNow() async {
    await FlightDetectionChannel.start();
    await _refresh();
    if (!mounted) return;
  }

  Future<void> _stop() async {
    await FlightDetectionChannel.stop();
    await _refresh();
  }

  Future<void> _addAirport() async {
    final airport = await showDialog<Airport>(
      context: context,
      builder: (_) => const AirportSearchDialog(title: 'Watch Airfield'),
    );
    if (airport == null) return;
    if (!mounted) return;
    if (airport.latitudeDeg == null || airport.longitudeDeg == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('This airfield has no position: it can\'t be watched'),
        ),
      );
      return;
    }
    await ref
        .read(flightDetectionSettingsProvider.notifier)
        .addAirport(airport.id);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final settings = ref.watch(flightDetectionSettingsProvider);
    final notifier = ref.read(flightDetectionSettingsProvider.notifier);
    final enabled = settings.enabled;
    final watched = ref.watch(watchedAirportsProvider).value;
    final android = Platform.isAndroid;

    Widget warning(String title, String subtitle, VoidCallback onAllow) =>
        ListTile(
          leading: Icon(Icons.warning_amber, color: cs.error),
          title: Text(title),
          subtitle: Text(subtitle),
          trailing: TextButton(onPressed: onAllow, child: const Text('Allow')),
        );

    final warnings = [
      if (_alwaysLocation == false)
        warning(
          'Location all the time',
          'Needed to notice you reached an airfield with Zenith closed.',
          _requestLocation,
        ),
      if (_notifications == false)
        warning(
          'Notifications are blocked',
          'Zenith tells you when it is watching and when a flight was '
              'recorded.',
          _requestNotifications,
        ),
      if (android && !settings.tapToArm && _batteryUnrestricted == false)
        warning(
          'Battery optimisation is on',
          'Android won\'t let detection start by itself until Zenith may '
              'run in the background.',
          _requestBattery,
        ),
    ];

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
          24 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          const PageTitle(
            'Flight Detection',
            belowCloseButton: true,
            horizontalPadding: 0,
          ),
          Card(
            child: Column(
              children: [
                SwitchListTile(
                  secondary: Icon(
                    enabled ? Icons.flight_takeoff : Icons.airplanemode_off,
                    color: cs.primary,
                  ),
                  title: const Text('Detect flights'),
                  value: enabled,
                  onChanged: _setEnabled,
                ),
                if (enabled)
                  for (final tile in warnings) ...[
                    const Divider(height: 1, indent: 16),
                    tile,
                  ],
                if (enabled) ...[
                  const Divider(height: 1, indent: 16),
                  if (_running)
                    ListTile(
                      leading: Icon(Icons.radar, color: cs.primary),
                      title: const Text('Detection is running'),
                      trailing: TextButton(
                        onPressed: _stop,
                        child: const Text('Stop'),
                      ),
                    )
                  else
                    ListTile(
                      leading: Icon(Icons.play_arrow, color: cs.primary),
                      title: const Text('Start detecting'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: _startNow,
                    ),
                ],
              ],
            ),
          ),
          IgnorePointer(
            ignoring: !enabled,
            child: AnimatedOpacity(
              opacity: enabled ? 1 : 0.5,
              duration: const Duration(milliseconds: 150),
              child: Column(
                children: [
                  const SizedBox(height: 8),
                  const SectionHeader(title: 'Aircraft', uppercase: true),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: isSoarFlavor
                          ? Text(
                              '$appName detects gliders: winch, aerotow and '
                              'self-launch. Flights are timed from take-off '
                              'to landing, and the track keeps the ground '
                              'roll.',
                              style: theme.textTheme.bodyMedium,
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                SegmentedButton<DetectionCategory>(
                                  segments: const [
                                    ButtonSegment(
                                      value: DetectionCategory.aeroplane,
                                      label: Text('Aeroplane'),
                                      icon: Icon(Icons.flight),
                                    ),
                                    ButtonSegment(
                                      value: DetectionCategory.helicopter,
                                      label: Text('Helicopter'),
                                      icon: Icon(Icons.air),
                                    ),
                                  ],
                                  selected: {settings.category},
                                  onSelectionChanged: (s) =>
                                      notifier.setCategory(s.single),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  settings.category ==
                                          DetectionCategory.helicopter
                                      ? 'Told by height alone, '
                                            'a hover can count as a landing'
                                      : 'From the first taxi to '
                                            'stop after landing (block '
                                            'time)',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                  if (android) ...[
                    const SizedBox(height: 8),
                    Card(
                      child: SwitchListTile(
                        secondary: Icon(
                          Icons.touch_app_outlined,
                          color: cs.primary,
                        ),
                        title: const Text('Tap to start'),
                        subtitle: const Text(
                          'For aggressive OEMs \n'
                          'like Xiaomi, Huawei...',
                        ),
                        value: settings.tapToArm,
                        onChanged: notifier.setTapToArm,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  SectionHeader(
                    title: 'Airfields',
                    uppercase: true,
                    trailing: watched == null
                        ? null
                        : Text(
                            '${watched.length} / $maxWatchedAirports',
                            style: theme.textTheme.bodySmall,
                          ),
                  ),
                  Card(
                    child: Column(
                      children: [
                        for (final w
                            in watched ?? const <WatchedAirport>[]) ...[
                          ListTile(
                            leading: Icon(
                              w.added ? Icons.push_pin_outlined : Icons.history,
                              color: cs.primary,
                            ),
                            title: Text(
                              w.airport.name ?? "",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              [
                                ?w.airport.ident,
                                if (!w.added) 'from your logbook',
                              ].join(' · '),
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: w.added
                                ? IconButton(
                                    tooltip: 'Stop watching',
                                    icon: const Icon(Icons.close),
                                    onPressed: () =>
                                        notifier.removeAirport(w.airport.id),
                                  )
                                : null,
                          ),
                          const Divider(height: 1, indent: 72),
                        ],
                        ListTile(
                          enabled:
                              watched == null ||
                              watched.length < maxWatchedAirports,
                          leading: Icon(Icons.add, color: cs.primary),
                          title: const Text('Add airfield'),
                          onTap: _addAirport,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
