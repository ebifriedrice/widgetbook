import 'package:flutter/material.dart';

import '../addons/addons.dart' hide WidgetbookTheme;
import '../fields/fields.dart';
import '../state/state.dart';
import '../widgetbook_theme.dart';
import 'safe_boundaries.dart';
import 'use_case_builder.dart';

/// Renders only the active use case with the configured app builder and
/// addons, without Widgetbook's navigation and settings panels.
///
/// This is the same preview surface used by the Widgetbook UI, exposed for
/// embedding and snapshot capture.
class WidgetbookPreview extends StatelessWidget {
  /// Creates a preview for the active [WidgetbookState].
  const WidgetbookPreview({super.key});

  /// Key of the [RepaintBoundary] wrapping the preview surface.
  static final GlobalKey previewBoundaryKey = GlobalKey(
    debugLabel: 'WidgetbookPreviewBoundary',
  );

  /// Key of the [RepaintBoundary] wrapping the entire Widgetbook application.
  static final GlobalKey appBoundaryKey = GlobalKey(
    debugLabel: 'WidgetbookAppBoundary',
  );

  @override
  Widget build(BuildContext context) {
    final state = WidgetbookState.of(context);
    final useCase = state.useCase;

    if (useCase == null) {
      return state.home;
    }

    final theme = WidgetbookTheme.of(context);

    return RepaintBoundary(
      key: previewBoundaryKey,
      child: Scaffold(
        // Some addons require a Scaffold to work properly.
        body: SafeBoundaries(
          child: state.appBuilder(
            context,
            ColoredBox(
              // Background color for the area behind device frame if
              // the [DeviceFrameAddon] is used.
              color: theme.scaffoldBackgroundColor,
              child: MultiAddonBuilder(
                addons: state.addons,
                builder: (context, addon, child) {
                  final state = WidgetbookState.of(context);
                  final groupMap = FieldCodec.decodeQueryGroup(
                    state.queryParams[addon.groupName],
                  );

                  final newSetting = addon.valueFromQueryGroup(groupMap);

                  return addon.buildUseCase(
                    context,
                    child,
                    newSetting,
                  );
                },
                child: const _PreviewBuilder(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds the current use case inside the preview.
class _PreviewBuilder extends StatelessWidget {
  const _PreviewBuilder();

  @override
  Widget build(BuildContext context) {
    // Get a fresh state that has updated addons, as the `state` variable from
    // above might be outdated.
    final state = WidgetbookState.of(context);

    return Stack(
      // The Stack is used to loosen the constraints of the UseCaseBuilder.
      // Without the Stack, UseCaseBuilder would expand to the whole size of
      // the preview.
      children: [
        UseCaseBuilder(
          key: ValueKey('${state.uri}#${state.scenarioResetCount}'),
          builder: (context) {
            final useCase = state.useCase;
            return useCase?.build(context) ?? const SizedBox.shrink();
          },
        ),
      ],
    );
  }
}
