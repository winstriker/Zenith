import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/models/flight_detection.dart';

/// A straight-line synthetic track, one fix every 2 s: each leg holds a
/// ground speed (m/s) and a climb rate (m/s) for a while. Heading north, or
/// back south with [back].
class _Track {
  final samples = <DetectorSample>[];
  var _time = DateTime.utc(2026, 6, 1, 9);
  double _lat = 45;
  double altitude = 200;

  _Track leg(
    Duration duration, {
    double speed = 0,
    double climb = 0,
    bool back = false,
  }) {
    for (var t = 0; t < duration.inSeconds; t += 2) {
      _time = _time.add(const Duration(seconds: 2));
      _lat += (back ? -1 : 1) * speed * 2 / 111320;
      altitude += climb * 2;
      samples.add(
        DetectorSample(
          time: _time,
          latitude: _lat,
          longitude: 9,
          altitude: altitude,
          speed: speed,
        ),
      );
    }
    return this;
  }

  _Track still(Duration duration) => leg(duration);

  /// Take-off roll, climb to [to] metres above, cruise, glide back down and
  /// roll out; ends rolling at taxi speed, back over the starting point.
  _Track circuit({double to = 300, bool touchAndGo = false}) {
    leg(const Duration(seconds: 20), speed: 20);
    leg(Duration(seconds: (to / 4).round()), speed: 35, climb: 4);
    leg(const Duration(minutes: 2), speed: 45);
    leg(Duration(seconds: (to / 4).round()), speed: 35, climb: -4, back: true);
    leg(const Duration(minutes: 3), speed: 45, back: true);
    if (touchAndGo) return leg(const Duration(seconds: 10), speed: 25);
    leg(const Duration(seconds: 20), speed: 10, back: true);
    return leg(const Duration(seconds: 20), speed: 5, back: true);
  }
}

class _Result {
  _Result(this.detector, this.stored);
  final FlightDetector detector;
  final List<DetectorSample> stored;
}

/// Where [_Track] starts, at its ground altitude.
const _airfield = (latitude: 45.0, longitude: 9.0, elevation: 200.0);

_Result _run(
  DetectionCategory category,
  List<DetectorSample> samples, {
  List<Airfield> airfields = const [],
}) {
  final detector = FlightDetector(category, airfields: airfields);
  final stored = <DetectorSample>[];
  for (final s in samples) {
    stored.addAll(detector.add(s));
  }
  return _Result(detector, stored);
}

