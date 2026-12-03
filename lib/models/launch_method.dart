// How a sailplane flight was launched (Part-SFCL, SFCL.155). Logged for each
// flight (AMC1 SFCL.050(a)(2)(vi)).
//
// Values are stored by name in the database (textEnum), so value names are
// part of the schema: don't rename them without a migration.

enum LaunchMethod {
  aerotow('AT', 'Aerotow'),
  winch('WL', 'Winch launch'),

  /// Grouped with the winch launch by SFCL.155(a)(1), and so logged in its
  /// column.
  car('WL', 'Car launch'),
  selfLaunch('SL', 'Self-launch'),
  bungee('BL', 'Bungee launch');

  const LaunchMethod(this.abbreviation, this.label);

  /// The logbook column it is counted in, which is also its SFCL.155(a)
  /// group: training for the winch launch covers the car launch and back.
  final String abbreviation;
  final String label;

  /// Whether a privilege for this method covers [other] (SFCL.155(a)(1)).
  bool covers(LaunchMethod other) => abbreviation == other.abbreviation;

  /// What a privilege for this method is called: its whole group.
  String get groupLabel => covers(winch) ? 'Winch and car launch' : label;
}

/// The launch methods the flight form offers. All of them by default:
/// students log the methods they train on. With [hideUnprivileged], only
/// those [privileges] cover, plus [current] (an edited flight keeps its
/// own); all again when no privilege is entered.
List<LaunchMethod> offeredLaunchMethods(
  Iterable<LaunchMethod> privileges, {
  required bool hideUnprivileged,
  LaunchMethod? current,
}) {
  if (!hideUnprivileged || privileges.isEmpty) return LaunchMethod.values;
  return [
    for (final m in LaunchMethod.values)
      if (m == current || privileges.any((p) => p.covers(m))) m,
  ];
}
