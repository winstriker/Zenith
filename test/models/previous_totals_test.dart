import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zenith/services/database.dart';

void main() {
  test('round trips through JSON', () {
    final totals = const PreviousTotals()
        .withTime(
          LogbookTimeField.total,
          const Duration(hours: 1250, minutes: 30),
        )
        .withTime(LogbookTimeField.pic, const Duration(hours: 800))
        .withLandings(day: 900, night: 42);
    final back = PreviousTotals.fromJson(
      (jsonDecode(jsonEncode(totals.toJson())) as Map).cast(),
    );
    expect(back, totals);
    expect(back.time(LogbookTimeField.total).inMinutes, 1250 * 60 + 30);
    expect(back.time(LogbookTimeField.dual), Duration.zero);
  });

  test('zero clears a column', () {
    final totals = const PreviousTotals()
        .withTime(LogbookTimeField.night, const Duration(hours: 3))
        .withTime(LogbookTimeField.night, Duration.zero);
    expect(totals.isEmpty, isTrue);
    expect(totals.toJson(), isEmpty);
  });

  test('unknown or bad values are dropped', () {
    final totals = PreviousTotals.fromJson({
      'times': {'total': 60, 'warp': 5, 'pic': 'x', 'ifr': -3},
      'dayLandings': 'many',
      'nightLandings': 2,
    });
    expect(totals.times, {LogbookTimeField.total: const Duration(hours: 1)});
    expect(totals.dayLandings, 0);
    expect(totals.nightLandings, 2);
  });

  test('a damaged column reads as empty', () {
    expect(PreviousTotals.converter.fromSql('not json'), PreviousTotals.empty);
  });

  test('Soar columns and launches round trip through JSON', () {
    final totals = const PreviousTotals()
        .withTime(LogbookTimeField.aerobatic, const Duration(hours: 2))
        .withTime(LogbookTimeField.examiner, const Duration(hours: 30))
        .withTime(LogbookTimeField.tmg, const Duration(hours: 12))
        .withLaunches('AT', 120)
        .withLaunches('WL', 340);
    final back = PreviousTotals.converter.fromSql(
      PreviousTotals.converter.toSql(totals),
    );
    expect(back, totals);
    expect(back.launchesOf('WL'), 340);
    expect(back.launchesOf('BL'), 0);
    expect(totals.withLaunches('AT', 0).launches, {'WL': 340});
  });

  test('totals saved before Soar still read, without launches', () {
    final old = PreviousTotals.converter.fromSql(
      '{"times": {"total": 600, "pic": 300}, "dayLandings": 40}',
    );
    expect(old.time(LogbookTimeField.total), const Duration(hours: 10));
    expect(old.dayLandings, 40);
    expect(old.launches, isEmpty);
    expect(old.toJson().containsKey('launches'), isFalse);
  });

  test('unknown launch columns or bad counts are dropped', () {
    final totals = PreviousTotals.fromJson({
      'launches': {'AT': 5, 'XX': 3, 'WL': -1, 'SL': 'many'},
    });
    expect(totals.launches, {'AT': 5});
  });
}
