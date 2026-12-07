import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:share_plus/share_plus.dart';

import '../core/app_info.dart';
import '../core/app_page_route.dart';
import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../models/flight_track.dart';
import '../models/logbook_entry.dart';
import '../providers/adsb_providers.dart';
import '../providers/flight_providers.dart';
import '../providers/person_providers.dart';
import '../providers/unit_provider.dart';
import '../providers/user_provider.dart';
import '../repositories/flight_repository.dart';
import '../services/adsb_track_source.dart';
import '../services/database.dart';
import '../services/igc_parser.dart';
import '../services/person_photo_store.dart';
import '../widgets/aircraft_card.dart';
import '../widgets/base_map_layer.dart';
import '../widgets/crew_card.dart';
import '../widgets/flight_card.dart';
import '../widgets/flight_route_layer.dart';
import '../widgets/flight_rules_card.dart';
import '../widgets/info_row.dart';
import '../widgets/landings_card.dart';
import '../widgets/map_attribution.dart';
import '../widgets/page_title.dart';
import '../widgets/remarks_card.dart';
import '../widgets/section_header.dart';
import '../widgets/simulator_card.dart';
import '../widgets/speed_dial_fab.dart';
import 'adsb_track_editor_page.dart';
import 'adsb_track_page.dart';
import 'aircraft_detail_page.dart';
import 'airport_detail_page.dart';
import 'flight_form_page.dart';
import 'igc_import.dart';
import 'logbook_overrides_page.dart';
import 'person_detail_page.dart';
import 'replay_page.dart';
import 'simulator_detail_page.dart';

class FlightDetailPage extends ConsumerWidget {
  const FlightDetailPage({super.key, required this.flightId});
  final int flightId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final flightAsync = ref.watch(flightByIdStreamProvider(flightId));

    return flightAsync.when(
      loading: () =>
          const Scaffold(body: Center(child: CircularProgressIndicator())),
      error: (e, _) =>
          Scaffold(body: Center(child: Text('Error loading flight: $e'))),
      data: (flight) {
        if (flight == null) {
          return const Scaffold(body: Center(child: Text('Flight not found')));
        }
        return _FlightDetailView(listed: flight);
      },
    );
  }
}

/// Height of the map at the top of the page, and where the cards start:
/// over its lower part.
const double _mapHeight = 350;
const double _cardsTop = 270;

class _FlightDetailView extends ConsumerWidget {
  const _FlightDetailView({required this.listed});

  /// The flight as the lists have it: without its track.
  final FlightWithStats listed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The track is only loaded here, where it is drawn. The same list comes
    // back until the track changes, which the map and the chart rely on to
    // not start over at every rebuild.
    final track = ref.watch(flightTrackProvider(listed.flight.id));
    final points = track.value ?? const <FlightDataPoint>[];
    final flight = points.isEmpty ? listed : listed.withTrack(points);
    final approachType = flight.flight.approachType;
    final flightRules = flight.flight.flightRules;
    final signatureName = flight.flight.signatureFile;
    final signatureDir = ref.watch(signatureDirectoryProvider).value;
    final signature = signatureName == null || signatureDir == null
        ? null
        : File('${signatureDir.path}/$signatureName');

