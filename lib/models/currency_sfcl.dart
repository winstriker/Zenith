// What keeps a glider pilot's licence usable in Zenith Soar: validity dates
// and recency worked out from the logbook, under EASA Part-SFCL (Annex III
// to Regulation (EU) 2018/1976, as amended by Regulation (EU) 2020/358) and
// Part-MED. Zenith's Part-FCL rules are in currency.dart; the two don't mix.
//
//  * SFCL.115(a)(2)(ii): passengers only after 10 hours or 30 launches as
//    PIC since the SPL was issued (or with an FI(S) certificate);
//  * SFCL.150: privileges for sailplanes and/or TMGs, entered as the class
//    ratings of the SPL; sailplanes only when none is entered;
//  * SFCL.155(c): 5 launches in 2 years for each launch method (bungee: 2);
//  * SFCL.160(a), (b): sailplane and TMG recency; (e) passengers;
//  * SFCL.205(f): 5 tows in 2 years for each towing rating;
//  * SFCL.215(e): cloud flying privileges;
//  * SFCL.360: FI(S) recency; SFCL.460: FE(S) validity.
// No recency for aerobatic privileges (SFCL.200) and the TMG night rating
// (SFCL.210).
//
// "Sailplanes" include powered sailplanes and TMGs unless the rule excludes
// TMGs (GM1 SFCL.001): AircraftClass.sailplane is a sailplane excluding
// TMGs, AircraftClass.tmg a TMG. Every landing ends one launch (sailplanes)
// or take-off (TMGs). FSTD sessions don't count for any Part-SFCL rule.

import '../services/database.dart';
import 'currency.dart';

/// The towing ratings of SFCL.205, as stored in a towing rating's name.
const sfclTowingNames = ['Sailplane', 'Banner'];

/// Works out every [CurrencyItem] of a glider pilot on [today].
class SfclCurrencyCalculator {
  SfclCurrencyCalculator({
    required this.licences,
    required this.medicals,
    required this.flights,
    required DateTime today,
  }) : today = dateOnly(today);

  final List<LicenceWithRatings> licences;
  final List<MedicalCertificate> medicals;
  final List<CurrencyFlight> flights;
  final DateTime today;

  /// The flights flown by the end of [today], most recent first.
  late final List<CurrencyFlight> _flown = [
    for (final f in flights)
      if (f.simulator == null && !dateOnly(f.date).isAfter(today)) f,
  ]..sort((a, b) => b.date.compareTo(a.date));

  late final List<LicenceWithRatings> _spls = [
    for (final l in licences)
      if (l.licence.kind == LicenceKind.spl) l,
  ];

  List<CurrencyItem> compute() => [
    for (final m in medicals) medicalCurrencyItem(m),
    for (final l in licences) ...[
      for (final r in l.ratings)
        if (r.expiryDate != null) _validity(l.licence, r),
      if (l.licence.kind == LicenceKind.spl) ..._splRecency(l),
      for (final r in l.ratings)
        if (r.kind == RatingKind.cloudFlying)
          _cloudFlying(l.licence, r)
        else if (r.kind == RatingKind.instructor)
          _instructor(l.licence, r)
        else if (r.kind == RatingKind.towing)
          _towing(l.licence, r),
    ],
    ..._passengerRecency(),
    ..._launchMethods(),
  ];

  // Privileges ---------------------------------------------------------------

  static bool _sailplane(CurrencyFlight f) =>
      f.aircraftClass == AircraftClass.sailplane;
  static bool _tmg(CurrencyFlight f) => f.aircraftClass == AircraftClass.tmg;

  /// On a sailplane, TMGs included (GM1 SFCL.001).
  static bool _anySailplane(CurrencyFlight f) => _sailplane(f) || _tmg(f);

  /// The privilege of [l] for [cls], when entered.
  static LicenceRating? _privilege(LicenceWithRatings l, AircraftClass cls) => l
      .ratings
      .where((r) => r.kind == RatingKind.classRating)
      .where((r) => r.aircraftClass == cls)
      .firstOrNull;

  /// SFCL.150: without privileges entered, an SPL is for sailplanes.
  static bool _holdsSailplane(LicenceWithRatings l) =>
      _privilege(l, AircraftClass.sailplane) != null ||
      !l.ratings.any(
        (r) =>
            r.kind == RatingKind.classRating &&
            r.aircraftClass == AircraftClass.tmg,
      );

