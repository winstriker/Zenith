import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/navigation_provider.dart';

/// For the top-level tabs: hides the navigation bar and the FABs (see
/// [bottomChromeVisibleProvider]) once the content of [child] has moved
/// [_threshold] down, and shows them once it has moved that much back up, as
/// Material's hide-on-scroll bars do. They stay as they are when the
/// scrolling stops, and always come back at the top of the content.
class HideChromeOnScroll extends ConsumerStatefulWidget {
  const HideChromeOnScroll({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<HideChromeOnScroll> createState() => _HideChromeOnScrollState();
}

class _HideChromeOnScrollState extends ConsumerState<HideChromeOnScroll> {
  /// How far the content must move one way before the bar follows, so tiny
  /// jitters of the finger don't toggle it.
  static const _threshold = 24.0;

  /// Distance moved in the current direction: positive down, negative up.
  double _travel = 0;

  bool _onScroll(ScrollUpdateNotification notification) {
    final metrics = notification.metrics;
    // Only the page's own scroll view, not e.g. a horizontal chip row.
    if (notification.depth != 0 || metrics.axis != Axis.vertical) return false;
    final chrome = ref.read(bottomChromeVisibleProvider.notifier);

    if (metrics.pixels <= metrics.minScrollExtent) {
      _travel = 0;
      chrome.show();
      return false;
    }
    // Ignore the overscroll bounce past the bottom edge.
    if (metrics.pixels > metrics.maxScrollExtent) return false;

    final delta = notification.scrollDelta ?? 0;
    if (delta == 0) return false;
    // Restart counting whenever the direction changes.
    if (delta.sign != _travel.sign) _travel = 0;
    _travel += delta;

    if (_travel > _threshold) {
      chrome.hide();
    } else if (_travel < -_threshold) {
      chrome.show();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollUpdateNotification>(
      onNotification: _onScroll,
      child: widget.child,
    );
  }
}

/// Slides a tab's FABs down and fades them out while
/// [bottomChromeVisibleProvider] hides the navigation bar.
class HidingFabs extends ConsumerWidget {
  const HidingFabs({super.key, required this.child});
  final Widget child;

  static const _duration = Duration(milliseconds: 260);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visible = ref.watch(bottomChromeVisibleProvider);
    final curve = visible ? Curves.easeOutCubic : Curves.easeInCubic;
    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedSlide(
        offset: visible ? Offset.zero : const Offset(0, 2.5),
        duration: _duration,
        curve: curve,
        child: AnimatedOpacity(
          opacity: visible ? 1 : 0,
          duration: _duration,
          curve: curve,
          child: child,
        ),
      ),
    );
  }
}

/// Brings the navigation bar back and scrolls [controller] to the top, as
/// when a tab is tapped again in the navigation bar.
Future<void> scrollTabToTop(WidgetRef ref, ScrollController controller) async {
  ref.read(bottomChromeVisibleProvider.notifier).show();
  if (!controller.hasClients) return;
  // From far down, jump to near the top first: animating past hundreds of
  // rows would be slow and build every card on the way.
  final nearTop = controller.position.viewportDimension * 2;
  if (controller.offset > nearTop) controller.jumpTo(nearTop);
  await controller.animateTo(
    0,
    duration: const Duration(milliseconds: 450),
    curve: Curves.easeOutCubic,
  );
}
