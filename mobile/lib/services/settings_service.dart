/// @file settings_service.dart
/// @brief Persistent operator settings (callsign, relay, transport, chips, theme).
/// @details Backed by `shared_preferences`, which is a plain key/value file on
///          every target we ship. Settings are tiny and read constantly, so we
///          keep them out of SQLite and expose a [ChangeNotifier] the UI can
///          listen to; flipping Night Vision re-themes the whole app live.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// @brief Which link the app should prefer when it starts or reconnects.
enum TransportMode {
  /// Try LAN first, fall back to a remembered BLE/USB radio.
  auto('Auto'),

  /// OrdnanceBox relay over Wi-Fi / wired LAN only.
  lan('OrdnanceBox LAN'),

  /// Direct Bluetooth LE to a carry node.
  ble('Direct BLE'),

  /// Direct USB-Serial to a carry node.
  serial('Direct USB-Serial');

  /// Human label for dropdowns.
  final String label;
  const TransportMode(this.label);
}

/// @brief Known OrdnanceBox relay presets.
/// @details `.0.1` is the relay's Wi-Fi AP, `.1.1` its wired LAN port; they sit
///          on different subnets on purpose so a laptop plugged into both never
///          sees overlapping routes.
class RelayPresets {
  /// Wi-Fi access point address.
  static const wifi = '10.88.0.1';

  /// Wired LAN address.
  static const wired = '10.88.1.1';

  /// Relay HTTP/WebSocket port.
  static const port = 8081;
}

/// @brief Loads, caches and persists every user-tunable setting.
class SettingsService extends ChangeNotifier {
  SettingsService._(this._prefs);

  final SharedPreferences _prefs;

  /// @brief Open the preference store.
  /// @return Ready-to-use service.
  static Future<SettingsService> load() async =>
      SettingsService._(await SharedPreferences.getInstance());

  /// Default quick-reply chips; also what "reset" restores.
  static const defaultChips = ['ROGER', 'MOVING', 'SET', 'CHECK IN'];

  /// Operator callsign used in chat, PLI and pins.
  String get callsign => _prefs.getString('callsign') ?? 'ALPHA1';

  /// Team colour name (ATAK palette).
  String get teamColor => _prefs.getString('team_color') ?? 'Cyan';

  /// Default CoT type for the operator's own PLI.
  String get cotType => _prefs.getString('cot_type') ?? 'a-f-G-U-C';

  /// Relay host (IP or name).
  String get relayHost => _prefs.getString('relay_host') ?? RelayPresets.wifi;

  /// Relay port.
  int get relayPort => _prefs.getInt('relay_port') ?? RelayPresets.port;

  /// Preferred transport mode.
  TransportMode get transportMode {
    final i = _prefs.getInt('transport_mode') ?? 0;
    return TransportMode.values[i.clamp(0, TransportMode.values.length - 1)];
  }

  /// Quick-reply chips shown in chat.
  List<String> get quickReplies =>
      _prefs.getStringList('quick_replies') ?? defaultChips;

  /// Red-light night vision toggle.
  bool get nightVision => _prefs.getBool('night_vision') ?? false;

  /// Absolute path to a local `.mbtiles` file, or empty for the fallback grid.
  String get mbtilesPath => _prefs.getString('mbtiles_path') ?? '';

  /// Remembered radio id (BLE remote id or serial port) for auto-reconnect.
  String get lastRadioId => _prefs.getString('last_radio_id') ?? '';

  /// Transport kind of the remembered radio (`ble` / `serial`).
  String get lastRadioKind => _prefs.getString('last_radio_kind') ?? '';

  /// @brief Persist a string and notify listeners.
  Future<void> setString(String key, String value) async {
    await _prefs.setString(key, value);
    notifyListeners();
  }

  /// @brief Persist an int and notify listeners.
  Future<void> setInt(String key, int value) async {
    await _prefs.setInt(key, value);
    notifyListeners();
  }

  /// @brief Persist a bool and notify listeners.
  Future<void> setBool(String key, bool value) async {
    await _prefs.setBool(key, value);
    notifyListeners();
  }

  /// @brief Persist the quick-reply chip list.
  /// @param chips New list; blanks are dropped, text is upper-cased because
  ///        gloved thumbs and sunlight favour shouty, short chips.
  Future<void> setQuickReplies(List<String> chips) async {
    final clean = chips.map((c) => c.trim().toUpperCase()).where((c) => c.isNotEmpty).toList();
    await _prefs.setStringList('quick_replies', clean.isEmpty ? defaultChips : clean);
    notifyListeners();
  }

  /// @brief Remember the last good radio so Auto mode can reconnect unattended.
  Future<void> rememberRadio(String kind, String id) async {
    await _prefs.setString('last_radio_kind', kind);
    await _prefs.setString('last_radio_id', id);
  }
}