    final isSession = flight.isSimulatorSession;
    final simulator = flight.simulator;
    final details = <Widget>[
      FlightCard(
        flight: flight,
        useOuterPadding: false,
        totalTimeOverride: flight
            .flight
            .logbookOverrides
            ?.times[isSession ? LogbookTimeField.fstd : LogbookTimeField.total],
        onAirportTap: (airport) => Navigator.of(context).push(
          AppPageRoute<void>(
            builder: (_) => AirportDetailPage(airportId: airport.id),
          ),
        ),
      ),
      const SizedBox(height: 12),
      if (isSession)
        SimulatorCard(
          simulator: simulator,
          useOuterPadding: false,
          onTap: simulator == null
              ? null
              : () => Navigator.of(context).push(
                  AppPageRoute<void>(
                    builder: (_) =>
                        SimulatorDetailPage(simulatorId: simulator.id),
                  ),
                ),
        )
      else
        AircraftCard(
          aircraft: flight.aircraftWithStats,
          useOuterPadding: false,
          onTap: switch (flight.aircraftWithStats) {
            final aircraft? => () => Navigator.of(context).push(
              AppPageRoute<void>(
                builder: (_) => AircraftDetailPage(aircraftId: aircraft.id),
              ),
            ),
            null => null,
          },
        ),
      // A flight the app recorded has none of these until it is edited.
      if (approachType != null) ...[
        const SizedBox(height: 12),
        LandingsCard(
          approachType: approachType,
          nightLandings: flight.flight.nightLandings ?? 0,
          dayLandings: flight.flight.dayLandings ?? 0,
          mountainLandings: switch (flight.flight.mountainLandings) {
            final n? when n > 0 => n,
            _ => null,
          },
          launchMethod: flight.flight.launchMethod,
          sailplaneTows: switch (flight.flight.sailplaneTows) {
            final n? when n > 0 => n,
            _ => null,
          },
          bannerTows: switch (flight.flight.bannerTows) {
            final n? when n > 0 => n,
            _ => null,
          },
        ),
      ],
      if (flightRules != null && !isSession) ...[
        const SizedBox(height: 12),
        _FlightRulesTimesCard(flight: flight),
      ],
      const SizedBox(height: 12),
      _FlightCrewCard(flight: flight.flight),
      if (flight.flight.remarks != null || signature != null) ...[
        const SizedBox(height: 12),
        RemarksCard(
          initialValue: flight.flight.remarks ?? '',
          signature: signature,
        ),
      ],
      if (flight.dataPoints.isNotEmpty) ...[
        const SizedBox(height: 12),
        _AltitudeChartCard(points: flight.dataPoints),
        const SizedBox(height: 12),
        _FlightDetailsCard(flight: flight),
      ] else if (track.hasValue &&
          !flight.flight.isRecording &&
          !isSession) ...[
        const SizedBox(height: 12),
        _NoTrackCard(flight: flight),
      ],
    ];

    return Scaffold(
      floatingActionButtonLocation: closeFabLocation,
      floatingActionButton: FloatingActionButton(
        heroTag: closeFabHeroTag,
        tooltip: 'Close',
        onPressed: () => Navigator.pop(context),
        child: const Icon(Icons.close),
      ),
      body: Scaffold(
        floatingActionButton: SpeedDialFab(
          actions: [
            SpeedDialAction(
              heroTag: 'logbookOverridesFab',
              icon: Icons.edit_note,
              label: 'Logbook overrides',
              onPressed: () => _openOverrides(context, flight),
            ),
            SpeedDialAction(
              heroTag: 'deleteFab',
              icon: Icons.delete_outline,
              label: 'Delete',
              backgroundColor: Theme.of(context).colorScheme.errorContainer,
              foregroundColor: Theme.of(context).colorScheme.onErrorContainer,
              onPressed: () => _delete(context, ref, flight),
            ),
          ],
          primaryIcon: Icons.edit,
          primaryLabel: 'Edit',
          onPrimaryPressed: () => Navigator.of(context).push(
            AppPageRoute<void>(
              builder: (_) => FlightFormPage(flightToEdit: flight),
            ),
          ),
        ),
        body: ListView(
          padding: EdgeInsets.zero,
          children: [
            if (isSession) ...[
              const PageTitle('Simulator Session', belowCloseButton: true),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(children: details),
              ),
            ] else
              Stack(
                clipBehavior: Clip.none,
                children: [
                  _FlightMapCard(flight: flight),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      children: [
                        const SizedBox(height: _cardsTop),
                        ...details,
                      ],
                    ),
                  ),
                ],
              ),
            // Room for the last card to scroll clear of the Edit button.
            const SizedBox(height: 96),
          ],
        ),
      ),
    );
  }
}

