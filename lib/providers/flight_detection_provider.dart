import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../core/app_info.dart';
import '../models/flight_detection.dart';
import '../repositories/flight_repository.dart';
import '../services/database.dart';
import '../services/flight_detection_session.dart';
import 'database_provider.dart';
import 'shared_preferences_provider.dart';

final _log = Logger('FlightDetection');

@immutable
class FlightDetectionSettings {
  const FlightDetectionSettings({
    this.enabled = false,
    this.category = DetectionCategory.aeroplane,
    this.tapToArm = false,
    this.airportIds = const [],
  });

  final bool enabled;
  final DetectionCategory category;

  /// Android: at an airfield, a notification starts detection when tapped,
  /// instead of detection starting by itself. For phones that stop apps
  /// starting in the background.
  final bool tapToArm;

  /// Airports the pilot added to the watched ones, newest last.
  final List<int> airportIds;

  FlightDetectionSettings copyWith({
    bool? enabled,
    DetectionCategory? category,
    bool? tapToArm,
    List<int>? airportIds,
  }) => FlightDetectionSettings(
    enabled: enabled ?? this.enabled,
    category: category ?? this.category,
    tapToArm: tapToArm ?? this.tapToArm,
    airportIds: airportIds ?? this.airportIds,
  );
}

class FlightDetectionSettingsNotifier
    extends Notifier<FlightDetectionSettings> {
  static const enabledKey = 'flight_detection_enabled';
  static const categoryKey = 'flight_detection_category';
  static const tapToArmKey = 'flight_detection_tap_to_arm';
  static const airportsKey = 'flight_detection_airports';

  @override
  FlightDetectionSettings build() {
    final prefs = ref.read(sharedPreferencesProvider);
    return FlightDetectionSettings(
      enabled: prefs.getBool(enabledKey) ?? false,
      // Zenith Soar is for gliders only.
      category: isSoarFlavor
          ? DetectionCategory.glider
          : DetectionCategory.byName(prefs.getString(categoryKey)) ??
                DetectionCategory.aeroplane,
      tapToArm: prefs.getBool(tapToArmKey) ?? false,
      airportIds: [
        for (final id in prefs.getStringList(airportsKey) ?? const <String>[])
          ?int.tryParse(id),
      ],
    );
  }

  Future<void> setEnabled(bool enabled) async {
    state = state.copyWith(enabled: enabled);
    await ref.read(sharedPreferencesProvider).setBool(enabledKey, enabled);
  }

  Future<void> setCategory(DetectionCategory category) async {
    state = state.copyWith(category: category);
    await ref
        .read(sharedPreferencesProvider)
        .setString(categoryKey, category.name);
  }

  Future<void> setTapToArm(bool tapToArm) async {
    state = state.copyWith(tapToArm: tapToArm);
    await ref.read(sharedPreferencesProvider).setBool(tapToArmKey, tapToArm);
  }

  Future<void> addAirport(int id) => _setAirports({...state.airportIds, id});

  Future<void> removeAirport(int id) =>
      _setAirports({...state.airportIds}..remove(id));

  Future<void> _setAirports(Set<int> ids) async {
    state = state.copyWith(airportIds: ids.toList());
    await ref.read(sharedPreferencesProvider).setStringList(airportsKey, [
      for (final id in ids) '$id',
    ]);
  }
}

final flightDetectionSettingsProvider =
    NotifierProvider<FlightDetectionSettingsNotifier, FlightDetectionSettings>(
      FlightDetectionSettingsNotifier.new,
    );

/// An airport detection watches, and whether the pilot added it (rather
/// than it being one of the most used in the logbook).
typedef WatchedAirport = ({Airport airport, bool added});

/// iOS monitors at most 20 regions per app; Android keeps to the same.
const maxWatchedAirports = 20;

/// How many of the airports most used in the logbook are watched.
const _logbookAirports = 10;

/// The airports detection watches: the pilot's own, then the ones most used
/// in the logbook. Only those with a position.
final watchedAirportsProvider = FutureProvider<List<WatchedAirport>>((
  ref,
) async {
  final added = ref.watch(
    flightDetectionSettingsProvider.select((s) => s.airportIds),
  );
  final db = ref.watch(databaseProvider);
  final used = await db
      .customSelect(
        'SELECT airport FROM ('
        'SELECT departure AS airport FROM flights WHERE departure IS NOT NULL '
        'UNION ALL '
        'SELECT arrival AS airport FROM flights WHERE arrival IS NOT NULL'
        ') GROUP BY airport ORDER BY COUNT(*) DESC LIMIT $_logbookAirports',
        readsFrom: {db.flights},
      )
      .get();
  final ids = {
    ...added,
    for (final row in used) row.read<int>('airport'),
  }.take(maxWatchedAirports).toList();
  final airports = {
    for (final a
        in await (db.select(db.airports)..where(
              (a) =>
                  a.id.isIn(ids) &
                  a.latitudeDeg.isNotNull() &
                  a.longitudeDeg.isNotNull(),
            ))
            .get())
      a.id: a,
  };
  return [
    for (final id in ids)
      if (airports[id] case final airport?)
        (airport: airport, added: added.contains(id)),
  ];
});

