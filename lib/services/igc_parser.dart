import 'dart:convert';
import 'dart:typed_data';

import '../models/flight_track.dart';

/// The file could not be read as an IGC file. [message] is meant to be shown
/// to the user.
class IgcFormatException implements Exception {
  const IgcFormatException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// What an IGC flight log (FAI's format, written by flight recorders,
/// XCSoar, LXNAV, SeeYou...) says of a flight.
class IgcFile {
  const IgcFile({
    required this.date,
    required this.points,
    this.pilot,
    this.copilot,
    this.gliderType,
    this.registration,
    this.competitionId,
    this.recorder,
  });

  /// The UTC day of the first fix.
  final DateTime date;

  /// The fixes, in order, one per second at most. At least two.
  final List<TrackPoint> points;

  final String? pilot;
  final String? copilot;

  /// As written in the header ("Duo Discus").
  final String? gliderType;

  /// The glider ID of the header, usually its registration ("D-1557").
  final String? registration;
  final String? competitionId;

  /// The flight recorder or app that wrote the file.
  final String? recorder;

  DateTime get start => points.first.time;
  DateTime get end => points.last.time;

  /// Ground speed above which a glider is taken to be flying, km/h.
  static const flyingKmh = 30.0;

  /// For how long it has to keep it, so that a gust of GPS noise isn't a
  /// take-off.
  static const _sustained = Duration(seconds: 20);

  /// When the glider took off: the first fix from which it kept flying
  /// speed. The start of the file when it never did.
  DateTime get takeoff => _flying(points)?.time ?? start;

  /// When it landed: the last fix up to which it kept flying speed.
  DateTime get landing => _flying(points.reversed.toList())?.time ?? end;

  /// The first of [points] from which the speed stays above [flyingKmh]
  /// for [_sustained], walking the list in its order.
  static TrackPoint? _flying(List<TrackPoint> points) {
    bool fast(TrackPoint p) => (p.speed ?? 0) > flyingKmh;
    for (var i = 0; i < points.length; i++) {
      if (!fast(points[i])) continue;
      var held = true;
      for (var j = i + 1; j < points.length; j++) {
        if (points[j].time.difference(points[i].time).abs() > _sustained) {
          break;
        }
        if (!fast(points[j])) {
          held = false;
          break;
        }
      }
      if (held) return points[i];
    }
    return null;
  }

  /// Reads [bytes], an IGC file. Throws [IgcFormatException] when it isn't
  /// one, or has no track.
  static IgcFile parseBytes(Uint8List bytes) =>
      // IGC is ASCII; Latin-1 never fails on whatever else a header holds.
      parse(latin1.decode(bytes, allowInvalid: true));

  /// See [parseBytes].
  static IgcFile parse(String text) {
    DateTime? date;
    String? pilot;
    String? copilot;
    String? gliderType;
    String? registration;
    String? competitionId;
    String? recorder;
    final fixes = <_Fix>[];

    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trimRight();
      if (line.length < 2) continue;
      switch (line[0]) {
        case 'H':
          final code = line.length >= 5 ? line.substring(2, 5) : '';
          final value = _headerValue(line);
          switch (code) {
            case 'DTE':
              date ??= _date(line);
            case 'PLT':
              pilot ??= value;
            case 'CM2':
              copilot ??= value;
            case 'GTY':
              gliderType ??= value;
            case 'GID':
              registration ??= value;
            case 'CID':
              competitionId ??= value;
            case 'FTY':
              recorder ??= value;
          }
        case 'B':
          final fix = _Fix.parse(line);
          if (fix != null) fixes.add(fix);
      }
    }

    if (date == null) {
      throw const IgcFormatException(
        "This isn't an IGC file: it doesn't say the date of the flight.",
      );
    }
    if (fixes.length < 2) {
      throw const IgcFormatException('The IGC file has no track.');
    }

    // Fixes carry only the time of day: a flight past midnight UTC goes on
    // into the next day. A step back of a few minutes is a recorder writing
    // a fix out of order, not a new day.
    final points = <TrackPoint>[];
    var day = date;
    int? previous;
    for (final fix in fixes) {
      if (previous != null && previous - fix.seconds > 12 * 3600) {
        day = day.add(const Duration(days: 1));
      }
      previous = fix.seconds;
      points.add(fix.toPoint(day));
    }
    final track = TrackTools.fillSpeeds(TrackTools.clean(points));
    if (track.length < 2) {
      throw const IgcFormatException('The IGC file has no track.');
    }
    return IgcFile(
      date: date,
      points: track,
      pilot: pilot,
      copilot: copilot,
      gliderType: gliderType,
      registration: registration,
      competitionId: competitionId,
      recorder: recorder,
    );
  }

