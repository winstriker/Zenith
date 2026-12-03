import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../models/launch_method.dart';
import '../widgets/landing_counter.dart';
import '../widgets/picker_sheet.dart';

class LandingsCard extends StatelessWidget {
  const LandingsCard({
    super.key,
    required this.approachType,
    this.onApproachTypeChanged,
    required this.nightLandings,
    this.onNightLandingsChanged,
    required this.dayLandings,
    this.onDayLandingsChanged,
    this.mountainLandings,
    this.onMountainLandingsChanged,
    this.launchMethod,
    this.onLaunchMethodChanged,
    this.launchMethods = LaunchMethod.values,
    this.sailplaneTows,
    this.onSailplaneTowsChanged,
    this.bannerTows,
    this.onBannerTowsChanged,
    this.launches = isSoarFlavor,
  });
  final String approachType;
  final ValueChanged<String>? onApproachTypeChanged;
  final int nightLandings;
  final ValueChanged<int>? onNightLandingsChanged;
  final int dayLandings;
  final ValueChanged<int>? onDayLandingsChanged;

  /// Landings on surfaces designated to require a mountain rating, of the
  /// day and night ones (FCL.815(d)). Not shown when null.
  final int? mountainLandings;
  final ValueChanged<int>? onMountainLandingsChanged;

  /// Zenith Soar: how the sailplane was launched, shown instead of the
  /// approach. Neither shown nor picked without one and without
  /// [onLaunchMethodChanged] (a TMG takes off under power).
  final LaunchMethod? launchMethod;
  final ValueChanged<LaunchMethod>? onLaunchMethodChanged;

  /// The launch methods offered: see [offeredLaunchMethods].
  final List<LaunchMethod> launchMethods;

  /// Zenith Soar: sailplanes and banners towed (SFCL.205), each shown when
  /// not null.
  final int? sailplaneTows;
  final ValueChanged<int>? onSailplaneTowsChanged;
  final int? bannerTows;
  final ValueChanged<int>? onBannerTowsChanged;

  /// Zenith Soar: every landing counts as one launch of [launchMethod]
  /// (AMC1 SFCL.050). No approach or mountain landings.
  final bool launches;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final labelStyle = theme.textTheme.labelSmall?.copyWith(
      color: cs.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    );
    final onLaunchMethodChanged = this.onLaunchMethodChanged;

    final mountain = launches ? null : mountainLandings;
    final sailplaneTows = launches ? this.sailplaneTows : null;
    final bannerTows = launches ? this.bannerTows : null;
    final landingsRow = Row(
      children: [
        Icon(Icons.flight_land, color: cs.onSurfaceVariant, size: 20),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!launches) ...[
                Text('APPROACH', style: labelStyle),
                const SizedBox(height: 2),
                InlineSelect<String>(
                  title: 'Approach',
                  value: approachType,
                  items: const [
                    'VISUAL',
                    'ILS',
                    'VOR',
                    'NDB',
                    'RNAV',
                    'GPS',
                    'LOC',
                    'TACAN',
                  ],
                  itemLabel: (v) => v,
                  onChanged: onApproachTypeChanged,
                ),
              ] else if (launchMethod != null ||
                  onLaunchMethodChanged != null) ...[
                Text('LAUNCH', style: labelStyle),
                const SizedBox(height: 2),
                InlineSelect<LaunchMethod?>(
                  title: 'Launch',
                  value: launchMethod,
                  items: launchMethods,
                  itemLabel: (m) => m?.label ?? 'Not set',
                  onChanged: onLaunchMethodChanged == null
                      ? null
                      : (m) => onLaunchMethodChanged(m!),
                ),
              ] else
                Text('LANDINGS', style: labelStyle),
            ],
          ),
        ),
        const SizedBox(width: 16),
        LandingCounter(
          label: 'NIGHT',
          value: nightLandings,
          onChanged: onNightLandingsChanged,
        ),
        const SizedBox(width: 16),
        LandingCounter(
          label: 'DAY',
          value: dayLandings,
          onChanged: onDayLandingsChanged,
        ),
      ],
    );

    return Card(
      margin: const EdgeInsets.all(0),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            landingsRow,
            // AMC1 FCL.050(i)(6): landings as pilot flying.
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                // A TMG has no launch method: its take-offs aren't launches.
                launches && onLaunchMethodChanged != null
                    ? 'Landings as pilot flying: each is one launch.'
                    : 'Landings as pilot flying.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            if (sailplaneTows != null || bannerTows != null) ...[
              const Divider(height: 24),
              Row(
                children: [
                  Icon(Icons.link, color: cs.onSurfaceVariant, size: 20),
                  const SizedBox(width: 12),
                  Expanded(child: Text('TOWS', style: labelStyle)),
                  if (sailplaneTows != null) ...[
                    const SizedBox(width: 16),
                    LandingCounter(
                      label: 'SAILPLANE',
                      value: sailplaneTows,
                      onChanged: onSailplaneTowsChanged,
                    ),
                  ],
                  if (bannerTows != null) ...[
                    const SizedBox(width: 16),
                    LandingCounter(
                      label: 'BANNER',
                      value: bannerTows,
                      onChanged: onBannerTowsChanged,
                    ),
                  ],
                ],
              ),
            ],
            if (mountain != null) ...[
              const Divider(height: 24),
              Row(
                children: [
                  Icon(
                    Icons.terrain_outlined,
                    color: cs.onSurfaceVariant,
                    size: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'MOUNTAIN SURFACES',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          'Of the landings above, on surfaces designated to '
                          'require a mountain rating',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 16),
                  LandingCounter(
                    label: 'MOUNTAIN',
                    value: mountain,
                    onChanged: onMountainLandingsChanged == null
                        ? null
                        : (v) => onMountainLandingsChanged!(
                            v.clamp(0, dayLandings + nightLandings),
                          ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
