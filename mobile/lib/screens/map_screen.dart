/// @file map_screen.dart
/// @brief Offline tactical map: own fix, heard [MT]/[MC] nodes and dropped pins.
/// @details Tiles come from a local `.mbtiles` archive (path in Settings) or a
///          labelled fallback grid. Tapping any marker opens a sheet with
///          callsign, coordinates, altitude and timestamp. The big Send PLI /
///          Drop PIN buttons float over the map so they stay reachable with
///          gloves on.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../services/app_controller.dart';
import '../services/tile_providers.dart';

/// @brief Map tab.
class MapScreen extends StatefulWidget {
  /// @param app Shared controller.
  const MapScreen({super.key, required this.app});

  /// Shared controller.
  final AppController app;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  final _map = MapController();
  MbtilesReader? _reader;
  String _loadedPath = '';
  String? _tileError;

  @override
  void dispose() {
    _reader?.close();
    super.dispose();
  }

  /// @brief (Re)open the configured archive when the setting changes.
  Future<void> _syncTiles() async {
    final path = widget.app.settings.mbtilesPath;
    if (path == _loadedPath) return;
    _loadedPath = path;
    await _reader?.close();
    _reader = null;
    _tileError = null;
    if (path.isNotEmpty) {
      try {
        _reader = await MbtilesReader.open(path);
      } catch (e) {
        _tileError = e.toString();
      }
    }
    if (mounted) setState(() {});
  }

  void _inspect(String title, double lat, double lon, double alt, String ts, {String? extra}) {
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: 8),
          Text('Lat/Lon: ${lat.toStringAsFixed(6)}, ${lon.toStringAsFixed(6)}'),
          Text('Altitude: ${alt.toStringAsFixed(0)} m'),
          Text('Time: $ts'),
          if (extra != null) Text(extra),
        ]),
      ),
    );
  }

  Future<void> _dropPin() async {
    final ctrl = TextEditingController(text: 'RALLY1');
    final label = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Drop tactical pin'),
        content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(labelText: 'Label')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, ctrl.text), child: const Text('Drop')),
        ],
      ),
    );
    ctrl.dispose();
    if (label != null) await widget.app.dropPin(label);
  }

  @override
  Widget build(BuildContext context) {
    _syncTiles();
    final app = widget.app;
    final scheme = Theme.of(context).colorScheme;
    final fix = app.fix;
    final center = fix != null
        ? LatLng(fix.latitude, fix.longitude)
        : app.nodes.isNotEmpty
            ? LatLng(app.nodes.first.lat, app.nodes.first.lon)
            : const LatLng(39.0, -98.0);
    final provider = _reader != null
        ? MbtilesTileProvider(_reader!)
        : GridTileProvider(line: scheme.primary.withValues(alpha: 0.6));

    final markers = <Marker>[
      for (final n in app.nodes)
        Marker(
          point: LatLng(n.lat, n.lon),
          width: 64,
          height: 52,
          child: GestureDetector(
            onTap: () => _inspect('[${n.net}] ${n.callsign}', n.lat, n.lon, n.alt, n.ts,
                extra: n.battery >= 0 ? 'Battery: ${n.battery}%' : null),
            child: Column(children: [
              Icon(Icons.navigation, color: n.net == 'MC' ? Colors.orangeAccent : Colors.greenAccent, size: 28),
              Text('[${n.net}]${n.callsign}',
                  overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, backgroundColor: Colors.black54)),
            ]),
          ),
        ),
      for (final p in app.pins)
        Marker(
          point: LatLng(p.lat, p.lon),
          width: 64,
          height: 52,
          child: GestureDetector(
            onTap: () => _inspect('PIN: ${p.label}', p.lat, p.lon, p.alt, p.ts, extra: 'Dropped by ${p.author}'),
            onLongPress: () => app.deletePin(p.id),
            child: Column(children: [
              const Icon(Icons.push_pin, color: Colors.redAccent, size: 28),
              Text(p.label, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 10, backgroundColor: Colors.black54)),
            ]),
          ),
        ),
      if (fix != null)
        Marker(
          point: LatLng(fix.latitude, fix.longitude),
          width: 48,
          height: 48,
          child: GestureDetector(
            onTap: () => _inspect('ME: ${app.settings.callsign}', fix.latitude, fix.longitude, fix.altitude,
                fix.timestamp.toUtc().toIso8601String()),
            child: const Icon(Icons.my_location, color: Colors.lightBlueAccent, size: 36),
          ),
        ),
    ];

    return Stack(children: [
      FlutterMap(
        mapController: _map,
        options: MapOptions(initialCenter: center, initialZoom: 14, maxZoom: 19),
        children: [
          TileLayer(
            tileProvider: provider,
            urlTemplate: 'offline/{z}/{x}/{y}',
            maxNativeZoom: _reader?.maxZoom ?? 19,
            minNativeZoom: _reader?.minZoom ?? 0,
          ),
          MarkerLayer(markers: markers),
        ],
      ),
      Positioned(
        top: 8,
        left: 8,
        right: 8,
        child: Card(
          color: scheme.surface.withValues(alpha: 0.85),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Text(_tileError ??
                (_reader != null ? 'Offline tiles: ${_loadedPath.split(RegExp(r'[\\/]')).last}' : 'No .mbtiles loaded: fallback grid (set a file in Settings)')),
          ),
        ),
      ),
      Positioned(
        right: 12,
        top: 72,
        child: FloatingActionButton.small(
          heroTag: 'locate',
          onPressed: () async {
            final p = await app.refreshFix();
            if (p != null) _map.move(LatLng(p.latitude, p.longitude), _map.camera.zoom);
          },
          child: const Icon(Icons.gps_fixed),
        ),
      ),
      Positioned(
        left: 12,
        right: 12,
        bottom: 12,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (app.lastResult.isNotEmpty)
            Card(color: scheme.surface.withValues(alpha: 0.85), child: Padding(padding: const EdgeInsets.all(6), child: Text(app.lastResult))),
          Row(children: [
            Expanded(
              child: SizedBox(
                height: 68,
                child: FilledButton.icon(
                  onPressed: app.sendPli,
                  icon: const Icon(Icons.my_location, size: 28),
                  label: const Text('Send PLI', style: TextStyle(fontSize: 20)),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: SizedBox(
                height: 68,
                child: FilledButton.tonalIcon(
                  onPressed: _dropPin,
                  icon: const Icon(Icons.push_pin, size: 28),
                  label: const Text('Drop PIN', style: TextStyle(fontSize: 20)),
                ),
              ),
            ),
          ]),
        ]),
      ),
    ]);
  }
}
