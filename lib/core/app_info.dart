import 'package:flutter/services.dart' show appFlavor;

/// Whether this is Zenith Debug, the flavor installed alongside Zenith.
const isDebugFlavor = appFlavor == 'dev';

/// Whether this is Zenith Soar Debug, installed alongside Zenith Soar.
const isSoarDebugFlavor = appFlavor == 'soardev';

/// Whether this is Zenith Soar (or its debug build), the flavor for glider
/// pilots: Part-SFCL licensing, sailplanes and TMGs only.
const isSoarFlavor = appFlavor == 'soar' || isSoarDebugFlavor;

const appName = isDebugFlavor
    ? 'Zenith Debug'
    : isSoarDebugFlavor
    ? 'Zenith Soar Debug'
    : isSoarFlavor
    ? 'Zenith Soar'
    : 'Zenith';
