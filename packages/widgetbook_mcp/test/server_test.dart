import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/client.dart';
import 'package:dart_mcp/stdio.dart';
import 'package:image/image.dart' as image;
import 'package:test/test.dart';

void main() {
  test('bridges MCP tools to the app and composites sequence panes', () async {
    final frames = [
      _framePng(255, 0, 0),
      _framePng(0, 255, 0),
      _framePng(0, 0, 255),
    ];
    final port = await _freePort();

    final process = await Process.start(
      Platform.isWindows ? 'dart.exe' : 'dart',
      [
        'run',
        'bin/widgetbook_mcp.dart',
        '--port',
        '$port',
      ],
      workingDirectory: Directory.current.path,
    );
    addTearDown(() async {
      process.kill();
      await process.exitCode;
    });

    final listening = Completer<void>();
    final logs = StringBuffer();
    process.stderr.transform(utf8.decoder).listen((chunk) {
      logs.write(chunk);
      if (!listening.isCompleted && chunk.contains('listening on')) {
        listening.complete();
      }
    });
    await listening.future.timeout(const Duration(seconds: 30));

    final client = MCPClient(
      Implementation(name: 'widgetbook_mcp_test', version: '0.1.0'),
    );
    addTearDown(client.shutdown);
    final server = client.connectServer(
      stdioChannel(input: process.stdout, output: process.stdin),
    );
    final initializeResult = await server.initialize(
      InitializeRequest(
        protocolVersion: ProtocolVersion.latestSupported,
        capabilities: client.capabilities,
        clientInfo: client.implementation,
      ),
    );
    expect(initializeResult.capabilities.tools, isNotNull);
    server.notifyInitialized();

    final tools = (await server.listTools(ListToolsRequest())).tools;
    expect(
      tools.map((tool) => tool.name),
      containsAll(<String>[
        'list_use_cases',
        'open_use_case',
        'get_controls',
        'set_control',
        'snapshot',
        'capture_animation',
        'capture_sequence',
        'send_event',
      ]),
    );

    final disconnected = await server.callTool(
      CallToolRequest(name: 'list_use_cases', arguments: const {}),
    );
    expect(disconnected.isError, isTrue);
    expect(
      (disconnected.content.single as TextContent).text,
      contains('No Widgetbook app is connected'),
    );

    final socket = await WebSocket.connect('ws://127.0.0.1:$port/');
    addTearDown(socket.close);
    socket.listen((data) {
      final request = jsonDecode(data as String) as Map<String, Object?>;
      final id = request['id'];
      final method = request['method'];
      final result = switch (method) {
        'list_use_cases' => {
          'useCases': [
            {'path': 'buttons/primary', 'name': 'Primary'},
          ],
        },
        'snapshot' => {
          'pngBase64': frames.first,
          'width': 4,
          'height': 3,
          'logicalWidth': 10,
          'logicalHeight': 10,
          'pixelRatio': 1,
          'path': 'buttons/primary',
          'errors': <String>[],
        },
        'capture_animation' => {
          'fps': 30,
          'frames': [
            for (var i = 0; i < frames.length; i++)
              {
                'elapsedMs': i * 33,
                'pngBase64': frames[i],
                'width': 4,
                'height': 3,
              },
          ],
          'logicalWidth': 10,
          'logicalHeight': 10,
          'pixelRatio': 1,
          'errors': <String>[],
        },
        'capture_sequence' => {
          'fps': 15,
          'frames': [
            for (var i = 0; i < frames.length; i++)
              {
                'elapsedMs': i * 66,
                'pngBase64': frames[i],
                'width': 4,
                'height': 3,
              },
          ],
          'events': [
            {'type': 'hover', 'atMs': 40},
          ],
          'logicalWidth': 10,
          'logicalHeight': 10,
          'pixelRatio': 1,
          'errors': <String>[],
        },
        _ => <String, Object?>{},
      };
      socket.add(jsonEncode({'id': id, 'result': result}));
    });
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final list = await server.callTool(
      CallToolRequest(name: 'list_use_cases', arguments: const {}),
    );
    expect(list.isError, isNot(isTrue));
    expect(
      (list.content.single as TextContent).text,
      contains('buttons/primary'),
    );

    final snapshot = await server.callTool(
      CallToolRequest(name: 'snapshot', arguments: const {}),
    );
    expect(snapshot.isError, isNot(isTrue));
    expect(snapshot.content, hasLength(2));
    expect(snapshot.content[1].isImage, isTrue);
    expect((snapshot.content[1] as ImageContent).data, frames.first);

    final animation = await server.callTool(
      CallToolRequest(name: 'capture_animation', arguments: const {}),
    );
    expect(animation.isError, isNot(isTrue), reason: _textOf(animation));
    expect(animation.content, hasLength(2));
    expect(animation.content[1].isImage, isTrue);
    final animationMeta =
        jsonDecode((animation.content.first as TextContent).text)
            as Map<String, Object?>;
    expect(animationMeta['frameCount'], 3);
    expect(animationMeta['columns'], 2);
    expect(animationMeta['rows'], 2);
    expect(animationMeta['sheetWidth'], 32);
    expect(animationMeta['sheetHeight'], 30);
    final animationSheet = File(animationMeta['sheetPath'] as String);
    expect(animationSheet.existsSync(), isTrue);
    expect(
      image.decodePng(animationSheet.readAsBytesSync())!.width,
      32,
    );

    final sequence = await server.callTool(
      CallToolRequest(
        name: 'capture_sequence',
        arguments: const {
          'events': [
            {'type': 'hover', 'x': 4, 'y': 4, 'atMs': 40},
          ],
        },
      ),
    );
    expect(sequence.isError, isNot(isTrue), reason: _textOf(sequence));
    final sequenceMeta =
        jsonDecode((sequence.content.first as TextContent).text)
            as Map<String, Object?>;
    expect(sequenceMeta['frameCount'], 3);
    expect(sequenceMeta['events'], hasLength(1));
    expect(File(sequenceMeta['sheetPath'] as String).existsSync(), isTrue);

    await server.shutdown();
  }, timeout: const Timeout(Duration(minutes: 2)));
}

String _textOf(CallToolResult result) {
  return result.content
      .where((content) => content.isText)
      .map((content) => (content as TextContent).text)
      .join('\n');
}

String _framePng(int red, int green, int blue) {
  final frame = image.Image(width: 4, height: 3, numChannels: 4);
  image.fill(
    frame,
    color: image.ColorRgba8(red, green, blue, 0xff),
  );
  return base64Encode(image.encodePng(frame));
}

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}