  // Validity -----------------------------------------------------------------

  /// A rating with an expiry date: in Part-SFCL only the FE(S) certificate
  /// has one (SFCL.460(a)).
  CurrencyItem _validity(Licence licence, LicenceRating r) {
    final expiry = dateOnly(r.expiryDate!);
    final check = r.lastCheckDate == null ? null : dateOnly(r.lastCheckDate!);
    var reference = r.kind.sfclReference;
    final notes = <String>[];
    final sections = <RequirementSection>[];
    if (r.kind == RatingKind.examiner) {
      if (expiry.isBefore(today)) {
        reference = 'SFCL.460(d)';
        notes.add(
          'Expired: to resume the privileges, complete an examiner refresher '
          'course and an assessment of competence (SFCL.445).',
        );
      } else {
        reference = 'SFCL.460(a)';
        final from = addMonths(expiry, -24);
        sections.add(
          RequirementSection(
            title: 'Revalidation',
            reference: 'SFCL.460(b)',
            requirements: [
              Requirement(
                'Demonstration to an inspector or authorised examiner',
                done:
                    check != null &&
                        !check.isBefore(from) &&
                        !check.isAfter(today)
                    ? 1
                    : 0,
                needed: 1,
              ),
            ],
            notes: [
              '${today.isBefore(from) ? 'From' : 'Since'} '
                  '${currencyDate(from)}, the 24 months before expiry: the '
                  'date entered as the last assessment of competence on the '
                  'certificate counts.',
              'An examiner refresher course during the validity period is '
                  'needed as well (SFCL.460(b)(1)); it isn\'t tracked here.',
            ],
          ),
        );
      }
    }
    return CurrencyItem(
      key: 'rating:${r.id}',
      kind: CurrencyKind.validity,
      title: r.title,
      subtitle: licence.title,
      reference: reference,
      validUntil: expiry,
      notes: notes,
      sections: sections,
      lastCheck: check,
      licenceId: licence.id,
      ratingId: r.id,
    );
  }

  // Recency ------------------------------------------------------------------

  /// SFCL.160(a) and (b), for the privileges the SPL [l] holds.
  List<CurrencyItem> _splRecency(LicenceWithRatings l) {
    final licence = l.licence;
    final sailplane = _privilege(l, AircraftClass.sailplane);
    final tmg = _privilege(l, AircraftClass.tmg);
    final onSailplanes = _flown.where(_anySailplane).toList();
    final items = <CurrencyItem>[];

    if (_holdsSailplane(l)) {
      final excludingTmg = _flown.where(_sailplane).toList();
      items.add(
        _twoYears(
          key: 'spl:${licence.id}:sailplane',
          title: '${licence.title} recency on sailplanes',
          reference: 'SFCL.160(a)',
          experience: [
            (
              'Flight time as PIC, dual or supervised solo',
              onSailplanes,
              (f) => (f.pic + f.dual).inMinutes,
              5 * 60,
              RequirementUnit.minutes,
            ),
            (
              'Launches on sailplanes, excluding TMGs',
              excludingTmg,
              (f) => f.landings,
              15,
              RequirementUnit.count,
            ),
            (
              'Training flights with an FI(S)',
              excludingTmg,
              (f) => f.dual > Duration.zero ? 1 : 0,
              2,
              RequirementUnit.count,
            ),
          ],
          check: _latest(
            _latest(
              _day(licence.proficiencyCheckDate),
              _day(sailplane?.lastCheckDate),
            ),
            _lastCheckFlight(_sailplane),
          ),
          checkNote:
              'Or pass a proficiency check with an FE(S) on a sailplane, '
              'excluding TMGs (SFCL.160(a)(2)).',
          notes: const [
            'The flight time may be on any sailplane, TMGs included. '
                'Supervised solo flights are logged as PIC.',
          ],
          licence: licence,
          rating: sailplane,
        ),
      );
    }

    if (tmg != null) {
      final onTmg = _flown.where(_tmg).toList();
      items.add(
        _twoYears(
          key: 'spl:${licence.id}:tmg',
          title: '${licence.title} recency on TMGs',
          reference: 'SFCL.160(b)',
          experience: [
            (
              'Flight time as PIC, dual or supervised solo',
              onSailplanes,
              (f) => (f.pic + f.dual).inMinutes,
              12 * 60,
              RequirementUnit.minutes,
            ),
            (
              'Flight time on TMGs',
              onTmg,
              (f) => (f.pic + f.dual).inMinutes,
              6 * 60,
              RequirementUnit.minutes,
            ),
            (
              'Take-offs and landings on TMGs',
              onTmg,
              (f) => f.landings,
              12,
              RequirementUnit.count,
            ),
            (
              'Training flight of 1 hour with an instructor',
              onTmg,
              (f) => f.dual >= const Duration(hours: 1) ? 1 : 0,
              1,
              RequirementUnit.count,
            ),
          ],
          check: _latest(_day(tmg.lastCheckDate), _lastCheckFlight(_tmg)),
          checkNote:
              'Or pass a proficiency check with an examiner on a TMG '
              '(SFCL.160(b)(2)).',
          notes: const [
            'Not needed while you also hold a Part-FCL licence with TMG '
                'privileges (SFCL.160(c)).',
          ],
          licence: licence,
          rating: tmg,
        ),
      );
    }

    final passengers = _passengerExperience(l);
    if (passengers != null) items.add(passengers);
    return items;
  }