  /// [points] (at least one) as an IGC file, the way a non-approved recorder
  /// writes it: GNSS altitude only, metres.
  // shortcut: no G (security) record, so the file isn't valid for badges or
  // records; adding one needs an IGC-approved recorder and its signing key.
  static String write(
    List<TrackPoint> points, {
    required String recorder,
    String? pilot,
    String? gliderType,
    String? registration,
  }) {
    String pad(num n, int width) => n.toString().padLeft(width, '0');
    // Degrees, then thousandths of a minute: "4441045N".
    String coord(double value, int width, String positive, String negative) {
      final thousandths = (value.abs() * 60000).round();
      return '${pad(thousandths ~/ 60000, width)}'
          '${pad(thousandths % 60000, 5)}${value < 0 ? negative : positive}';
    }

    String altitude(double metres) {
      final m = metres.round().clamp(-9999, 99999);
      return m < 0 ? '-${pad(-m, 4)}' : pad(m, 5);
    }

    // Header values sit on one line each.
    String header(String? value) =>
        (value ?? '').replaceAll(RegExp(r'\s'), ' ');

    final day = points.first.time.toUtc();
    return [
      'AXZN001',
      'HFDTEDATE:${pad(day.day, 2)}${pad(day.month, 2)}'
          '${pad(day.year % 100, 2)},01',
      'HFPLTPILOTINCHARGE:${header(pilot)}',
      'HFGTYGLIDERTYPE:${header(gliderType)}',
      'HFGIDGLIDERID:${header(registration)}',
      'HFDTMGPSDATUM:WGS84',
      'HFFTYFRTYPE:${header(recorder)}',
      for (final p in points)
        () {
          final t = p.time.toUtc();
          final alt = p.altitude;
          return 'B${pad(t.hour, 2)}${pad(t.minute, 2)}${pad(t.second, 2)}'
              '${coord(p.latitude, 2, 'N', 'S')}'
              '${coord(p.longitude, 3, 'E', 'W')}'
              '${alt == null ? 'V' : 'A'}00000${altitude(alt ?? 0)}';
        }(),
      '',
    ].join('\r\n');
  }

  /// "HFGTYGLIDERTYPE:Duo Discus" → "Duo Discus". Null when empty or a
  /// placeholder.
  static String? _headerValue(String line) {
    final colon = line.indexOf(':');
    if (colon < 0) return null;
    final value = line.substring(colon + 1).trim();
    if (value.isEmpty || const {'-', 'NIL', 'NKN'}.contains(value)) {
      return null;
    }
    return value;
  }

  /// "HFDTE230926" or "HFDTEDATE:230926,01" → 23 September 2026.
  static DateTime? _date(String line) {
    final match = RegExp(
      r'(\d{2})(\d{2})(\d{2})',
    ).firstMatch(line.substring(5));
    if (match == null) return null;
    final day = int.parse(match[1]!);
    final month = int.parse(match[2]!);
    final year = int.parse(match[3]!);
    if (day < 1 || day > 31 || month < 1 || month > 12) return null;
    // Two digits: GPS recorders date from the eighties at the earliest.
    return DateTime.utc(year < 80 ? 2000 + year : 1900 + year, month, day);
  }
}

/// One B record: `B HHMMSS DDMMmmm N DDDMMmmm E V PPPPP GGGGG`.
class _Fix {
  const _Fix(
    this.seconds,
    this.latitude,
    this.longitude,
    this.pressureAltitude,
    this.gnssAltitude,
    this.valid,
  );

  /// Of the UTC day.
  final int seconds;
  final double latitude;
  final double longitude;
  final int? pressureAltitude;
  final int? gnssAltitude;

  /// A 3D fix ('A'), rather than 2D ('V').
  final bool valid;

  static final _pattern = RegExp(
    r'^B(\d{2})(\d{2})(\d{2})(\d{2})(\d{5})([NS])(\d{3})(\d{5})([EW])([AV])'
    r'([-\d]\d{4})?([-\d]\d{4})?',
  );

  static _Fix? parse(String line) {
    final m = _pattern.firstMatch(line);
    if (m == null) return null;
    final h = int.parse(m[1]!);
    final min = int.parse(m[2]!);
    final s = int.parse(m[3]!);
    if (h > 23 || min > 59 || s > 59) return null;
    var lat = int.parse(m[4]!) + int.parse(m[5]!) / 60000;
    var lon = int.parse(m[7]!) + int.parse(m[8]!) / 60000;
    if (m[6] == 'S') lat = -lat;
    if (m[9] == 'W') lon = -lon;
    return _Fix(
      h * 3600 + min * 60 + s,
      lat,
      lon,
      int.tryParse(m[11] ?? ''),
      int.tryParse(m[12] ?? ''),
      m[10] == 'A',
    );
  }

  TrackPoint toPoint(DateTime day) {
    // GNSS altitude is above the geoid, pressure altitude above the 1013 hPa
    // level. The GNSS one is the truer, when the fix is a 3D one: recorders
    // without a fix write zero.
    final gnss = gnssAltitude;
    final altitude = valid && gnss != null && gnss != 0
        ? gnss
        : pressureAltitude ?? gnss;
    return TrackPoint(
      time: day.add(Duration(seconds: seconds)),
      latitude: latitude,
      longitude: longitude,
      altitude: altitude?.toDouble(),
    );
  }
}
