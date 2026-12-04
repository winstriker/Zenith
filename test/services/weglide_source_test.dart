import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zenith/services/adsb_track_source.dart';
import 'package:zenith/services/weglide_source.dart';

// Real answers of WeGlide (4 December 2026), shortened.

/// https://api.weglide.org/v1/flight?user_id_in=43287&scoring_date_start=…
const _flights = [
  {
    'id': 1244278,
    'user': {'id': 43287, 'name': 'Nicolò Cerioli'},
    'co_user': {'id': 38434, 'name': 'Roberto Zecchi', 'badge': false},
    'takeoff_airport': {
      'id': 154913,
      'name': 'Castellazzo',
      'region': 'IT',
      'timezone': 'Europe/Rome',
    },
    'aircraft': {'id': 348, 'name': 'Duo Discus'},
    'takeoff_time': '2026-09-23T12:41:30+00:00',
    'landing_time': '2026-09-23T15:45:40+00:00',
    'scoring_date': '2026-09-23',
    'bbox': [10.68398, 44.55757, 10.9089, 45.0925],
    'junior': false,
    'rank': true,
  },
];

/// https://api.weglide.org/v1/user/aircraft/43287
const _recentAircraft = [
  {
    'id': 1244278,
    'aircraft': {'id': 348, 'name': 'Duo Discus'},
    'scoring_date': '2026-09-23',
    'registration': 'D-1557',
    'competition_id': null,
  },
];

http.Response _json(Object body, [int status = 200]) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: {'content-type': 'application/json'},
);

final _account = WeGlideAccount(
  userId: 43287,
  dateOfBirth: DateTime(2006, 5, 4),
);

