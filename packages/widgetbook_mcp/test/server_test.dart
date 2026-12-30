import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/client.dart';
import 'package:dart_mcp/stdio.dart';
import 'package:test/test.dart';

const _pngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';

void main() {
  test('bridges MCP tools to the app and stitches sequence panes', () async {
    final temp = await Directory.systemTemp.createTemp('widgetbook_mcp_test_');
    addTearDown(() => temp.delete(recursive: true));

    final fixture = File('${temp.path}${Platform.pathSeparator}fixture.png');
    await fixture.writeAsBytes(base64Decode(_pngBase64), flush: true);

    final ffmpegPath = await _createFakeFfmpeg(temp, fixture);
    final port = await _freePort();

    final process = await Process.start(
      Platform.isWindows ? 'dart.exe' : 'dart',
      [
        'run',
        'bin/widgetbook_mcp.dart',
        '--port',
        '$port',
        '--ffmpeg',
        ffmpegPath,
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

    // Without an app, tools fail with an actionable error.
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
          'pngBase64': _pngBase64,
          'width': 1,
          'height': 1,
          'logicalWidth': 10,
          'logicalHeight': 10,
          'pixelRatio': 1,
          'path': 'buttons/primary',
          'errors': <String>[],
        },
        'capture_animation' => {
          'fps': 30,
          'frames': [
            for (var i = 0; i < 4; i++)
              {
                'elapsedMs': i * 33,
                'pngBase64': _pngBase64,
                'width': 1,
                'height': 1,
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
            for (var i = 0; i < 3; i++)
              {
                'elapsedMs': i * 66,
                'pngBase64': _pngBase64,
                'width': 1,
                'height': 1,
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
    expect((snapshot.content[1] as ImageContent).data, _pngBase64);

    final animation = await server.callTool(
      CallToolRequest(name: 'capture_animation', arguments: const {}),
    );
    expect(animation.isError, isNot(isTrue), reason: _textOf(animation));
    expect(animation.content, hasLength(2));
    expect(animation.content[1].isImage, isTrue);
    final animationMeta =
        jsonDecode((animation.content.first as TextContent).text)
            as Map<String, Object?>;
    expect(animationMeta['frameCount'], 4);
    expect(animationMeta['columns'], 2);
    expect(animationMeta['rows'], 2);
    expect(File(animationMeta['sheetPath'] as String).existsSync(), isTrue);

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

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<String> _createFakeFfmpeg(Directory temp, File fixture) async {
  if (Platform.isWindows) {
    final script = File('${temp.path}${Platform.pathSeparator}fake_ffmpeg.bat');
    final fixturePath = fixture.path.replaceAll('\\', '\\\\');
    await script.writeAsString(
      '@echo off\r\n'
      'if "%1"=="-version" exit /b 0\r\n'
      'set "last="\r\n'
      'for %%a in (%*) do set "last=%%~a"\r\n'
      'copy /Y "$fixturePath" "%last%" >nul\r\n',
      flush: true,
    );
    return script.path;
  }
  final script = File('${temp.path}${Platform.pathSeparator}fake_ffmpeg');
  await script.writeAsString(
    '#!/bin/sh\n'
    'if [ "\$1" = "-version" ]; then exit 0; fi\n'
    'for arg in "\$@"; do last="\$arg"; done\n'
    'cp "${fixture.path}" "\$last"\n',
    flush: true,
  );
  await Process.run('chmod', ['+x', script.path]);
  return script.path;
}