/// The native side of automatic detection (MainActivity.kt,
/// AppDelegate.swift): the geofences around the watched airports, and the
/// engine detection runs in.
abstract final class FlightDetectionChannel {
  static const _channel = MethodChannel('zenith/flight_detection');

  static bool get supported =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// Watches [airports]; none stops watching.
  static Future<void> watch(List<Airport> airports, {required bool tapToArm}) =>
      _channel.invokeMethod('watch', {
        'airports': [
          for (final a in airports)
            {
              'name': a.icaoCode ?? a.ident ?? a.name ?? 'the airfield',
              'latitude': a.latitudeDeg,
              'longitude': a.longitudeDeg,
            },
        ],
        'tapToArm': tapToArm,
      });

  /// Whether detection is running: watching for a take-off or recording.
  static Future<bool> isRunning() async =>
      supported && (await _channel.invokeMethod<bool>('isRunning') ?? false);

  /// Starts detection now, wherever the aircraft is.
  static Future<void> start() => _channel.invokeMethod('start');

  /// Stops detection; a flight detected so far is kept.
  static Future<void> stop() => _channel.invokeMethod('stop');

  /// Whether Android lets the app run in the background unrestricted:
  /// needed for detection to start by itself. Always true on iOS.
  static Future<bool> batteryUnrestricted() async =>
      !Platform.isAndroid ||
      (await _channel.invokeMethod<bool>('batteryUnrestricted') ?? false);

  static Future<void> requestBatteryExemption() =>
      _channel.invokeMethod('requestBatteryExemption');
}

/// Keeps the native geofences in step with the settings and the logbook.
/// Listen to it for as long as the app runs.
final flightDetectionSyncProvider = Provider<void>((ref) {
  if (!FlightDetectionChannel.supported) return;
  final settings = ref.watch(flightDetectionSettingsProvider);
  final watched = settings.enabled
      ? ref.watch(watchedAirportsProvider).value
      : const <WatchedAirport>[];
  if (watched == null) return;
  unawaited(
    FlightDetectionChannel.watch(
      [for (final w in watched) w.airport],
      tapToArm: settings.tapToArm,
    ).catchError((Object e) => _log.warning('Geofences not set', e)),
  );
});

/// Runs automatic detection in the engine native code starts for it, and
/// again whenever native code asks: one session at a time. The engine is
/// kept for as long as the app's process lives.
Future<void> runFlightDetection(ProviderContainer container) async {
  const channel = MethodChannel('zenith/flight_detection_engine');
  FlightDetectionSession? session;

  Future<void> runOnce() async {
    if (session != null) return;
    try {
      // The app may have changed them from its own engine.
      await container.read(sharedPreferencesProvider).reload();
      container
        ..invalidate(flightDetectionSettingsProvider)
        ..invalidate(watchedAirportsProvider);
      final settings = container.read(flightDetectionSettingsProvider);
      final airports = await container.read(watchedAirportsProvider.future);
      final current = session = FlightDetectionSession(
        repository: container.read(flightRepositoryProvider),
        prefs: container.read(sharedPreferencesProvider),
        category: settings.category,
        airports: [
          for (final w in airports)
            (
              latitude: w.airport.latitudeDeg!,
              longitude: w.airport.longitudeDeg!,
              elevation: switch (w.airport.elevationFt) {
                final ft? => ft * 0.3048,
                null => null,
              },
            ),
        ],
        onRecording: () => unawaited(channel.invokeMethod('recording')),
        onRecorded: () => unawaited(channel.invokeMethod('recorded')),
        onWatching: () => unawaited(channel.invokeMethod('watching')),
      );
      await current.run();
    } catch (e, s) {
      _log.severe('Detection failed', e, s);
    } finally {
      session = null;
      await channel.invokeMethod('done');
    }
  }

  channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'start':
        unawaited(runOnce());
      case 'stop':
        if (session case final running?) {
          await running.stop();
        } else {
          await channel.invokeMethod('done');
        }
    }
  });
  await runOnce();
}
