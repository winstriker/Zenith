import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Something the Hsyco server didn't accept, or couldn't be reached.
class HsycoException implements Exception {
  const HsycoException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// A pilot on the club's roster, as Hsyco numbers its pilots internally:
/// reports are filtered by this id, not by name.
class HsycoPilot {
  const HsycoPilot({required this.id, required this.name});
  final int id;
  final String name;
}

/// Which of the two flights in each Hsyco row a report is about: Hsyco logs
/// a glider flight together with the aerotow that launched it.
enum HsycoLeg {
  /// The glider's flight, for its pilots (Zenith Soar).
  glider,

  /// The tow plane's flight, for the tow pilot (Zenith).
  tow,
}

/// One leg of a row of a pilot's flight report, before it is turned into a
/// flight to log.
class HsycoFlightRow {
  const HsycoFlightRow({
    required this.id,
    required this.departure,
    required this.departureAirport,
    required this.arrivalAirport,
    required this.pilot,
    required this.secondPilot,
    required this.aircraft,
    required this.arrival,
    required this.duration,
    required this.landings,
    required this.type,
    required this.notes,
    this.towed,
  });

  /// Hsyco's own row id: stable across reports, used to tell flights
  /// already imported from new ones.
  final String id;

  /// When glider and tow plane took off together.
  final DateTime departure;

  /// Airfields as the club's Hsyco names them ("CASTELLAZZO", "LIPM -
  /// MODENA"): free text, not codes. The arrival is the departure's when
  /// Hsyco left it empty.
  final String departureAirport;
  final String arrivalAirport;

  /// The pilot in the first seat, and whoever was in the second (empty
  /// when flown solo).
  final String pilot;
  final String secondPilot;

  /// The registration of the glider, or of the tow plane for a tow.
  final String aircraft;

  /// For a tow: the registration of the glider it launched. Null for a
  /// glider's flight, and for a tow plane flying on its own (a service or
  /// passenger flight, say).
  final String? towed;

  /// Null when the flight never landed on record (a cancelled lesson, say).
  final DateTime? arrival;
  final Duration? duration;
  final int landings;

  /// Hsyco's flight type code ("SCU" for a training flight, and so on): the
  /// glider's, or the tow plane's own when it flew without one.
  final String type;
  final String notes;

  /// Whether this row is a flight at all: lessons that never flew are
  /// logged either without an arrival or, for ground school, landing the
  /// minute they took off. Neither is imported.
  bool get isFlight => arrival != null && arrival!.isAfter(departure);
}

/// Talks to a club's Hsyco Volo a Vela instance: signs in with a PIN (and,
/// the first time, a PUK), lists the pilots on its roster and downloads a
/// pilot's flights as Hsyco's own report CSV.
///
/// Hsyco is a push-state web control panel, not a REST API: screens are
/// "pages" kept alive with long-polled `/x/getstate` calls, and actions are
/// sent as `/x/virtualremote` variable writes. This talks the same protocol
/// directly, without a browser. The project page ([baseUrl]) hands out the
/// session's `key` cookie; the PIN, and the PUK with it when the server asks
/// for one, go to `/x/auth`; a report is run with `/x/virtualremote`, and its
/// CSV is fetched from `/x/raw`. Every `/x/` endpoint sits at the server's
/// root, not under the project page.
class HsycoClient {
  HsycoClient(this._client, {required String baseUrl, this.onBadCertificate})
    : _baseUrl = Uri.parse(
        baseUrl.endsWith('/')
            ? baseUrl.substring(0, baseUrl.length - 1)
            : baseUrl,
      ),
      _cid = _randomId();

  /// A client for [baseUrl] that accepts that host's certificate even when
  /// it isn't signed by a public authority: club servers often run on one
  /// they made themselves, and a address the user typed in by hand is proof
  /// enough of which server they mean to trust.
  factory HsycoClient.direct({required String baseUrl}) {
    final host = Uri.parse(baseUrl).host;
    final httpClient = HttpClient()
      ..badCertificateCallback = (cert, certHost, port) => certHost == host;
    return HsycoClient(
      IOClient(httpClient),
      baseUrl: baseUrl,
      // The raw socket only ever connects to that same host.
      onBadCertificate: (_) => true,
    );
  }

