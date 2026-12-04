import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/services.dart' show appBuildName;
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';

import '../models/flight_track.dart';
import 'adsb_track_source.dart';
import 'aircraft_lookup_service.dart' show planespottersContact;
import 'registry_database.dart';

/// The WeGlide account the user entered: what flight recorders and XCSoar
/// upload with. WeGlide takes the date of birth in place of a password.
class WeGlideAccount {
  const WeGlideAccount({required this.userId, required this.dateOfBirth});
  final int userId;

  /// The day only.
  final DateTime dateOfBirth;

  String get dateOfBirthText => DateFormat('yyyy-MM-dd').format(dateOfBirth);
}

/// A WeGlide user, as WeGlide shows them.
class WeGlideUser {
  const WeGlideUser({required this.id, required this.name, this.club});
  final int id;
  final String name;
  final String? club;
}

/// What an upload to WeGlide came to.
class WeGlideUpload {
  const WeGlideUpload({this.flightId});

  /// The flight WeGlide made of the file, when it says.
  final int? flightId;

  Uri? get flightUrl => flightId == null
      ? null
      : Uri.parse('https://www.weglide.org/flight/$flightId');
}

/// The flights of the user on WeGlide (https://api.weglide.org/redoc).
/// Flights there are public: listing them and their tracks needs only the
/// user's id. The date of birth is for uploads.
class WeGlideSource extends AdsbTrackSource implements PilotFlightSource {
  WeGlideSource({this.account});

  /// Null when the user entered none: then nothing can be listed.
  final WeGlideAccount? account;

  static const _host = 'api.weglide.org';

  /// WeGlide turns away requests whose user agent doesn't look like one of
  /// a browser or a mobile app (plain "Zenith/…" or "Dart/…" get a 403).
  /// This one says what platform the app runs on, and that it is Zenith.
  static String get userAgent =>
      'Mozilla/5.0 ($_platform) Zenith/${appBuildName ?? 'dev'} '
      '(+$planespottersContact)';

  static String get _platform {
    try {
      if (Platform.isAndroid) return 'Linux; Android';
      if (Platform.isIOS) return 'iPhone; CPU iPhone OS like Mac OS X';
      if (Platform.isMacOS) return 'Macintosh; Mac OS X';
      if (Platform.isWindows) return 'Windows NT 10.0';
    } catch (_) {
      // No dart:io (web): fall through.
    }
    return 'X11; Linux x86_64';
  }

  static Map<String, String> get _headers => {
    'User-Agent': userAgent,
    'Accept': 'application/json',
  };

  @override
  AdsbProvider get provider => AdsbProvider.weglide;

  // WeGlide knows neither ICAO addresses nor callsigns.

  @override
  Future<List<AdsbFlight>> flightsOfAircraft(
    http.Client client,
    String icao24,
    AdsbWindow window,
  ) async => const [];

  @override
  Future<List<AdsbFlight>> flightsOfCallsign(
    http.Client client,
    String callsign,
    AdsbWindow window, {
    String? departureIcao,
    String? arrivalIcao,
  }) async => const [];

  static final _day = DateFormat('yyyy-MM-dd');

  @override
  Future<List<AdsbFlight>> flightsOfPilot(
    http.Client client,
    AdsbWindow window,
  ) async {
    final userId = account?.userId;
    if (userId == null) {
      throw const AdsbException(
        'Enter your WeGlide account to list your flights.',
        needsSetup: true,
      );
    }
    // WeGlide files a flight under the local day it took place: a day
    // either side catches those of the UTC days of the window.
    final first = window.from.subtract(const Duration(days: 1));
    final last = window.to.add(const Duration(days: 1));
    final body = await _get(client, '/v1/flight', {
      'user_id_in': '$userId',
      'scoring_date_start': _day.format(first),
      'scoring_date_end': _day.format(last),
      'limit': '100',
      'include_story': 'false',
    });
    if (body is! List) {
      throw const AdsbException("WeGlide sent something that can't be read.");
    }

    final flights = <AdsbFlight>[];
    for (final item in body) {
      final flight = parseFlight(item);
      if (flight != null && window.overlaps(flight.start, flight.end)) {
        flights.add(flight);
      }
    }
    if (flights.isEmpty) return flights;

    // The list doesn't give registrations: the user's latest aircraft do,
    // flight by flight. Without them the import goes on all the same.
    Map<int, String> registrations = const {};
    try {
      registrations = await recentRegistrations(client, userId);
    } catch (_) {}
    return [
      for (final flight in flights)
        registrations[int.tryParse(flight.reference ?? '')] == null
            ? flight
            : AdsbFlight(
                provider: flight.provider,
                icao24: flight.icao24,
                start: flight.start,
                end: flight.end,
                reference: flight.reference,
                aircraftType: flight.aircraftType,
                registration:
                    registrations[int.tryParse(flight.reference ?? '')],
              ),
    ]..sort((a, b) => a.start.compareTo(b.start));
  }