Future<void> _delete(
  BuildContext context,
  WidgetRef ref,
  FlightWithStats flight,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Delete Flight'),
      content: Text(
        'Are you sure you want to delete "${flight.flight.title}"?',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(ctx).colorScheme.error,
            foregroundColor: Theme.of(ctx).colorScheme.onError,
          ),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  // Pop first so the page doesn't flash "Flight not found" while closing.
  final service = ref.read(flightServiceProvider);
  Navigator.pop(context);
  await service.deleteSession(flight.flight.id);
}

void _openOverrides(BuildContext context, FlightWithStats flight) {
  Navigator.of(context).push(
    AppPageRoute<void>(builder: (_) => LogbookOverridesPage(flight: flight)),
  );
}

// -----------------------------------------------------------------------------
// Flight rules
// -----------------------------------------------------------------------------

/// Flight rules with the IFR, VFR and night time logged for the flight,
/// overrides included. A value that differs from the flight's own (directly
/// overridden, or following an overridden total) is marked.
class _FlightRulesTimesCard extends StatelessWidget {
  const _FlightRulesTimesCard({required this.flight});
  final FlightWithStats flight;

  @override
  Widget build(BuildContext context) {
    final f = flight.flight;
    final original = LogbookEntry.of(flight, overrides: LogbookOverrides.empty);
    final logged = LogbookEntry.of(flight);
    final duration = flight.duration;
    final blockKnown = duration != null && !duration.isNegative;

    // What a value is, from the flight alone or with the overrides: null
    // when it isn't known (and not overridden).
    Duration? total(LogbookEntry e) =>
        blockKnown || e.isOverridden(LogbookTimeField.total)
        ? e.time(LogbookTimeField.total)
        : null;
    Duration? ifr(LogbookEntry e) =>
        e.isOverridden(LogbookTimeField.ifr) ||
            FlightRulesKind.of(f.flightRules) != FlightRulesKind.mixed ||
            f.instrumentMinutes != null
        ? e.time(LogbookTimeField.ifr)
        : null;
    Duration? vfr(LogbookEntry e) {
      final t = total(e);
      final i = ifr(e);
      return t == null || i == null ? null : t - i;
    }

    Duration? night(LogbookEntry e) =>
        e.isOverridden(LogbookTimeField.night) || f.nightMinutes != null
        ? e.time(LogbookTimeField.night)
        : null;

    bool changed(LogbookTimeField field, Duration? Function(LogbookEntry) of) =>
        logged.isOverridden(field) || of(logged) != of(original);

    return FlightRulesCard(
      flightRules: f.flightRules!,
      instrumentTime: ifr(logged),
      visualTime: vfr(logged),
      nightTime: night(logged),
      instrumentOverridden: changed(LogbookTimeField.ifr, ifr),
      visualOverridden: vfr(logged) != vfr(original),
      nightOverridden: changed(LogbookTimeField.night, night),
      // Zenith Soar: the IFR time is the time flown in cloud.
      aerobatic: f.aerobatic,
    );
  }
}

// -----------------------------------------------------------------------------
// Crew card
// -----------------------------------------------------------------------------

