import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/flight_detection.dart';
import '../models/flight_track.dart' show greatCircleKm;
import '../repositories/flight_repository.dart';
import '../utils/night_time.dart';

final _log = Logger('FlightDetection');

/// Preference with the id of the flight automatic detection is recording:
/// the app's own recorder leaves that one to it.
const detectedFlightKey = 'flight_detection_flight_id';

/// One stay at an airfield: watches the GPS for a take-off, records the
/// flight into the database as a temporary flight, and after landing
/// watches for the next one. Ends once the aircraft is far from every
/// watched airport without flying (driving home, an outlanding), or when
/// stopped.
///
/// Runs in the engine native code starts for detection (see `main.dart`),
/// with the app open or not.
class FlightDetectionSession {
  FlightDetectionSession({
    required this.repository,
    required this.prefs,
    required this.category,
    required this.airports,
    required this.onRecording,
    required this.onRecorded,
    required this.onWatching,
  });

  final FlightRepository repository;
  final SharedPreferences prefs;
  final DetectionCategory category;

  /// The watched airports.
  final List<Airfield> airports;

  /// Once a take-off has been detected.
  final VoidCallback onRecording;

  /// When the flight has been saved as a temporary flight.
  final VoidCallback onRecorded;

  /// Watching for the next take-off, after a flight.
  final VoidCallback onWatching;

  /// Without a flight, detection ends this far from every watched airport
  /// (and from where it started), km. Geofences are 3 km.
  static const leaveRadiusKm = 6.0;

  FlightDetector? _detector;
  int? _flightId;
  StreamSubscription<Position>? _positions;
  Future<void> _writes = Future.value();
  final _done = Completer<void>();
  bool _finishing = false;

  /// Runs until the session ends.
  Future<void> run() async {
    await prefs.reload();
    final active = await repository.activeRecording();
    if (active != null) {
      // Recorded by hand: that recording has the GPS.
      if (active.id != prefs.getInt(detectedFlightKey)) return;
      // Detection was stopped mid-flight (the app killed): carry on.
      _flightId = active.id;
      _detector = FlightDetector(category, airborne: true, airfields: airports);
      onRecording();
    } else {
      _detector = FlightDetector(category, airfields: airports);
    }
    _positions = Geolocator.getPositionStream(locationSettings: _settings)
        .listen(
          _onPosition,
          onError: (Object e) {
            _log.warning('Position stream failed', e);
            unawaited(stop());
          },
        );
    await _done.future;
  }

  /// Ends the session; a flight detected so far is kept.
  Future<void> stop() async {
    if (_finishing) return _done.future;
    _finishing = true;
    await _positions?.cancel();
    final detector = _detector;
    _store(detector?.finish() ?? const []);
    try {
      await _writes;
      if (detector != null) await _endFlight(detector);
    } catch (e, s) {
      _log.severe('Detected flight not saved', e, s);
    }
    if (!_done.isCompleted) _done.complete();
  }

  ({double latitude, double longitude})? _start;

  void _onPosition(Position p) {
    if (_finishing) return;
    // Fixes this rough would read as climbs and descents.
    if (p.accuracy > 50) return;
    _start ??= (latitude: p.latitude, longitude: p.longitude);
    final detector = _detector!;
    _store(
      detector.add(
        DetectorSample(
          time: p.timestamp,
          latitude: p.latitude,
          longitude: p.longitude,
          altitude: p.altitude,
          // Vertical error unknown: trusted; altitude unknown: not.
          altitudeAccuracy: !p.hasAltitude
              ? double.infinity
              : p.hasAltitudeAccuracy
              ? p.altitudeAccuracy
              : null,
          speed: p.speed,
          heading: p.heading,
        ),
      ),
    );
    if (detector.finished) {
      _nextFlight(detector);
    } else if (!detector.hasFlown &&
        ![
          for (final a in airports)
            (latitude: a.latitude, longitude: a.longitude),
          _start!,
        ].any(
          (a) =>
              greatCircleKm(a.latitude, a.longitude, p.latitude, p.longitude) <=
              leaveRadiusKm,
        )) {
      unawaited(stop());
    }
  }

  void _store(List<DetectorSample> samples) {
    if (samples.isEmpty) return;
    _writes = _writes.then((_) async {
      try {
        final id = _flightId ??= await _startFlight();
        for (final s in samples) {
          await repository.addDataPoint(
            flightId: id,
            latitude: s.latitude,
            longitude: s.longitude,
            altitude: s.altitude,
            timestamp: s.time,
            // Tracks store km/h.
            speed: s.speed == null ? null : s.speed! * 3.6,
            heading: s.heading,
          );
        }
      } catch (e, s) {
        _log.severe('Positions not saved', e, s);
      }
    });
  }

  /// Saves the flight [finished] detected, and watches for the next one:
  /// the phone stays at the airfield, so no zone entry would start it.
  void _nextFlight(FlightDetector finished) {
    _detector = FlightDetector(category, airfields: airports);
    _writes = _writes.then((_) async {
      try {
        await _endFlight(finished);
      } catch (e, s) {
        _log.severe('Detected flight not saved', e, s);
      }
      onWatching();
    });
  }

  Future<int> _startFlight() async {
    final id = await repository.startSession();
    await prefs.setInt(detectedFlightKey, id);
    onRecording();
    return id;
  }

  Future<void> _endFlight(FlightDetector detector) async {
    final id = _flightId;
    if (id == null) return;
    // The next take-off is another flight.
    _flightId = null;
    final landings = detector.landings;
    final night = landings
        .where(
          (l) => NightTime.isNight(l.time, (
            latitude: l.latitude,
            longitude: l.longitude,
          )),
        )
        .length;
    final airborneTime = category.logsAirborneTime;
    final kept = await repository.endSession(
      id,
      from: airborneTime ? detector.takeOff : null,
      to: airborneTime ? landings.lastOrNull?.time : null,
      dayLandings: landings.isEmpty ? null : landings.length - night,
      nightLandings: landings.isEmpty ? null : night,
    );
    await prefs.remove(detectedFlightKey);
    if (kept) onRecorded();
  }

  /// The detection engine runs in a foreground service (Android) or with
  /// background location (iOS), so neither needs geolocator's own.
  ///
  /// shortcut: the GPS runs every 2 s for as long as the pilot stays at the
  /// airfield, a few % of battery an hour. Slower fixes while standing still
  /// would save most of it.
  static LocationSettings get _settings =>
      defaultTargetPlatform == TargetPlatform.iOS
      ? AppleSettings(activityType: ActivityType.airborne)
      : AndroidSettings(intervalDuration: const Duration(seconds: 2));
}