  /// One flight of WeGlide's flight list, or null when it lacks what a
  /// flight needs.
  static AdsbFlight? parseFlight(Object? item) {
    if (item is! Map<String, dynamic>) return null;
    final id = item['id'];
    final start = DateTime.tryParse('${item['takeoff_time']}')?.toUtc();
    final end = DateTime.tryParse('${item['landing_time']}')?.toUtc();
    if (id is! int || start == null || end == null || end.isBefore(start)) {
      return null;
    }
    return AdsbFlight(
      provider: AdsbProvider.weglide,
      icao24: '',
      start: start,
      end: end,
      reference: '$id',
      aircraftType: AdsbTrackSource.text(item['aircraft'], 'name'),
    );
  }

  /// Registration of each of the user's latest flights, by flight id.
  static Future<Map<int, String>> recentRegistrations(
    http.Client client,
    int userId,
  ) async {
    final body = await _get(client, '/v1/user/aircraft/$userId');
    return {
      if (body is List)
        for (final item in body)
          if (item is Map<String, dynamic> &&
              item['id'] is int &&
              AdsbTrackSource.text(item, 'registration') != null)
            item['id'] as int: AdsbTrackSource.text(item, 'registration')!,
    };
  }

  @override
  Future<List<TrackPoint>> track(http.Client client, AdsbFlight flight) async {
    final id = flight.reference;
    if (id == null) {
      throw const AdsbException('WeGlide has no positions for this flight.');
    }
    return parseFlightData(await _get(client, '/v1/flightdata/$id'));
  }

  /// The track in WeGlide's flight data. Times and altitudes come thinned
  /// out to a few thousand, evenly spread; the positions come apart, about
  /// every fix of the file. Evenly spread too, the position of a time is
  /// the one as far along the line.
  static List<TrackPoint> parseFlightData(Object? body) {
    if (body is! Map<String, dynamic>) {
      throw const AdsbException("WeGlide sent something that can't be read.");
    }
    final times = body['time'];
    final altitudes = body['alt'];
    final geometry = body['geom'];
    final coordinates = geometry is Map<String, dynamic>
        ? geometry['coordinates']
        : null;
    if (times is! List || coordinates is! List || coordinates.isEmpty) {
      return const [];
    }
    final n = times.length;
    final c = coordinates.length;
    final points = <TrackPoint>[];
    for (var i = 0; i < n; i++) {
      final time = times[i];
      final at = n == 1 ? 0 : (i * (c - 1) / (n - 1)).round();
      final position = coordinates[at];
      if (time is! num || position is! List || position.length < 2) continue;
      final lon = position[0];
      final lat = position[1];
      if (lon is! num || lat is! num) continue;
      final altitude = altitudes is List && i < altitudes.length
          ? altitudes[i]
          : null;
      points.add(
        TrackPoint(
          time: AdsbTrackSource.fromUnix(time),
          latitude: lat.toDouble(),
          longitude: lon.toDouble(),
          altitude: altitude is num ? altitude.toDouble() : null,
        ),
      );
    }
    return points;
  }

  // ---------------------------------------------------------------------------
  // Account
  // ---------------------------------------------------------------------------