void main() {
  test('asks with a user agent WeGlide lets through', () {
    expect(WeGlideSource.userAgent, startsWith('Mozilla/5.0 ('));
    expect(WeGlideSource.userAgent, contains('Zenith/'));
  });

  group('flightsOfPilot', () {
    test('lists the flights of the day with their registration', () async {
      final asked = <Uri>[];
      final client = MockClient((request) async {
        asked.add(request.url);
        expect(request.headers['User-Agent'], WeGlideSource.userAgent);
        return switch (request.url.path) {
          '/v1/flight' => _json(_flights),
          '/v1/user/aircraft/43287' => _json(_recentAircraft),
          _ => _json({'error': 'nope'}, 404),
        };
      });
      final flights = await WeGlideSource(
        account: _account,
      ).flightsOfPilot(client, AdsbWindow.forDay(DateTime.utc(2026, 9, 23)));

      expect(asked.first.queryParameters, containsPair('user_id_in', '43287'));
      expect(
        asked.first.queryParameters,
        containsPair('scoring_date_start', '2026-09-22'),
      );
      expect(
        asked.first.queryParameters,
        containsPair('scoring_date_end', '2026-09-25'),
      );
      expect(flights, hasLength(1));
      final flight = flights.single;
      expect(flight.provider, AdsbProvider.weglide);
      expect(flight.reference, '1244278');
      expect(flight.start, DateTime.utc(2026, 9, 23, 12, 41, 30));
      expect(flight.end, DateTime.utc(2026, 9, 23, 15, 45, 40));
      expect(flight.aircraftType, 'Duo Discus');
      expect(flight.registration, 'D-1557');
      expect(flight.icao24, isEmpty);
    });

    test('leaves out the flights of other days', () async {
      final client = MockClient(
        (request) async => request.url.path == '/v1/flight'
            ? _json(_flights)
            : _json(_recentAircraft),
      );
      final flights = await WeGlideSource(
        account: _account,
      ).flightsOfPilot(client, AdsbWindow.forDay(DateTime.utc(2026, 9, 24)));
      expect(flights, isEmpty);
    });

    test('needs an account', () {
      expect(
        () => WeGlideSource().flightsOfPilot(
          MockClient((_) async => _json([])),
          AdsbWindow.forDay(DateTime.utc(2026, 9, 23)),
        ),
        throwsA(
          isA<AdsbException>().having((e) => e.needsSetup, 'setup', true),
        ),
      );
    });

    test('says so when WeGlide turns the request away', () {
      expect(
        () => WeGlideSource(account: _account).flightsOfPilot(
          MockClient((_) async => http.Response('<html>403</html>', 403)),
          AdsbWindow.forDay(DateTime.utc(2026, 9, 23)),
        ),
        throwsA(isA<AdsbException>()),
      );
    });
  });

  test('pairs the thinned-out times with the positions', () {
    // Times and altitudes thinned to 3, positions every fix (5).
    final points = WeGlideSource.parseFlightData({
      'id': 1,
      'time': [1790167290, 1790167296, 1790167302],
      'alt': [47, 65, 87],
      'ground_alt': [46, 46, 46],
      'geom': {
        'type': 'LineString',
        'coordinates': [
          [10.0, 44.0],
          [10.1, 44.1],
          [10.2, 44.2],
          [10.3, 44.3],
          [10.4, 44.4],
        ],
      },
    });
    expect([for (final p in points) p.longitude], [10.0, 10.2, 10.4]);
    expect([for (final p in points) p.latitude], [44.0, 44.2, 44.4]);
    expect([for (final p in points) p.altitude], [47, 65, 87]);
    expect(points.first.time, DateTime.utc(2026, 9, 23, 12, 41, 30));
  });

  group('user', () {
    test('finds the user and their club', () async {
      final user = await WeGlideSource.user(
        MockClient(
          (_) async => _json({
            'id': 43287,
            'name': 'Nicolò Cerioli',
            'club': {'id': 775, 'name': 'AeC Volovelistico Tricolore'},
          }),
        ),
        43287,
      );
      expect(user?.name, 'Nicolò Cerioli');
      expect(user?.club, 'AeC Volovelistico Tricolore');
    });

    test('is null for an unknown id', () async {
      final user = await WeGlideSource.user(
        MockClient((_) async => _json({'error': 'User not found.'}, 404)),
        1,
      );
      expect(user, isNull);
    });
  });

  group('upload', () {
    test('sends the file with the account and aircraft', () async {
      late String body;
      final client = MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/v1/igcfile');
        expect(request.headers['User-Agent'], WeGlideSource.userAgent);
        body = latin1.decode(request.bodyBytes);
        return _json([
          {'id': 1250000},
        ], 201);
      });
      final upload = await WeGlideSource.upload(
        client,
        account: _account,
        bytes: Uint8List.fromList(latin1.encode('AXCSROB\r\n')),
        fileName: '2026-09-23-zenith.igc',
        aircraftId: 348,
      );
      expect(body, contains('name="user_id"\r\n\r\n43287'));
      expect(body, contains('name="date_of_birth"\r\n\r\n2006-05-04'));
      expect(body, contains('name="aircraft_id"\r\n\r\n348'));
      expect(body, contains('filename="2026-09-23-zenith.igc"'));
      expect(body, contains('AXCSROB'));
      expect(upload.flightId, 1250000);
      expect(
        upload.flightUrl.toString(),
        'https://www.weglide.org/flight/1250000',
      );
    });

    test('passes on why WeGlide turned it down', () async {
      final client = MockClient(
        (_) async => _json({'error': 'User not found'}, 400),
      );
      expect(
        () => WeGlideSource.upload(
          client,
          account: _account,
          bytes: Uint8List(0),
          fileName: 'x.igc',
        ),
        throwsA(
          isA<AdsbException>()
              .having((e) => e.message, 'message', 'WeGlide: User not found')
              .having((e) => e.needsSetup, 'setup', true),
        ),
      );
    });
  });

  group('aircraftId', () {
    test('takes the type last flown with the registration', () async {
      final id = await WeGlideSource.aircraftId(
        MockClient((_) async => _json(_recentAircraft)),
        userId: 43287,
        registration: 'd1557',
      );
      expect(id, 348);
    });

    test('else the type named alike', () async {
      final id = await WeGlideSource.aircraftId(
        MockClient(
          (request) async => request.url.path == '/v1/aircraft'
              ? _json([
                  {'id': 764, 'name': 'AK-X'},
                  {'id': 348, 'name': 'Duo Discus'},
                ])
              : _json(const []),
        ),
        userId: 43287,
        registration: 'I-ABCD',
        gliderType: 'DUO DISCUS',
      );
      expect(id, 348);
    });
  });
}
