import 'package:flutter/foundation.dart';

import 'flight_track.dart' show greatCircleKm;

/// What automatic flight detection is tuned for. Zenith Soar detects
/// gliders only; Zenith, aeroplanes or helicopters.
enum DetectionCategory {
  aeroplane(
    'Aeroplane',
    liftOffSpeed: 18, // 35 kt
    climbHeight: 90, // 300 ft
    stopSpeed: 12, // 23 kt
    stopWindow: Duration(seconds: 15),
  ),

  /// shortcut: a helicopter can take off and hover without moving, so its
  /// take-off is told by height alone and a long, still hover reads as a
  /// landing. A barometer (and rotor vibration) would tell them apart.
  helicopter(
    'Helicopter',
    liftOffSpeed: 0,
    climbHeight: 60, // 200 ft
    stopSpeed: 1,
    stopWindow: Duration(seconds: 60),
  ),
  glider(
    'Glider',
    liftOffSpeed: 13, // 25 kt
    climbHeight: 90,
    stopSpeed: 5, // 10 kt
    stopWindow: Duration(seconds: 10),
  );

  const DetectionCategory(
    this.label, {
    required this.liftOffSpeed,
    required this.climbHeight,
    required this.stopSpeed,
    required this.stopWindow,
  });

  final String label;

  /// Ground speed, m/s, an aircraft climbing away has at least.
  final double liftOffSpeed;

  /// Height above where it was on the ground, metres, that confirms a
  /// take-off. GPS altitude only: high enough to stay clear of its noise.
  final double climbHeight;

  /// Ground speed, m/s, below which for [stopWindow], level, it has landed.
  final double stopSpeed;
  final Duration stopWindow;

  /// Gliders log take-off to landing (FCL.050); the others block time.
  bool get logsAirborneTime => this == glider;

  static DetectionCategory? byName(String? name) =>
      values.where((c) => c.name == name).firstOrNull;
}

/// A watched airfield; [elevation] in metres above sea level, when known.
typedef Airfield = ({double latitude, double longitude, double? elevation});

/// One GPS fix.
@immutable
class DetectorSample {
  const DetectorSample({
    required this.time,
    required this.latitude,
    required this.longitude,
    required this.altitude,
    this.altitudeAccuracy,
    this.speed,
    this.heading,
  });

  final DateTime time;
  final double latitude;
  final double longitude;

  /// Metres, as the GPS gives it: differences between fixes, and the height
  /// above a known airfield, give or take the geoid.
  final double altitude;

  /// Vertical error, metres; null when the GPS doesn't say.
  final double? altitudeAccuracy;

  /// Ground speed, m/s; null when the GPS doesn't know it.
  final double? speed;

  /// Degrees.
  final double? heading;

  /// Vertical error, metres, beyond which a fix's altitude isn't used.
  static const maxAltitudeError = 30.0;

  /// Whether [altitude] can be trusted for the ground, climbs and landings.
  bool get altitudeReliable =>
      altitudeAccuracy == null || altitudeAccuracy! <= maxAltitudeError;

  DetectorSample _withSpeed(double speed) => DetectorSample(
    time: time,
    latitude: latitude,
    longitude: longitude,
    altitude: altitude,
    altitudeAccuracy: altitudeAccuracy,
    speed: speed,
    heading: heading,
  );
}

/// Tells take-offs and landings from a stream of GPS fixes, and which fixes
/// make up the flight. Pure: feeds nothing anywhere, so it can be tested
/// with synthetic tracks.
///
/// Before the first take-off it keeps the fixes, so that once it is sure the
/// aircraft is flying the track can start where it started moving (off
/// block), taxi included. After a landing it keeps them again until it
/// either takes off again (full stop, taxi back: the same flight) or stands
/// still, which ends the flight where it stopped moving (on block).
class FlightDetector {
  /// [airborne]: picks up a flight already in the air, as when detection
  /// restarts mid-flight. [airfields]: the watched ones, whose elevation
  /// tells a flight detection started in the air (see [aloftHeight]).
  FlightDetector(
    this.category, {
    bool airborne = false,
    this.airfields = const [],
  }) : _airborne = airborne,
       _flown = airborne;

