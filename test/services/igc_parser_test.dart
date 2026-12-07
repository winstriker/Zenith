import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/models/flight_track.dart';
import 'package:zenith/services/igc_parser.dart';

/// "B" + hhmmss + position + validity + pressure and GNSS altitudes.
String _b(
  String time, {
  String lat = '4441040N',
  String lon = '01044400E',
  int pressure = 47,
  int gnss = 47,
  String valid = 'A',
}) =>
    'B$time$lat$lon$valid'
    '${pressure.toString().padLeft(5, '0')}${gnss.toString().padLeft(5, '0')}';

/// Fixes every [step] seconds from [from] (seconds of the day), moving north
/// by [latStep] thousandths of a minute each.
List<String> _fixes(int from, int count, {int step = 3, int latStep = 0}) => [
  for (var i = 0; i < count; i++)
    () {
      final s = (from + i * step) % 86400;
      final time =
          '${(s ~/ 3600).toString().padLeft(2, '0')}'
          '${(s % 3600 ~/ 60).toString().padLeft(2, '0')}'
          '${(s % 60).toString().padLeft(2, '0')}';
      final minutes = 41040 + i * latStep;
      return _b(
        time,
        lat: '44${minutes.toString().padLeft(5, '0')}N',
        gnss: 47 + i,
      );
    }(),
];

void main() {
  group('IgcFile.parse', () {
    test('reads the header and the fixes, as XCSoar writes them', () {
      final igc = IgcFile.parse(
        [
          'AXCSROB',
          'HFDTE230926',
          'HFPLTPILOTINCHARGE:ROBERTO ZECCHI',
          'HFCM2CREW2:',
          'HFGTYGLIDERTYPE:Duo Discus',
          'HFGIDGLIDERID:D-1557',
          'HFCIDCOMPETITIONID:',
          'HFFTYFRTYPE:XCSOAR,XCSOAR iOS 7.45.1',
          'I023638FXA3940SIU',
          // Written before the first fix, as XCSoar does.
          'B1241304441045N01044394EA000470004700000',
          'F123831',
          'B1238314440897N01044298EA000490004900000',
          'B1238344440897N01044298EA000490005000000',
        ].join('\r\n'),
      );
      expect(igc.date, DateTime.utc(2026, 9, 23));
      expect(igc.pilot, 'ROBERTO ZECCHI');
      expect(igc.copilot, isNull);
      expect(igc.gliderType, 'Duo Discus');
      expect(igc.registration, 'D-1557');
      expect(igc.competitionId, isNull);
      expect(igc.recorder, 'XCSOAR,XCSOAR iOS 7.45.1');

      // In time order: the early fix goes last.
      expect(
        [for (final p in igc.points) p.time],
        [
          DateTime.utc(2026, 9, 23, 12, 38, 31),
          DateTime.utc(2026, 9, 23, 12, 38, 34),
          DateTime.utc(2026, 9, 23, 12, 41, 30),
        ],
      );
      final first = igc.points.first;
      expect(first.latitude, closeTo(44 + 40.897 / 60, 1e-9));
      expect(first.longitude, closeTo(10 + 44.298 / 60, 1e-9));
      expect(first.altitude, 49);
      expect(igc.points[1].altitude, 50, reason: 'GNSS altitude');
      expect(first.speed, isNotNull);
    });

    test('reads the long form of the date and southern/western fixes', () {
      final igc = IgcFile.parse(
        [
          'HFDTEDATE:010127,01',
          _b('100000', lat: '3330000S', lon: '07040000W'),
          _b('100001', lat: '3330001S', lon: '07040000W'),
        ].join('\n'),
      );
      expect(igc.date, DateTime.utc(2027));
      expect(igc.points.first.latitude, closeTo(-33.5, 1e-9));
      expect(igc.points.first.longitude, closeTo(-70 - 40 / 60, 1e-9));
    });

    test('goes on into the next day past midnight UTC', () {
      final igc = IgcFile.parse(
        ['HFDTE311226', _b('235958'), _b('000001')].join('\n'),
      );
      expect(igc.points.last.time, DateTime.utc(2027, 1, 1, 0, 0, 1));
    });

    test('takes the pressure altitude without a 3D fix', () {
      final igc = IgcFile.parse(
        [
          'HFDTE230926',
          _b('100000', pressure: 300, gnss: 0),
          _b('100001', pressure: 310, gnss: 290, valid: 'V'),
        ].join('\n'),
      );
      expect([for (final p in igc.points) p.altitude], [300, 310]);
    });

    test('turns down what is not an IGC file', () {
      expect(() => IgcFile.parse('hello'), throwsA(isA<IgcFormatException>()));
      expect(
        () => IgcFile.parse('HFDTE230926\n${_b('100000')}'),
        throwsA(isA<IgcFormatException>()),
      );
    });

    test('works out take-off and landing from the ground speed', () {
      // 60 s still, 10 min at about 90 km/h (75 m every 3 s), 60 s still.
      const still = 20;
      final lines = [
        'HFDTE230926',
        ..._fixes(36000, still),
        ..._fixes(36000 + still * 3, 200, latStep: 40),
      ];
      // Still again where it stopped.
      final stop = lines.last.substring(7, 24);
      for (var i = 0; i < still; i++) {
        final s = 36000 + (still + 200 + i) * 3;
        lines.add(
          'B${(s ~/ 3600).toString().padLeft(2, '0')}'
          '${(s % 3600 ~/ 60).toString().padLeft(2, '0')}'
          '${(s % 60).toString().padLeft(2, '0')}${stop}A0004700047',
        );
      }
      final igc = IgcFile.parse(lines.join('\n'));
      expect(igc.start, DateTime.utc(2026, 9, 23, 10));
      expect(
        igc.takeoff.difference(DateTime.utc(2026, 9, 23, 10, 1)).abs(),
        lessThanOrEqualTo(const Duration(seconds: 3)),
      );
      expect(
        igc.landing.difference(DateTime.utc(2026, 9, 23, 10, 11)).abs(),
        lessThanOrEqualTo(const Duration(seconds: 3)),
      );
      expect(igc.end, DateTime.utc(2026, 9, 23, 10, 11, 57));
    });
  });

  test('IgcFile.write reads back as it was written, past midnight', () {
    final points = [
      for (var i = 0; i < 4; i++)
        TrackPoint(
          time: DateTime.utc(2026, 9, 23, 23, 59, 58).add(Duration(seconds: i)),
          latitude: -44.69 + i / 1000,
          longitude: -10.74,
          altitude: i == 3 ? -12 : 470.0 + i,
        ),
    ];
    final text = IgcFile.write(
      points,
      recorder: 'Zenith Soar',
      pilot: 'Nico\nC.',
      gliderType: 'Duo Discus',
      registration: 'D-1557',
    );
    expect(text, contains('B2359584441400S01044400WA0000000470\r\n'));
    final igc = IgcFile.parse(text);
    expect(igc.pilot, 'Nico C.');
    expect(igc.registration, 'D-1557');
    expect(igc.points.map((p) => p.time), points.map((p) => p.time));
    expect(igc.points.last.altitude, -12);
    for (var i = 0; i < 4; i++) {
      expect(igc.points[i].latitude, closeTo(points[i].latitude, 1e-5));
      expect(igc.points[i].longitude, closeTo(-10.74, 1e-5));
    }
  });
}
