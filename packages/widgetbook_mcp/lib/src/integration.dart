import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:meta/meta.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:widgetbook/widgetbook.dart';

/// Connects a running Widgetbook to the `widgetbook_mcp` server.
///
/// Add this integration to your Widgetbook:
///
/// ```dart
/// Widgetbook.material(
///   integrations: [WidgetbookMcpIntegration()],
///   ...
/// )
/// ```
///
/// The integration connects to the MCP bridge on [port] and reconnects when
/// the bridge is not running yet or restarts. It exposes the live Widgetbook
/// state (catalog, controls), snapshots of the preview or whole app, live
/// animation frame sequences, and synthesized pointer input.
class WidgetbookMcpIntegration extends WidgetbookIntegration {
  /// Creates an MCP integration connecting to `ws://[host]:[port]`.
  WidgetbookMcpIntegration({
    this.host = '127.0.0.1',
    this.port = 43123,
    this.reconnectDelay = const Duration(seconds: 1),
    this.autoConnect = true,
  });

  /// Host of the MCP bridge.
  final String host;

  /// Port of the MCP bridge. Must match the server's `--port`.
  final int port;

  /// Delay between connection attempts while the bridge is unavailable.
  final Duration reconnectDelay;

  /// Whether to connect to the bridge automatically on initialization.
  ///
  /// Disable when driving the integration manually in tests.
  final bool autoConnect;

  WidgetbookState? _state;
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _reconnectTimer;
  Future<void> _requestQueue = Future.value();
  bool _connecting = false;
  bool _disposed = false;

  void Function(FlutterErrorDetails)? _previousFlutterErrorHandler;
  void Function(FlutterErrorDetails)? _installedErrorHandler;
  final List<String> _errors = [];
  static const _maxBufferedErrors = 50;

  int _nextPointer = 5000;
  int? _mousePointer;
  Offset? _lastMousePosition;
  bool _mouseDown = false;
  final Stopwatch _clock = Stopwatch()..start();

  @override
  void onInit(WidgetbookState state) {
    _state = state;
    _installErrorHandler();
    if (autoConnect) unawaited(_connect());
  }

  /// Handles a bridge request directly. Intended for tests.
  @visibleForTesting
  Future<Object?> debugHandleRequest(
    String method, [
    Map<String, Object?> params = const {},
  ]) {
    return _handleRequest(method, params);
  }

