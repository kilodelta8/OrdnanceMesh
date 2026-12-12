/// @file settings_screen.dart
/// @brief Persistent operator settings plus Field Portal launchers.
/// @details Every field writes straight to [SettingsService], so there is no
///          "save" button to forget in the field. Relay changes only trigger a
///          reconnect when the operator taps Apply, to avoid dropping a good
///          link mid-typing.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_controller.dart';
import '../services/settings_service.dart';

/// @brief Settings tab.
class SettingsScreen extends StatefulWidget {
  /// @param app Shared controller.
  const SettingsScreen({super.key, required this.app});

  /// Shared controller.
  final AppController app;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final _callsign = TextEditingController(text: widget.app.settings.callsign);
  late final _host = TextEditingController(text: widget.app.settings.relayHost);
  late final _port = TextEditingController(text: '${widget.app.settings.relayPort}');
  late final _chips = TextEditingController(text: widget.app.settings.quickReplies.join(', '));
  late final _mbtiles = TextEditingController(text: widget.app.settings.mbtilesPath);

  static const _teams = ['White', 'Yellow', 'Orange', 'Magenta', 'Red', 'Maroon', 'Purple', 'Dark Blue', 'Blue', 'Cyan', 'Teal', 'Green', 'Dark Green', 'Brown'];
  static const _cotTypes = {
    'a-f-G-U-C': 'Friendly ground unit',
    'a-f-G-E-V': 'Friendly vehicle',
    'a-f-A': 'Friendly air',
    'a-n-G': 'Neutral ground',
  };

  @override
  void dispose() {
    for (final c in [_callsign, _host, _port, _chips, _mbtiles]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _launch(String url) async {
    final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not open $url')));
    }
  }

  Future<void> _pickMbtiles() async {
    final r = await FilePicker.pickFiles(type: FileType.any);
    final path = r.isEmpty ? null : r.first.path;
    if (path != null) {
      _mbtiles.text = path;
      await widget.app.settings.setString('mbtiles_path', path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.app.settings;
    final gap = const SizedBox(height: 12);
    return ListView(padding: const EdgeInsets.all(16), children: [
      Text('Operator', style: Theme.of(context).textTheme.titleMedium),
      gap,
      TextField(
        controller: _callsign,
        decoration: const InputDecoration(labelText: 'Callsign', border: OutlineInputBorder()),
        onChanged: (v) => s.setString('callsign', v.trim().isEmpty ? 'ALPHA1' : v.trim()),
      ),
      gap,
      DropdownButtonFormField<String>(
        initialValue: _teams.contains(s.teamColor) ? s.teamColor : 'Cyan',
        decoration: const InputDecoration(labelText: 'Team / unit colour', border: OutlineInputBorder()),
        items: [for (final t in _teams) DropdownMenuItem(value: t, child: Text(t))],
        onChanged: (v) => s.setString('team_color', v ?? 'Cyan'),
      ),
      gap,
      DropdownButtonFormField<String>(
        initialValue: _cotTypes.containsKey(s.cotType) ? s.cotType : 'a-f-G-U-C',
        decoration: const InputDecoration(labelText: 'Default CoT type', border: OutlineInputBorder()),
        items: [for (final e in _cotTypes.entries) DropdownMenuItem(value: e.key, child: Text('${e.key}  ${e.value}'))],
        onChanged: (v) => s.setString('cot_type', v ?? 'a-f-G-U-C'),
      ),
      const Divider(height: 32),
      Text('OrdnanceBox relay', style: Theme.of(context).textTheme.titleMedium),
      gap,
      Wrap(spacing: 8, children: [
        ActionChip(label: const Text('Wi-Fi (10.88.0.1)'), onPressed: () => _host.text = RelayPresets.wifi),
        ActionChip(label: const Text('Wired LAN (10.88.1.1)'), onPressed: () => _host.text = RelayPresets.wired),
      ]),
      gap,
      Row(children: [
        Expanded(
          flex: 3,
          child: TextField(controller: _host, decoration: const InputDecoration(labelText: 'Relay host / IP', border: OutlineInputBorder())),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _port,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'Port', border: OutlineInputBorder()),
          ),
        ),
      ]),
      gap,
      FilledButton.icon(
        icon: const Icon(Icons.sync),
        label: const Text('Apply & reconnect'),
        onPressed: () async {
          await s.setString('relay_host', _host.text.trim().isEmpty ? RelayPresets.wifi : _host.text.trim());
          await s.setInt('relay_port', int.tryParse(_port.text) ?? RelayPresets.port);
          await widget.app.applyRelaySettings();
        },
      ),
      gap,
      DropdownButtonFormField<TransportMode>(
        initialValue: s.transportMode,
        decoration: const InputDecoration(labelText: 'Default transport', border: OutlineInputBorder()),
        items: [for (final m in TransportMode.values) DropdownMenuItem(value: m, child: Text(m.label))],
        onChanged: (v) => s.setInt('transport_mode', (v ?? TransportMode.auto).index),
      ),
      const Divider(height: 32),
      Text('Quick replies', style: Theme.of(context).textTheme.titleMedium),
      gap,
      TextField(
        controller: _chips,
        decoration: const InputDecoration(labelText: 'Comma-separated chips', border: OutlineInputBorder()),
        onChanged: (v) => s.setQuickReplies(v.split(',')),
      ),
      TextButton(
        onPressed: () {
          _chips.text = SettingsService.defaultChips.join(', ');
          s.setQuickReplies(SettingsService.defaultChips);
        },
        child: const Text('Reset to defaults'),
      ),
      const Divider(height: 32),
      Text('Display & map', style: Theme.of(context).textTheme.titleMedium),
      SwitchListTile(
        title: const Text('Red-light night vision'),
        subtitle: const Text('Preserves dark adaptation'),
        value: s.nightVision,
        onChanged: (v) => s.setBool('night_vision', v),
      ),
      Row(children: [
        Expanded(
          child: TextField(
            controller: _mbtiles,
            decoration: const InputDecoration(labelText: 'Local .mbtiles path', border: OutlineInputBorder()),
            onChanged: (v) => s.setString('mbtiles_path', v.trim()),
          ),
        ),
        IconButton(onPressed: _pickMbtiles, icon: const Icon(Icons.folder_open)),
      ]),
      const Divider(height: 32),
      Text('Field portals', style: Theme.of(context).textTheme.titleMedium),
      Card(
        child: ListTile(
          leading: const Icon(Icons.map),
          title: const Text('OpenTAKServer'),
          subtitle: const Text('https://10.88.0.1:8443'),
          onTap: () => _launch('https://10.88.0.1:8443'),
        ),
      ),
      Card(
        child: ListTile(
          leading: const Icon(Icons.menu_book),
          title: const Text('Project NOMAD'),
          subtitle: const Text('http://10.88.0.1'),
          onTap: () => _launch('http://10.88.0.1'),
        ),
      ),
      Card(
        child: ListTile(
          leading: const Icon(Icons.headset_mic),
          title: const Text('Mumble'),
          subtitle: const Text('10.88.0.1:64738'),
          // mumble:// is the URI scheme the desktop and mobile clients register.
          onTap: () => _launch('mumble://10.88.0.1:64738'),
        ),
      ),
    ]);
  }
}
