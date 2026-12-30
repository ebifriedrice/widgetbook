import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_mcp/server.dart';

/// MCP server that bridges agent tools to a running Widgetbook app.
///
/// The server listens for the in-app `WidgetbookMcpIntegration` on a loopback
/// WebSocket and exposes the live Widgetbook catalog, controls, snapshots,
/// live animation sequences, event/screenshot sequences, and pointer input.
base class WidgetbookMcpServer extends MCPServer with ToolsSupport {
  /// Creates a server on the given stdio [channel].
  WidgetbookMcpServer(
    super.channel, {
    this.port = 43123,
    this.ffmpegPath = 'ffmpeg',
  }) : super.fromStreamChannel(
         implementation: Implementation(
           name: 'widgetbook',
           version: '0.1.0',
         ),
         instructions:
             'Interact with a running Widgetbook app through WidgetbookMcpIntegration. '
             'Use list_use_cases/open_use_case to navigate, get_controls/set_control '
             'to configure addons and knobs, snapshot for single frames, '
             'capture_animation/capture_sequence for ffmpeg-stitched contact-sheet '
             'panes, and send_event to inject pointer input.',
       ) {
    _ready = _start();
    _registerTools();
  }

  /// Loopback port the Widgetbook integration connects to.
  final int port;

  /// Executable used for stitching frame panes.
  final String ffmpegPath;

  late final Future<void> _ready;
  HttpServer? _httpServer;
  WebSocket? _app;
  int _nextRequestId = 0;
  final Map<int, Completer<Map<String, Object?>>> _pending = {};
  Future<void> _requestQueue = Future.value();
  bool? _ffmpegAvailable;

  /// Completes once the loopback WebSocket listener is bound.
  Future<void> get started => _ready;

  @override
  Future<void> shutdown() async {
    _failPending('Widgetbook MCP server is shutting down.');
    await _app?.close();
    _app = null;
    await _httpServer?.close(force: true);
    _httpServer = null;
    await super.shutdown();
  }

  Future<void> _start() async {
    _httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _httpServer!.listen(_handleHttpRequest);
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response
        ..statusCode = HttpStatus.notFound
        ..write('Widgetbook MCP WebSocket endpoint');
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    _attachApp(socket);
  }

  void _attachApp(WebSocket socket) {
    final previous = _app;
    if (previous != null && previous != socket) {
      _failPending('Widgetbook app reconnected.');
      unawaited(previous.close());
    }
    _app = socket;
    socket.listen(
      (data) {
        if (data is! String) return;
        Map<String, Object?> message;
        try {
          final decoded = jsonDecode(data);
          if (decoded is! Map<String, Object?>) return;
          message = decoded;
        } catch (_) {
          return;
        }
        final id = message['id'];
        if (id is! num) return;
        final completer = _pending.remove(id.toInt());
        if (completer != null && !completer.isCompleted) {
          completer.complete(message);
        }
      },
      onDone: () {
        if (identical(_app, socket)) {
          _app = null;
          _failPending('Widgetbook app disconnected.');
        }
      },
      onError: (_) {
        if (identical(_app, socket)) {
          _app = null;
          _failPending('Widgetbook app connection error.');
        }
      },
    );
  }

  void _failPending(String reason) {
    final pending = List<Completer<Map<String, Object?>>>.from(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(StateError(reason));
      }
    }
  }

  Future<Map<String, Object?>> _callApp(
    String method,
    Map<String, Object?> params,
  ) {
    final completer = Completer<Map<String, Object?>>();
    _requestQueue = _requestQueue.then((_) async {
      try {
        completer.complete(await _sendToApp(method, params));
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<Map<String, Object?>> _sendToApp(
    String method,
    Map<String, Object?> params,
  ) async {
    final socket = _app;
    if (socket == null || socket.readyState != WebSocket.open) {
      throw StateError(
        'No Widgetbook app is connected. Add '
        'WidgetbookMcpIntegration(port: $port) to your Widgetbook '
        'integrations and start/restart the app.',
      );
    }
    final id = ++_nextRequestId;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    socket.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    final response = await completer.future.timeout(
      const Duration(seconds: 180),
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException(
          'Widgetbook did not respond to "$method" in time.',
        );
      },
    );
    final error = response['error'];
    if (error is Map) {
      final message = error['message'] ?? error.toString();
      throw StateError(message.toString());
    }
    final result = response['result'];
    if (result is! Map) {
      throw StateError('Widgetbook returned an invalid response to "$method".');
    }
    return Map<String, Object?>.from(result);
  }

  void _registerTools() {
    registerTool(
      Tool(
        name: 'list_use_cases',
        description:
            'Lists every use case in the running Widgetbook catalog with its path.',
        inputSchema: Schema.object(properties: const {}),
      ),
      (request) => _guard(() => _callApp('list_use_cases', const {})),
    );

    registerTool(
      Tool(
        name: 'open_use_case',
        description:
            'Navigates the running Widgetbook to a use case and returns its current controls.',
        inputSchema: Schema.object(
          properties: {
            'path': Schema.string(
              description: 'Use case path from list_use_cases.',
            ),
          },
          required: const ['path'],
        ),
      ),
      (request) {
        final args = _arguments(request);
        return _guard(
          () => _callApp('open_use_case', {'path': args['path']}),
        );
      },
    );

    registerTool(
      Tool(
        name: 'get_controls',
        description:
            'Returns metadata and current values for addons and knobs applicable to the active use case.',
        inputSchema: Schema.object(properties: const {}),
      ),
      (request) => _guard(() => _callApp('get_controls', const {})),
    );

    registerTool(
      Tool(
        name: 'set_control',
        description:
            'Updates an addon or knob field on the active use case. Values may be JSON primitives or string encodings; pass null to nullify a nullable field.',
        inputSchema: Schema.object(
          properties: {
            'group': Schema.string(
              description:
                  'Control group from get_controls (e.g. "knobs", "theme").',
            ),
            'name': Schema.string(description: 'Field name from get_controls.'),
            'value': Schema.fromMap({
              'description':
                  'New value. Booleans, numbers, strings, colors as 6/8-digit hex, durations as milliseconds, dateTimes as strings, object fields as their label, iterable fields as a list or bracketed string.',
            }),
          },
          required: const ['group', 'name'],
        ),
      ),
      (request) {
        final args = _arguments(request);
        return _guard(
          () => _callApp('set_control', {
            'group': args['group'],
            'name': args['name'],
            'value': args['value'],
          }),
        );
      },
    );

    registerTool(
      Tool(
        name: 'clear_controls',
        description:
            'Clears all addon and knob query parameters and resets the active use case.',
        inputSchema: Schema.object(properties: const {}),
      ),
      (request) => _guard(() => _callApp('clear_controls', const {})),
    );

    registerTool(
      Tool(
        name: 'reset_scenario',
        description:
            'Resets the active use case widget state while preserving its path and controls.',
        inputSchema: Schema.object(properties: const {}),
      ),
      (request) => _guard(() => _callApp('reset_scenario', const {})),
    );

    registerTool(
      Tool(
        name: 'snapshot',
        description:
            'Captures a single PNG snapshot of the preview surface (default) or the entire Widgetbook app. Waits for the next painted frame.',
        inputSchema: Schema.object(
          properties: {
            'scope': _scopeSchema(),
            'pixelRatio': Schema.num(
              description:
                  'Rasterization scale; defaults to the view device pixel ratio.',
            ),
          },
        ),
      ),
      _snapshot,
    );

    registerTool(
      Tool(
        name: 'capture_animation',
        description:
            'Captures a live real-time frame sequence over a duration and returns it as a single ffmpeg-stitched contact-sheet pane. Frames are sampled from the actual app; timestamps are real elapsed time, not deterministic.',
        inputSchema: Schema.object(
          properties: {
            'durationMs': Schema.int(
              description:
                  'Total live capture duration in milliseconds (default 1000).',
              minimum: 0,
            ),
            'fps': Schema.num(
              description: 'Target sampling rate (default 30).',
              exclusiveMinimum: 0,
              maximum: 60,
            ),
            'maxFrames': Schema.int(
              description: 'Maximum frames to capture (default 30).',
              minimum: 1,
              maximum: 60,
            ),
            'scope': _scopeSchema(),
            'pixelRatio': Schema.num(description: 'Rasterization scale.'),
          },
        ),
      ),
      _captureAnimation,
    );

    registerTool(
      Tool(
        name: 'capture_sequence',
        description:
            'Captures a live frame sequence while injecting one or more pointer events at scheduled offsets, then returns a single ffmpeg-stitched contact-sheet pane showing how the UI changed. Example: events [{type:"hover", x:120, y:80, atMs:150}] with durationMs 1000.',
        inputSchema: Schema.object(
          properties: {
            'events': Schema.list(
              description:
                  'Events to inject during the capture. Each event has type (hover, click, tap, press, release, drag, scroll) and optional atMs offset (default 0). Drag uses fromX/fromY/toX/toY; scroll uses x/y/deltaX/deltaY.',
              items: Schema.fromMap({
                'type': 'object',
                'properties': {
                  'type': {'type': 'string'},
                  'atMs': {'type': 'integer', 'minimum': 0},
                  'x': {'type': 'number'},
                  'y': {'type': 'number'},
                  'fromX': {'type': 'number'},
                  'fromY': {'type': 'number'},
                  'toX': {'type': 'number'},
                  'toY': {'type': 'number'},
                  'deltaX': {'type': 'number'},
                  'deltaY': {'type': 'number'},
                  'steps': {'type': 'integer', 'minimum': 1},
                  'durationMs': {'type': 'integer', 'minimum': 0},
                  'scope': {
                    'type': 'string',
                    'enum': ['preview', 'app'],
                  },
                },
                'required': ['type'],
              }),
            ),
            'durationMs': Schema.int(
              description: 'Total live capture duration (default 1500).',
              minimum: 0,
            ),
            'fps': Schema.num(
              description: 'Target sampling rate (default 15).',
              exclusiveMinimum: 0,
              maximum: 60,
            ),
            'maxFrames': Schema.int(
              description: 'Maximum frames to capture (default 30).',
              minimum: 1,
              maximum: 60,
            ),
            'scope': _scopeSchema(),
            'pixelRatio': Schema.num(description: 'Rasterization scale.'),
          },
          required: const ['events'],
        ),
      ),
      _captureSequence,
    );

    registerTool(
      Tool(
        name: 'send_event',
        description:
            'Injects a live pointer event into the running Widgetbook. Coordinates are logical pixels relative to the preview (default) or whole app. Types: hover, click, tap, press, release, drag (fromX/fromY/toX/toY, steps, durationMs), scroll (x/y/deltaX/deltaY).',
        inputSchema: Schema.object(
          properties: {
            'type': Schema.fromMap({
              'type': 'string',
              'enum': [
                'hover',
                'click',
                'tap',
                'press',
                'release',
                'drag',
                'scroll',
              ],
            }),
            'x': Schema.num(),
            'y': Schema.num(),
            'fromX': Schema.num(),
            'fromY': Schema.num(),
            'toX': Schema.num(),
            'toY': Schema.num(),
            'deltaX': Schema.num(),
            'deltaY': Schema.num(),
            'steps': Schema.int(minimum: 1),
            'durationMs': Schema.int(minimum: 0),
            'scope': _scopeSchema(),
          },
          required: const ['type'],
        ),
      ),
      (request) {
        final args = _arguments(request);
        return _guard(() => _callApp('send_event', args));
      },
    );
  }

  Schema _scopeSchema() => Schema.fromMap({
    'type': 'string',
    'enum': ['preview', 'app'],
    'description':
        'Coordinate/capture scope: "preview" (workbench preview only, default) or "app" (entire Widgetbook window).',
  });

  Map<String, Object?> _arguments(CallToolRequest request) {
    final arguments = request.arguments;
    if (arguments == null) return {};
    return Map<String, Object?>.from(arguments);
  }

  Future<CallToolResult> _guard(Future<Object?> Function() action) async {
    try {
      final result = await action();
      return CallToolResult(
        content: [TextContent(text: jsonEncode(result))],
      );
    } catch (error) {
      return CallToolResult(
        content: [TextContent(text: error.toString())],
        isError: true,
      );
    }
  }

  Future<CallToolResult> _snapshot(CallToolRequest request) async {
    final args = _arguments(request);
    try {
      final result = await _callApp('snapshot', {
        if (args['scope'] != null) 'scope': args['scope'],
        if (args['pixelRatio'] != null) 'pixelRatio': args['pixelRatio'],
      });
      final png = result['pngBase64'] as String;
      final metadata = Map<String, Object?>.from(result)..remove('pngBase64');
      return CallToolResult(
        content: [
          TextContent(text: jsonEncode(metadata)),
          ImageContent(data: png, mimeType: 'image/png'),
        ],
      );
    } catch (error) {
      return CallToolResult(
        content: [TextContent(text: error.toString())],
        isError: true,
      );
    }
  }

  Future<CallToolResult> _captureAnimation(CallToolRequest request) async {
    final args = _arguments(request);
    try {
      await _ensureFfmpeg();
      final result = await _callApp('capture_animation', {
        if (args['durationMs'] != null) 'durationMs': args['durationMs'],
        if (args['fps'] != null) 'fps': args['fps'],
        if (args['maxFrames'] != null) 'maxFrames': args['maxFrames'],
        if (args['scope'] != null) 'scope': args['scope'],
        if (args['pixelRatio'] != null) 'pixelRatio': args['pixelRatio'],
      });
      return await _sequenceResult(result, kind: 'animation');
    } catch (error) {
      return CallToolResult(
        content: [TextContent(text: error.toString())],
        isError: true,
      );
    }
  }

  Future<CallToolResult> _captureSequence(CallToolRequest request) async {
    final args = _arguments(request);
    try {
      await _ensureFfmpeg();
      final result = await _callApp('capture_sequence', {
        'events': args['events'] ?? const [],
        if (args['durationMs'] != null) 'durationMs': args['durationMs'],
        if (args['fps'] != null) 'fps': args['fps'],
        if (args['maxFrames'] != null) 'maxFrames': args['maxFrames'],
        if (args['scope'] != null) 'scope': args['scope'],
        if (args['pixelRatio'] != null) 'pixelRatio': args['pixelRatio'],
      });
      return await _sequenceResult(result, kind: 'sequence');
    } catch (error) {
      return CallToolResult(
        content: [TextContent(text: error.toString())],
        isError: true,
      );
    }
  }

  Future<CallToolResult> _sequenceResult(
    Map<String, Object?> result, {
    required String kind,
  }) async {
    final rawFrames = result['frames'];
    if (rawFrames is! List || rawFrames.isEmpty) {
      throw StateError('Capture returned no frames.');
    }
    final frames = rawFrames.cast<Map<String, Object?>>();
    final fps = (result['fps'] as num?)?.toDouble() ?? 30;
    final sheet = await _stitchFrames(frames, fps: fps, prefix: kind);
    final metadata = <String, Object?>{
      'kind': kind,
      'fps': fps,
      'frameCount': frames.length,
      'frameTimesMs': [
        for (final frame in frames) frame['elapsedMs'],
      ],
      'sheetPath': sheet.path,
      'sheetWidth': sheet.width,
      'sheetHeight': sheet.height,
      'columns': sheet.columns,
      'rows': sheet.rows,
      if (result['events'] != null) 'events': result['events'],
      if (result['logicalWidth'] != null)
        'logicalWidth': result['logicalWidth'],
      if (result['logicalHeight'] != null)
        'logicalHeight': result['logicalHeight'],
      if (result['pixelRatio'] != null) 'pixelRatio': result['pixelRatio'],
      'errors': result['errors'] ?? const [],
    };
    return CallToolResult(
      content: [
        TextContent(text: jsonEncode(metadata)),
        ImageContent(
          data: base64Encode(sheet.bytes),
          mimeType: 'image/png',
        ),
      ],
    );
  }

  Future<void> _ensureFfmpeg() async {
    if (_ffmpegAvailable == true) return;
    if (_ffmpegAvailable == false) {
      throw StateError(
        'ffmpeg is required to stitch capture sequences into a pane but was not found on PATH.',
      );
    }
    try {
      final result = await Process.run(ffmpegPath, ['-version']);
      _ffmpegAvailable = result.exitCode == 0;
    } catch (_) {
      _ffmpegAvailable = false;
    }
    if (_ffmpegAvailable != true) {
      throw StateError(
        'ffmpeg is required to stitch capture sequences into a pane but was not found on PATH.',
      );
    }
  }

  Future<_ContactSheet> _stitchFrames(
    List<Map<String, Object?>> frames, {
    required double fps,
    required String prefix,
  }) async {
    final directory = await Directory.systemTemp.createTemp(
      'widgetbook_mcp_${prefix}_',
    );
    try {
      for (var i = 0; i < frames.length; i++) {
        final frame = frames[i];
        final base64Data = frame['pngBase64'];
        if (base64Data is! String) {
          throw StateError('Frame $i is missing image data.');
        }
        final path =
            '${directory.path}${Platform.pathSeparator}frame_${i.toString().padLeft(5, '0')}.png';
        await File(path).writeAsBytes(base64Decode(base64Data), flush: true);
      }

      final firstWidth = (frames.first['width'] as num?)?.toDouble() ?? 320;
      final cellWidth = math.min(firstWidth, 320.0).round();
      final columns = math.sqrt(frames.length).ceil();
      final rows = (frames.length / columns).ceil();
      final sheetPath = '${directory.path}${Platform.pathSeparator}sheet.png';
      final filter =
          'scale=$cellWidth:-1,tile=${columns}x$rows:padding=8:margin=8:color=0x202020';
      final args = <String>[
        '-y',
        '-hide_banner',
        '-loglevel',
        'error',
        '-framerate',
        fps.toString(),
        '-start_number',
        '0',
        '-i',
        '${directory.path}${Platform.pathSeparator}frame_%05d.png',
        '-vf',
        filter,
        '-frames:v',
        '1',
        sheetPath,
      ];
      final result = await Process.run(ffmpegPath, args);
      if (result.exitCode != 0) {
        throw StateError(
          'ffmpeg failed to stitch the capture pane: ${result.stderr}',
        );
      }
      final bytes = await File(sheetPath).readAsBytes();
      final dimensions = _pngDimensions(bytes);
      return _ContactSheet(
        path: sheetPath,
        bytes: bytes,
        width: dimensions.$1,
        height: dimensions.$2,
        columns: columns,
        rows: rows,
      );
    } catch (_) {
      // Leave the directory in place only when it contains a sheet for the
      // agent to inspect; otherwise clean up.
      final sheet = File(
        '${directory.path}${Platform.pathSeparator}sheet.png',
      );
      if (!await sheet.exists()) {
        await directory.delete(recursive: true);
      }
      rethrow;
    }
  }

  (int, int) _pngDimensions(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    return (data.getUint32(16), data.getUint32(20));
  }
}

class _ContactSheet {
  _ContactSheet({
    required this.path,
    required this.bytes,
    required this.width,
    required this.height,
    required this.columns,
    required this.rows,
  });

  final String path;
  final Uint8List bytes;
  final int width;
  final int height;
  final int columns;
  final int rows;
}
