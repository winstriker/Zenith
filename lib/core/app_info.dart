import 'package:flutter/services.dart' show appFlavor;

/// Whether this is Zenith Debug, the flavor installed alongside Zenith.
const isDebugFlavor = appFlavor == 'dev';

/// Whether this is Zenith Soar, the flavor for glider pilots.
const isSoarFlavor = appFlavor == 'soar';

const appName = isDebugFlavor
    ? 'Zenith Debug'
    : isSoarFlavor
    ? 'Zenith Soar'
    : 'Zenith';
