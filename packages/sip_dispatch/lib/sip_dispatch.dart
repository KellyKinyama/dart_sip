/// Weighted destination dispatch + OPTIONS health probing +
/// sticky-by-Call-ID selection. Pure value layer: callers wire it
/// into their own routing pipeline.
library;

export 'src/destination.dart';
export 'src/options_prober.dart';
export 'src/sticky_dispatcher.dart';
export 'src/weighted_picker.dart';