  /// A 2-year rule met by all of [experience] or by a check: SFCL.160(a)
  /// and (b). Each experience is (label, flights, amount, needed, unit).
  CurrencyItem _twoYears({
    required String key,
    required String title,
    required String reference,
    required List<
      (
        String,
        List<CurrencyFlight>,
        int Function(CurrencyFlight),
        int,
        RequirementUnit,
      )
    >
    experience,
    required DateTime? check,
    required String checkNote,
    required List<String> notes,
    required Licence licence,
    LicenceRating? rating,
  }) {
    final rolled = [
      for (final (_, flown, amount, needed, _) in experience)
        rollingWindow(
          flown,
          today: today,
          amount: amount,
          needed: needed,
          until: _in2Years,
        ),
    ];
    final ends = [for (final r in rolled) r.validUntil];
    final byExperience = ends.contains(null)
        ? null
        : ends.nonNulls.reduce((a, b) => a.isBefore(b) ? a : b);
    final byCheck = check == null ? null : _in2Years(check);
    return CurrencyItem(
      key: key,
      kind: CurrencyKind.recency,
      title: title,
      subtitle: 'Last 2 years',
      reference: reference,
      validUntil: _latest(byExperience, byCheck),
      requirementsTitle: 'In the last 2 years',
      requirements: [
        for (final (i, (label, _, _, needed, unit)) in experience.indexed)
          Requirement(label, done: rolled[i].done, needed: needed, unit: unit),
      ],
      notes: [
        if (byCheck != null)
          'Proficiency check on ${currencyDate(check!)}: recent until '
              '${currencyDate(byCheck)}.'
        else
          checkNote,
        ...notes,
        'The FI(S) signs the dual, supervised and training flights, the '
            'examiner the check, in the logbook (SFCL.160(d)).',
      ],
      licenceId: licence.id,
      ratingId: rating?.id,
    );
  }

  /// SFCL.115(a)(2)(ii)(A): passengers only after 10 hours or 30 launches
  /// (or take-offs and landings) as PIC on sailplanes since the SPL was
  /// issued, and a training flight with an FI(S). Not needed with an FI(S)
  /// certificate ((B)).
  CurrencyItem? _passengerExperience(LicenceWithRatings l) {
    final issued = _day(l.licence.issueDate);
    final instructor = licences.any(
      (x) => x.ratings.any((r) => r.kind == RatingKind.instructor),
    );
    if (issued == null || instructor) return null;
    final since = [
      for (final f in _flown)
        if (_anySailplane(f) &&
            f.pic > Duration.zero &&
            !dateOnly(f.date).isBefore(issued))
          f,
    ];
    final pic = since.fold(Duration.zero, (s, f) => s + f.pic);
    final launches = since.fold(0, (s, f) => s + f.landings);
    // shortcut: the training flight with an FI(S) isn't logged as such, so
    // the item goes once the experience is met; track it if pilots ask.
    if (pic >= const Duration(hours: 10) || launches >= 30) return null;
    return CurrencyItem(
      key: 'spl-passengers:${l.licence.id}',
      kind: CurrencyKind.recency,
      title: 'Passengers on ${l.licence.title}',
      reference: 'SFCL.115(a)(2)(ii)',
      validUntil: null,
      requirementsTitle: 'As PIC since the licence was issued',
      requirements: [
        Requirement.time(
          'PIC time on sailplanes',
          done: pic,
          needed: const Duration(hours: 10),
        ),
        Requirement(
          'Launches or take-offs and landings',
          done: launches,
          needed: 30,
        ),
      ],
      anyRequirement: true,
      notes: [
        'Counted since ${currencyDate(issued)}, when the licence was issued.',
        'Then fly a training flight demonstrating to an FI(S) the competence '
            'to carry passengers, signed by them in the logbook '
            '(SFCL.115(d)). Not needed with an FI(S) certificate.',
      ],
      licenceId: l.licence.id,
    );
  }