/// Read-only crew. Hidden for flights with neither a role nor crew (e.g.
/// recorded flights never edited). Tapping a person opens their profile.
class _FlightCrewCard extends ConsumerWidget {
  const _FlightCrewCard({required this.flight});
  final Flight flight;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final crew = ref.watch(flightCrewProvider(flight.id)).value ?? const [];
    final pilotRole = flight.pilotRole;
    if (pilotRole == null && crew.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: CrewCard.readOnly(
        pilotRole: CrewRole.fromString(pilotRole ?? CrewRole.pic.name),
        crewMembers: crew,
        onCrewMemberTap: (member) => Navigator.push(
          context,
          AppPageRoute<void>(
            builder: (_) => PersonDetailPage(personId: member.person.id),
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Map card
// -----------------------------------------------------------------------------

class _FlightMapCard extends ConsumerStatefulWidget {
  const _FlightMapCard({required this.flight});
  final FlightWithStats flight;

  @override
  ConsumerState<_FlightMapCard> createState() => _FlightMapCardState();
}

class _FlightMapCardState extends ConsumerState<_FlightMapCard> {
  final MapController _mapController = MapController();
  bool _mapReady = false;

  /// How far the cards below come up over the map.
  static const _cardOverlap = _mapHeight - _cardsTop;

  /// The track as the map wants it. Worked out once per track, not at every
  /// rebuild: a track has thousands of points.
  late List<LatLng> _path = _pathOf(widget.flight);

  static List<LatLng> _pathOf(FlightWithStats flight) => [
    for (final p in flight.dataPoints) LatLng(p.latitude, p.longitude),
  ];

  @override
  void didUpdateWidget(_FlightMapCard old) {
    super.didUpdateWidget(old);
    // The track arrives after the page opens, and changes when one is
    // fetched or removed.
    if (!identical(old.flight.dataPoints, widget.flight.dataPoints)) {
      _path = _pathOf(widget.flight);
    }
    // The map can't be moved: it follows the flight, airports edited too.
    WidgetsBinding.instance.addPostFrameCallback((_) => _fitMapBounds());
  }

  @override
  void dispose() {
    _mapController.dispose();
    super.dispose();
  }

  void _fitMapBounds() {
    if (!_mapReady || !mounted) return;
    final extent = FlightRouteLayer.extent(widget.flight, _path);
    if (extent.isEmpty) return;
    final bounds = LatLngBounds.fromPoints(extent);
    if (bounds.southWest == bounds.northEast) {
      // One spot (a flight back to where it left from, without a track):
      // there is nothing to fit.
      _mapController.move(bounds.southWest, 10);
      return;
    }
    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: bounds,
        // Clear of the status bar and close button at the top, and of the
        // flight card, which is drawn over the bottom of the map.
        padding: EdgeInsets.fromLTRB(
          40,
          closeFabTopOf(context) + 24,
          40,
          _cardOverlap + 24,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final flight = widget.flight;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final extent = FlightRouteLayer.extent(flight, _path);

    final Widget content;
    if (extent.isEmpty) {
      content = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.map_outlined,
              size: 32,
              color: cs.onSurfaceVariant.withValues(alpha: 0.4),
            ),
            const SizedBox(height: 8),
            Text(
              'No route data',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    } else {
      content = FlutterMap(
        mapController: _mapController,
        options: MapOptions(
          initialCenter: extent.first,
          initialZoom: 10.0,
          interactionOptions: const InteractionOptions(
            flags: InteractiveFlag.none,
          ),
          onTap: (_, _) => Navigator.of(context).push(
            AppPageRoute<void>(builder: (_) => ReplayPage(flight: flight)),
          ),
          onMapReady: () {
            _mapReady = true;
            _fitMapBounds();
          },
        ),
        children: [
          const BaseMapLayer(),
          const MapAttribution(),
          if (_path.length >= 2)
            PolylineLayer(
              polylines: [
                // Edged in the surface color to stand out on any map, as in
                // the replay.
                Polyline(
                  points: _path,
                  strokeWidth: 3,
                  color: cs.primary,
                  borderStrokeWidth: 2,
                  borderColor: cs.surface,
                ),
              ],
            ),
          FlightRouteLayer(flight: flight, path: _path),
        ],
      );
    }

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: SizedBox(height: _mapHeight, child: content),
    );
  }
}

// -----------------------------------------------------------------------------
// Cards shown only for recorded flights
// -----------------------------------------------------------------------------

/// Icon badge + section title used at the top of the detail cards.
class _CardTitle extends StatelessWidget {
  const _CardTitle({required this.icon, required this.title, this.trailing});

  final IconData icon;
  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: cs.primaryContainer,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, size: 18, color: cs.onPrimaryContainer),
        ),
        const SizedBox(width: 12),
        SectionHeader(
          title: title,
          style: theme.textTheme.labelSmall?.copyWith(
            color: cs.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (trailing != null) ...[const Spacer(), trailing!],
      ],
    );
  }
}

enum _ProfileKind { altitude, speed }

/// A vertical scale of the profile chart. The chart itself runs from 0 to
/// its number of divisions, so that two scales can share its grid: each
/// division is one [step], from [low] up.
class _ProfileAxis {
  const _ProfileAxis(this.low, this.step, this.divisions);

  /// Round steps from below [min] to above [max], about four of them.
  factory _ProfileAxis.fit(double min, double max) {
    final step = _roundStep(math.max(max - min, 1) / 4);
    final low = (min / step).floorToDouble() * step;
    final high = (max / step).ceilToDouble() * step;
    return _ProfileAxis(low, step, math.max(1, ((high - low) / step).round()));
  }

  final double low;
  final double step;
  final int divisions;

  double toChart(double value) => (value - low) / step;
  double fromChart(double y) => low + y * step;

  /// The smallest of 1, 2, 2.5 (from 25 up) or 5 times a power of ten that
  /// is at least [size], and at least 1: the labels are whole numbers.
  static double _roundStep(double size) {
    final magnitude = math
        .pow(10, (math.log(math.max(size, 1)) / math.ln10).floor())
        .toDouble();
    for (final m in const [1, 2, 2.5, 5]) {
      if (m == 2.5 && magnitude < 10) continue;
      if (m * magnitude >= size - 1e-9) return m * magnitude;
    }
    return 10 * magnitude;
  }
}

class _AltitudeChartCard extends ConsumerStatefulWidget {
  const _AltitudeChartCard({required this.points});
  final List<FlightDataPoint> points;

  @override
  ConsumerState<_AltitudeChartCard> createState() => _AltitudeChartCardState();
}

class _AltitudeChartCardState extends ConsumerState<_AltitudeChartCard> {
  static const _maxSpots = 300;

  Set<_ProfileKind> _shown = {_ProfileKind.altitude};

  /// Units picked by tapping the unit label, for this chart only. Null
  /// until then: the app's setting.
  bool? _metric;

  /// The [kind] values along the flight, in the chosen units, with x from 0
  /// (takeoff) to 1 (landing).
  List<FlSpot> _values(_ProfileKind kind, bool isMetric) {
    final points = widget.points;
    if (points.length < 2) return const [];
    final firstTime = points.first.timestamp;
    final durationMs = points.last.timestamp
        .difference(firstTime)
        .inMilliseconds
        .toDouble();
    final isSpeed = kind == _ProfileKind.speed;
    final charted = isSpeed
        ? [
            for (final p in points)
              if (p.speed != null) p,
          ]
        : points;
    num value(FlightDataPoint p) => isSpeed ? p.speed! : p.altitude;
    // Speed is stored in km/h, altitude in metres.
    final factor = isMetric ? 1.0 : (isSpeed ? 1 / 1.852 : 3.28084);

    // A track has thousands of points, the chart a few hundred pixels:
    // drawing them all is slow and looks no different.
    return [
      for (final point in TrackTools.thin(charted, _maxSpots, value))
        FlSpot(
          durationMs > 0
              ? point.timestamp.difference(firstTime).inMilliseconds /
                    durationMs
              : 0.0,
          value(point) * factor,
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isMetric =
        _metric ?? ref.watch(unitProvider) == MeasurementUnit.metric;
    final hasSpeed = widget.points.any((p) => p.speed != null);

    // What is drawn, altitude first: on the left scale when both are.
    final kinds = [
      for (final kind in _ProfileKind.values)
        if (_shown.contains(kind) && (kind != _ProfileKind.speed || hasSpeed))
          kind,
    ];
    if (kinds.isEmpty) kinds.add(_ProfileKind.altitude);
    final both = kinds.length > 1;

    Color colorOf(_ProfileKind kind) =>
        kind == _ProfileKind.speed ? cs.tertiary : cs.primary;
    String unitOf(_ProfileKind kind) => kind == _ProfileKind.speed
        ? (isMetric ? 'km/h' : 'kt')
        : (isMetric ? 'm' : 'ft');

    final series = [
      for (final kind in kinds)
        if (_values(kind, isMetric) case final spots when spots.length >= 2)
          (
            kind: kind,
            spots: spots,
            axis: _ProfileAxis.fit(
              spots.map((s) => s.y).reduce(math.min),
              spots.map((s) => s.y).reduce(math.max),
            ),
          ),
    ];
    // The scales share the grid: as many divisions as the one needing most.
    final divisions = series.fold(1, (n, s) => math.max(n, s.axis.divisions));

    SideTitles scaleOf(int index) => SideTitles(
      showTitles: true,
      reservedSize: 42,
      interval: 1,
      getTitlesWidget: (value, meta) {
        if (value != value.roundToDouble()) return const SizedBox.shrink();
        final s = series[index];
        return Text(
          '${s.axis.fromChart(value).round()}',
          style: theme.textTheme.labelSmall?.copyWith(
            color: both ? colorOf(s.kind) : null,
          ),
        );
      },
    );

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CardTitle(
              icon: Icons.show_chart,
              title: both
                  ? 'FLIGHT PROFILE'
                  : kinds.single == _ProfileKind.speed
                  ? 'SPEED PROFILE'
                  : 'ALTITUDE PROFILE',
              trailing: InkWell(
                onTap: () => setState(() => _metric = !isMetric),
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  // Each unit in its line's color, in the order of the
                  // scales: left, then right.
                  child: Text.rich(
                    TextSpan(
                      children: [
                        for (final (i, kind) in kinds.indexed) ...[
                          if (i > 0)
                            TextSpan(
                              text: ' · ',
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                          TextSpan(
                            text: unitOf(kind),
                            style: TextStyle(color: colorOf(kind)),
                          ),
                        ],
                      ],
                    ),
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<_ProfileKind>(
                multiSelectionEnabled: true,
                segments: [
                  const ButtonSegment(
                    value: _ProfileKind.altitude,
                    label: Text('Altitude'),
                  ),
                  ButtonSegment(
                    value: _ProfileKind.speed,
                    label: const Text('Speed'),
                    enabled: hasSpeed,
                  ),
                ],
                selected: kinds.toSet(),
                onSelectionChanged: (s) => setState(() => _shown = s),
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 200,
              child: series.isNotEmpty
                  ? LineChart(
                      LineChartData(
                        minY: 0,
                        maxY: divisions.toDouble(),
                        gridData: FlGridData(
                          drawVerticalLine: false,
                          horizontalInterval: 1,
                          getDrawingHorizontalLine: (value) => FlLine(
                            color: cs.outlineVariant.withValues(alpha: 0.5),
                          ),
                        ),
                        titlesData: FlTitlesData(
                          leftTitles: AxisTitles(sideTitles: scaleOf(0)),
                          rightTitles: series.length > 1
                              ? AxisTitles(sideTitles: scaleOf(1))
                              : const AxisTitles(),
                          bottomTitles: AxisTitles(
                            sideTitles: SideTitles(
                              showTitles: true,
                              reservedSize: 28,
                              interval: 0.25,
                              getTitlesWidget: (value, meta) {
                                if (value == 0) return const Text('');
                                return Text(
                                  '${(value * 100).toInt()}%',
                                  style: theme.textTheme.labelSmall,
                                );
                              },
                            ),
                          ),
                          topTitles: const AxisTitles(),
                        ),
                        borderData: FlBorderData(show: false),
                        lineTouchData: LineTouchData(
                          touchTooltipData: LineTouchTooltipData(
                            getTooltipItems: (touched) => [
                              for (final t in touched)
                                LineTooltipItem(
                                  '${series[t.barIndex].axis.fromChart(t.y).round()} '
                                  '${unitOf(series[t.barIndex].kind)}',
                                  TextStyle(
                                    color: colorOf(series[t.barIndex].kind),
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        lineBarsData: [
                          for (final s in series)
                            LineChartBarData(
                              spots: [
                                for (final spot in s.spots)
                                  FlSpot(spot.x, s.axis.toChart(spot.y)),
                              ],
                              isCurved: true,
                              preventCurveOverShooting: true,
                              color: colorOf(s.kind),
                              barWidth: 3,
                              dotData: const FlDotData(show: false),
                              // Only one filled area: two would muddy each
                              // other.
                              belowBarData: BarAreaData(
                                show: s.kind == series.first.kind,
                                color: colorOf(s.kind).withValues(alpha: 0.15),
                              ),
                            ),
                        ],
                      ),
                    )
                  : Center(
                      child: Text(
                        'Not enough data points',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FlightDetailsCard extends ConsumerWidget {
  const _FlightDetailsCard({required this.flight});
  final FlightWithStats flight;

  static final _dateFormat = DateFormat('MMM d, y – HH:mm');
  static final _number = NumberFormat.decimalPattern();

  Future<void> _removeTrack(BuildContext context, WidgetRef ref) async {
    final recorded = flight.flight.trackSource == null;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Track'),
        content: Text(
          recorded
              ? 'The track the app recorded for this flight is deleted for '
                    "good: it can't be recorded again. The flight itself "
                    'stays in the logbook.'
              : 'The track is deleted. The flight itself stays in the '
                    'logbook, and the track can be fetched again while the '
                    'provider still has it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(flightRepositoryProvider).deleteTrack(flight.flight.id);
  }

  /// What can be done to the track: each tile closes the sheet and runs its
  /// action against the card's [context], which outlives the sheet.
  void _trackOptions(
    BuildContext context,
    WidgetRef ref,
    AdsbProvider? provider,
  ) {
    final error = Theme.of(context).colorScheme.error;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        ListTile tile(IconData icon, String title, VoidCallback action) =>
            ListTile(
              leading: Icon(icon),
              title: Text(title),
              onTap: () {
                Navigator.pop(ctx);
                action();
              },
            );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              tile(
                Icons.radar,
                isSoarFlavor
                    ? 'Fetch online track'
                    : provider == null
                    ? 'Use ADS-B track'
                    : 'Fetch ADS-B track again',
                () => _findAdsbTrack(context, flight),
              ),
              if (isSoarFlavor)
                tile(
                  Icons.upload_file,
                  'Use IGC file',
                  () => importIgcTrack(context, ref, flight),
                ),
              if (flight.dataPoints.length >= 2)
                tile(
                  Icons.content_cut,
                  'Edit track',
                  () => _cutTrack(context, ref),
                ),
              if (isSoarFlavor && flight.dataPoints.length >= 2)
                tile(
                  Icons.ios_share,
                  'Export .igc',
                  () => _exportIgc(context, ref),
                ),
              ListTile(
                leading: Icon(Icons.delete_outline, color: error),
                title: Text('Remove track', style: TextStyle(color: error)),
                onTap: () {
                  Navigator.pop(ctx);
                  _removeTrack(context, ref);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  List<TrackPoint> get _points => [
    for (final p in flight.dataPoints)
      TrackPoint(
        time: p.timestamp.toUtc(),
        latitude: p.latitude,
        longitude: p.longitude,
        altitude: p.altitude.toDouble(),
        speed: p.speed,
        heading: p.heading,
      ),
  ];

  /// Shares the track as an IGC file.
  Future<void> _exportIgc(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    final aircraft = flight.aircraftWithStats;
    final igc = IgcFile.write(
      _points,
      recorder: appName,
      pilot: ref.read(userSignatureNameProvider),
      gliderType: aircraft?.modelFullName,
      registration: aircraft?.tailNumber,
    );
    final date = DateFormat('yyyy-MM-dd').format(flight.flight.departureTime);
    try {
      await SharePlus.instance.share(
        ShareParams(
          files: [
            XFile.fromData(
              utf8.encode(igc),
              mimeType: 'application/octet-stream',
            ),
          ],
          fileNameOverrides: ['$date-zenith.igc'],
        ),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not export the track ($e).')),
      );
    }
  }

  /// Opens the track in the editor, and saves the part the user keeps.
  Future<void> _cutTrack(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    final repository = ref.read(flightRepositoryProvider);
    final points = _points;
    final kept = await Navigator.of(context).push<({int first, int last})>(
      AppPageRoute(builder: (_) => AdsbTrackEditorPage(points: points)),
    );
    if (kept == null || !context.mounted) return;
    if (kept.first == 0 && kept.last == points.length - 1) return;

    if (flight.flight.trackSource == null) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Cut Track'),
          content: const Text(
            'The cut positions will be deleted from the device',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Cut'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    try {
      final saved = await repository.replaceTrack(
        flight.flight.id,
        points.sublist(kept.first, kept.last + 1),
        source: flight.flight.trackSource,
      );
      messenger.showSnackBar(
        SnackBar(
          content: Text('Track cut · ${_number.format(saved)} positions kept'),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not save the track ($e).')),
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final isMetric = ref.watch(unitProvider) == MeasurementUnit.metric;
    final provider = AdsbProvider.byId(flight.flight.trackSource);
    final distance = flight.totalDistance;
    final maxAltitude = flight.maxAltitude;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CardTitle(
              icon: Icons.info_outline,
              title: 'TRACK DETAILS',
              trailing: !flight.flight.isRecording
                  ? IconButton(
                      onPressed: () => _trackOptions(context, ref, provider),
                      tooltip: 'Track options',
                      icon: const Icon(Icons.more_horiz, size: 18),
                      color: theme.colorScheme.primary,
                      // As tall as the title's icon, so the row keeps its
                      // height.
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 34,
                        height: 34,
                      ),
                    )
                  : null,
            ),
            const SizedBox(height: 16),
            InfoRow(
              label: 'Start',
              value: _dateFormat.format(flight.flight.departureTime),
            ),
            if (flight.flight.arrivalTime != null)
              InfoRow(
                label: 'End',
                value: _dateFormat.format(flight.flight.arrivalTime!),
              ),
            InfoRow(
              label: 'Track',
              value: provider?.label ?? 'Recorded by this device',
            ),
            if (distance != null)
              InfoRow(
                label: 'Distance',
                value: isMetric
                    ? '${_number.format(distance.round())} km'
                    : '${_number.format((distance / 1.852).round())} NM',
              ),
            if (maxAltitude != null)
              InfoRow(
                label: 'Max Altitude',
                value: isMetric
                    ? '${_number.format(maxAltitude)} m'
                    : '${_number.format((maxAltitude * 3.28084).round())} ft',
              ),
            InfoRow(
              label: 'Data Points',
              value: _number.format(flight.dataPoints.length),
            ),
            if (provider?.attribution case final credit?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  credit,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            const SizedBox(height: 16),
            _ReplayButtonCard(flight: flight),
          ],
        ),
      ),
    );
  }
}

/// Opens the search for the flight's track on the ADS-B providers, and says
/// so when one was saved.
Future<void> _findAdsbTrack(
  BuildContext context,
  FlightWithStats flight,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final saved = await Navigator.of(
    context,
  ).push<int>(AppPageRoute(builder: (_) => AdsbTrackPage(flight: flight)));
  if (saved == null) return;
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        'Track saved · ${NumberFormat.decimalPattern().format(saved)} '
        'positions',
      ),
    ),
  );
}

/// Shown instead of the track cards for a flight that has no track: the way
/// to fetch one.
class _NoTrackCard extends StatelessWidget {
  const _NoTrackCard({required this.flight});
  final FlightWithStats flight;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _CardTitle(icon: Icons.route, title: 'TRACK'),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                onPressed: () => _findAdsbTrack(context, flight),
                icon: const Icon(Icons.radar),
                label: const Text(
                  isSoarFlavor ? 'Find Online Track' : 'Find ADS-B Track',
                ),
              ),
            ),
            if (isSoarFlavor) ...[
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: Consumer(
                  builder: (context, ref, _) => FilledButton.tonalIcon(
                    onPressed: () => importIgcTrack(context, ref, flight),
                    icon: const Icon(Icons.upload_file),
                    label: const Text('Import IGC File'),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ReplayButtonCard extends StatelessWidget {
  const _ReplayButtonCard({required this.flight});
  final FlightWithStats flight;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(0),
        child: SizedBox(
          width: double.infinity,
          height: 52,
          child: FilledButton.icon(
            onPressed: () {
              Navigator.of(context).push(
                AppPageRoute<void>(builder: (_) => ReplayPage(flight: flight)),
              );
            },
            icon: const Icon(Icons.play_circle_filled),
            label: const Text('View Replay'),
          ),
        ),
      ),
    );
  }
}