  final DetectionCategory category;
  final List<Airfield> airfields;

  /// Faster than this, m/s (5 kt), the aircraft is moving rather than
  /// standing or being walked around.
  static const movingSpeed = 2.5;

  /// Below this height above the ground, metres, it is on the ground (GPS
  /// noise included).
  static const groundHeight = 15.0;

  /// A take-off must have left the ground within this: a car slowly
  /// climbing a hill road next to the airfield doesn't.
  static const climbTime = Duration(minutes: 3);

  /// A stop at least this long before moving again is where the flight
  /// starts: a run-up or a wait at the holding point is shorter.
  static const offBlockGap = Duration(minutes: 15);

  /// How far back before take-off fixes are kept.
  static const maxPreRoll = Duration(minutes: 45);

  /// Standing still this long after landing ends the flight.
  static const stillToEnd = Duration(minutes: 3);

  /// Moving this long after landing without taking off again (driving
  /// home, a glider retrieve) ends the flight at the landing.
  static const maxAfterLanding = Duration(minutes: 20);

  /// Touch-and-goes are only counted within this of a known ground point,
  /// kilometres.
  static const _stripRadiusKm = 3.0;

  /// Faster than this, m/s, between two fixes, the GPS altitude is settling
  /// (a cold start, out of a hangar), not the aircraft climbing: a winch
  /// launch peaks well below it.
  static const maxClimbRate = 50.0;

  /// Detection that starts in the air (back into an airfield's zone after
  /// a tow or a cross-country) has no ground to measure a climb from: this
  /// high above the nearest airfield's elevation, metres, at flying speed
  /// for [aloftTime], it is flying. Generous: GPS altitude is above the
  /// ellipsoid on Android, up to about 100 m off sea level.
  ///
  /// shortcut: a car on a mountain road this far above the airfield, at
  /// flying speed for [aloftTime], would read as a flight.
  static const aloftHeight = 200.0;
  static const aloftTime = Duration(seconds: 30);

  /// At least this fast, m/s (25 kt), for [aloftHeight]: a helicopter's
  /// lift-off speed is none.
  static const aloftSpeed = 13.0;

  /// The airfield whose elevation is used must be within this, km.
  static const _aloftRadiusKm = 6.0;

  bool _airborne;
  bool _flown;
  bool _finished = false;

  /// Fixes not handed out yet: before take-off, and since the last landing.
  final _pending = <DetectorSample>[];

  /// The last fixes in the air, for the landing check.
  final _recent = <DetectorSample>[];

  /// Altitude of the ground where the aircraft is standing or taxiing.
  double? _groundAltitude;

  /// Where it has been on the ground, with the ground's altitude: the
  /// runways a touch-and-go can be seen on.
  final _strips = <DetectorSample>[];

  /// The fix where it came down to a runway in the air, for a touch-and-go.
  DetectorSample? _low;
  DetectorSample? _lowStrip;
  DetectorSample? _last;

  /// The last fix with a reliable altitude, to tell the GPS settling.
  DetectorSample? _lastAltitude;

  /// The first of the fixes high above the airfield at flying speed, up to
  /// now, on the ground.
  DetectorSample? _aloft;

  /// The first of the fixes standing level up to now, on the ground.
  DetectorSample? _level;
  static const _levelTime = Duration(seconds: 30);

  /// Whether it has taken off at least once: there is a flight.
  bool get hasFlown => _flown;
  bool get airborne => _airborne;

  /// Whether the flight is over (or there was none and [finish] was called).
  bool get finished => _finished;

  /// First lift-off: null when detection started in the air.
  DateTime? takeOff;

  /// Where it touched down, in order: full stops and touch-and-goes.
  final landings = <DetectorSample>[];

  /// The last fix handed out: on block, when [finished].
  DetectorSample? lastStored;

