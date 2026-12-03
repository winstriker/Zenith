import '../core/app_info.dart';
import '../services/database.dart';
import 'crew_rules.dart';

/// Flight rules as filed: anything other than plain VFR or IFR is a flight
/// that changes rules on the way (Y, Z, ...).
enum FlightRulesKind {
  vfr,
  ifr,
  mixed;

  static FlightRulesKind of(String? rules) => switch (rules) {
    null || 'VFR' => vfr,
    'IFR' => ifr,
    _ => mixed,
  };
}

/// One flight as a line of the EASA logbook: every column worked out from
/// the flight, with the pilot's [overrides] on top.
class LogbookEntry {
  LogbookEntry._({
    required this.computed,
    required this.overrides,
    required this.computedPicName,
    required this.remarks,
    required this.dayLandings,
    required this.nightLandings,
    required this.launches,
  });

  /// [selfPicName] goes in the PIC NAME column when the pilot is the PIC
  /// ("SELF" or their own name, as set in the settings).
  factory LogbookEntry.of(
    FlightWithStats flight, {
    List<CrewMember> crew = const [],
    String selfPicName = 'SELF',
    LogbookOverrides? overrides,
    bool soar = isSoarFlavor,
  }) {
    final f = flight.flight;
    final applied = overrides ?? f.logbookOverrides ?? LogbookOverrides.empty;
    final block = flight.duration;
    final blockTime = block == null || block.isNegative ? Duration.zero : block;

    // AMC1 FCL.050(i)(9): a session in an FSTD only fills in column 11, the
    // total time of the session. It isn't flight time: no aircraft, landings
    // or pilot function columns.
    if (flight.isSimulatorSession) {
      return LogbookEntry._(
        computed: {
          for (final field in LogbookTimeField.values) field: Duration.zero,
          LogbookTimeField.fstd: blockTime,
        },
        overrides: applied,
        computedPicName: '',
        // AMC1 FCL.050(i)(9)(iii): the exercise goes in the remarks.
        remarks: _remarks(
          f.remarks,
          automatic: _checkRemarks(f, crew, multiPilotOnly: false),
        ),
        dayLandings: 0,
        nightLandings: 0,
        launches: const {},
      );
    }

    // Everything below is a share of the flight's total time: an overridden
    // total moves them along, unless they're overridden as well.
    final total = applied.times[LogbookTimeField.total] ?? blockTime;
    Duration capped(Duration? d) =>
        d == null ? Duration.zero : (d > total ? total : d);

    final multiEngine = (flight.aircraftWithStats?.engineCount ?? 1) > 1;
    final selfRole = CrewRole.fromString(f.pilotRole ?? CrewRole.pic.name);
    final logbook = LogbookFunction.resolve(
      selfRole,
      crew,
      proficiencyCheck: f.proficiencyCheck,
    );
    // A second in command on board (or being it) makes it a multi-pilot
    // flight: its time goes in that column instead of the single-pilot ones.
    final multiPilot = isMultiPilot(selfRole, crew);
    Duration singlePilot({required bool me}) =>
        !multiPilot && multiEngine == me ? total : Duration.zero;
    Duration function(PilotFunction fn) =>
        logbook.function == fn ? total : Duration.zero;

    final ifr = switch (FlightRulesKind.of(f.flightRules)) {
      FlightRulesKind.vfr => Duration.zero,
      FlightRulesKind.ifr => total,
      FlightRulesKind.mixed => capped(
        f.instrumentMinutes == null
            ? null
            : Duration(minutes: f.instrumentMinutes!),
      ),
    };
    // AMC1 SFCL.050(a)(2)(vi): every landing ends one launch of the
    // flight's launch method.
    final launchCount = (f.dayLandings ?? 0) + (f.nightLandings ?? 0);

    return LogbookEntry._(
      computed: {
        LogbookTimeField.total: blockTime,
        LogbookTimeField.singlePilotSe: singlePilot(me: false),
        LogbookTimeField.singlePilotMe: singlePilot(me: true),
        LogbookTimeField.multiPilot: multiPilot ? total : Duration.zero,
        LogbookTimeField.night: capped(
          f.nightMinutes == null ? null : Duration(minutes: f.nightMinutes!),
        ),
        LogbookTimeField.ifr: ifr,
        // An instructor or an examiner is the PIC as well: their time goes
        // in both columns (AMC1 SFCL.050(b)(1)(iii), (iv)). The FCL logbook
        // has no examiner column: there it's PIC time only, as before.
        LogbookTimeField.pic: switch (logbook.function) {
          PilotFunction.instructor || PilotFunction.examiner => total,
          _ => function(PilotFunction.pic),
        },
        LogbookTimeField.picus: Duration.zero,
        LogbookTimeField.coPilot: function(PilotFunction.coPilot),
        LogbookTimeField.dual: function(PilotFunction.dual),
        LogbookTimeField.instructor: function(PilotFunction.instructor),
        LogbookTimeField.examiner: function(PilotFunction.examiner),
        // AMC1 SFCL.050(a)(2)(ix): aerobatic is an operational condition.
        LogbookTimeField.aerobatic: f.aerobatic ? total : Duration.zero,
        LogbookTimeField.tmg:
            flight.aircraftWithStats?.aircraftClass == AircraftClass.tmg
            ? total
            : Duration.zero,
        LogbookTimeField.fstd: Duration.zero,
      },
      overrides: applied,
      computedPicName: logbook.picPerson?.surname ?? selfPicName,
      remarks: _remarks(
        f.remarks,
        automatic: [
          ..._checkRemarks(
            f,
            crew,
            // AMC1 FCL.050(i)(10)(v): a check in a single-pilot aircraft
            // flown in multi-pilot operation says so. Class rated
            // aeroplanes are single-pilot ones.
            multiPilotOnly:
                multiPilot &&
                (flight.aircraftWithStats?.aircraftClass?.isClassRating ??
                    false),
          ),
          ..._functionRemarks(selfRole, crew, f, soar: soar),
          // The logbook has no tow column: the remarks keep the count
          // SFCL.205(f) asks for.
          ?_tows(f.sailplaneTows, 'sailplane'),
          ?_tows(f.bannerTows, 'banner'),
        ],
      ),
      dayLandings: f.dayLandings ?? 0,
      nightLandings: f.nightLandings ?? 0,
      launches: {
        if (f.launchMethod case final m? when launchCount > 0)
          m.abbreviation: launchCount,
      },
    );
  }

