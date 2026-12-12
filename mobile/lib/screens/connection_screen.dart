/// @file connection_screen.dart
/// @brief Connection manager: scan, pair, switch transports, live link status.
/// @details One card per transport (OrdnanceBox LAN, BLE, USB-Serial). Each
///          shows state, lets you scan, and connects to the picked device.
///          Unsupported transports (USB-Serial on iOS) stay visible with the
///          reason, so nobody wastes time hunting for a missing button.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:material_ui/material_ui.dart';

import '../services/app_controller.dart';
import '../transport/radio_codec.dart';
import '../transport/radio_transport.dart';

/// @brief Link tab.
class ConnectionScreen extends StatelessWidget {
  /// @param app Shared controller.
  const ConnectionScreen({super.key, required this.app});

  /// Shared controller.
  final AppController app;

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.all(12),
        children: [for (final t in app.transports) _TransportCard(app: app, transport: t)],
      );
}

class _TransportCard extends StatefulWidget {
  const _TransportCard({required this.app, required this.transport});
  final AppController app;
  final RadioTransport transport;

  @override
  State<_TransportCard> createState() => _TransportCardState();
}

class _TransportCardState extends State<_TransportCard> {
  List<RadioDevice> _found = [];
  RadioFirmware _fw = RadioFirmware.meshtastic;
  bool _busy = false;

  Color _stateColor(LinkState s) => switch (s) {
        LinkState.connected => Colors.greenAccent,
        LinkState.connecting || LinkState.scanning => Colors.amberAccent,
        LinkState.error => Colors.redAccent,
        LinkState.disconnected => Colors.grey,
      };

  Future<void> _scan() async {
    setState(() => _busy = true);
    final r = await widget.transport.scan();
    if (mounted) {
      setState(() {
        _found = r;
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.transport;
    final reason = t.unsupportedReason;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.circle, size: 14, color: reason != null ? Colors.grey : _stateColor(t.state)),
            const SizedBox(width: 8),
            Text(t.kind.label, style: Theme.of(context).textTheme.titleMedium),
            const Spacer(),
            Text(reason != null ? 'UNAVAILABLE' : t.state.name.toUpperCase()),
          ]),
          if (reason != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(reason)),
          if (reason == null) ...[
            if (t.detail.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(t.detail)),
            if (t.device != null) Text('Linked: ${t.device!.name}'),
            const SizedBox(height: 8),
            Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              FilledButton.icon(
                onPressed: _busy ? null : _scan,
                icon: const Icon(Icons.search),
                label: Text(_busy ? 'Scanning…' : 'Scan'),
              ),
              if (t.state == LinkState.connected)
                OutlinedButton(onPressed: () => widget.app.disconnect(t), child: const Text('Disconnect')),
              if (t.kind == TransportKind.serial)
                DropdownButton<RadioFirmware>(
                  value: _fw,
                  items: const [
                    DropdownMenuItem(value: RadioFirmware.meshtastic, child: Text('Meshtastic')),
                    DropdownMenuItem(value: RadioFirmware.meshcore, child: Text('MeshCore')),
                  ],
                  onChanged: (v) => setState(() => _fw = v ?? _fw),
                ),
            ]),
            for (final d in _found)
              ListTile(
                dense: true,
                title: Text(d.name),
                subtitle: Text(d.detail),
                trailing: const Icon(Icons.link),
                onTap: () => widget.app.connect(t, d, firmware: t.kind == TransportKind.serial ? _fw : d.firmware),
              ),
          ],
        ]),
      ),
    );
  }
}
