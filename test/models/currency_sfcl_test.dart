import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/models/currency.dart';
import 'package:zenith/models/currency_sfcl.dart';
import 'package:zenith/services/database.dart';

void main() {
  final today = DateTime(2026, 11, 16);

  Licence spl({DateTime? check, DateTime? issued}) => Licence(
    syncId: 'test',
    id: 1,
    kind: LicenceKind.spl,
    category: AircraftCategory.sailplane,
    proficiencyCheckDate: check,
    issueDate: issued,
  );

  var nextRatingId = 1;
  LicenceRating rating(
    RatingKind kind, {
    AircraftClass? cls,
    DateTime? expiry,
    DateTime? lastCheck,
    String? name,
    LaunchMethod? launch,
  }) => LicenceRating(
    id: nextRatingId++,
    licence: 1,
    kind: kind,
    aircraftClass: cls,
    name: name,
    launchMethod: launch,
    expiryDate: expiry,
    lastCheckDate: lastCheck,
    lightSingleEngine: false,
  );

  CurrencyFlight flight(
    DateTime date, {
    AircraftClass cls = AircraftClass.sailplane,
    int landings = 1,
    int nightLandings = 0,
    Duration total = const Duration(hours: 1),
    Duration? pic,
    Duration dual = Duration.zero,
    Duration instructor = Duration.zero,
    Duration examiner = Duration.zero,
    Duration ifr = Duration.zero,
    LaunchMethod? launch,
    int sailplaneTows = 0,
    int bannerTows = 0,
  }) => CurrencyFlight(
    date: date,
    total: total,
    pic: pic ?? (dual > Duration.zero ? Duration.zero : total),
    dual: dual,
    instructor: instructor,
    examiner: examiner,
    ifr: ifr,
    picIfr: ifr,
    dayLandings: landings,
    nightLandings: nightLandings,
    aircraftClass: cls,
    launchMethod: launch,
    sailplaneTows: sailplaneTows,
    bannerTows: bannerTows,
  );

  List<CurrencyItem> compute(
    List<LicenceRating> ratings,
    List<CurrencyFlight> flights, {
    Licence? licence,
  }) => SfclCurrencyCalculator(
    licences: [LicenceWithRatings(licence ?? spl(), ratings)],
    medicals: const [],
    flights: flights,
    today: today,
  ).compute();

  CurrencyItem item(List<CurrencyItem> items, String key) =>
      items.singleWhere((i) => i.key == key);

  group('sailplanes (SFCL.160(a))', () {
    final training = [
      for (var d = 1; d <= 2; d++)
        flight(DateTime(2026, 3, d), dual: const Duration(hours: 1)),
    ];

    test('5 h, 15 launches and 2 training flights in 2 years', () {
      final items = compute(const [], [
        ...training,
        for (var d = 1; d <= 13; d++) flight(DateTime(2026, 4, d)),
      ]);
      final recency = item(items, 'spl:1:sailplane');
      expect(recency.reference, 'SFCL.160(a)');
      expect(recency.requirements.every((r) => r.met), isTrue);
      // The training flights reach the 15 launches and the 2 flights.
      expect(recency.validUntil, DateTime(2028, 3));
      // Without privileges entered: sailplanes only.
      expect(items.where((i) => i.key == 'spl:1:tmg'), isEmpty);
    });

    test('TMG take-offs count for the time, not the launches', () {
      final items = compute(const [], [
        ...training,
        for (var d = 1; d <= 12; d++) flight(DateTime(2026, 4, d)),
        for (var d = 1; d <= 10; d++)
          flight(DateTime(2026, 5, d), cls: AircraftClass.tmg),
      ]);
      final recency = item(items, 'spl:1:sailplane');
      expect(recency.requirements[0].done, 24 * 60);
      expect(recency.requirements[1].done, 14);
      expect(recency.requirements[1].met, isFalse);
      expect(recency.validUntil, isNull);
    });

    test('or a proficiency check with an FE(S)', () {
      final items = compute(
        const [],
        const [],
        licence: spl(check: DateTime(2026, 6, 15)),
      );
      expect(item(items, 'spl:1:sailplane').validUntil, DateTime(2028, 6, 15));
    });
  });

  group('TMGs (SFCL.160(b))', () {
    test('12 h, 6 h and 12 take-offs on TMG, 1 h training flight', () {
      final tmg = rating(RatingKind.classRating, cls: AircraftClass.tmg);
      final items = compute(
        [tmg],
        [
          flight(
            DateTime(2026, 2),
            cls: AircraftClass.tmg,
            dual: const Duration(hours: 1),
          ),
          for (var d = 1; d <= 11; d++)
            flight(DateTime(2026, 5, d), cls: AircraftClass.tmg),
        ],
      );
      // TMG privileges only: no sailplane recency (SFCL.150(d)).
      expect(items.where((i) => i.key == 'spl:1:sailplane'), isEmpty);
      final recency = item(items, 'spl:1:tmg');
      expect(recency.reference, 'SFCL.160(b)');
      expect(recency.ratingId, tmg.id);
      expect(recency.requirements.every((r) => r.met), isTrue);
      expect(recency.validUntil, DateTime(2028, 2));
    });

    test('a training flight under 1 hour is not enough', () {
      final items = compute(
        [rating(RatingKind.classRating, cls: AircraftClass.tmg)],
        [
          flight(
            DateTime(2026, 2),
            cls: AircraftClass.tmg,
            total: const Duration(minutes: 50),
            dual: const Duration(minutes: 50),
          ),
          for (var d = 1; d <= 12; d++)
            flight(DateTime(2026, 5, d), cls: AircraftClass.tmg),
        ],
      );
      final recency = item(items, 'spl:1:tmg');
      expect(recency.requirements.last.met, isFalse);
      expect(recency.validUntil, isNull);
    });
  });

  group('passengers', () {
    test('3 launches as PIC in 90 days (SFCL.160(e))', () {
      final items = compute(
        [
          rating(RatingKind.classRating, cls: AircraftClass.sailplane),
          rating(RatingKind.classRating, cls: AircraftClass.tmg),
          rating(RatingKind.night),
        ],
        [
          flight(DateTime(2026, 11, 10), landings: 2),
          flight(DateTime(2026, 10)),
          // Dual, and a TMG: not launches as PIC in a sailplane.
          flight(
            DateTime(2026, 10, 20),
            landings: 3,
            dual: const Duration(hours: 1),
          ),
          flight(
            DateTime(2026, 9),
            cls: AircraftClass.tmg,
            landings: 2,
            nightLandings: 1,
          ),
        ],
      );
      final pax = item(items, 'passengers:sailplane');
      expect(pax.reference, 'SFCL.160(e)(1)');
      expect(pax.requirements.single.done, 3);
      expect(pax.validUntil, DateTime(2026, 12, 30));
      expect(item(items, 'passengers:tmg').validUntil, DateTime(2026, 11, 30));
      expect(item(items, 'night:tmg').validUntil, DateTime(2026, 11, 30));
    });

    test('10 h or 30 launches as PIC since the issue (SFCL.115)', () {
      final licence = spl(issued: DateTime(2026));
      final flights = [
        flight(DateTime(2025, 12), total: const Duration(hours: 9)),
        for (var d = 1; d <= 5; d++) flight(DateTime(2026, 5, d), landings: 2),
      ];
      final pax = item(
        compute(const [], flights, licence: licence),
        'spl-passengers:1',
      );
      expect(pax.anyRequirement, isTrue);
      expect(pax.requirements[0].done, 5 * 60);
      expect(pax.requirements[1].done, 10);
      expect(pax.validUntil, isNull);
      // Not needed with an FI(S) certificate.
      expect(
        compute(
          [rating(RatingKind.instructor)],
          flights,
          licence: licence,
        ).where((i) => i.key == 'spl-passengers:1'),
        isEmpty,
      );
    });
  });

  test('launch methods: 5 in 2 years, bungee 2 (SFCL.155(c))', () {
    final items = compute(const [], [
      flight(DateTime(2026, 7), landings: 2, launch: LaunchMethod.car),
      flight(DateTime(2026, 6), landings: 3, launch: LaunchMethod.winch),
      flight(DateTime(2026, 5), landings: 2, launch: LaunchMethod.selfLaunch),
      // TMG take-offs count as self-launches.
      flight(DateTime(2026, 4), cls: AircraftClass.tmg, landings: 3),
      flight(DateTime(2025, 12), landings: 2, launch: LaunchMethod.bungee),
    ]);
    final winch = item(items, 'launch:winch');
    expect(winch.requirements.single.done, 5);
    expect(winch.validUntil, DateTime(2028, 6));
    final selfLaunch = item(items, 'launch:selfLaunch');
    expect(selfLaunch.requirements.single.done, 5);
    expect(selfLaunch.validUntil, DateTime(2028, 4));
    expect(item(items, 'launch:bungee').validUntil, DateTime(2027, 12));
    // Never flown: not tracked.
    expect(items.where((i) => i.key == 'launch:aerotow'), isEmpty);
  });

  group('launch method privileges (SFCL.155)', () {
    test('drive the items, flown or not', () {
      final aerotow = rating(
        RatingKind.launchMethod,
        launch: LaunchMethod.aerotow,
      );
      final items = compute(
        [aerotow],
        [flight(DateTime(2026, 6), landings: 3, launch: LaunchMethod.winch)],
      );
      final item_ = item(items, 'launch:aerotow');
      expect(item_.ratingId, aerotow.id);
      expect(item_.validUntil, isNull);
      expect(item_.requirements.single.done, 0);
      // Flown without the privilege entered: not tracked.
      expect(items.where((i) => i.key == 'launch:winch'), isEmpty);
    });

    test('a winch launch privilege covers car launches', () {
      final winch = rating(RatingKind.launchMethod, launch: LaunchMethod.winch);
      final items = compute(
        [winch],
        [
          flight(DateTime(2026, 7), landings: 3, launch: LaunchMethod.car),
          flight(DateTime(2026, 6), landings: 2, launch: LaunchMethod.winch),
        ],
      );
      final item_ = item(items, 'launch:winch');
      expect(item_.title, 'Winch and car launch privileges');
      expect(item_.requirements.single.done, 5);
      expect(item_.validUntil, DateTime(2028, 6));
      expect(winch.title, 'Winch and car launch privileges');
    });

    test('offered in the flight form', () {
      const winch = [LaunchMethod.winch];
      expect(
        offeredLaunchMethods(winch, hideUnprivileged: false),
        LaunchMethod.values,
      );
      expect(
        offeredLaunchMethods(const [], hideUnprivileged: true),
        LaunchMethod.values,
      );
      expect(offeredLaunchMethods(winch, hideUnprivileged: true), [
        LaunchMethod.winch,
        LaunchMethod.car,
      ]);
      // An edited flight keeps its own.
      expect(
        offeredLaunchMethods(
          winch,
          hideUnprivileged: true,
          current: LaunchMethod.bungee,
        ),
        [LaunchMethod.winch, LaunchMethod.car, LaunchMethod.bungee],
      );
    });
  });

  group('towing (SFCL.205(f))', () {
    final flights = [
      flight(DateTime(2026, 8), cls: AircraftClass.tmg, sailplaneTows: 3),
      flight(DateTime(2026, 7), cls: AircraftClass.tmg, bannerTows: 1),
      flight(DateTime(2025, 9), cls: AircraftClass.tmg, sailplaneTows: 2),
    ];

    test('5 sailplane tows in 2 years', () {
      final r = rating(RatingKind.towing, name: 'Sailplane');
      final towing = item(compute([r], flights), 'towing:${r.id}');
      expect(towing.reference, 'SFCL.205(f)');
      expect(towing.requirements.single.done, 5);
      expect(towing.validUntil, DateTime(2027, 9));
      expect(towing.notes.join(), isNot(contains('SFCL.205(g)')));
    });

    test('banner tows count on their own; unmet, SFCL.205(g)', () {
      final r = rating(RatingKind.towing, name: 'Banner');
      final towing = item(compute([r], flights), 'towing:${r.id}');
      expect(towing.requirements.single.label, 'Banner tows');
      expect(towing.requirements.single.done, 1);
      expect(towing.validUntil, isNull);
      expect(towing.notes.join(), contains('SFCL.205(g)'));
    });

    test('an unrecognised name counts every tow', () {
      final r = rating(RatingKind.towing, name: 'TMG');
      final towing = item(compute([r], flights), 'towing:${r.id}');
      expect(towing.requirements.single.done, 6);
      expect(towing.validUntil, DateTime(2027, 9));
    });
  });

  test('cloud flying: 1 h or 5 flights as PIC in 2 years (SFCL.215(e))', () {
    final cloud = rating(RatingKind.cloudFlying);
    final flights = [
      for (var d = 1; d <= 4; d++)
        flight(DateTime(2026, 6, d), ifr: const Duration(minutes: 10)),
    ];
    final notYet = item(compute([cloud], flights), 'cloud:${cloud.id}');
    expect(notYet.requirements[0].done, 40);
    expect(notYet.requirements[1].done, 4);
    expect(notYet.validUntil, isNull);
    final items = compute(
      [cloud],
      [...flights, flight(DateTime(2025, 8), ifr: const Duration(minutes: 5))],
    );
    expect(item(items, 'cloud:${cloud.id}').validUntil, DateTime(2027, 8));
  });

  group('FI(S) (SFCL.360)', () {
    final teaching = [
      for (var d = 1; d <= 20; d++)
        flight(
          DateTime(2026, 1, d),
          landings: 3,
          instructor: const Duration(hours: 1),
        ),
    ];

    test('refresher training and 60 launches in 3 years', () {
      final fi = rating(
        RatingKind.instructor,
        lastCheck: DateTime(2025, 1, 10),
      );
      final recency = item(compute([fi], teaching), 'fis:${fi.id}');
      expect(recency.requirements[0].met, isFalse); // 20 h
      expect(recency.requirements[1].done, 60);
      expect(recency.sections.single.met, isTrue);
      // The refresher training lapses first.
      expect(recency.validUntil, DateTime(2028, 1, 10));
      expect(RatingKind.instructor.validityFor(soar: true), isNull);
    });

    test('FE(S) hours count towards the 30 hours', () {
      final fi = rating(RatingKind.instructor, lastCheck: DateTime(2026, 2));
      final items = compute(
        [fi],
        [
          ...teaching,
          flight(
            DateTime(2026, 3),
            total: const Duration(hours: 10),
            examiner: const Duration(hours: 10),
          ),
        ],
      );
      expect(item(items, 'fis:${fi.id}').requirements[0].done, 30 * 60);
    });

    test('not current without a refresher training', () {
      final fi = rating(RatingKind.instructor);
      final recency = item(compute([fi], teaching), 'fis:${fi.id}');
      expect(recency.validUntil, isNull);
      expect(recency.sections.single.met, isFalse);
    });
  });

  group('FE(S) (SFCL.460)', () {
    test('valid 5 years in Soar, 3 under Part-FCL', () {
      expect(RatingKind.examiner.validityFor(soar: true), 60);
      expect(RatingKind.examiner.validityFor(), 36);
      expect(RatingKind.examiner.sfclReference, 'SFCL.460');
    });

    test('revalidation: a demonstration in the last 24 months', () {
      final fe = rating(
        RatingKind.examiner,
        expiry: DateTime(2028, 3, 31),
        lastCheck: DateTime(2026, 6),
      );
      final validity = item(compute([fe], const []), 'rating:${fe.id}');
      expect(validity.kind, CurrencyKind.validity);
      expect(validity.validUntil, DateTime(2028, 3, 31));
      expect(validity.sections.single.reference, 'SFCL.460(b)');
      expect(validity.sections.single.met, isTrue);
    });

    test('expired: refresher course and assessment of competence', () {
      final fe = rating(RatingKind.examiner, expiry: DateTime(2026, 1, 31));
      final validity = item(compute([fe], const []), 'rating:${fe.id}');
      expect(validity.reference, 'SFCL.460(d)');
      expect(validity.statusOn(today, warnDays: 30), CurrencyStatus.expired);
    });
  });

  test('Soar offers only Part-SFCL licences, ratings and medicals', () {
    expect(LicenceKind.offered(soar: true), [
      LicenceKind.spl,
      LicenceKind.other,
    ]);
    expect(LicenceKind.other.offeredCategories(soar: true), [
      AircraftCategory.sailplane,
    ]);
    expect(MedicalClass.offered(soar: true).first, MedicalClass.lapl);
    expect(
      RatingKind.sfclKinds,
      isNot(contains(RatingKind.languageProficiency)),
    );
    expect(LicenceKind.offered(), LicenceKind.values);
  });
}