  /// Whether a flight is logged as multi-pilot: when it has a second in
  /// command or a cruise relief co-pilot, the pilot or one of the crew.
  static bool isMultiPilot(CrewRole selfRole, List<CrewMember> crew) {
    bool coPilot(CrewRole r) => r == CrewRole.sic || r == CrewRole.crcp;
    return coPilot(selfRole) || crew.any((m) => coPilot(m.role));
  }

  /// [remarks] typed by the pilot, after the entries AMC1 FCL.050(i)(10)
  /// says should always be made.
  static String _remarks(String? remarks, {required List<String> automatic}) =>
      [
        ...automatic,
        if (remarks?.trim() case final r? when r.isNotEmpty) r,
      ].join('. ');

  /// "3 sailplane tows", "1 banner tow"; null without any.
  static String? _tows(int? count, String what) => count == null || count < 1
      ? null
      : '$count $what tow${count == 1 ? '' : 's'}';

  static Person? _single(List<CrewMember> crew, CrewRole role) {
    final matches = crew.where((m) => m.role == role).toList();
    return matches.length == 1 ? matches.first.person : null;
  }

  /// AMC1 FCL.050(i)(10)(ii) and (v): the details of skill tests and
  /// proficiency checks, with the examiner's name.
  static List<String> _checkRemarks(
    Flight f,
    List<CrewMember> crew, {
    required bool multiPilotOnly,
  }) {
    final examiner = _single(crew, CrewRole.exm);
    if (!f.proficiencyCheck || examiner == null) return const [];
    final typed = (f.remarks ?? '').toLowerCase();
    // The pilot already said which test or check it was.
    final described =
        typed.contains('skill test') ||
        typed.contains('check') ||
        typed.contains('opc') ||
        typed.contains('lpc');
    return [
      described
          ? 'Examiner ${examiner.fullName}'
          : 'Proficiency check, examiner ${examiner.fullName}',
      if (multiPilotOnly) 'MP only',
    ];
  }

  /// AMC1 FCL.050(i)(10)(iii), (iv) and (vi): who certifies PICUS and SPIC
  /// time, the instructor of a dual flight that is part of an SEP, TMG or
  /// single-engine helicopter revalidation or of LAPL recency (as the pilot
  /// marked it: [Flight.revalidationFlight]), and CRCP.
  static List<String> _functionRemarks(
    CrewRole selfRole,
    List<CrewMember> crew,
    Flight f, {
    required bool soar,
  }) => switch (selfRole) {
    CrewRole.picus => [
      if (_single(crew, CrewRole.pic) case final pic?)
        'PICUS, PIC ${pic.fullName}',
    ],
    CrewRole.spic => [
      if (_single(crew, CrewRole.ins) ?? _single(crew, CrewRole.pic)
          case final ins?)
        'SPIC, instructor ${ins.fullName}',
    ],
    // Part-SFCL asks for no such remark (AMC1 SFCL.050): the instructor is
    // already in the PIC name column.
    CrewRole.dual when f.revalidationFlight && !f.proficiencyCheck && !soar => [
      if (_single(crew, CrewRole.ins) case final ins?)
        'Instructor ${ins.fullName}',
    ],
    CrewRole.crcp => const ['CRCP'],
    _ => const [],
  };

  /// Each column as worked out from the flight, before the overrides.
  final Map<LogbookTimeField, Duration> computed;
  final LogbookOverrides overrides;
  final String computedPicName;

  /// The remarks typed for the flight, after the entries the logbook should
  /// always have (AMC1 FCL.050(i)(10)): checks and their examiner, who
  /// certifies PICUS and SPIC time, the instructor of revalidation and
  /// recency dual flights, CRCP.
  /// They can't be overridden.
  final String remarks;

  /// Landings are logged as they are: they can't be overridden. None for a
  /// simulator session, whose landings only count for recent experience.
  final int dayLandings;
  final int nightLandings;

  /// One launch per landing, in the launch method's logbook column
  /// ('AT', 'WL', 'SL', 'BL'). Not overridable.
  final Map<String, int> launches;

  Duration time(LogbookTimeField field) =>
      overrides.times[field] ?? computed[field]!;

  String get picName => overrides.picName ?? computedPicName;

  bool isOverridden(LogbookTimeField field) =>
      overrides.times.containsKey(field);
}