  /// Takes the next fix; returns the fixes to store as the flight's track
  /// (none while it isn't sure there is a flight).
  List<DetectorSample> add(DetectorSample raw) {
    if (_finished) return const [];
    final previous = _last;
    // iOS gives -1 when it doesn't know.
    final known = raw.speed != null && raw.speed! >= 0;
    final sample = known
        ? raw
        : raw._withSpeed(
            previous == null
                ? 0
                : _speedBetween(previous, raw) ?? previous.speed ?? 0,
          );
    _last = sample;
    final stored = _airborne ? _inAir(sample) : _onGround(sample);
    if (sample.altitudeReliable) _lastAltitude = sample;
    if (stored.isNotEmpty) lastStored = stored.last;
    return stored;
  }

  /// Ends detection now: what was pending after a landing up to the last
  /// movement is returned, what was pending before any take-off is dropped.
  List<DetectorSample> finish() {
    if (_finished) return const [];
    _finished = true;
    if (!_flown || _airborne) return const [];
    final stored = _untilLastMove();
    if (stored.isNotEmpty) lastStored = stored.last;
    return stored;
  }

  List<DetectorSample> _onGround(DetectorSample s) {
    _pending.add(s);
    if (!_flown) {
      while (s.time.difference(_pending.first.time) > maxPreRoll) {
        _pending.removeAt(0);
      }
    }
    if (s.altitudeReliable) {
      if (_climbedAway(s) case final stored?) return stored;
    }

    if (_flown) {
      final landed = landings.last.time;
      final lastMove =
          _pending.lastOrNullWhere((p) => p.speed! >= movingSpeed)?.time ??
          landed;
      if (s.time.difference(lastMove) >= stillToEnd ||
          s.time.difference(landed) >= maxAfterLanding) {
        return finish();
      }
    }
    return const [];
  }

  /// Follows the ground under [s], a fix with a reliable altitude; returns
  /// the fixes to store if it has taken off, or is found flying.
  List<DetectorSample>? _climbedAway(DetectorSample s) {
    final before = _lastAltitude;
    if (before != null && _verticalRate(before, s).abs() > maxClimbRate) {
      // The GPS altitude settling: the ground measured so far, and the
      // altitudes of the fixes before, were wrong.
      _groundAltitude = null;
      _level = null;
      _aloft = null;
      if (!_flown) _pending.removeRange(0, _pending.length - 1);
    }

    // The ground follows slow fixes near it, and jumps to wherever the
    // aircraft has been standing level for a while (a car parked up a hill
    // road). Not to slow fixes far from it: a helicopter lifting off.
    final level = _level;
    if (level == null ||
        s.speed! >= movingSpeed ||
        (s.altitude - level.altitude).abs() > 5) {
      _level = s;
    }
    final ground = _groundAltitude;
    if (ground == null || s.time.difference(_level!.time) >= _levelTime) {
      _groundAltitude = s.altitude;
    } else if (s.speed! < movingSpeed &&
        (s.altitude - ground).abs() < groundHeight) {
      _groundAltitude = ground * 0.9 + s.altitude * 0.1;
    }

    final groundNow = _groundAltitude!;
    if (s.altitude - groundNow >= category.climbHeight &&
        s.speed! >= category.liftOffSpeed) {
      // When it left the ground: the last fix near it.
      final liftOff = _pending.lastWhere(
        (p) => p.altitudeReliable && p.altitude - groundNow < groundHeight,
        orElse: () => _pending.first,
      );
      if (s.time.difference(liftOff.time) <= climbTime &&
          liftOff != _pending.first) {
        _strips.add(
          DetectorSample(
            time: liftOff.time,
            latitude: liftOff.latitude,
            longitude: liftOff.longitude,
            altitude: groundNow,
          ),
        );
        takeOff ??= liftOff.time;
        return _liftedOff(s, _flown ? List.of(_pending) : _fromOffBlock());
      }
    }

    final field = _fieldElevation(s);
    if (field != null &&
        s.speed! >= category.liftOffSpeed &&
        s.speed! >= aloftSpeed &&
        s.altitude - field >= aloftHeight) {
      final since = _aloft ??= s;
      if (s.time.difference(since.time) >= aloftTime) {
        // Detection started in the air: the take-off was missed, the
        // flight starts here.
        final from = _pending.indexOf(since);
        return _liftedOff(
          s,
          _flown ? List.of(_pending) : _pending.sublist(from < 0 ? 0 : from),
        );
      }
    } else {
      _aloft = null;
    }
    return null;
  }