  /// The user with [id]. Null when WeGlide has none; throws an
  /// [AdsbException] when it can't be asked.
  static Future<WeGlideUser?> user(http.Client client, int id) async {
    final Object? body;
    try {
      body = await _get(client, '/v1/user/$id');
    } on _NotFound {
      return null;
    }
    final name = AdsbTrackSource.text(body, 'name');
    if (name == null) return null;
    return WeGlideUser(
      id: id,
      name: name,
      club: AdsbTrackSource.text(
        body is Map<String, dynamic> ? body['club'] : null,
        'name',
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Upload
  // ---------------------------------------------------------------------------

  /// WeGlide's id of the glider type of a flight to upload: the one the
  /// user last flew [registration] as, else the type named [gliderType]
  /// (as an IGC header names it). Null when neither is found: WeGlide then
  /// goes by the file.
  static Future<int?> aircraftId(
    http.Client client, {
    required int userId,
    String? registration,
    String? gliderType,
  }) async {
    String key(String value) =>
        value.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');

    if (registration != null) {
      try {
        final body = await _get(client, '/v1/user/aircraft/$userId');
        final wanted = RegistryDatabase.normalizeRegistration(registration);
        if (body is List) {
          for (final item in body) {
            if (item is! Map<String, dynamic>) continue;
            final own = AdsbTrackSource.text(item, 'registration');
            final aircraft = item['aircraft'];
            if (own != null &&
                RegistryDatabase.normalizeRegistration(own) == wanted &&
                aircraft is Map<String, dynamic> &&
                aircraft['id'] is int) {
              return aircraft['id'] as int;
            }
          }
        }
      } on AdsbException {
        // Try the type.
      }
    }
    if (gliderType == null || key(gliderType).isEmpty) return null;
    try {
      final body = await _get(client, '/v1/aircraft');
      if (body is! List) return null;
      final wanted = key(gliderType);
      for (final item in body) {
        if (item is Map<String, dynamic> &&
            item['id'] is int &&
            key('${item['name']}') == wanted) {
          return item['id'] as int;
        }
      }
    } on AdsbException {
      return null;
    }
    return null;
  }

  /// Uploads [bytes], an IGC file named [fileName], as a flight of
  /// [account]. [aircraftId] is WeGlide's id of the glider type, see
  /// [aircraftId].
  static Future<WeGlideUpload> upload(
    http.Client client, {
    required WeGlideAccount account,
    required Uint8List bytes,
    required String fileName,
    int? aircraftId,
  }) async {
    final request =
        http.MultipartRequest('POST', Uri.https(_host, '/v1/igcfile'))
          ..headers.addAll(_headers)
          ..fields['user_id'] = '${account.userId}'
          ..fields['date_of_birth'] = account.dateOfBirthText
          ..files.add(
            http.MultipartFile.fromBytes('file', bytes, filename: fileName),
          );
    if (aircraftId != null) {
      request.fields['aircraft_id'] = '$aircraftId';
    }
    final http.Response response;
    try {
      response = await http.Response.fromStream(
        await client.send(request).timeout(AdsbTrackSource.timeout),
      ).timeout(AdsbTrackSource.timeout);
    } on TimeoutException {
      throw const AdsbException('WeGlide did not answer in time.');
    } catch (_) {
      throw const AdsbException('WeGlide could not be reached.');
    }
    final body = AdsbTrackSource.tryJson(response);
    if (response.statusCode == 200 || response.statusCode == 201) {
      final first = body is List && body.isNotEmpty ? body.first : body;
      final id = first is Map<String, dynamic> ? first['id'] : null;
      return WeGlideUpload(flightId: id is int ? id : null);
    }
    final reason = _error(body);
    throw AdsbException(
      reason == null
          ? 'WeGlide turned the flight down (${response.statusCode}).'
          : 'WeGlide: $reason',
      // A wrong id or date of birth is fixed in the settings.
      needsSetup:
          reason != null &&
          RegExp('user|birth', caseSensitive: false).hasMatch(reason),
    );
  }

  // ---------------------------------------------------------------------------
  // HTTP
  // ---------------------------------------------------------------------------

  /// "User not found" from `{"error": …}` or FastAPI's `{"detail": …}`.
  static String? _error(Object? body) {
    if (body is! Map<String, dynamic>) return null;
    final error = body['error'] ?? body['detail'];
    if (error is String && error.trim().isNotEmpty) return error.trim();
    if (error is List && error.isNotEmpty) {
      final first = error.first;
      if (first is Map<String, dynamic> && first['msg'] is String) {
        return first['msg'] as String;
      }
    }
    return null;
  }

  static Future<Object?> _get(
    http.Client client,
    String path, [
    Map<String, String>? query,
  ]) async {
    final http.Response response;
    try {
      response = await client
          .get(Uri.https(_host, path, query), headers: _headers)
          .timeout(AdsbTrackSource.timeout);
    } on TimeoutException {
      throw const AdsbException('WeGlide did not answer in time.');
    } catch (_) {
      throw const AdsbException('WeGlide could not be reached.');
    }
    if (response.statusCode == 404) throw const _NotFound();
    if (response.statusCode == 429) {
      throw const AdsbException(
        'WeGlide is getting too many requests. Try again in a while.',
      );
    }
    if (response.statusCode != 200) {
      throw AdsbException(
        'WeGlide answered with an error (${response.statusCode}).',
      );
    }
    final body = AdsbTrackSource.tryJson(response);
    if (body == null) {
      throw const AdsbException("WeGlide sent something that can't be read.");
    }
    return body;
  }
}

class _NotFound extends AdsbException {
  const _NotFound() : super('WeGlide has nothing there.');
}