  /// SFCL.160(e): passengers on sailplanes and on TMGs, at night as well
  /// with a TMG night rating.
  List<CurrencyItem> _passengerRecency() {
    final sailplane = _spls.where(_holdsSailplane).firstOrNull;
    final tmg = _spls
        .where((l) => _privilege(l, AircraftClass.tmg) != null)
        .firstOrNull;
    final night =
        tmg != null &&
        _spls.any((l) => l.ratings.any((r) => r.kind == RatingKind.night));

    CurrencyItem item({
      required String key,
      required String title,
      required String reference,
      required String label,
      required bool Function(CurrencyFlight) on,
      required int Function(CurrencyFlight) amount,
      required int needed,
      required LicenceWithRatings licence,
      required AircraftClass cls,
    }) {
      final rolled = rollingWindow(
        [
          for (final f in _flown)
            if (on(f) && f.pic > Duration.zero) f,
        ],
        today: today,
        amount: amount,
        needed: needed,
        until: plus90Days,
      );
      return CurrencyItem(
        key: key,
        kind: CurrencyKind.recency,
        title: title,
        subtitle: 'As PIC, last 90 days',
        reference: reference,
        validUntil: rolled.validUntil,
        requirementsTitle: 'In the last 90 days',
        requirements: [Requirement(label, done: rolled.done, needed: needed)],
        licenceId: licence.licence.id,
        ratingId: _privilege(licence, cls)?.id,
      );
    }

    return [
      if (sailplane != null)
        item(
          key: 'passengers:sailplane',
          title: 'Passengers on sailplanes',
          reference: 'SFCL.160(e)(1)',
          label: 'Launches as PIC, excluding TMGs',
          on: _sailplane,
          amount: (f) => f.landings,
          needed: 3,
          licence: sailplane,
          cls: AircraftClass.sailplane,
        ),
      if (tmg != null)
        item(
          key: 'passengers:tmg',
          title: 'Passengers on TMGs',
          reference: 'SFCL.160(e)(2)',
          label: 'Take-offs and landings as PIC',
          on: _tmg,
          amount: (f) => f.landings,
          needed: 3,
          licence: tmg,
          cls: AircraftClass.tmg,
        ),
      if (night)
        item(
          key: 'night:tmg',
          title: 'Night passengers on TMGs',
          reference: 'SFCL.160(e)(2)',
          label: 'Night take-offs and landings as PIC',
          on: _tmg,
          amount: (f) => f.nightLandings,
          needed: 1,
          licence: tmg,
          cls: AircraftClass.tmg,
        ),
    ];
  }

