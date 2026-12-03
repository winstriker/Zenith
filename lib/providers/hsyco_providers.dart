import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../repositories/aircraft_repository.dart';
import '../repositories/airport_repository.dart';
import '../repositories/flight_repository.dart';
import '../services/hsyco_client.dart';
import '../services/hsyco_import_service.dart';
import '../services/registry_database.dart';
import '../services/secret_store.dart';
import 'shared_preferences_provider.dart';

// ---------------------------------------------------------------------------
// Credentials: the club's Hsyco address, and the PIN and PUK it was set up
// with.
// ---------------------------------------------------------------------------

@immutable
class HsycoCredentials {
  const HsycoCredentials({this.baseUrl, this.pin, this.puk});
  final String? baseUrl;
  final String? pin;
  final String? puk;

  bool get isSet => baseUrl != null && pin != null;
}

class HsycoCredentialsNotifier extends AsyncNotifier<HsycoCredentials> {
  static const _baseUrlKey = 'hsyco_base_url';
  static const _pinKey = 'hsyco_pin';
  static const _pukKey = 'hsyco_puk';

  @override
  Future<HsycoCredentials> build() async {
    final store = ref.watch(secretStoreProvider);
    try {
      return HsycoCredentials(
        baseUrl: await store.read(_baseUrlKey),
        pin: await store.read(_pinKey),
        puk: await store.read(_pukKey),
      );
    } catch (_) {
      return const HsycoCredentials();
    }
  }

  /// Saves the club's Hsyco address and the PIN/PUK it was set up with, or
  /// forgets all three when [baseUrl] is null.
  Future<void> set({String? baseUrl, String? pin, String? puk}) async {
    final store = ref.read(secretStoreProvider);
    await store.write(_baseUrlKey, baseUrl);
    await store.write(_pinKey, baseUrl == null ? null : pin);
    await store.write(_pukKey, baseUrl == null ? null : puk);
    state = AsyncData(
      baseUrl == null
          ? const HsycoCredentials()
          : HsycoCredentials(baseUrl: baseUrl, pin: pin, puk: puk),
    );
  }
}

final hsycoCredentialsProvider =
    AsyncNotifierProvider<HsycoCredentialsNotifier, HsycoCredentials>(
      HsycoCredentialsNotifier.new,
    );

// ---------------------------------------------------------------------------
// The pilot picked on the club's roster.
// ---------------------------------------------------------------------------

@immutable
class HsycoPilotSelection {
  const HsycoPilotSelection({this.id, this.name});
  final int? id;
  final String? name;

  bool get isSet => id != null;
}

class HsycoPilotSelectionNotifier extends Notifier<HsycoPilotSelection> {
  static const _idKey = 'hsyco_pilot_id';
  static const _nameKey = 'hsyco_pilot_name';

  @override
  HsycoPilotSelection build() {
    final prefs = ref.watch(sharedPreferencesProvider);
    return HsycoPilotSelection(
      id: prefs.getInt(_idKey),
      name: prefs.getString(_nameKey),
    );
  }

  Future<void> setPilot(HsycoPilot pilot) async {
    final prefs = ref.read(sharedPreferencesProvider);
    await prefs.setInt(_idKey, pilot.id);
    await prefs.setString(_nameKey, pilot.name);
    state = HsycoPilotSelection(id: pilot.id, name: pilot.name);
  }
}

final hsycoPilotSelectionProvider =
    NotifierProvider<HsycoPilotSelectionNotifier, HsycoPilotSelection>(
      HsycoPilotSelectionNotifier.new,
    );

// ---------------------------------------------------------------------------
// The Zenith airports the club's Hsyco airfield names were matched to.
// ---------------------------------------------------------------------------

/// Per Hsyco address, each airfield name (as
/// [HsycoImportService.airfieldKey] spells it) and the id of the Zenith
/// airport the user matched it to: asked once, remembered after.
class HsycoAirfieldsNotifier extends Notifier<Map<String, Map<String, int>>> {
  static const _key = 'hsyco_airfields';

  @override
  Map<String, Map<String, int>> build() {
    final raw = ref.watch(sharedPreferencesProvider).getString(_key);
    if (raw == null) return const {};
    try {
      return {
        for (final MapEntry(:key, :value)
            in (jsonDecode(raw) as Map<String, dynamic>).entries)
          key: (value as Map<String, dynamic>).cast<String, int>(),
      };
    } catch (_) {
      return const {};
    }
  }

  Future<void> match(String baseUrl, String name, int airportId) async {
    state = {
      ...state,
      baseUrl: {
        ...?state[baseUrl],
        HsycoImportService.airfieldKey(name): airportId,
      },
    };
    await ref
        .read(sharedPreferencesProvider)
        .setString(_key, jsonEncode(state));
  }
}

final hsycoAirfieldsProvider =
    NotifierProvider<HsycoAirfieldsNotifier, Map<String, Map<String, int>>>(
      HsycoAirfieldsNotifier.new,
    );

/// The ICAO code an Hsyco airfield name starts with ("LIPM - MODENA"), if
/// any: such names are matched without asking.
String? hsycoAirfieldIcao(String name) =>
    RegExp(r'^([A-Z]{4})\b').firstMatch(name.trim().toUpperCase())?.group(1);

/// The airport whose ICAO code (or ident) is [icao], if Zenith has it.
Future<int?> findAirportByIcao(AirportRepository airports, String icao) async {
  final found = await airports.findAirports(icao, limit: 30);
  for (final a in found) {
    if (a.icaoCode?.toUpperCase() == icao || a.ident?.toUpperCase() == icao) {
      return a.id;
    }
  }
  return null;
}

// ---------------------------------------------------------------------------
// The client and import service.
// ---------------------------------------------------------------------------

/// A client signed in with [credentials]: a fresh one every time, so that
/// every import signs in again. The caller closes it.
///
/// Not a provider: nothing would watch it between its sign-in and its
/// download, so an auto-disposed one closed itself mid-request.
Future<HsycoClient> signInToHsyco(HsycoCredentials credentials) async {
  if (!credentials.isSet) {
    throw const HsycoException('Hsyco is not set up yet');
  }
  final client = HsycoClient.direct(baseUrl: credentials.baseUrl!);
  try {
    await client.login(pin: credentials.pin!, puk: credentials.puk);
    return client;
  } catch (_) {
    client.close();
    rethrow;
  }
}

/// An import service matched against the user's aircraft and logbook as
/// they are now. Not a provider, for the same reason as [signInToHsyco].
Future<HsycoImportService> loadHsycoImportService(
  AircraftRepository aircraftRepository,
  FlightRepository flightRepository, {
  required Map<String, int> airfields,
}) async {
  final aircraft = await aircraftRepository.watchAircraftsWithStats().first;
  final byRegistration = {
    for (final a in aircraft)
      RegistryDatabase.normalizeRegistration(a.tailNumber): a.id,
  };
  final logged = await flightRepository.allRecordedFlights();
  return HsycoImportService(
    aircraftIdByRegistration: (reg) => byRegistration[reg],
    loggedDepartureTimes: {for (final f in logged) f.flight.departureTime},
    airportIdByName: (name) => airfields[name],
  );
}
