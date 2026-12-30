import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:widgetbook/widgetbook.dart';
import 'package:widgetbook_mcp/widgetbook_mcp.dart';

void main() {
  testWidgets('serves catalog, controls, snapshots, and live input', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final integration = WidgetbookMcpIntegration(autoConnect: false);
    await tester.pumpWidget(_DemoWidgetbook(integration: integration));
    await tester.pumpAndSettle();

    final list =
        await _request(
              tester,
              integration,
              'list_use_cases',
            )
            as Map<String, Object?>;
    final useCases = (list['useCases'] as List).cast<Map<String, Object?>>();
    expect(
      useCases.map((entry) => entry['path']),
      contains('controls/demo/default'),
    );

    final opened =
        await _request(
              tester,
              integration,
              'open_use_case',
              {'path': 'controls/demo/default'},
            )
            as Map<String, Object?>;
    expect(opened['errors'], isEmpty);
    final controls = (opened['controls'] as List).cast<Map<String, Object?>>();
    final amount = controls.firstWhere((c) => c['name'] == 'Amount');
    expect(
      ((amount['fields'] as List).single as Map)['value'],
      0.5,
    );
    expect(
      controls.map((c) => c['name']),
      containsAll(<String>['Alignment', 'Text scale']),
    );

    final updated =
        await _request(
              tester,
              integration,
              'set_control',
              {'group': 'knobs', 'name': 'Amount', 'value': 0.75},
            )
            as Map<String, Object?>;
    expect(updated['errors'], isEmpty);
    final preview = find.byKey(WidgetbookPreview.previewBoundaryKey);
    Finder inPreview(Finder finder) =>
        find.descendant(of: preview, matching: finder);
    expect(tester.widget<Slider>(inPreview(find.byType(Slider))).value, 0.75);

    final snapshot =
        await _request(
              tester,
              integration,
              'snapshot',
            )
            as Map<String, Object?>;
    expect(snapshot['errors'], isEmpty);
    final png = base64Decode(snapshot['pngBase64'] as String);
    expect(png.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
    expect(snapshot['width'], isPositive);
    expect(snapshot['height'], isPositive);

    final appSnapshot =
        await _request(
              tester,
              integration,
              'snapshot',
              {'scope': 'app'},
            )
            as Map<String, Object?>;
    expect(appSnapshot['errors'], isEmpty);
    expect((appSnapshot['logicalWidth'] as num).toDouble(), 1000);

    final previewBox = tester.renderObject<RenderBox>(
      find.byKey(WidgetbookPreview.previewBoundaryKey),
    );

    Offset localCenterOf(Finder finder) {
      final rect = tester.getRect(finder);
      return previewBox.globalToLocal(rect.center);
    }

    final hoverBox = find.byKey(const ValueKey('hover-box'));
    final initialWidth = tester.getSize(hoverBox).width;
    final hoverResult =
        await _request(
              tester,
              integration,
              'send_event',
              {'type': 'hover', ..._xy(localCenterOf(hoverBox))},
            )
            as Map<String, Object?>;
    expect(hoverResult['errors'], isEmpty);
    await tester.pumpAndSettle();
    expect(tester.getSize(hoverBox).width, greaterThan(initialWidth));

    final toggle = inPreview(find.byType(Switch));
    final wasEnabled = tester.widget<Switch>(toggle).value;
    final clickResult =
        await _request(
              tester,
              integration,
              'send_event',
              {'type': 'click', ..._xy(localCenterOf(toggle))},
            )
            as Map<String, Object?>;
    expect(clickResult['errors'], isEmpty);
    expect(tester.widget<Switch>(toggle).value, isNot(wasEnabled));

    final slider = inPreview(find.byType(Slider));
    final sliderRect = Rect.fromPoints(
      previewBox.globalToLocal(tester.getRect(slider).topLeft),
      previewBox.globalToLocal(tester.getRect(slider).bottomRight),
    );
    final dragResult =
        await _request(
              tester,
              integration,
              'send_event',
              {
                'type': 'drag',
                'fromX': sliderRect.left + 12,
                'fromY': sliderRect.center.dy,
                'toX': sliderRect.right - 12,
                'toY': sliderRect.center.dy,
                'durationMs': 120,
              },
            )
            as Map<String, Object?>;
    expect(dragResult['errors'], isEmpty);
    expect(tester.widget<Slider>(slider).value, greaterThan(0.85));
  });

  testWidgets('captures live animation and event sequences', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final integration = WidgetbookMcpIntegration(autoConnect: false);
    await tester.pumpWidget(_DemoWidgetbook(integration: integration));
    await tester.pumpAndSettle();
    await _request(
      tester,
      integration,
      'open_use_case',
      {'path': 'controls/demo/default'},
    );

    final animation =
        await _request(
              tester,
              integration,
              'capture_animation',
              {'durationMs': 120, 'fps': 10, 'maxFrames': 2},
            )
            as Map<String, Object?>;
    expect(animation['errors'], isEmpty);
    expect((animation['frames'] as List).length, 2);

    final previewBox = tester.renderObject<RenderBox>(
      find.byKey(WidgetbookPreview.previewBoundaryKey),
    );
    final hoverBox = find.byKey(const ValueKey('hover-box'));
    final center = previewBox.globalToLocal(tester.getRect(hoverBox).center);
    final sequence =
        await _request(
              tester,
              integration,
              'capture_sequence',
              {
                'durationMs': 120,
                'fps': 10,
                'maxFrames': 2,
                'events': [
                  {'type': 'hover', ..._xy(center), 'atMs': 20},
                ],
              },
            )
            as Map<String, Object?>;
    expect(sequence['errors'], isEmpty);
    expect((sequence['frames'] as List).length, 2);
    expect(sequence['events'], hasLength(1));
    expect(
      base64Decode(
        ((sequence['frames'] as List).last as Map)['pngBase64'] as String,
      ).sublist(0, 8),
      [137, 80, 78, 71, 13, 10, 26, 10],
    );
  });
}

