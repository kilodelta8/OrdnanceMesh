/// @file telemetry_screen.dart
/// @brief OrdnanceBox relay health dashboard (CPU temp, throttle, WAN, bridges, radios).
/// @details Fed by relay WebSocket `status` events (or HTTP polling fallback)
///          through [AppController.relayStatus]; no timers of its own.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:material_ui/material_ui.dart';

import '../services/app_controller.dart';
import '../services/relay_api.dart';

/// @brief Relay tab.
class TelemetryScreen extends StatelessWidget {
  /// @param app Shared controller.
  const TelemetryScreen({super.key, required this.app});

  /// Shared controller.
  final AppController app;

  Widget _tile(String label, String value, bool ok) => Card(
        child: ListTile(
          leading: Icon(ok ? Icons.check_circle : Icons.error, color: ok ? Colors.greenAccent : Colors.redAccent),
          title: Text(label),
          trailing: Text(value, style: const TextStyle(fontWeight: FontWeight.bold)),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final s = app.relayStatus;
    if (s == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.wifi_off, size: 48),
            const SizedBox(height: 12),
            Text('No relay telemetry yet.\nLink: ${app.relay.link.name} (${app.relay.baseUrl})', textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(onPressed: app.applyRelaySettings, child: const Text('Reconnect')),
          ]),
        ),
      );
    }
    return ListView(padding: const EdgeInsets.all(12), children: [
      _tile('Stream', app.relay.link == RelayLink.websocket ? 'WEBSOCKET' : 'HTTP POLL', app.relay.link == RelayLink.websocket),
      _tile('RPi 5 CPU Temp', '${s.cpuTempC} °C', s.cpuTempC > 0 && s.cpuTempC < 75),
      _tile('Throttle / Voltage', s.throttledHex, s.throttledHex == '0x0'),
      _tile('Starlink Mini WAN', s.wanState, s.wanState == 'ONLINE'),
      _tile('Dual-Mesh Bridge (AMMB)', s.bridgeActive ? 'ACTIVE' : 'DOWN', s.bridgeActive),
      _tile('MeshCore-to-CoT Bridge', s.cotBridgeActive ? 'ACTIVE' : 'DOWN', s.cotBridgeActive),
      _tile('Meshtastic USB Radio', s.meshtasticUsb ? 'LINKED' : 'MISSING', s.meshtasticUsb),
      _tile('MeshCore USB Radio', s.meshcoreUsb ? 'LINKED' : 'MISSING', s.meshcoreUsb),
    ]);
  }
}
