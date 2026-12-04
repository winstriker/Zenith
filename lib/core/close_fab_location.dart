import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The close FAB's top edge never sits higher than this.
///
/// Without an app bar, [FloatingActionButtonLocation.startTop] pins the FAB
/// right at the top inset. That clears a camera cutout's tall status bar
/// comfortably, but on a plain 20–24 dp status bar (or none) the FAB ends up
/// flush against the top of the screen.
const _minCloseFabTop = 40.0;

/// Top edge of the close FAB for a given top inset.
double closeFabTop(double topInset) => math.max(topInset, _minCloseFabTop);

/// [topInset], raised to at least the room a camera cutout's status bar
/// leaves, so layouts sized off the status bar don't shrink without one.
double clearTopInset(double topInset) => closeFabTop(topInset);

/// Top edge of the close FAB on this page: content laid out below or around
/// the FAB offsets from this instead of the raw status bar height.
double closeFabTopOf(BuildContext context) =>
    closeFabTop(MediaQuery.viewPaddingOf(context).top);

/// Top-left placement for the close FAB, kept clear of the screen edge.
const FloatingActionButtonLocation closeFabLocation = _CloseFabLocation();

class _CloseFabLocation extends StandardFabLocation with FabStartOffsetX {
  const _CloseFabLocation();

  @override
  double getOffsetY(
    ScaffoldPrelayoutGeometry scaffoldGeometry,
    double adjustment,
  ) => closeFabTop(scaffoldGeometry.minViewPadding.top);

  @override
  String toString() => 'closeFabLocation';
}