Map<String, Object> _xy(Offset point) => {
  'x': point.dx,
  'y': point.dy,
};

Future<Object?> _request(
  WidgetTester tester,
  WidgetbookMcpIntegration integration,
  String method, [
  Map<String, Object?> params = const {},
]) async {
  Object? result;
  Object? error;
  StackTrace? stackTrace;
  var done = false;
  final future = integration.debugHandleRequest(method, params);
  unawaited(
    future.then(
      (value) {
        result = value;
        done = true;
      },
      onError: (Object e, StackTrace st) {
        error = e;
        stackTrace = st;
        done = true;
      },
    ),
  );

  for (var i = 0; i < 120 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!done) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 4)),
      );
    }
  }
  if (!done) {
    throw StateError('Timed out handling "$method".');
  }
  if (error != null) {
    Error.throwWithStackTrace(error!, stackTrace ?? StackTrace.current);
  }
  return result;
}

class _DemoWidgetbook extends StatelessWidget {
  const _DemoWidgetbook({required this.integration});

  final WidgetbookMcpIntegration integration;

  @override
  Widget build(BuildContext context) {
    return Widgetbook.material(
      home: const SizedBox.shrink(),
      integrations: [integration],
      addons: [
        AlignmentAddon(),
        TextScaleAddon(),
      ],
      directories: [
        WidgetbookFolder(
          name: 'Controls',
          children: [
            WidgetbookComponent(
              name: 'Demo',
              useCases: [
                WidgetbookUseCase(
                  name: 'Default',
                  builder: (context) {
                    final amount = context.knobs.double.slider(
                      label: 'Amount',
                      initialValue: 0.5,
                      min: 0,
                      max: 1,
                    );
                    return _InteractiveDemo(initialValue: amount);
                  },
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

class _InteractiveDemo extends StatefulWidget {
  const _InteractiveDemo({required this.initialValue});

  final double initialValue;

  @override
  State<_InteractiveDemo> createState() => _InteractiveDemoState();
}

class _InteractiveDemoState extends State<_InteractiveDemo> {
  late double _value = widget.initialValue;
  bool _enabled = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MouseRegion(
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: AnimatedContainer(
              key: const ValueKey('hover-box'),
              duration: const Duration(milliseconds: 120),
              width: _hovered ? 220 : 120,
              height: 60,
              color: _hovered ? Colors.teal : Colors.blueGrey,
            ),
          ),
          SizedBox(
            width: 260,
            child: Slider(
              value: _value,
              onChanged: (value) => setState(() => _value = value),
            ),
          ),
          Switch(
            value: _enabled,
            onChanged: (value) => setState(() => _enabled = value),
          ),
        ],
      ),
    );
  }
}
