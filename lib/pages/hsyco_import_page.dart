import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:timezone/timezone.dart' as tz;

import '../core/app_info.dart';
import '../core/app_page_route.dart';
import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../providers/flight_providers.dart';
import '../providers/hsyco_providers.dart';
import '../repositories/aircraft_repository.dart';
import '../repositories/airport_repository.dart';
import '../repositories/flight_repository.dart';
import '../repositories/person_repository.dart';
import '../services/database.dart';
import '../services/hsyco_client.dart';
import '../services/hsyco_import_service.dart';
import '../utils/duration_formatter.dart' show DurationFormatter;
import '../utils/tz_datetime.dart';
import '../widgets/airport_search_dialog.dart';
import '../widgets/page_title.dart';
import '../widgets/secret_status.dart';
import '../widgets/section_header.dart';
import 'aircraft_form_page.dart';

String _errorText(Object e) => e is HsycoException ? e.message : '$e';

/// Which leg of Hsyco's glider-and-tow rows this logbook keeps: the glider's
/// in Zenith Soar, the tow plane's in Zenith.
const _leg = isSoarFlavor ? HsycoLeg.glider : HsycoLeg.tow;

/// What the aircraft of [_leg] is called, singular and plural.
const _craft = isSoarFlavor ? 'glider' : 'tow plane';
const _crafts = isSoarFlavor ? 'gliders' : 'tow planes';

/// Sets up a club's Hsyco account (PIN and PUK, which pilot), and from
/// there fetches and logs that pilot's flights.
///
/// Hsyco logs each glider flight together with the tow that launched it.
/// Zenith Soar logs the glider's leg, as an aerotow launch (SFCL.155); Zenith
/// logs the tows the pilot flew, as sailplane tows (FCL.805). Each flight is
/// logged with its aircraft and airfields: the user adds an aircraft Zenith
/// doesn't have yet, and matches each of the club's airfield names to an
/// airport once.
class HsycoImportPage extends ConsumerStatefulWidget {
  const HsycoImportPage({super.key});

  @override
  ConsumerState<HsycoImportPage> createState() => _HsycoImportPageState();
}

class _HsycoImportPageState extends ConsumerState<HsycoImportPage> {
  static final _dateFormat = DateFormat('EEE d MMM y, HH:mm');
  static final _dayFormat = DateFormat('d MMM y');

  /// The days the flights to check are between, both included; null leaves
  /// that end open.
  DateTime? _from;
  DateTime? _to;

  /// Years whose flights are folded away under their header.
  final Set<int> _collapsed = {};

  List<HsycoImportDraft>? _drafts;
  final Set<int> _selected = {};
  bool _fetching = false;
  String? _error;

  /// While importing: how many of the ticked flights are in so far.
  int? _imported;

  /// Airfield names rarely match the search settings' filters (a club's
  /// strip often has no ICAO code), so their search covers every airport.
  final _searchAll = ValueNotifier(true);

  bool get _importing => _imported != null;

  @override
  void dispose() {
    _searchAll.dispose();
    super.dispose();
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String? get _baseUrl => ref.read(hsycoCredentialsProvider).value?.baseUrl;

  Future<void> _editAccount() async {
    final credentials = ref.read(hsycoCredentialsProvider).value;
    await showDialog<void>(
      context: context,
      builder: (_) => _AccountDialog(credentials: credentials),
    );
  }

  Future<void> _choosePilot() async {
    setState(() => _error = null);
    final List<HsycoPilot> pilots;
    try {
      final client = await signInToHsyco(
        await ref.read(hsycoCredentialsProvider.future),
      );
      try {
        pilots = await client.fetchPilots();
      } finally {
        client.close();
      }
    } catch (e) {
      _snack(_errorText(e));
      return;
    }
    if (!mounted) return;
    final picked = await showModalBottomSheet<HsycoPilot>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _PilotSheet(pilots),
    );
    if (picked == null) return;
    await ref.read(hsycoPilotSelectionProvider.notifier).setPilot(picked);
    // The flights checked so far were someone else's.
    if (mounted) {
      setState(() {
        _drafts = null;
        _selected.clear();
      });
    }
  }