  final http.Client _client;

  /// The project page, e.g. `https://club.hsyco.net/hsycoserver/avt`.
  final Uri _baseUrl;

  /// Whether to accept a certificate no public authority signed, on the
  /// raw socket [_rawGet] opens to the same host.
  final bool Function(X509Certificate cert)? onBadCertificate;

  /// The project's id, the page's last path segment ("avt"), which
  /// `/x/getstate` asks for by name.
  String get _projectId =>
      _baseUrl.pathSegments.lastWhere((s) => s.isNotEmpty, orElse: () => '');

  /// A per-session id Hsyco's own page would generate in the browser: not
  /// checked against anything of the server's, just kept consistent between
  /// the report request and its download.
  final String _cid;

  /// The `key` cookie Hsyco hands out on login, which names this session to
  /// every request after it (including the report download).
  String? _sessionKey;

  bool get isSignedIn => _sessionKey != null;

  void close() => _client.close();

  static String _randomId() {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random();
    return List.generate(9, (_) => chars[random.nextInt(chars.length)]).join();
  }

  Map<String, String> get _headers =>
      _sessionKey == null ? const {} : {'cookie': 'key=$_sessionKey'};

  Uri _uri(String path, [String query = '']) =>
      _baseUrl.replace(path: '/$path', query: query.isEmpty ? null : query);

  static int get _ts => DateTime.now().millisecondsSinceEpoch;

  Future<http.Response> _get(Uri uri, {bool followRedirects = true}) async {
    final http.Response response;
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = followRedirects
        ..headers.addAll(_headers);
      response = await http.Response.fromStream(await _client.send(request));
    } catch (e) {
      throw HsycoException('Could not reach the Hsyco server: $e');
    }
    final setCookie = response.headers['set-cookie'];
    final match = setCookie == null
        ? null
        : RegExp('key=([^;]+)').firstMatch(setCookie);
    if (match != null) _sessionKey = match.group(1);
    return response;
  }

  /// Signs in with [pin], adding [puk] when the server asks for it (a
  /// session it doesn't recognise yet, which a fresh client always is).
  ///
  /// Throws an [HsycoException] when either is refused.
  Future<void> login({required String pin, String? puk}) async {
    // The project page hands out the session cookie (on its redirect to the
    // login page, so that redirect isn't followed): Hsyco drops the
    // connection on an `/x/auth` without one.
    await _get(_baseUrl, followRedirects: false);
    if (!isSignedIn) {
      throw const HsycoException('This does not look like a Hsyco address');
    }
    var reply = (await _get(_uri('x/auth', '*$pin*.$_ts'))).body.trim();
    if (reply.startsWith('puk')) {
      if (puk == null || puk.isEmpty) {
        throw const HsycoException('Hsyco asks for the PUK too');
      }
      reply = (await _get(_uri('x/auth', '*$pin*$puk*.$_ts'))).body.trim();
      if (!reply.startsWith('authorized')) {
        throw const HsycoException('The PIN or PUK was not accepted');
      }
    } else if (!reply.startsWith('authorized')) {
      throw const HsycoException('The PIN was not accepted');
    }
  }

  /// The pilots on the club's roster, as the flight report's pilot picker
  /// lists them: their Hsyco id and display name ("Surname Name").
  Future<List<HsycoPilot>> fetchPilots() async {
    final response = await _get(
      _uri(
        'x/getstate',
        'ts=0&cid=$_cid&pid=$_projectId&page=reports&or=landscape&t=$_ts',
      ),
    );
    final Map<String, dynamic> json;
    try {
      json = jsonDecode(response.body) as Map<String, dynamic>;
    } catch (e) {
      throw HsycoException('Unexpected reply from Hsyco: $e');
    }
    final ui = (json['hsycostate'] as Map?)?['ui'] as Map?;
    final labelsRaw = ui?['avm.reports.gl.pilot.labels'] as String?;
    final valuesRaw = ui?['avm.reports.gl.pilot.values'] as String?;
    if (labelsRaw == null || valuesRaw == null) {
      throw const HsycoException(
        'The pilot list is not where it was expected: not signed in?',
      );
    }
    // Each list is URL-encoded as a whole, commas included.
    final labels = Uri.decodeComponent(labelsRaw).split(',');
    final values = Uri.decodeComponent(valuesRaw).split(',');
    // Index 0 is "+1" (add a pilot), not a roster entry.
    return [
      for (var i = 1; i < labels.length && i < values.length; i++)
        HsycoPilot(id: int.parse(values[i]), name: labels[i]),
    ];
  }

