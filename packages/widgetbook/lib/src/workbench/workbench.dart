import 'package:flutter/widgets.dart';
import 'package:meta/meta.dart';

import '../state/state.dart';
import '../widgetbook_theme.dart';
import 'widgetbook_preview.dart';

/// The [Workbench] is the main widget that displays the current use case
/// in the context of the [WidgetbookState]. It is responsible for building
/// the use case and applying the necessary addons.
@internal
class Workbench extends StatelessWidget {
  const Workbench({super.key});

  @override
  Widget build(BuildContext context) {
    final state = WidgetbookState.of(context);
    final useCase = state.useCase;

    if (useCase == null) {
      return state.home;
    }

    // Keep the theme lookup here so theme changes rebuild the workbench.
    WidgetbookTheme.of(context);

    return const WidgetbookPreview();
  }
}
