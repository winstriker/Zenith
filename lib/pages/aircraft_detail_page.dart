import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/app_page_route.dart';
import '../core/close_fab_location.dart';
import '../core/fab_hero_tags.dart';
import '../providers/aircraft_providers.dart';
import '../repositories/aircraft_repository.dart';
import '../services/database.dart';
import '../widgets/aircraft_details_card.dart';
import '../widgets/aircraft_photo_view.dart';
import '../widgets/flight_card.dart';
import '../widgets/full_screen_image.dart';
import '../widgets/load_more.dart';
import '../widgets/speed_dial_fab.dart';
import 'aircraft_form_page.dart';
import 'aircraft_logbook_page.dart';
import 'flight_detail_page.dart';

/// An aircraft with its details and the flights flown with it, older ones
/// loading as the page is scrolled to its end.
class AircraftDetailPage extends ConsumerStatefulWidget {
  const AircraftDetailPage({super.key, required this.aircraftId});
  final int aircraftId;

  @override
  ConsumerState<AircraftDetailPage> createState() => _AircraftDetailPageState();
}

class _AircraftDetailPageState extends ConsumerState<AircraftDetailPage> {
  /// How many flights the list asks for; grows as it is scrolled.
  int _limit = loadMorePageSize;

  /// The last flights loaded, shown while older ones load.
  List<FlightWithStats>? _flights;

  @override
  Widget build(BuildContext context) {
    final aircraftId = widget.aircraftId;
    final aircraft = ref.watch(aircraftWithStatsByIdStreamProvider(aircraftId));
    final page = ref.watch(
      aircraftFlightsPageProvider((aircraftId: aircraftId, limit: _limit)),
    );
    if (page.hasValue) _flights = page.value;
    final flights = _flights;
    final hasMore = flights != null && flights.length >= _limit;
    return aircraft.when(
      data: (aircraft) {
        if (aircraft == null) {
          return const Text("Error while loading aircraft!");
        }
        final theme = Theme.of(context);
        final cs = theme.colorScheme;
        final photo = aircraft.photo;

        return Scaffold(
          floatingActionButtonLocation: closeFabLocation,
          floatingActionButton: FloatingActionButton(
            heroTag: closeFabHeroTag,
            onPressed: () => Navigator.pop(context),
            child: const Icon(Icons.close),
          ),
          body: Scaffold(
            floatingActionButton: SpeedDialFab(
              actions: [
                SpeedDialAction(
                  heroTag: 'aircraftLogbookOverridesFab',
                  icon: Icons.edit_note,
                  label: 'Logbook overrides',
                  onPressed: () => Navigator.push(
                    context,
                    AppPageRoute<void>(
                      builder: (_) => AircraftLogbookPage(aircraft: aircraft),
                    ),
                  ),
                ),
                SpeedDialAction(
                  heroTag: 'deleteFab',
                  icon: Icons.delete_outline,
                  label: 'Delete',
                  backgroundColor: cs.errorContainer,
                  foregroundColor: cs.onErrorContainer,
                  onPressed: () => _delete(context, ref, aircraft),
                ),
              ],
              primaryIcon: Icons.edit,
              primaryLabel: 'Edit',
              onPrimaryPressed: () => Navigator.push(
                context,
                AppPageRoute<void>(
                  builder: (_) => AircraftFormPage(aircraft: aircraft),
                ),
              ),
            ),
            body: LoadMoreScrollView(
              hasMore: hasMore,
              loading: !page.hasValue,
              onLoadMore: () => setState(() => _limit += loadMorePageSize),
              builder: (context, controller) => CustomScrollView(
                controller: controller,
                slivers: [
                  SliverToBoxAdapter(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        const cardOverlap = 48.0;
                        final photoHeight =
                            constraints.maxWidth / aircraftPhotoAspectRatio;
                        final cardTop = photoHeight - cardOverlap;
                        return Stack(
                          children: [
                            GestureDetector(
                              onTap: photo == null
                                  ? null
                                  : () => showFullScreenImage(
                                      context,
                                      title: aircraft.tailNumber,
                                      caption: photo.isOnline
                                          ? AircraftPhotoCredit(photo: photo)
                                          : null,
                                      SizedBox.expand(
                                        child: AircraftPhotoView(
                                          photo: photo,
                                          fit: BoxFit.contain,
                                          placeholder: const SizedBox.shrink(),
                                        ),
                                      ),
                                    ),
                              child: SizedBox(
                                height: photoHeight,
                                width: double.infinity,
                                child: AircraftPhotoView(
                                  photo: photo,
                                  placeholder: const AircraftHeaderGradient(),
                                ),
                              ),
                            ),
                            // Above the part of the photo the details card
                            // covers.
                            if (photo != null && photo.isOnline)
                              Positioned(
                                top: cardTop - 26,
                                left: 16,
                                right: 16,
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: AircraftPhotoCredit(photo: photo),
                                ),
                              ),
                            Padding(
                              padding: EdgeInsets.fromLTRB(16, cardTop, 16, 16),
                              child: AircraftDetailsCard(
                                aircraft: aircraft,
                                useOuterPadding: false,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                      child: Text(
                        'Flights',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  ...switch (flights) {
                    null when page.hasError => const [
                      SliverToBoxAdapter(
                        child: Text(
                          "Error while loading flights for this aircraft!",
                        ),
                      ),
                    ],
                    null => const [
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.symmetric(vertical: 40),
                          child: Center(child: CircularProgressIndicator()),
                        ),
                      ),
                    ],
                    [] => [
                      SliverToBoxAdapter(
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 40),
                            child: Column(
                              children: [
                                Icon(
                                  Icons.flight_land,
                                  size: 48,
                                  color: cs.onSurfaceVariant.withValues(
                                    alpha: 0.3,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  'No flights with this aircraft yet',
                                  style: theme.textTheme.bodyLarge?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                    final list => [
                      SliverList.builder(
                        itemCount: list.length,
                        itemBuilder: (context, index) => FlightCard(
                          flight: list[index],
                          onTap: () => Navigator.push(
                            context,
                            AppPageRoute<void>(
                              builder: (_) => FlightDetailPage(
                                flightId: list[index].flight.id,
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (hasMore)
                        const SliverToBoxAdapter(child: LoadMoreIndicator()),
                    ],
                  },
                  // Keeps the last flight clear of the FABs.
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: 96 + MediaQuery.paddingOf(context).bottom,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
      error: (_, _) {
        return const Text("Error while loading aircraft!");
      },
      loading: () {
        return const CircularProgressIndicator();
      },
    );
  }
}

Future<void> _delete(
  BuildContext context,
  WidgetRef ref,
  AircraftWithStats aircraft,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Delete Aircraft'),
      content: Text(
        'Delete "${aircraft.tailNumber}"? Flights using this aircraft will be '
        'unlinked.',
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
  // Pop first so the page doesn't flash an error while closing.
  final repository = ref.read(aircraftRepositoryProvider);
  Navigator.pop(context);
  await repository.deleteAircraft(aircraft.id);
}