  /// Runs [pilotId]'s flight report and downloads it, every flight they
  /// are in regardless of date: callers narrow the range themselves.
  ///
  /// For [HsycoLeg.glider], the flights they flew in a glider; for
  /// [HsycoLeg.tow], the tows they flew. Pilots have the same id either way.
  ///
  /// Only flights from the day [from] to the day [to], both included, when
  /// given; either one left out leaves that end open.
  Future<List<HsycoFlightRow>> fetchFlights(
    int pilotId, {
    HsycoLeg leg = HsycoLeg.glider,
    DateTime? from,
    DateTime? to,
  }) async {
    String day(DateTime d) =>
        '${d.year.toString().padLeft(4, '0')}'
        '${d.month.toString().padLeft(2, '0')}'
        '${d.day.toString().padLeft(2, '0')}';
    final key = _sessionKey;
    if (key == null) {
      throw const HsycoException('Not signed in to Hsyco');
    }
    final vars = {
      'avm.reports.gl.pilot': leg == HsycoLeg.glider ? '$pilotId' : '',
      'avm.reports.gl.reg': '',
      'avm.reports.tow.pilot': leg == HsycoLeg.tow ? '$pilotId' : '',
      'avm.reports.tow.reg': '',
      'avm.reports.type': '',
      // Left empty, the start date defaults to the first of this year; the
      // end date, to no end. Both days are included.
      'avm.reports.date.from': from == null ? '19700101' : day(from),
      'avm.reports.date.to': to == null ? '' : day(to),
      'avm.reports.groupby': '',
    };
    // Hsyco splits this query on its dots, so the dots inside variable
    // names must be sent escaped.
    String escape(String name) => name.replaceAll('.', '%2E');
    final query = [
      for (final MapEntry(:key, :value) in vars.entries) ...[
        escape(key),
        value,
      ],
      '${escape('avm.reports.run')}.$_cid.$_ts',
    ].join('@');
    final reply = await _rawGet('/x/virtualremote?$query');
    if (!reply.startsWith('ack')) {
      throw HsycoException('Hsyco did not run the report: $reply');
    }

    // The report is generated asynchronously; retried while it catches up
    // (a few seconds for an instructor's years of flights).
    for (var attempt = 0; attempt < 20; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final response = await _get(
        _uri('x/raw', 'avm.reports.download=$key/$_cid'),
      );
      if (response.statusCode == 200 &&
          response.headers['content-type'] == 'application/octet-stream') {
        return _parseCsv(response.bodyBytes, leg);
      }
    }
    throw const HsycoException('The report took too long to generate');
  }

  /// GETs [target] (path and query) exactly as spelled, and returns the
  /// reply's body.
  ///
  /// Dart's [Uri] always decodes an escaped `%2E` back into a dot, which
  /// `/x/virtualremote` rejects by dropping the connection; this request is
  /// written onto the socket by hand instead.
  Future<String> _rawGet(String target) async {
    final host = _baseUrl.host;
    final port = _baseUrl.port;
    final Socket socket;
    try {
      socket = _baseUrl.scheme == 'https'
          ? await SecureSocket.connect(
              host,
              port,
              onBadCertificate: onBadCertificate,
              timeout: const Duration(seconds: 20),
            )
          : await Socket.connect(
              host,
              port,
              timeout: const Duration(seconds: 20),
            );
    } catch (e) {
      throw HsycoException('Could not reach the Hsyco server: $e');
    }
    try {
      final hostHeader = _baseUrl.hasPort ? '$host:$port' : host;
      socket.add(
        latin1.encode(
          'GET $target HTTP/1.1\r\n'
          'Host: $hostHeader\r\n'
          '${_headers.entries.map((e) => '${e.key}: ${e.value}\r\n').join()}'
          'Connection: close\r\n'
          '\r\n',
        ),
      );
      await socket.flush();
      // Read until the body's Content-Length is in (or the server hangs up).
      final bytes = <int>[];
      int? bodyStart;
      int? length;
      await for (final chunk in socket.timeout(const Duration(seconds: 30))) {
        bytes.addAll(chunk);
        if (bodyStart == null) {
          final head = latin1.decode(bytes, allowInvalid: true);
          final split = head.indexOf('\r\n\r\n');
          if (split < 0) continue;
          bodyStart = split + 4;
          final match = RegExp(
            r'^content-length:\s*(\d+)',
            caseSensitive: false,
            multiLine: true,
          ).firstMatch(head.substring(0, split));
          length = match == null ? null : int.parse(match.group(1)!);
        }
        if (length != null && bytes.length - bodyStart >= length) break;
      }
      final head = latin1.decode(
        bytes.take(bodyStart ?? bytes.length).toList(),
      );
      if (bodyStart == null || !RegExp(r'^HTTP/1\.[01] 200').hasMatch(head)) {
        throw HsycoException(
          'Unexpected reply from Hsyco: ${head.split('\r\n').first}',
        );
      }
      return utf8.decode(bytes.sublist(bodyStart), allowMalformed: true).trim();
    } on HsycoException {
      rethrow;
    } catch (e) {
      throw HsycoException('Could not reach the Hsyco server: $e');
    } finally {
      socket.destroy();
    }
  }