  @override
  void onDispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _subscription?.cancel();
    _channel?.sink.close();
    _channel = null;
    _restoreErrorHandler();
  }

  Future<void> _connect() async {
    if (_disposed || _channel != null || _connecting) return;
    _connecting = true;
    try {
      final channel = WebSocketChannel.connect(
        Uri.parse('ws://$host:$port/'),
      );
      await channel.ready.timeout(const Duration(seconds: 3));
      if (_disposed) {
        await channel.sink.close();
        return;
      }
      _channel = channel;
      _subscription = channel.stream.listen(
        _onMessage,
        onDone: _onDisconnected,
        onError: (_) => _onDisconnected(),
      );
    } catch (_) {
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  void _scheduleReconnect() {
    if (_disposed || _reconnectTimer != null) return;
    _reconnectTimer = Timer(reconnectDelay, () {
      _reconnectTimer = null;
      unawaited(_connect());
    });
  }

  void _onDisconnected() {
    _subscription?.cancel();
    _subscription = null;
    _channel = null;
    if (!_disposed) _scheduleReconnect();
  }

  void _onMessage(dynamic data) {
    if (data is! String) return;
    Map<String, Object?> message;
    try {
      final decoded = jsonDecode(data);
      if (decoded is! Map<String, Object?>) return;
      message = decoded;
    } catch (_) {
      return;
    }
    _requestQueue = _requestQueue.then((_) => _handleMessage(message));
  }

  Future<void> _handleMessage(Map<String, Object?> message) async {
    final id = message['id'];
    final method = message['method'];
    if (id == null || method is! String) return;
    final params = message['params'] is Map
        ? Map<String, Object?>.from(message['params'] as Map)
        : <String, Object?>{};

    try {
      final result = await _handleRequest(method, params);
      _send({'id': id, 'result': result});
    } catch (error, stackTrace) {
      _send({
        'id': id,
        'error': {
          'message': error.toString(),
          if (error is ArgumentError && error.name != null)
            'argument': error.name,
          'stack': stackTrace.toString(),
        },
      });
    }
  }

  void _send(Map<String, Object?> message) {
    final channel = _channel;
    if (channel == null) return;
    try {
      channel.sink.add(jsonEncode(message));
    } catch (_) {
      _onDisconnected();
    }
  }

  void _installErrorHandler() {
    final previous = FlutterError.onError;
    _previousFlutterErrorHandler = previous;
    void handler(FlutterErrorDetails details) {
      _errors.add(details.toString());
      if (_errors.length > _maxBufferedErrors) _errors.removeAt(0);
      previous?.call(details);
    }

    _installedErrorHandler = handler;
    FlutterError.onError = handler;
  }

  void _restoreErrorHandler() {
    final installed = _installedErrorHandler;
    if (installed != null && FlutterError.onError == installed) {
      FlutterError.onError = _previousFlutterErrorHandler;
    }
    _installedErrorHandler = null;
    _previousFlutterErrorHandler = null;
  }

  List<String> _takeErrors() {
    final errors = List<String>.from(_errors);
    _errors.clear();
    return errors;
  }

  WidgetbookState get _requireState {
    final state = _state;
    if (state == null) {
      throw StateError('Widgetbook integration has not been initialized.');
    }
    return state;
  }

  Future<Object?> _handleRequest(
    String method,
    Map<String, Object?> params,
  ) async {
    switch (method) {
      case 'list_use_cases':
        return _listUseCases();
      case 'open_use_case':
        return _openUseCase(params);
      case 'get_controls':
        return {
          'controls': _controlsJson(),
          'errors': _takeErrors(),
        };
      case 'set_control':
        return _setControl(params);
      case 'clear_controls':
        return _clearControls();
      case 'reset_scenario':
        await _resetScenario();
        return {
          'path': _requireState.path,
          'errors': _takeErrors(),
        };
      case 'snapshot':
        return _snapshot(params);
      case 'capture_animation':
        return _captureAnimation(params);
      case 'capture_sequence':
        return _captureSequence(params);
      case 'send_event':
        return _sendEvent(params);
      default:
        throw ArgumentError.value(method, 'method', 'Unknown method.');
    }
  }

  Map<String, Object?> _listUseCases() {
    final state = _requireState;
    return {
      'useCases': [
        for (final entry in state.useCases.entries)
          {
            'path': entry.key,
            'name': entry.value.name,
          },
      ],
    };
  }

  Future<Map<String, Object?>> _openUseCase(Map<String, Object?> params) async {
    final state = _requireState;
    final path = _string(params, 'path');
    state.selectUseCase(path);
    await _nextFrame();
    await _nextFrame();
    return {
      'path': state.path,
      'controls': _controlsJson(),
      'errors': _takeErrors(),
    };
  }

  Future<Map<String, Object?>> _setControl(Map<String, Object?> params) async {
    final state = _requireState;
    final group = _string(params, 'group');
    final name = _string(params, 'name');
    final field = _findField(group: group, name: name);
    final param = _valueToParam(field, params['value']);
    state.updateQueryField(group: group, field: name, value: param);
    await _nextFrame();
    await _nextFrame();
    return {
      'controls': _controlsJson(),
      'errors': _takeErrors(),
    };
  }

  Future<Map<String, Object?>> _clearControls() async {
    final state = _requireState;
    state.queryParams.clear();
    state.resetScenario();
    await _nextFrame();
    await _nextFrame();
    return {
      'controls': _controlsJson(),
      'errors': _takeErrors(),
    };
  }

  Future<void> _resetScenario() async {
    final state = _requireState;
    _mouseDown = false;
    state.resetScenario();
    await _nextFrame();
    await _nextFrame();
  }

  List<Map<String, dynamic>> _controlsJson() {
    final state = _requireState;
    final controls = <Map<String, dynamic>>[];
    final addons = (state.addons ?? const <WidgetbookAddon>[]).where(
      (addon) => addon.fields.isNotEmpty,
    );
    for (final addon in addons) {
      controls.add(
        _controlToJson(
          kind: 'addon',
          composable: addon,
          group: addon.groupName,
        ),
      );
    }
    for (final knob in state.knobs.values) {
      controls.add(
        _controlToJson(
          kind: 'knob',
          composable: knob,
          group: knob.groupName,
        ),
      );
    }
    return controls;
  }

  Map<String, dynamic> _controlToJson({
    required String kind,
    required FieldsComposable<dynamic> composable,
    required String group,
  }) {
    final state = _requireState;
    final groupMap = FieldCodec.decodeQueryGroup(state.queryParams[group]);
    return {
      'name': composable.name,
      'description': composable.description,
      'kind': kind,
      'group': group,
      'nullable': composable.isNullable,
      'fields': [
        for (final field in composable.fields)
          {
            'name': field.name,
            'type': field.type.name,
            'value': _currentValueJson(field, composable, groupMap),
            'default': field.initialValueStringified,
            'nullable': composable.isNullable,
            ...field.toJson(),
          },
      ],
    };
  }

  Object? _currentValueJson(
    Field<dynamic> field,
    FieldsComposable<dynamic> composable,
    Map<String, String> groupMap,
  ) {
    var param = groupMap[field.name];
    if (param == null) {
      if (composable.defaultToNull &&
          composable.isNullable &&
          !groupMap.containsKey(field.name)) {
        return null;
      }
      param = field.initialValueStringified ?? field.defaultValueStringified;
    }
    if (param.startsWith(Field.nullabilitySymbol)) {
      if (groupMap.containsKey(field.name)) return null;
      param = param.replaceFirst(Field.nullabilitySymbol, '');
    }

    switch (field.type) {
      case FieldType.boolean:
        return param == 'true';
      case FieldType.duration:
        return int.tryParse(param) ?? param;
      case FieldType.doubleSlider:
      case FieldType.doubleInput:
        return double.tryParse(param) ?? param;
      case FieldType.intSlider:
      case FieldType.intInput:
        return int.tryParse(param) ?? param;
      case FieldType.string:
      case FieldType.color:
      case FieldType.dateTime:
      case FieldType.objectDropdown:
      case FieldType.objectSegmented:
      case FieldType.iterableSegmented:
      // ignore: deprecated_member_use
      case FieldType.list:
        return param;
    }
  }

  Field<dynamic> _findField({required String group, required String name}) {
    final state = _requireState;
    final addons = (state.addons ?? const <WidgetbookAddon>[]).where(
      (addon) => addon.fields.isNotEmpty,
    );
    for (final addon in addons) {
      if (addon.groupName != group) continue;
      for (final field in addon.fields) {
        if (field.name == name) return field;
      }
    }
    if (group == 'knobs') {
      for (final knob in state.knobs.values) {
        for (final field in knob.fields) {
          if (field.name == name) return field;
        }
      }
    }
    throw ArgumentError('Unknown control field "$group.$name".');
  }

  String _valueToParam(Field<dynamic> field, Object? value) {
    if (value == null) {
      return '${Field.nullabilitySymbol}'
          '${field.initialValueStringified ?? field.defaultValueStringified}';
    }

    switch (field.type) {
      case FieldType.boolean:
        if (value is! bool && value != 'true' && value != 'false') {
          throw ArgumentError.value(
            value,
            'value',
            'Expected a boolean for ${field.name}.',
          );
        }
        return value.toString();
      case FieldType.string:
        return value.toString();
      case FieldType.color:
        String hex;
        if (value is Color) {
          hex = value.toARGB32().toRadixString(16);
        } else if (value is int) {
          hex = value.toRadixString(16);
        } else {
          hex = value.toString().replaceFirst('#', '');
        }
        if (!RegExp(r'^(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$').hasMatch(hex)) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected a 6- or 8-digit hex color for ${field.name}.',
          );
        }
        return hex;
      case FieldType.duration:
        final milliseconds = value is num
            ? value.round()
            : int.tryParse(value.toString());
        if (milliseconds == null) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected a number of milliseconds for ${field.name}.',
          );
        }
        return milliseconds.toString();
      case FieldType.dateTime:
        final parsed = value is DateTime
            ? value
            : DateTime.tryParse(value.toString());
        if (parsed == null) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected a DateTime for ${field.name}.',
          );
        }
        String pad(int number) => number.toString().padLeft(2, '0');
        return '${parsed.year}-${pad(parsed.month)}-${pad(parsed.day)} '
            '${pad(parsed.hour)}:${pad(parsed.minute)}';
      case FieldType.iterableSegmented:
        if (value is Iterable) {
          return '[${value.join(',')}]';
        }
        final param = value.toString();
        if (!param.startsWith('[') || !param.endsWith(']')) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected a list or bracketed labels for ${field.name}.',
          );
        }
        return param;
      case FieldType.objectDropdown:
      case FieldType.objectSegmented:
      // ignore: deprecated_member_use
      case FieldType.list:
        final param = value.toString();
        final values = field.toJson()['values'];
        if (values is List && !values.contains(param)) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected one of $values for ${field.name}.',
          );
        }
        return param;
      case FieldType.doubleSlider:
      case FieldType.doubleInput:
        final parsed = value is num
            ? value.toDouble()
            : double.tryParse(value.toString());
        if (parsed == null) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected a number for ${field.name}.',
          );
        }
        return parsed.toString();
      case FieldType.intSlider:
      case FieldType.intInput:
        final parsed = value is int ? value : int.tryParse(value.toString());
        if (parsed == null) {
          throw ArgumentError.value(
            value,
            'value',
            'Expected an integer for ${field.name}.',
          );
        }
        return parsed.toString();
    }
  }

  Future<Map<String, Object?>> _snapshot(Map<String, Object?> params) async {
    final captured = await _capture(
      scope: _scope(params),
      pixelRatio: _optionalDouble(params, 'pixelRatio'),
    );
    return {
      'pngBase64': base64Encode(captured.pngBytes),
      'width': captured.pixelWidth,
      'height': captured.pixelHeight,
      'logicalWidth': captured.logicalSize.width,
      'logicalHeight': captured.logicalSize.height,
      'pixelRatio': captured.pixelRatio,
      'path': _requireState.path,
      'errors': _takeErrors(),
    };
  }

  Future<Map<String, Object?>> _captureAnimation(
    Map<String, Object?> params,
  ) async {
    final scope = _scope(params);
    final pixelRatio = _optionalDouble(params, 'pixelRatio');
    final durationMs = _optionalInt(params, 'durationMs') ?? 1000;
    final fps = _optionalDouble(params, 'fps') ?? 30;
    final maxFrames = _optionalInt(params, 'maxFrames') ?? 30;
    if (fps <= 0) throw ArgumentError.value(fps, 'fps', 'Must be > 0.');
    if (durationMs < 0) {
      throw ArgumentError.value(durationMs, 'durationMs', 'Must be >= 0.');
    }
    if (maxFrames < 1) {
      throw ArgumentError.value(maxFrames, 'maxFrames', 'Must be >= 1.');
    }
    final interval = Duration(microseconds: (1000000 / fps).round());
    final totalFrames = durationMs * 1000 ~/ interval.inMicroseconds + 1;
    final frameCount = totalFrames.clamp(1, maxFrames);
    final stopwatch = Stopwatch()..start();
    final frames = <Map<String, Object?>>[];
    var first = true;
    Size? logicalSize;
    var capturedRatio = pixelRatio;

    for (var i = 0; i < frameCount; i++) {
      if (i > 0) {
        await _sleepUntil(stopwatch, interval * i);
      }
      final captured = await _capture(
        scope: scope,
        pixelRatio: pixelRatio,
      );
      logicalSize = captured.logicalSize;
      capturedRatio = captured.pixelRatio;
      frames.add({
        'elapsedMs': stopwatch.elapsedMilliseconds,
        'pngBase64': base64Encode(captured.pngBytes),
        'width': captured.pixelWidth,
        'height': captured.pixelHeight,
        if (first) 'errors': _takeErrors(),
      });
      first = false;
    }

    return {
      'fps': fps,
      'frames': frames,
      'logicalWidth': logicalSize?.width,
      'logicalHeight': logicalSize?.height,
      'pixelRatio': capturedRatio,
      'errors': [
        for (final frame in frames)
          ...(frame['errors'] as List<String>? ?? const <String>[]),
      ],
    };
  }

  Future<Map<String, Object?>> _captureSequence(
    Map<String, Object?> params,
  ) async {
    final scope = _scope(params);
    final pixelRatio = _optionalDouble(params, 'pixelRatio');
    final durationMs = _optionalInt(params, 'durationMs') ?? 1500;
    final fps = _optionalDouble(params, 'fps') ?? 15;
    final maxFrames = _optionalInt(params, 'maxFrames') ?? 30;
    if (fps <= 0) throw ArgumentError.value(fps, 'fps', 'Must be > 0.');
    if (durationMs < 0) {
      throw ArgumentError.value(durationMs, 'durationMs', 'Must be >= 0.');
    }
    if (maxFrames < 1) {
      throw ArgumentError.value(maxFrames, 'maxFrames', 'Must be >= 1.');
    }

    final eventParams = params['events'];
    final events = <_ScheduledEvent>[];
    if (eventParams is List) {
      for (final raw in eventParams) {
        if (raw is! Map) continue;
        final event = Map<String, Object?>.from(raw);
        final atMs = _optionalInt(event, 'atMs') ?? 0;
        events.add(_ScheduledEvent(atMs: atMs, event: event));
      }
    }
    events.sort((a, b) => a.atMs.compareTo(b.atMs));

    final interval = Duration(microseconds: (1000000 / fps).round());
    final totalFrames = durationMs * 1000 ~/ interval.inMicroseconds + 1;
    final frameCount = totalFrames.clamp(1, maxFrames);
    final stopwatch = Stopwatch()..start();
    final frames = <Map<String, Object?>>[];
    final dispatched = <Map<String, Object?>>[];
    var eventIndex = 0;
    var eventSinceCapture = false;
    var first = true;
    Size? logicalSize;
    var capturedRatio = pixelRatio;

    for (var i = 0; i < frameCount; i++) {
      final frameTarget = interval * i;

      while (eventIndex < events.length &&
          events[eventIndex].atMs <= frameTarget.inMilliseconds) {
        final scheduled = events[eventIndex++];
        await _sleepUntil(stopwatch, Duration(milliseconds: scheduled.atMs));
        await _dispatchEvent(scheduled.event, scope: scope);
        await _nextFrame();
        eventSinceCapture = true;
        dispatched.add({
          'type': scheduled.event['type'],
          'atMs': stopwatch.elapsedMilliseconds,
        });
      }

      await _sleepUntil(stopwatch, frameTarget);
      if (eventSinceCapture) {
        await _nextFrame();
        eventSinceCapture = false;
      }
      final captured = await _capture(
        scope: scope,
        pixelRatio: pixelRatio,
      );
      logicalSize = captured.logicalSize;
      capturedRatio = captured.pixelRatio;
      frames.add({
        'elapsedMs': stopwatch.elapsedMilliseconds,
        'pngBase64': base64Encode(captured.pngBytes),
        'width': captured.pixelWidth,
        'height': captured.pixelHeight,
        if (first) 'errors': _takeErrors(),
      });
      first = false;
    }

    return {
      'fps': fps,
      'frames': frames,
      'events': dispatched,
      'logicalWidth': logicalSize?.width,
      'logicalHeight': logicalSize?.height,
      'pixelRatio': capturedRatio,
      'errors': [
        for (final frame in frames)
          ...(frame['errors'] as List<String>? ?? const <String>[]),
      ],
    };
  }

  Future<Map<String, Object?>> _sendEvent(Map<String, Object?> params) async {
    final type = _string(params, 'type');
    await _dispatchEvent(params);
    await _nextFrame();
    return {
      'type': type,
      'errors': _takeErrors(),
    };
  }

  Future<void> _dispatchEvent(
    Map<String, Object?> params, {
    _Scope? scope,
  }) async {
    final type = _string(params, 'type');
    final eventScope = scope ?? _scope(params);
    switch (type) {
      case 'hover':
        await _hover(_point(params, 'x', 'y'), eventScope);
      case 'click':
        await _click(_point(params, 'x', 'y'), eventScope);
      case 'tap':
        await _tap(_point(params, 'x', 'y'), eventScope);
      case 'press':
        await _press(_point(params, 'x', 'y'), eventScope);
      case 'release':
        await _release(eventScope);
      case 'drag':
        await _drag(
          _point(params, 'fromX', 'fromY'),
          _point(params, 'toX', 'toY'),
          eventScope,
          steps: _optionalInt(params, 'steps') ?? 10,
          durationMs: _optionalInt(params, 'durationMs') ?? 200,
        );
      case 'scroll':
        await _scroll(
          _point(params, 'x', 'y'),
          Offset(
            _optionalDouble(params, 'deltaX') ?? 0,
            _optionalDouble(params, 'deltaY') ?? 0,
          ),
          eventScope,
        );
      default:
        throw ArgumentError.value(type, 'type', 'Unknown event type.');
    }
  }

  Future<void> _hover(Offset local, _Scope scope) async {
    final global = _toGlobal(scope, local);
    _sendMouseHover(global);
    await _nextFrame();
  }

  Future<void> _click(Offset local, _Scope scope) async {
    final global = _toGlobal(scope, local);
    _sendMouseHover(global);
    _sendMouseDown(global);
    await _nextFrame();
    _sendMouseUp(global);
    await _nextFrame();
  }

  Future<void> _press(Offset local, _Scope scope) async {
    final global = _toGlobal(scope, local);
    _sendMouseHover(global);
    _sendMouseDown(global);
    await _nextFrame();
  }

  Future<void> _release(_Scope scope) async {
    if (!_mouseDown || _lastMousePosition == null) {
      throw StateError('Cannot release: no mouse button is pressed.');
    }
    _sendMouseUp(_lastMousePosition!);
    await _nextFrame();
  }

  Future<void> _tap(Offset local, _Scope scope) async {
    final global = _toGlobal(scope, local);
    final pointer = _nextPointer++;
    _handlePointer(
      PointerDownEvent(
        pointer: pointer,
        kind: PointerDeviceKind.touch,
        device: pointer,
        position: global,
        buttons: kPrimaryButton,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
    await _nextFrame();
    _handlePointer(
      PointerUpEvent(
        pointer: pointer,
        kind: PointerDeviceKind.touch,
        device: pointer,
        position: global,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
    await _nextFrame();
  }

  Future<void> _drag(
    Offset fromLocal,
    Offset toLocal,
    _Scope scope, {
    required int steps,
    required int durationMs,
  }) async {
    if (steps < 1) throw ArgumentError.value(steps, 'steps', 'Must be >= 1.');
    final from = _toGlobal(scope, fromLocal);
    final to = _toGlobal(scope, toLocal);
    final pointer = _nextPointer++;
    var previous = from;
    _handlePointer(
      PointerDownEvent(
        pointer: pointer,
        kind: PointerDeviceKind.touch,
        device: pointer,
        position: from,
        buttons: kPrimaryButton,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
    await _nextFrame();
    final stepDelay = Duration(
      microseconds: (durationMs * 1000 / steps).round(),
    );
    for (var i = 1; i <= steps; i++) {
      final position = Offset.lerp(from, to, i / steps)!;
      if (stepDelay > Duration.zero) await Future<void>.delayed(stepDelay);
      _handlePointer(
        PointerMoveEvent(
          pointer: pointer,
          kind: PointerDeviceKind.touch,
          device: pointer,
          position: position,
          delta: position - previous,
          buttons: kPrimaryButton,
          viewId: _viewId,
          timeStamp: _clock.elapsed,
        ),
      );
      previous = position;
      await _nextFrame();
    }
    _handlePointer(
      PointerUpEvent(
        pointer: pointer,
        kind: PointerDeviceKind.touch,
        device: pointer,
        position: to,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
    await _nextFrame();
  }

  Future<void> _scroll(
    Offset local,
    Offset delta,
    _Scope scope,
  ) async {
    final global = _toGlobal(scope, local);
    _sendMouseHover(global);
    final pointer = _mousePointer ?? _nextPointer++;
    _handlePointer(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        device: pointer,
        position: global,
        scrollDelta: delta,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
    await _nextFrame();
  }

  void _sendMouseHover(Offset global) {
    final pointer = _mousePointer ??= _nextPointer++;
    if (_lastMousePosition == null) {
      _handlePointer(
        PointerAddedEvent(
          pointer: pointer,
          kind: PointerDeviceKind.mouse,
          device: pointer,
          position: global,
          viewId: _viewId,
          timeStamp: _clock.elapsed,
        ),
      );
    }
    final previous = _lastMousePosition;
    _lastMousePosition = global;
    _handlePointer(
      PointerHoverEvent(
        pointer: pointer,
        kind: PointerDeviceKind.mouse,
        device: pointer,
        position: global,
        delta: previous == null ? Offset.zero : global - previous,
        buttons: _mouseDown ? kPrimaryButton : 0,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
  }

  void _sendMouseDown(Offset global) {
    final pointer = _mousePointer!;
    _mouseDown = true;
    _handlePointer(
      PointerDownEvent(
        pointer: pointer,
        kind: PointerDeviceKind.mouse,
        device: pointer,
        position: global,
        buttons: kPrimaryButton,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
  }

  void _sendMouseUp(Offset global) {
    final pointer = _mousePointer!;
    _mouseDown = false;
    _handlePointer(
      PointerUpEvent(
        pointer: pointer,
        kind: PointerDeviceKind.mouse,
        device: pointer,
        position: global,
        viewId: _viewId,
        timeStamp: _clock.elapsed,
      ),
    );
  }

  void _handlePointer(PointerEvent event) {
    GestureBinding.instance.handlePointerEvent(event);
  }

  int get _viewId {
    final context =
        WidgetbookPreview.appBoundaryKey.currentContext ??
        WidgetbookPreview.previewBoundaryKey.currentContext;
    if (context == null) return 0;
    return View.maybeOf(context)?.viewId ?? 0;
  }

  Future<void> _sleepUntil(Stopwatch stopwatch, Duration target) async {
    final remaining = target - stopwatch.elapsed;
    if (remaining > Duration.zero) {
      await Future<void>.delayed(remaining);
    }
  }

  Future<void> _nextFrame() {
    final completer = Completer<void>();
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) completer.complete();
    });
    SchedulerBinding.instance.scheduleFrame();
    return completer.future;
  }

  _Scope _scope(Map<String, Object?> params) {
    final value = params['scope'];
    if (value == null || value == 'preview') return _Scope.preview;
    if (value == 'app') return _Scope.app;
    throw ArgumentError.value(value, 'scope', 'Expected "preview" or "app".');
  }

  GlobalKey _keyFor(_Scope scope) => switch (scope) {
    _Scope.preview => WidgetbookPreview.previewBoundaryKey,
    _Scope.app => WidgetbookPreview.appBoundaryKey,
  };

  Offset _toGlobal(_Scope scope, Offset local) {
    final context = _keyFor(scope).currentContext;
    if (context == null) {
      throw StateError(
        scope == _Scope.preview
            ? 'Preview is not mounted. Open a use case first.'
            : 'Widgetbook is not mounted.',
      );
    }
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) {
      throw StateError('Widgetbook boundary is not laid out yet.');
    }
    return box.localToGlobal(local);
  }

  Future<_CapturedPng> _capture({
    required _Scope scope,
    required double? pixelRatio,
  }) async {
    final key = _keyFor(scope);
    final context = key.currentContext;
    if (context == null) {
      throw StateError(
        scope == _Scope.preview
            ? 'Preview is not mounted. Open a use case first.'
            : 'Widgetbook is not mounted.',
      );
    }
    await _nextFrame();
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderRepaintBoundary || !renderObject.hasSize) {
      throw StateError('Widgetbook capture boundary is not available.');
    }
    while (renderObject.debugNeedsPaint) {
      await _nextFrame();
    }
    final ratio = pixelRatio ?? View.maybeOf(context)?.devicePixelRatio ?? 1.0;
    final logicalSize = renderObject.size;
    final image = await renderObject.toImage(pixelRatio: ratio);
    final pixelWidth = image.width;
    final pixelHeight = image.height;
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    final bytes = byteData!.buffer.asUint8List();
    image.dispose();
    return _CapturedPng(
      pngBytes: bytes,
      logicalSize: logicalSize,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight,
      pixelRatio: ratio,
    );
  }

  String _string(Map<String, Object?> params, String key) {
    final value = params[key];
    if (value is! String) {
      throw ArgumentError.value(value, key, 'Expected a string.');
    }
    return value;
  }

  Offset _point(Map<String, Object?> params, String xKey, String yKey) {
    return Offset(_number(params, xKey), _number(params, yKey));
  }

  double _number(Map<String, Object?> params, String key) {
    final value = _optionalDouble(params, key);
    if (value == null) {
      throw ArgumentError.value(value, key, 'Expected a number.');
    }
    return value;
  }

  double? _optionalDouble(Map<String, Object?> params, String key) {
    final value = params[key];
    if (value == null) return null;
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    throw ArgumentError.value(value, key, 'Expected a number.');
  }

  int? _optionalInt(Map<String, Object?> params, String key) {
    final value = params[key];
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.round();
    if (value is String) return int.tryParse(value);
    throw ArgumentError.value(value, key, 'Expected an integer.');
  }
}

enum _Scope { preview, app }

class _ScheduledEvent {
  _ScheduledEvent({required this.atMs, required this.event});

  final int atMs;
  final Map<String, Object?> event;
}

class _CapturedPng {
  _CapturedPng({
    required this.pngBytes,
    required this.logicalSize,
    required this.pixelWidth,
    required this.pixelHeight,
    required this.pixelRatio,
  });

  final Uint8List pngBytes;
  final Size logicalSize;
  final int pixelWidth;
  final int pixelHeight;
  final double pixelRatio;
}
