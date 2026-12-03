import 'hsyco_client.dart';
import 'registry_database.dart';

/// A row from Hsyco's flight report, matched against the user's logbook,
/// aircraft and airfields, ready to be logged or skipped.
class HsycoImportDraft {
  const HsycoImportDraft({
    required this.row,
    required this.alreadyLogged,
    this.aircraftId,
    this.registration,
    this.departureId,
    this.arrivalId,
  });

  final HsycoFlightRow row;

  /// Whether a flight at this exact departure time is already in the
  /// logbook: ticked off by default, so re-running an import is harmless.
  final bool alreadyLogged;

  /// The user's aircraft with [registration], when they have one.
  final int? aircraftId;

  /// The aircraft's registration (glider or tow plane), spelled as Hsyco
  /// has it.
  final String? registration;

  /// The Zenith airports the row's Hsyco airfield names were matched to,
  /// when they have been.
  final int? departureId;
  final int? arrivalId;
}

/// Turns each row of a pilot's Hsyco report (one leg of each: see
/// [HsycoLeg]) into a draft ready to log, skipping rows that never flew (a
/// cancelled lesson, say).
class HsycoImportService {
  HsycoImportService({
    required this.aircraftIdByRegistration,
    required this.loggedDepartureTimes,
    required this.airportIdByName,
  });

  /// The id of the user's aircraft with a registration (normalized, as
  /// `RegistryDatabase.normalizeRegistration` spells it), when they have
  /// one.
  final int? Function(String registration) aircraftIdByRegistration;

  /// Departure times already in the logbook: what marks a row as already
  /// imported.
  final Set<DateTime> loggedDepartureTimes;

  /// The Zenith airport an Hsyco airfield name (as [airfieldKey] spells it)
  /// was matched to, when it has been.
  final int? Function(String name) airportIdByName;

  /// How an Hsyco airfield name is compared and remembered: Hsyco's own
  /// spelling, trimmed and upper-cased.
  static String airfieldKey(String name) => name.trim().toUpperCase();

  List<HsycoImportDraft> prepare(List<HsycoFlightRow> rows) {
    return [
      for (final row in rows)
        if (row.isFlight)
          HsycoImportDraft(
            row: row,
            alreadyLogged: loggedDepartureTimes.contains(row.departure),
            aircraftId: aircraftIdByRegistration(
              RegistryDatabase.normalizeRegistration(row.aircraft),
            ),
            registration: row.aircraft,
            departureId: airportIdByName(airfieldKey(row.departureAirport)),
            arrivalId: airportIdByName(airfieldKey(row.arrivalAirport)),
          ),
    ];
  }
}
