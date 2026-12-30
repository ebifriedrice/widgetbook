import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dart_mcp/stdio.dart';
import 'package:widgetbook_mcp/src/server.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption(
      'port',
      defaultsTo: '43123',
      help: 'Loopback port for the Widgetbook integration WebSocket.',
    )
    ..addOption(
      'ffmpeg',
      defaultsTo: 'ffmpeg',
      help: 'Path to the ffmpeg executable used to stitch capture panes.',
    )
    ..addFlag('help', abbr: 'h', negatable: false);

  final ArgResults results;
  try {
    results = parser.parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    stderr.writeln(parser.usage);
    exitCode = 64;
    return;
  }

  if (results['help'] as bool) {
    stderr.writeln(parser.usage);
    return;
  }

  final port = int.tryParse(results['port'] as String);
  if (port == null || port < 1 || port > 65535) {
    stderr.writeln('Invalid --port value: ${results['port']}');
    exitCode = 64;
    return;
  }

  final server = WidgetbookMcpServer(
    stdioChannel(input: stdin, output: stdout),
    port: port,
    ffmpegPath: results['ffmpeg'] as String,
  );

  try {
    await server.started;
  } catch (error) {
    stderr.writeln(
      'Failed to start Widgetbook MCP bridge on port $port: $error',
    );
    exitCode = 1;
    await server.shutdown();
    return;
  }
  stderr.writeln(
    'Widgetbook MCP bridge listening on ws://127.0.0.1:$port',
  );
  await server.done;
}