  List<DetectorSample> _liftedOff(
    DetectorSample s,
    List<DetectorSample> stored,
  ) {
    _flown = true;
    _airborne = true;
    _aloft = null;
    _pending.clear();
    _recent
      ..clear()
      ..add(s);
    return stored;
  }

  /// Elevation of the nearest airfield to [s] that has one, if near.
  double? _fieldElevation(DetectorSample s) {
    double? elevation;
    var nearest = _aloftRadiusKm;
    for (final a in airfields) {
      if (a.elevation == null) continue;
      final km = greatCircleKm(
        a.latitude,
        a.longitude,
        s.latitude,
        s.longitude,
      );
      if (km <= nearest) {
        nearest = km;
        elevation = a.elevation;
      }
    }
    return elevation;
  }

  static double _verticalRate(DetectorSample a, DetectorSample b) {
    final seconds = b.time.difference(a.time).inMilliseconds / 1000;
    return seconds <= 0 ? 0 : (b.altitude - a.altitude) / seconds;
  }

  List<DetectorSample> _inAir(DetectorSample s) {
    _recent.add(s);
    while (s.time.difference(_recent.first.time) > category.stopWindow * 2) {
      _recent.removeAt(0);
    }

    // A touch-and-go: down to a runway it has been on, then up again.
    if (category != DetectionCategory.helicopter && s.altitudeReliable) {
      final strip = _lowStrip ?? _stripNear(s);
      if (strip != null) {
        final height = s.altitude - strip.altitude;
        if (height < groundHeight) {
          _low ??= s;
          _lowStrip = strip;
        } else if (_low != null && height >= 3 * groundHeight) {
          landings.add(_low!);
          _low = null;
          _lowStrip = null;
        } else if (_low == null) {
          _lowStrip = null;
        }
      }
    }

    // A full stop: slow and level for a while.
    final window = [
      for (final p in _recent)
        if (s.time.difference(p.time) <= category.stopWindow) p,
    ];
    final covered =
        s.time.difference(_recent.first.time) >= category.stopWindow;
    if (covered && window.every((p) => p.speed! < category.stopSpeed)) {
      final altitudes = window.map((p) => p.altitude);
      final spread =
          altitudes.reduce((a, b) => a > b ? a : b) -
          altitudes.reduce((a, b) => a < b ? a : b);
      if (spread < 10) {
        landings.add(_low ?? window.first);
        _low = null;
        _lowStrip = null;
        _airborne = false;
        _groundAltitude = s.altitude;
        _level = null;
        _strips.add(s);
        _pending.clear();
      }
    }
    return [s];
  }

  /// Before the first take-off: from the first movement after the last long
  /// stop.
  List<DetectorSample> _fromOffBlock() {
    var start = 0;
    DateTime? lastMoving;
    for (var i = 0; i < _pending.length; i++) {
      final p = _pending[i];
      if (p.speed! < movingSpeed) continue;
      if (lastMoving == null || p.time.difference(lastMoving) >= offBlockGap) {
        start = i;
      }
      lastMoving = p.time;
    }
    return _pending.sublist(start);
  }

  /// After a landing: up to where it last moved.
  List<DetectorSample> _untilLastMove() {
    final last = _pending.lastIndexWhere((p) => p.speed! >= movingSpeed);
    return _pending.sublist(0, last + 1);
  }

  DetectorSample? _stripNear(DetectorSample s) => _strips
      .where(
        (strip) =>
            greatCircleKm(
              strip.latitude,
              strip.longitude,
              s.latitude,
              s.longitude,
            ) <=
            _stripRadiusKm,
      )
      .firstOrNull;

  static double? _speedBetween(DetectorSample a, DetectorSample b) {
    final seconds = b.time.difference(a.time).inMilliseconds / 1000;
    if (seconds <= 0) return null;
    return greatCircleKm(a.latitude, a.longitude, b.latitude, b.longitude) *
        1000 /
        seconds;
  }
}

extension on List<DetectorSample> {
  DetectorSample? lastOrNullWhere(bool Function(DetectorSample) test) {
    for (var i = length - 1; i >= 0; i--) {
      if (test(this[i])) return this[i];
    }
    return null;
  }
}