void main() {
  test('a flight starts at the first taxi and ends on block', () {
    final track = _Track()
      ..still(const Duration(minutes: 30)) // at the club
      ..leg(const Duration(minutes: 4), speed: 5) // taxi
      ..still(const Duration(minutes: 3)); // run-up
    final taxiStart = track.samples.length;
    track
      ..circuit()
      ..leg(const Duration(minutes: 2), speed: 4) // taxi in
      ..still(const Duration(minutes: 5));
    final result = _run(DetectionCategory.aeroplane, track.samples);

    final d = result.detector;
    expect(d.hasFlown, isTrue);
    expect(d.finished, isTrue);
    expect(d.landings, hasLength(1));
    // From the first taxi fix (the run-up stop is too short to cut it)…
    expect(result.stored.first.speed, 5);
    expect(result.stored.first.time, track.samples[taxiStart - 120 - 90].time);
    // …to the last moving fix.
    expect(result.stored.last.speed, 4);
    expect(d.takeOff!.isAfter(result.stored.first.time), isTrue);
  });

  test('a car driving past the airfield is not a flight', () {
    final track = _Track()
      ..still(const Duration(minutes: 5))
      ..leg(const Duration(minutes: 10), speed: 30);
    final result = _run(DetectionCategory.aeroplane, track.samples);
    expect(result.detector.hasFlown, isFalse);
    expect(result.stored, isEmpty);
  });

  test('a car driving fast at the airfield is not a flight', () {
    final track = _Track()..leg(const Duration(minutes: 3), speed: 30);
    final result = _run(
      DetectionCategory.glider,
      track.samples,
      airfields: [_airfield],
    );
    expect(result.detector.hasFlown, isFalse);
  });

  test('a car slowly climbing a hill road is not a take-off', () {
    final track = _Track()
      ..still(const Duration(minutes: 5))
      ..leg(const Duration(minutes: 10), speed: 20, climb: 0.25);
    final result = _run(DetectionCategory.aeroplane, track.samples);
    expect(result.detector.hasFlown, isFalse);
  });

  test('touch-and-goes count as landings of the same flight', () {
    final track = _Track()
      ..still(const Duration(minutes: 2))
      ..leg(const Duration(minutes: 1), speed: 5)
      ..circuit(touchAndGo: true)
      ..circuit(touchAndGo: true)
      ..circuit()
      ..still(const Duration(minutes: 5));
    final result = _run(DetectionCategory.aeroplane, track.samples);
    expect(result.detector.landings, hasLength(3));
    expect(result.detector.finished, isTrue);
  });

  test('a full stop and taxi back is still the same flight', () {
    final track = _Track()
      ..still(const Duration(minutes: 2))
      ..leg(const Duration(minutes: 1), speed: 5)
      ..circuit()
      ..leg(const Duration(minutes: 1), speed: 5)
      ..still(const Duration(minutes: 1))
      ..circuit()
      ..still(const Duration(minutes: 5));
    final result = _run(DetectionCategory.aeroplane, track.samples);
    expect(result.detector.landings, hasLength(2));
    expect(result.detector.finished, isTrue);
    // Nothing of the second taxi is lost.
    final times = result.stored.map((s) => s.time).toList();
    for (var i = 1; i < times.length; i++) {
      expect(times[i].difference(times[i - 1]), const Duration(seconds: 2));
    }
  });

  test('a glider winch launch is a take-off', () {
    final track = _Track()
      ..still(const Duration(minutes: 20))
      ..leg(const Duration(seconds: 6), speed: 20)
      ..leg(const Duration(seconds: 40), speed: 28, climb: 8)
      ..leg(const Duration(minutes: 10), speed: 22, climb: -0.5)
      ..leg(const Duration(minutes: 2), speed: 22, climb: -1, back: true)
      ..leg(const Duration(seconds: 10), speed: 4)
      ..still(const Duration(minutes: 5));
    final result = _run(DetectionCategory.glider, track.samples);
    expect(result.detector.hasFlown, isTrue);
    expect(result.detector.landings, hasLength(1));
    expect(result.detector.finished, isTrue);
  });

  test('a glider slow in a headwind while climbing has not landed', () {
    final track = _Track()
      ..still(const Duration(minutes: 1))
      ..leg(const Duration(seconds: 6), speed: 20)
      ..leg(const Duration(seconds: 40), speed: 28, climb: 8)
      // Into a strong wind: barely moving over the ground, but climbing.
      ..leg(const Duration(minutes: 2), speed: 3, climb: 1.5);
    final result = _run(DetectionCategory.glider, track.samples);
    expect(result.detector.airborne, isTrue);
    expect(result.detector.landings, isEmpty);
  });

  test('a helicopter lifting off vertically is a take-off', () {
    final track = _Track()
      ..still(const Duration(minutes: 2))
      ..leg(const Duration(seconds: 40), climb: 2)
      ..leg(const Duration(minutes: 5), speed: 50)
      ..leg(const Duration(seconds: 40), climb: -2)
      ..still(const Duration(minutes: 5));
    final result = _run(DetectionCategory.helicopter, track.samples);
    expect(result.detector.hasFlown, isTrue);
    expect(result.detector.landings, hasLength(1));
  });

  test('finishing before any take-off stores nothing', () {
    final track = _Track()..leg(const Duration(minutes: 5), speed: 5);
    final result = _run(DetectionCategory.aeroplane, track.samples);
    expect(result.detector.finish(), isEmpty);
    expect(result.detector.finished, isTrue);
  });

  test('detection starting in the air picks the flight up', () {
    // Back into the airfield's zone at 600 m, gliding home.
    final track = _Track()..altitude = 800;
    track
      ..leg(const Duration(minutes: 3), speed: 25, climb: -1.5, back: true)
      ..leg(const Duration(minutes: 2), speed: 25, climb: -1, back: true)
      ..leg(const Duration(seconds: 20), speed: 10, back: true)
      ..leg(const Duration(seconds: 20), speed: 4, back: true)
      ..still(const Duration(minutes: 5));
    final result = _run(
      DetectionCategory.glider,
      track.samples,
      airfields: [_airfield],
    );
    final d = result.detector;
    expect(d.hasFlown, isTrue);
    expect(d.takeOff, isNull);
    expect(d.landings, hasLength(1));
    expect(d.finished, isTrue);
    expect(result.stored.first.time, track.samples.first.time);
  });

  test('without a known airfield elevation, a start in the air is no '
      'flight', () {
    final track = _Track()..altitude = 800;
    track
      ..leg(const Duration(minutes: 5), speed: 25, climb: -1.5)
      ..still(const Duration(minutes: 5));
    final result = _run(DetectionCategory.glider, track.samples);
    expect(result.detector.hasFlown, isFalse);
  });

  test(
    'GPS altitude settling after a start in the air is not the take-off',
    () {
      // As recorded on 5 Dec 2026: the GPS just on, a minute of altitudes
      // ~500 m low, then the true one.
      final track = _Track()..altitude = -14 + 200;
      track.leg(const Duration(minutes: 1), speed: 26, climb: -1);
      final settled = track.samples.length;
      track
        ..altitude = 449 + 200
        ..leg(const Duration(minutes: 4), speed: 27, climb: -1.5, back: true)
        ..leg(const Duration(seconds: 20), speed: 10, back: true)
        ..leg(const Duration(seconds: 20), speed: 4, back: true)
        ..still(const Duration(minutes: 5));
      final result = _run(
        DetectionCategory.glider,
        track.samples,
        airfields: [_airfield],
      );
      final d = result.detector;
      expect(d.hasFlown, isTrue);
      // Not when the altitude jumped: unknown.
      expect(d.takeOff, isNull);
      expect(d.landings, hasLength(1));
      // None of the wrong altitudes.
      expect(result.stored.first.time, track.samples[settled].time);
      expect(result.stored.every((s) => s.altitude > 200), isTrue);
    },
  );

  test('GPS altitude settling on the ground is not a take-off', () {
    final track = _Track()..altitude = 200 - 150;
    track.still(const Duration(minutes: 1));
    track
      ..altitude = 200
      ..leg(const Duration(minutes: 2), speed: 20);
    final result = _run(DetectionCategory.glider, track.samples);
    expect(result.detector.hasFlown, isFalse);
  });

  test('altitudes with a large vertical error are not a climb', () {
    final track = _Track()..still(const Duration(minutes: 2));
    final good = track.samples.length;
    track.leg(const Duration(minutes: 1), speed: 20, climb: 5);
    final samples = [
      for (final (i, s) in track.samples.indexed)
        DetectorSample(
          time: s.time,
          latitude: s.latitude,
          longitude: s.longitude,
          altitude: s.altitude,
          altitudeAccuracy: i < good ? 5 : 80,
          speed: s.speed,
        ),
    ];
    final result = _run(DetectionCategory.glider, samples);
    expect(result.detector.hasFlown, isFalse);
  });
}
