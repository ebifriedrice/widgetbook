# widgetbook_mcp

MCP server and live-app integration that let agents drive a running Widgetbook the way a designer would: browse the catalog, change addons and knobs, take snapshots, capture animation and interaction sequences, and inject pointer events.

The MCP runs on top of the real Widgetbook process. Frames come from the live app, not a headless test renderer.

## Setup

Add `widgetbook_mcp` as a dev dependency and register the integration:

```dart
import 'package:widgetbook/widgetbook.dart';
import 'package:widgetbook_mcp/widgetbook_mcp.dart';

Widgetbook.material(
  integrations: [
    WidgetbookMcpIntegration(), // defaults to ws://127.0.0.1:43123
  ],
  directories: directories,
  addons: addons,
)
```

Sequence captures are stitched into a single contact-sheet pane with [ffmpeg](https://ffmpeg.org/), so `ffmpeg` must be on `PATH` (or pass `--ffmpeg <path>` to the server).

Run the MCP server from the Widgetbook project:

```sh
dart run widgetbook_mcp
```

Options:

- `--port <port>` — loopback port for the integration connection (default `43123`).
- `--ffmpeg <path>` — ffmpeg executable used to stitch capture panes.

Configure your agent/client to run `dart run widgetbook_mcp` with the project directory as the working directory. The integration reconnects automatically whenever the app restarts or the server is started after the app.

The server only listens on `127.0.0.1`. Launching, hot reloading, widget-tree inspection, DevTools, errors, and performance remain the job of the Dart/Flutter MCP tools.

## Tools

| Tool | Description |
| --- | --- |
| `list_use_cases` | Every use case path in the running catalog |
| `open_use_case` | Select a use case and return its controls |
| `get_controls` | Addons and knobs with current values, types, defaults, ranges/options |
| `set_control` | Set an addon/knob field (`group`, `name`, `value`) |
| `clear_controls` | Clear addon/knob query parameters |
| `reset_scenario` | Reset the active use case widget state |
| `snapshot` | Single PNG of the preview (default) or whole app (`scope: "app"`) |
| `capture_animation` | Live frame series over a duration, returned as an ffmpeg-stitched contact-sheet pane |
| `capture_sequence` | Inject scheduled events (hover/click/drag/scroll/...) during a live frame capture, returned as an ffmpeg-stitched pane |
| `send_event` | Inject a pointer event (`hover`, `click`, `tap`, `press`, `release`, `drag`, `scroll`) |

Coordinates are logical pixels relative to the preview surface by default, or relative to the whole Widgetbook window with `scope: "app"`.

### Interaction capture

`capture_sequence` records a real-time filmstrip while injecting events at `atMs` offsets. For example, to see a hover transition:

```json
{
  "durationMs": 1500,
  "fps": 15,
  "events": [
    {"type": "hover", "x": 120, "y": 80, "atMs": 150}
  ]
}
```

The result is metadata plus a single PNG contact-sheet pane containing all sampled frames in order, also saved to a temp path reported in the metadata. Frames are sampled from actual painted frames in the running app, so timestamps are real elapsed time; `capture_sequence` and `capture_animation` are not deterministic.