  /// SFCL.155(c): 5 launches in 2 years for each launch method the pilot
  /// holds privileges for (2 for the bungee launch). Winch and car launch
  /// go together (SFCL.155(a)(1)); TMG take-offs count as self-launches.
  List<CurrencyItem> _launchMethods() {
    final privileges = [
      for (final l in licences)
        for (final r in l.ratings)
          if (r.kind == RatingKind.launchMethod && r.launchMethod != null)
            (licence: l.licence, rating: r),
    ];
    final spl = _spls.firstOrNull;
    if (privileges.isEmpty && spl == null) return const [];
    const groups = [
      ('aerotow', 'Aerotow', [LaunchMethod.aerotow], 5),
      (
        'winch',
        'Winch and car launch',
        [LaunchMethod.winch, LaunchMethod.car],
        5,
      ),
      ('selfLaunch', 'Self-launch', [LaunchMethod.selfLaunch], 5),
      ('bungee', 'Bungee launch', [LaunchMethod.bungee], 2),
    ];
    return [
      for (final (key, title, methods, needed) in groups)
        if (privileges
                .where((p) => p.rating.launchMethod!.covers(methods.first))
                .firstOrNull
            case final privilege
            // Without privileges entered, shown once the method has been
            // flown.
            when privilege != null ||
                (privileges.isEmpty &&
                    _flown.any((f) => methods.contains(f.launchMethod))))
          () {
            final selfLaunch = methods.contains(LaunchMethod.selfLaunch);
            final rolled = rollingWindow(
              [
                for (final f in _flown)
                  if (methods.contains(f.launchMethod) ||
                      (selfLaunch && _tmg(f)))
                    f,
              ],
              today: today,
              amount: (f) => f.landings,
              needed: needed,
              until: _in2Years,
            );
            return CurrencyItem(
              key: 'launch:$key',
              kind: CurrencyKind.recency,
              title: '$title privileges',
              subtitle: 'Last 2 years',
              reference: 'SFCL.155(c)',
              validUntil: rolled.validUntil,
              requirementsTitle: 'In the last 2 years',
              requirements: [
                Requirement(
                  selfLaunch ? 'Self-launches or TMG take-offs' : 'Launches',
                  done: rolled.done,
                  needed: needed,
                ),
              ],
              notes: [
                'Launches as PIC, dual or supervised solo count.',
                'Otherwise fly the missing launches dual or solo under the '
                    'supervision of an instructor (SFCL.155(d)).',
                if (privilege == null)
                  'Shown for the methods in your logbook: enter your launch '
                      'method privileges on the SPL to follow those instead.',
              ],
              licenceId: privilege?.licence.id ?? spl!.licence.id,
              ratingId: privilege?.rating.id,
            );
          }(),
    ];
  }

  /// SFCL.205(f), (g): 5 tows in the last 2 years for a sailplane towing or
  /// banner towing rating, each counting its own tows.
  CurrencyItem _towing(Licence licence, LicenceRating r) {
    final name = r.name?.toLowerCase() ?? '';
    final sailplane = name.contains('sailplane') || name.contains('glider');
    final banner = name.contains('banner');
    // A name that says neither (typed before the choice, or none): every
    // tow counts.
    final sailplanes = sailplane || !banner;
    final banners = banner || !sailplane;
    final rolled = rollingWindow(
      _flown,
      today: today,
      amount: (f) =>
          (sailplanes ? f.sailplaneTows : 0) + (banners ? f.bannerTows : 0),
      needed: 5,
      until: _in2Years,
    );
    return CurrencyItem(
      key: 'towing:${r.id}',
      kind: CurrencyKind.recency,
      title: '${r.title} privileges',
      subtitle: 'Last 2 years',
      reference: 'SFCL.205(f)',
      validUntil: rolled.validUntil,
      requirementsTitle: 'In the last 2 years',
      requirements: [
        Requirement(
          switch ((sailplanes, banners)) {
            (true, false) => 'Sailplane tows',
            (false, true) => 'Banner tows',
            _ => 'Tows',
          },
          done: rolled.done,
          needed: 5,
        ),
      ],
      notes: [
        'Tows are logged on TMG flights.',
        if (rolled.validUntil == null)
          'Before towing again, fly the missing tows with or under the '
              'supervision of an instructor (SFCL.205(g)).',
      ],
      licenceId: licence.id,
      ratingId: r.id,
    );
  }

  /// SFCL.215(e): 1 hour or 5 flights as PIC in cloud in the last 2 years.
  /// Cloud flying time is logged as IFR time.
  CurrencyItem _cloudFlying(Licence licence, LicenceRating r) {
    final inCloud = [
      for (final f in _flown)
        if (_anySailplane(f) && f.picIfr > Duration.zero) f,
    ];
    final time = rollingWindow(
      inCloud,
      today: today,
      amount: (f) => f.picIfr.inMinutes,
      needed: 60,
      until: _in2Years,
    );
    final count = rollingWindow(
      inCloud,
      today: today,
      amount: (_) => 1,
      needed: 5,
      until: _in2Years,
    );
    return CurrencyItem(
      key: 'cloud:${r.id}',
      kind: CurrencyKind.recency,
      title: r.title,
      subtitle: 'Last 2 years',
      reference: 'SFCL.215(e)',
      validUntil: _latest(time.validUntil, count.validUntil),
      requirementsTitle: 'In the last 2 years, as PIC in cloud',
      requirements: [
        Requirement.time(
          'Cloud flying time',
          done: Duration(minutes: time.done),
          needed: const Duration(hours: 1),
        ),
        Requirement('Cloud flights', done: count.done, needed: 5),
      ],
      anyRequirement: true,
      notes: const [
        'Cloud flying time is the IFR time logged as PIC on sailplanes.',
        'Otherwise pass a proficiency check with an FE(S), or fly the missing '
            'time or flights with an FI(S) (SFCL.215(f)).',
        'Holding a BIR or an IR(A), this is fully credited (SFCL.215(g)).',
      ],
      licenceId: licence.id,
      ratingId: r.id,
    );
  }