  Future<void> _fetch() async {
    final pilot = ref.read(hsycoPilotSelectionProvider);
    if (!pilot.isSet) return;
    setState(() {
      _fetching = true;
      _error = null;
      _drafts = null;
    });
    try {
      final client = await signInToHsyco(
        await ref.read(hsycoCredentialsProvider.future),
      );
      final List<HsycoFlightRow> rows;
      try {
        rows = await client.fetchFlights(
          pilot.id!,
          leg: _leg,
          from: _from,
          to: _to,
        );
      } finally {
        client.close();
      }
      await _matchIcaoAirfields(rows);
      final drafts = await _match(rows);
      setState(() {
        _drafts = drafts;
        // Only the latest year open: an instructor's report runs to years.
        _collapsed
          ..clear()
          ..addAll({for (final d in drafts) d.row.departure.year}.skip(1));
        _selected
          ..clear()
          ..addAll([
            for (final (i, d) in drafts.indexed)
              if (!d.alreadyLogged) i,
          ]);
      });
    } catch (e) {
      setState(() => _error = _errorText(e));
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  /// Picks the first ([from]) or last day of flights to check. The flights
  /// already checked are dropped, as they may no longer be in range.
  Future<void> _pickDay({required bool from}) async {
    final current = from ? _from : _to;
    final picked = await showDatePicker(
      context: context,
      initialDate: current ?? (from ? _to : _from) ?? DateTime.now(),
      firstDate: from ? DateTime(1970) : _from ?? DateTime(1970),
      lastDate: from ? _to ?? DateTime(2100) : DateTime(2100),
      helpText: from ? 'Flights from' : 'Flights until',
    );
    if (picked == null || !mounted) return;
    _setDay(from: from, day: picked);
  }

  void _setDay({required bool from, required DateTime? day}) => setState(() {
    if (from) {
      _from = day;
    } else {
      _to = day;
    }
    _drafts = null;
    _selected.clear();
  });

  /// Matches, without asking, the not yet matched airfields of [rows] whose
  /// Hsyco name starts with an ICAO code Zenith knows ("LIPM - MODENA").
  Future<void> _matchIcaoAirfields(List<HsycoFlightRow> rows) async {
    final baseUrl = _baseUrl;
    if (baseUrl == null) return;
    final matched = ref.read(hsycoAirfieldsProvider)[baseUrl] ?? const {};
    final names = {
      for (final row in rows) ...[row.departureAirport, row.arrivalAirport],
    }.where((n) => !matched.containsKey(HsycoImportService.airfieldKey(n)));
    final airports = ref.read(airportRepositoryProvider);
    for (final name in names) {
      final icao = hsycoAirfieldIcao(name);
      if (icao == null) continue;
      final id = await findAirportByIcao(airports, icao);
      if (id != null) {
        await ref
            .read(hsycoAirfieldsProvider.notifier)
            .match(baseUrl, name, id);
      }
    }
  }

  /// [rows] matched against the user's aircraft, airfields and logbook as
  /// they are now, latest first.
  Future<List<HsycoImportDraft>> _match(List<HsycoFlightRow> rows) async {
    final service = await loadHsycoImportService(
      ref.read(aircraftRepositoryProvider),
      ref.read(flightRepositoryProvider),
      airfields: ref.read(hsycoAirfieldsProvider)[_baseUrl] ?? const {},
    );
    return service.prepare(rows)
      ..sort((a, b) => b.row.departure.compareTo(a.row.departure));
  }

  /// Matches the downloaded flights again, after an aircraft was added or
  /// an airfield matched. The rows are the same and in the same order, so
  /// the ticked flights stay ticked.
  Future<void> _rematch() async {
    final drafts = _drafts;
    if (drafts == null) return;
    try {
      final matched = await _match([for (final d in drafts) d.row]);
      if (mounted) setState(() => _drafts = matched);
    } catch (e) {
      _snack(_errorText(e));
    }
  }

  /// The aircraft (gliders or tow planes) of the ticked flights that aren't
  /// in Zenith yet, with how many ticked flights each one flew, most flown
  /// first.
  List<(String, int)> get _missingAircraft {
    final drafts = _drafts;
    if (drafts == null) return const [];
    final counts = <String, int>{};
    for (final i in _selected) {
      final d = drafts[i];
      if (d.aircraftId != null) continue;
      final reg = d.row.aircraft.trim();
      counts[reg] = (counts[reg] ?? 0) + 1;
    }
    return [for (final e in counts.entries) (e.key, e.value)]
      ..sort((a, b) => b.$2.compareTo(a.$2));
  }

  /// The airfield names of the ticked flights not yet matched to a Zenith
  /// airport, with how many ticked flights used each one, most used first.
  List<(String, int)> get _missingAirfields {
    final drafts = _drafts;
    if (drafts == null) return const [];
    final counts = <String, int>{};
    for (final i in _selected) {
      final d = drafts[i];
      final names = {
        if (d.departureId == null) d.row.departureAirport.trim(),
        if (d.arrivalId == null) d.row.arrivalAirport.trim(),
      };
      for (final name in names) {
        counts[name] = (counts[name] ?? 0) + 1;
      }
    }
    return [for (final e in counts.entries) (e.key, e.value)]
      ..sort((a, b) => b.$2.compareTo(a.$2));
  }

  /// Adds the aircraft [registration] to Zenith, then matches the flights
  /// again so that its flights pick it up.
  Future<void> _addAircraft(String registration) async {
    final id = await Navigator.push<Object?>(
      context,
      AppPageRoute(
        builder: (_) => AircraftFormPage(initialTailNumber: registration),
      ),
    );
    if (id is int && mounted) await _rematch();
  }

  /// Asks which Zenith airport the Hsyco airfield [name] is, remembers it
  /// for this club, then matches the flights again.
  Future<void> _matchAirfield(String name) async {
    final baseUrl = _baseUrl;
    if (baseUrl == null) return;
    final airport = await showDialog<Airport>(
      context: context,
      builder: (_) => AirportSearchDialog(
        title: 'Which airport is "$name"?',
        initialQuery: _airfieldQuery(name),
        searchAll: _searchAll,
      ),
    );
    if (airport == null || !mounted) return;
    await ref
        .read(hsycoAirfieldsProvider.notifier)
        .match(baseUrl, name, airport.id);
    await _rematch();
  }

  /// What to search for an Hsyco airfield name with: its longest word, as
  /// clubs dress the place's name up with codes and provinces
  /// ("ENEMONZO -UD-", "EDVOE - VOLKLESHOFEN") that airport names lack.
  static String _airfieldQuery(String name) {
    final words = name.split(RegExp('[^A-Za-zÀ-ÿ]+'))
      ..sort((a, b) => b.length.compareTo(a.length));
    return words.first.isEmpty ? name.trim() : words.first;
  }

  static (String, String) _splitName(String fullName) {
    final tokens = fullName.trim().split(RegExp(r'\s+'));
    if (tokens.length <= 1) return (tokens.first, '');
    return (tokens.skip(1).join(' '), tokens.first);
  }

  /// The user's own role on [row], and the other pilot's, when there is one.
  ///
  /// Hsyco lists a training flight ("SCU") under its student first and its
  /// instructor second, so which of the two is the user tells dual received
  /// from dual given. A tow flown by two is tow training (FCL.805(b)), with
  /// the trainee first in the same way. Any other flight is logged as PIC,
  /// with whoever else was on board.
  static (CrewRole self, String? other, CrewRole otherRole) _roles(
    HsycoFlightRow row,
    String? selfName,
  ) {
    String norm(String s) => s.trim().toLowerCase();
    final first = row.pilot.trim();
    final second = row.secondPilot.trim();
    final selfIsSecond =
        selfName != null &&
        second.isNotEmpty &&
        norm(second) == norm(selfName) &&
        norm(first) != norm(selfName);
    final other = selfIsSecond ? first : second;
    if (other.isEmpty) return (CrewRole.pic, null, CrewRole.oth);
    if (row.towed != null || row.type == 'SCU') {
      return selfIsSecond
          ? (CrewRole.ins, other, CrewRole.dual)
          : (CrewRole.dual, other, CrewRole.ins);
    }
    return (CrewRole.pic, other, CrewRole.oth);
  }

  Future<void> _import() async {
    final drafts = _drafts;
    final selfName = ref.read(hsycoPilotSelectionProvider).name;
    if (drafts == null || _selected.isEmpty) return;
    final selected = _selected.toList()..sort();
    setState(() => _imported = 0);
    try {
      final airports = ref.read(airportRepositoryProvider);
      final flightService = ref.read(flightServiceProvider);
      final people = ref.read(personRepositoryProvider);

      // Each airport once: its code, and the time zone it's in.
      final places = <int, (String, tz.Location)>{};
      Future<(String, tz.Location)> place(int id) async {
        if (places[id] case final known?) return known;
        final a = await airports.getAirport(id);
        return places[id] = (
          a?.ident ?? a?.icaoCode ?? a?.iataCode ?? a?.name ?? '',
          TZDateTimeParser.locationAt(a?.latitudeDeg, a?.longitudeDeg) ??
              tz.UTC,
        );
      }

      for (final (n, i) in selected.indexed) {
        final draft = drafts[i];
        final row = draft.row;
        final (depCode, depZone) = await place(draft.departureId!);
        final (arrCode, arrZone) = await place(draft.arrivalId!);
        // Hsyco logs both times as the club's local time.
        tz.TZDateTime local(DateTime naive) => tz.TZDateTime(
          depZone,
          naive.year,
          naive.month,
          naive.day,
          naive.hour,
          naive.minute,
        );
        final (selfRole, other, otherRole) = _roles(row, selfName);
        var crew = const <CrewMember>[];
        if (other != null) {
          final (name, surname) = _splitName(other);
          final person = await people.findOrAddPerson(
            name: name,
            surname: surname,
          );
          crew = [CrewMember(person: person, role: otherRole)];
        }
        await flightService.addFlight(
          departureId: draft.departureId,
          arrivalId: draft.arrivalId,
          title: '$depCode → $arrCode',
          departureTime: local(row.departure),
          arrivalTime: row.arrival == null ? null : local(row.arrival!),
          departureIanaLocation: depZone.name,
          arrivalIanaLocation: arrZone.name,
          aircraftId: draft.aircraftId,
          dayLandings: row.landings,
          flightRules: 'VFR',
          remarks: switch (row.towed) {
            final towed? => 'Sailplane tow: $towed',
            null => row.notes.trim().isEmpty ? null : row.notes.trim(),
          },
          pilotRole: selfRole.name,
          launchMethod: switch (_leg) {
            HsycoLeg.glider => LaunchMethod.aerotow,
            HsycoLeg.tow => null,
          },
          aerobatic: _leg == HsycoLeg.glider && row.type == 'ACR',
          sailplaneTows: row.towed != null ? 1 : null,
          crew: crew,
        );
        if (mounted) setState(() => _imported = n + 1);
      }
      final count = selected.length;
      _snack('$count flight${count == 1 ? '' : 's'} imported');
      if (mounted) Navigator.pop(context);
    } catch (e) {
      _snack('Import failed: $e');
    } finally {
      if (mounted) setState(() => _imported = null);
    }
  }

  static String _plural(int n, String one, String many) =>
      '$n ${n == 1 ? one : many}';

  /// A card listing what the ticked flights still need before they can be
  /// imported (an aircraft to add, an airfield to match), each with the
  /// button that sorts it out.
  Widget _todoCard({
    required String explanation,
    required IconData icon,
    required List<(String, int)> items,
    required String action,
    required void Function(String) onAction,
    required bool busy,
  }) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              explanation,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          for (final (name, count) in items)
            ListTile(
              leading: Icon(icon),
              title: Text(name),
              subtitle: Text(
                '${_plural(count, 'flight', 'flights')} to import',
              ),
              trailing: FilledButton.tonal(
                onPressed: busy ? null : () => onAction(name),
                child: Text(action),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final credentials =
        ref.watch(hsycoCredentialsProvider).value ?? const HsycoCredentials();
    final pilot = ref.watch(hsycoPilotSelectionProvider);
    final busy = _fetching || _importing;
    final drafts = _drafts;
    final missingAircraft = _missingAircraft;
    final missingAirfields = _missingAirfields;

    // The flights, latest first, under a header for each year that folds
    // them away.
    final byYear = <int, List<int>>{};
    final entries = <({int? year, int? index})>[];
    for (final (i, d) in (drafts ?? const <HsycoImportDraft>[]).indexed) {
      final year = d.row.departure.year;
      if (!byYear.containsKey(year)) entries.add((year: year, index: null));
      (byYear[year] ??= []).add(i);
      if (!_collapsed.contains(year)) entries.add((year: null, index: i));
    }

    final blocker = missingAirfields.isNotEmpty
        ? 'Match the airfields first'
        : missingAircraft.isNotEmpty
        ? 'Add the missing '
              '${missingAircraft.length == 1 ? _craft : _crafts} first'
        : null;
    final selectedCount = _selected.length;

    return Scaffold(
      floatingActionButtonLocation: closeFabLocation,
      floatingActionButton: FloatingActionButton(
        heroTag: closeFabHeroTag,
        tooltip: 'Close',
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Icon(Icons.close),
      ),
      // Pinned, so that a long list needn't be scrolled through to import.
      bottomNavigationBar: drafts == null || drafts.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton(
                  onPressed: selectedCount == 0 || blocker != null || busy
                      ? null
                      : _import,
                  child: Text(switch (_imported) {
                    final n? => 'Importing $n of $selectedCount…',
                    null =>
                      blocker ??
                          'Import ${_plural(selectedCount, 'flight', 'flights')}',
                  }),
                ),
              ),
            ),
      body: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverList.list(
              children: [
                const PageTitle(
                  'Import from Hsyco',
                  belowCloseButton: true,
                  horizontalPadding: 0,
                ),
                const SectionHeader(title: 'Club Account', uppercase: true),
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.vpn_key_outlined),
                    title: Text(credentials.baseUrl ?? 'Not set up'),
                    subtitle: SecretStatus(
                      isSet: credentials.isSet,
                      missing: 'Enter the club\'s Hsyco address, PIN and PUK',
                    ),
                    trailing: FilledButton.tonal(
                      onPressed: busy ? null : _editAccount,
                      child: Text(credentials.isSet ? 'Change' : 'Set up'),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                const SectionHeader(title: 'Pilot', uppercase: true),
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.person_outline),
                    title: const Text('Pilot'),
                    subtitle: Text(pilot.name ?? 'Not chosen'),
                    trailing: TextButton(
                      onPressed: credentials.isSet && !busy
                          ? _choosePilot
                          : null,
                      child: const Text('Choose'),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                const SectionHeader(title: 'Flights', uppercase: true),
                Card(
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (final from in [true, false]) ...[
                        ListTile(
                          leading: Icon(
                            from ? Icons.event_outlined : Icons.event_available,
                          ),
                          title: Text(from ? 'From' : 'To'),
                          subtitle: Text(switch (from ? _from : _to) {
                            final day? => _dayFormat.format(day),
                            null =>
                              from ? 'The first flight' : 'The last flight',
                          }),
                          trailing: (from ? _from : _to) == null
                              ? null
                              : IconButton(
                                  tooltip: 'Clear',
                                  icon: const Icon(Icons.close),
                                  onPressed: busy
                                      ? null
                                      : () => _setDay(from: from, day: null),
                                ),
                          enabled: !busy,
                          onTap: () => _pickDay(from: from),
                        ),
                        const Divider(height: 1, indent: 16),
                      ],
                      ListTile(
                        leading: const Icon(Icons.cloud_download_outlined),
                        title: const Text('Check for flights'),
                        subtitle: _error != null
                            ? Text(
                                _error!,
                                style: TextStyle(
                                  color: theme.colorScheme.error,
                                ),
                              )
                            : null,
                        trailing: _fetching
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.chevron_right),
                        enabled: credentials.isSet && pilot.isSet && !busy,
                        onTap: _fetch,
                      ),
                    ],
                  ),
                ),
                if (missingAirfields.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  const SectionHeader(
                    title: 'Airfields to Match',
                    uppercase: true,
                  ),
                  _todoCard(
                    explanation:
                        'Hsyco names airfields its own way. Tell Zenith which '
                        'airport each one is: it is remembered for next time. '
                        'Or untick their flights to leave them out.',
                    icon: Icons.place_outlined,
                    items: missingAirfields,
                    action: 'Choose',
                    onAction: _matchAirfield,
                    busy: busy,
                  ),
                ],
                if (missingAircraft.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  const SectionHeader(
                    title: '$_crafts to Add',
                    uppercase: true,
                  ),
                  _todoCard(
                    explanation:
                        'Every flight is logged with its $_craft. Add '
                        '${missingAircraft.length == 1 ? 'this one' : 'these'} '
                        'to Zenith first, or untick '
                        '${missingAircraft.length == 1 ? 'its' : 'their'} '
                        'flights to leave them out.',
                    icon: Icons.flight_outlined,
                    items: missingAircraft,
                    action: 'Add',
                    onAction: _addAircraft,
                    busy: busy,
                  ),
                ],
                if (drafts != null && drafts.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('No flights found on Hsyco for this pilot.'),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          ),
          // Built as they scroll into view: an instructor's report runs to
          // thousands of flights.
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverList.builder(
              itemCount: entries.length,
              itemBuilder: (context, n) {
                final entry = entries[n];
                if (entry.year case final year?) {
                  final indices = byYear[year]!;
                  final ticked = indices.where(_selected.contains).length;
                  final collapsed = _collapsed.contains(year);
                  return Padding(
                    padding: const EdgeInsets.only(top: 8, bottom: 4),
                    child: ListTile(
                      tileColor: theme.colorScheme.surfaceContainerHigh,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      contentPadding: const EdgeInsets.only(left: 4, right: 16),
                      // Ticks or unticks the whole year.
                      leading: Checkbox(
                        tristate: true,
                        value: ticked == 0
                            ? false
                            : ticked == indices.length
                            ? true
                            : null,
                        onChanged: busy
                            ? null
                            : (_) => setState(() {
                                if (ticked == indices.length) {
                                  _selected.removeAll(indices);
                                } else {
                                  _selected.addAll(indices);
                                }
                              }),
                      ),
                      title: Text(
                        '$year',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        '${_plural(indices.length, 'flight', 'flights')}'
                        '${ticked == indices.length ? '' : ' · $ticked ticked'}',
                      ),
                      trailing: AnimatedRotation(
                        turns: collapsed ? 0 : 0.5,
                        duration: const Duration(milliseconds: 200),
                        child: const Icon(Icons.expand_more),
                      ),
                      // Folds or unfolds the year's flights.
                      onTap: () => setState(() {
                        if (!_collapsed.remove(year)) _collapsed.add(year);
                      }),
                    ),
                  );
                }
                final i = entry.index!;
                final d = drafts![i];
                return CheckboxListTile(
                  contentPadding: const EdgeInsets.only(left: 16, right: 16),
                  value: _selected.contains(i),
                  onChanged: busy
                      ? null
                      : (checked) => setState(() {
                          if (checked ?? false) {
                            _selected.add(i);
                          } else {
                            _selected.remove(i);
                          }
                        }),
                  title: Text(
                    '${_dateFormat.format(d.row.departure)} · '
                    '${d.registration}',
                  ),
                  subtitle: Text(
                    [
                      if (d.row.duration != null)
                        DurationFormatter.hm(d.row.duration!),
                      if (d.row.towed case final towed?) 'Towing $towed',
                      if (HsycoImportService.airfieldKey(
                            d.row.departureAirport,
                          ) !=
                          HsycoImportService.airfieldKey(d.row.arrivalAirport))
                        '${d.row.departureAirport} → ${d.row.arrivalAirport}',
                      ?_roles(d.row, pilot.name).$2,
                      if (d.aircraftId == null)
                        '${_craft[0].toUpperCase()}${_craft.substring(1)} '
                            'not in Zenith',
                      if (d.alreadyLogged) 'Already in the logbook',
                    ].join(' · '),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _AccountDialog extends ConsumerStatefulWidget {
  const _AccountDialog({required this.credentials});
  final HsycoCredentials? credentials;

  @override
  ConsumerState<_AccountDialog> createState() => _AccountDialogState();
}

class _AccountDialogState extends ConsumerState<_AccountDialog> {
  late final _url = TextEditingController(text: widget.credentials?.baseUrl);
  late final _pin = TextEditingController(text: widget.credentials?.pin);
  late final _puk = TextEditingController(text: widget.credentials?.puk);
  bool _checking = false;
  bool _show = false;
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    _pin.dispose();
    _puk.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final url = _url.text.trim();
    final pin = _pin.text.trim();
    final puk = _puk.text.trim();
    if (url.isEmpty || pin.isEmpty) {
      setState(() => _error = 'Enter the Hsyco address and PIN');
      return;
    }
    setState(() {
      _checking = true;
      _error = null;
    });
    await ref
        .read(hsycoCredentialsProvider.notifier)
        .set(baseUrl: url, pin: pin, puk: puk.isEmpty ? null : puk);
    if (!mounted) return;
    Navigator.pop(context);
  }

  Future<void> _remove() async {
    await ref.read(hsycoCredentialsProvider.notifier).set();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final isSet = widget.credentials?.isSet ?? false;
    return AlertDialog(
      title: Text(isSet ? 'Change Hsyco Account' : 'Hsyco Account'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _url,
              enabled: !_checking,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Hsyco address',
                hintText: 'https://club.hsyco.net/hsycoserver/avt',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _pin,
              enabled: !_checking,
              autocorrect: false,
              obscureText: !_show,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'PIN',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _puk,
              enabled: !_checking,
              autocorrect: false,
              obscureText: !_show,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'PUK',
                helperText: 'Asked the first time an app or device signs in',
                helperMaxLines: 2,
                border: const OutlineInputBorder(),
                errorText: _error,
                suffixIcon: IconButton(
                  tooltip: _show ? 'Hide' : 'Show',
                  icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _show = !_show),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _checking ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (isSet)
          TextButton(
            onPressed: _checking ? null : _remove,
            child: const Text('Remove'),
          ),
        FilledButton(
          onPressed: _checking ? null : _save,
          child: _checking
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Save'),
        ),
      ],
    );
  }
}

/// Picks a pilot out of the club's roster, searchable by name.
class _PilotSheet extends StatefulWidget {
  const _PilotSheet(this.pilots);
  final List<HsycoPilot> pilots;

  @override
  State<_PilotSheet> createState() => _PilotSheetState();
}

class _PilotSheetState extends State<_PilotSheet> {
  final _controller = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _query.trim().toLowerCase();
    final filtered = query.isEmpty
        ? widget.pilots
        : widget.pilots
              .where((p) => p.name.toLowerCase().contains(query))
              .toList();
    // Kept above the keyboard the search field opens.
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                controller: _controller,
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'Search your name',
                  prefixIcon: Icon(Icons.search),
                  border: OutlineInputBorder(),
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final pilot in filtered)
                    ListTile(
                      title: Text(pilot.name),
                      onTap: () => Navigator.pop(context, pilot),
                    ),
                ],
              ),
            ),
            SizedBox(height: 16 + MediaQuery.paddingOf(context).bottom),
          ],
        ),
      ),
    );
  }
}