  static List<HsycoFlightRow> _parseCsv(List<int> bytes, HsycoLeg leg) {
    // UTF-8 with a BOM; the header row is skipped.
    final text = utf8.decode(bytes);
    final lines = const LineSplitter().convert(text)
      ..removeWhere((l) => l.trim().isEmpty);
    if (lines.isEmpty) return const [];
    // id;date;depTime;depAirport;
    // glider leg: pilot;secondPilot;reg;arrTime;arrAirport;duration;cycles;
    // tow leg: pilot;secondPilot;reg;arrTime;arrAirport;duration;cycles;
    // altitude;type;notes
    final at = leg == HsycoLeg.glider ? 4 : 11;
    final rows = <HsycoFlightRow>[];
    for (final line in lines.skip(1)) {
      final f = line.split(';');
      if (f.length < 20) continue;
      final date = f[1].replaceFirst('﻿', '');
      final departure = _dateTime(date, f[2]);
      if (departure == null) continue;
      rows.add(
        HsycoFlightRow(
          id: f[0],
          departure: departure,
          departureAirport: f[3],
          arrivalAirport: f[at + 4].trim().isEmpty ? f[3] : f[at + 4],
          pilot: f[at],
          secondPilot: f[at + 1],
          aircraft: f[at + 2],
          arrival: _dateTime(date, f[at + 3], after: departure),
          duration: _duration(f[at + 5]),
          landings: int.tryParse(f[at + 6]) ?? 1,
          type: f[19],
          // Notes are about the glider's flight, unless the tow plane
          // flew on its own.
          notes: (leg == HsycoLeg.glider || f[6].isEmpty) && f.length > 20
              ? f[20]
              : '',
          towed: leg == HsycoLeg.tow && f[6].isNotEmpty ? f[6] : null,
        ),
      );
    }
    return rows;
  }

  static DateTime? _dateTime(String date, String time, {DateTime? after}) {
    if (time.isEmpty) return null;
    final d = date.split('-');
    final t = time.split(':');
    if (d.length != 3 || t.length != 2) return null;
    final year = int.tryParse(d[0]);
    final month = int.tryParse(d[1]);
    final day = int.tryParse(d[2]);
    final hour = int.tryParse(t[0]);
    final minute = int.tryParse(t[1]);
    if (year == null ||
        month == null ||
        day == null ||
        hour == null ||
        minute == null) {
      return null;
    }
    var result = DateTime(year, month, day, hour, minute);
    // An arrival past midnight is logged on the departure's date.
    if (after != null && result.isBefore(after)) {
      result = result.add(const Duration(days: 1));
    }
    return result;
  }

  static Duration? _duration(String value) {
    final parts = value.split(':');
    if (parts.length != 2) return null;
    final hours = int.tryParse(parts[0]);
    final minutes = int.tryParse(parts[1]);
    if (hours == null || minutes == null) return null;
    return Duration(hours: hours, minutes: minutes);
  }
}