  /// SFCL.360: an FI(S) instructs with, in the last 3 years, an instructor
  /// refresher training and 30 hours or 60 launches (or take-offs and
  /// landings) of instruction, FE(S) hours included.
  CurrencyItem _instructor(Licence licence, LicenceRating r) {
    DateTime until(DateTime d) => addMonths(d, 36);
    final instructing = _flown.where(_anySailplane).toList();
    final hours = rollingWindow(
      instructing,
      today: today,
      amount: (f) => (f.instructor + f.examiner).inMinutes,
      needed: 30 * 60,
      until: until,
    );
    final launches = rollingWindow(
      instructing,
      today: today,
      amount: (f) => f.instructor > Duration.zero ? f.landings : 0,
      needed: 60,
      until: until,
    );
    // shortcut: the rating's last check date stands for the last refresher
    // training; the 9-year demonstration of ability (SFCL.360(a)(2)) has no
    // date of its own yet; add one if pilots ask.
    final refresher = _day(r.lastCheckDate);
    final byRefresher = refresher == null ? null : until(refresher);
    final byExperience = _latest(hours.validUntil, launches.validUntil);
    return CurrencyItem(
      key: 'fis:${r.id}',
      kind: CurrencyKind.recency,
      title: '${r.title} privileges',
      subtitle: 'Last 3 years',
      reference: 'SFCL.360(a)(1)(ii)',
      validUntil: byExperience == null || byRefresher == null
          ? null
          : (byExperience.isBefore(byRefresher) ? byExperience : byRefresher),
      requirementsTitle: 'Instruction in the last 3 years',
      requirements: [
        Requirement.time(
          'Flight instruction as FI(S) or FE(S)',
          done: Duration(minutes: hours.done),
          needed: const Duration(hours: 30),
        ),
        Requirement(
          'Launches or take-offs and landings as FI(S)',
          done: launches.done,
          needed: 60,
        ),
      ],
      anyRequirement: true,
      notes: const [
        'Hours as FE(S) in skill tests, proficiency checks and assessments of '
            'competence count (SFCL.360(b)).',
        'Within the last 9 years you also need to have demonstrated your '
            'ability to instruct to a nominated FI(S) (SFCL.360(a)(2)); it '
            'isn\'t tracked here.',
        'Otherwise, to resume: instructor refresher training and an '
            'assessment of competence (SFCL.360(d), SFCL.345).',
      ],
      sections: [
        RequirementSection(
          title: 'Instructor refresher training',
          reference: 'SFCL.360(a)(1)(i)',
          requirements: [
            Requirement(
              'Refresher training in the last 3 years',
              done: byRefresher != null && !byRefresher.isBefore(today) ? 1 : 0,
              needed: 1,
            ),
          ],
          notes: [
            refresher == null
                ? 'Enter the date of your last instructor refresher training '
                      'on the certificate.'
                : 'Last refresher training, as entered on the certificate: '
                      '${currencyDate(refresher)}.',
          ],
        ),
      ],
      lastCheck: refresher,
      licenceId: licence.id,
      ratingId: r.id,
    );
  }

  // Helpers ------------------------------------------------------------------

  /// The day of the last flight logged as a proficiency check that [test]
  /// accepts.
  DateTime? _lastCheckFlight(bool Function(CurrencyFlight) test) {
    for (final f in _flown) {
      if (f.proficiencyCheck && test(f)) return dateOnly(f.date);
    }
    return null;
  }

  static DateTime? _day(DateTime? d) => d == null ? null : dateOnly(d);

  static DateTime? _latest(DateTime? a, DateTime? b) =>
      a == null || (b != null && b.isAfter(a)) ? b : a;

  static DateTime _in2Years(DateTime d) => addMonths(d, 24);
}
