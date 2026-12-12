/// @file app_controller.dart
/// @brief App-wide state hub: transports, persistence, live data and the retry queue.
/// @details Screens listen to this [ChangeNotifier] and call its verbs
///          (`sendChat`, `sendPli`, `dropPin`, `connect`). Everything that comes
///          in from any transport is funnelled through [_onInbound], written to
///          SQLite first, then shown, so a crash right after receipt can't lose it.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../models/models.dart';
import '../transport/ble_transport.dart';
import '../transport/lan_transport.dart';
import '../transport/radio_codec.dart';
import '../transport/radio_transport.dart';
import '../transport/serial_transport.dart';
import 'database_service.dart';
import 'relay_api.dart';
import 'settings_service.dart';

/// @brief Central controller for the running app.
class AppController extends ChangeNotifier {
  /// @param settings Loaded settings store.
  /// @param db Open database.
  AppController(this.settings, this.db) {
    relay = RelayApiClient(host: settings.relayHost, port: settings.relayPort);
    lan = LanTransport(relay);
    ble = BleTransport();
    serial = SerialTransport();
    for (final t in transports) {
      (t as TransportBase).stateStream.listen((_) => notifyListeners());
      (t).inbound.listen(_onInbound);
    }
    relay.events.listen((e) {
      if (e.type == 'status') {
        relayStatus = RelayApiClient.parseStatus(e.data);
        notifyListeners();
      }
    });
    settings.addListener(notifyListeners);
  }

  /// Persistent settings.
  final SettingsService settings;

  /// Local database.
  final DatabaseService db;

  /// Relay client (shared with the LAN transport).
  late final RelayApiClient relay;

  /// OrdnanceBox LAN transport.
  late final LanTransport lan;

  /// Direct BLE transport.
  late final BleTransport ble;

  /// Direct USB-Serial transport.
  late final SerialTransport serial;

  /// All transports in display order.
  List<RadioTransport> get transports => [lan, ble, serial];

  /// Latest relay status, if any.
  RelayStatus? relayStatus;

  /// Chat history, newest first.
  List<ChatMessage> messages = [];

  /// Heard nodes.
  List<NodePosition> nodes = [];

  /// Dropped pins.
  List<TacticalPin> pins = [];

  /// Operator's own latest GPS fix.
  Position? fix;

  /// Outbound items waiting for a link.
  int pendingCount = 0;

  /// Last human-readable action result.
  String lastResult = 'Ready';

  Timer? _retryTimer;

  /// @brief The connected transport, preferring LAN, or null.
  RadioTransport? get active {
    for (final t in transports) {
      if (t.state == LinkState.connected) return t;
    }
    return null;
  }

  /// @brief Load history from SQLite and start background work.
  Future<void> init() async {
    messages = await db.messages();
    nodes = await db.nodes();
    pins = await db.pins();
    pendingCount = (await db.pendingOutbound()).length;
    notifyListeners();
    _retryTimer = Timer.periodic(const Duration(seconds: 10), (_) => flushQueue());
    unawaited(autoConnect());
    unawaited(refreshFix());
  }

  /// @brief Connect per the saved [TransportMode].
  /// @details Auto tries the relay first (cheapest, richest data) and gives it a
  ///          few seconds before falling back to the last-used personal radio.
  Future<void> autoConnect() async {
    relay
      ..host = settings.relayHost
      ..port = settings.relayPort;
    final mode = settings.transportMode;
    final lanDev = RadioDevice(
        kind: TransportKind.lan, id: '${settings.relayHost}:${settings.relayPort}', name: 'OrdnanceBox');
    if (mode == TransportMode.lan || mode == TransportMode.auto) {
      await lan.connect(lanDev);
      if (mode == TransportMode.lan) return;
      await Future<void>.delayed(const Duration(seconds: 6));
      if (lan.relay.link != RelayLink.down) return;
    }
    final id = settings.lastRadioId;
    final kind = settings.lastRadioKind;
    if (id.isEmpty) return;
    if ((mode == TransportMode.ble || mode == TransportMode.auto) && kind == 'ble') {
      await _tryConnect(ble, RadioDevice(kind: TransportKind.ble, id: id, name: id));
    } else if ((mode == TransportMode.serial || mode == TransportMode.auto) && kind == 'serial') {
      await _tryConnect(serial, RadioDevice(kind: TransportKind.serial, id: id, name: id));
    }
  }

  Future<void> _tryConnect(RadioTransport t, RadioDevice d, {RadioFirmware? firmware}) async {
    try {
      await t.connect(d, firmware: firmware);
      if (t.kind != TransportKind.lan) {
        await settings.rememberRadio(t.kind == TransportKind.ble ? 'ble' : 'serial', d.id);
      }
    } catch (e) {
      lastResult = 'Connect failed: $e';
    }
    notifyListeners();
  }

  /// @brief User-initiated connect from the connection manager.
  /// @param t Transport to use.
  /// @param d Device to open.
  /// @param firmware Optional firmware override.
  Future<void> connect(RadioTransport t, RadioDevice d, {RadioFirmware? firmware}) =>
      _tryConnect(t, d, firmware: firmware);

  /// @brief Disconnect one transport.
  Future<void> disconnect(RadioTransport t) async {
    await t.disconnect();
    notifyListeners();
  }

  /// @brief Re-read relay host/port from settings and reconnect the LAN link.
  Future<void> applyRelaySettings() async {
    if (lan.state != LinkState.disconnected) {
      await lan.disconnect();
    }
    await autoConnect();
  }

  // ---------------------------------------------------------------- inbound

  Future<void> _onInbound(RadioInbound i) async {
    var changed = false;
    final c = i.chat;
    if (c != null) {
      final pin = parsePinText(c.text, c.sender);
      if (pin != null) {
        await db.insertPin(pin);
        pins = await db.pins();
      }
      if (await db.insertMessage(c)) {
        messages = [c, ...messages];
        if (messages.length > 300) messages = messages.sublist(0, 300);
      }
      changed = true;
    }
    final p = i.position;
    if (p != null) {
      await db.upsertNode(p);
      nodes = [p, ...nodes.where((n) => n.nodeId != p.nodeId)];
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// @brief Parse a `PIN:LABEL lat,lon[,alt]` chat line into a pin.
  /// @param text Message text.
  /// @param author Sender callsign.
  /// @return Pin, or null if [text] isn't a pin message.
  static TacticalPin? parsePinText(String text, String author) {
    final m = RegExp(r'^PIN:(\S+)\s+(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)(?:,(-?\d+(?:\.\d+)?))?')
        .firstMatch(text.trim());
    if (m == null) return null;
    final lat = double.parse(m.group(2)!), lon = double.parse(m.group(3)!);
    if (lat.abs() > 90 || lon.abs() > 180) return null;
    return TacticalPin(
        label: m.group(1)!,
        lat: lat,
        lon: lon,
        alt: double.tryParse(m.group(4) ?? '') ?? 0,
        author: author,
        ts: DateTime.now().toUtc().toIso8601String());
  }

  // --------------------------------------------------------------- outbound

  /// @brief Send a chat line over the active link, or queue it.
  /// @param text Message body.
  Future<void> sendChat(String text) async {
    final body = text.trim();
    if (body.isEmpty) return;
    final sender = settings.callsign;
    final t = active;
    if (t != null && await t.sendText(body, sender: sender)) {
      // Relay echoes our message back with an id; radio links don't echo, so log locally.
      if (t.kind != TransportKind.lan) {
        final net = t.device?.firmware == RadioFirmware.meshcore ? MeshNet.mc : MeshNet.mt;
        await _onInbound(RadioInbound(
            chat: ChatMessage(
                ts: DateTime.now().toUtc().toIso8601String(), net: net.tag, sender: sender, text: body)));
      }
      return;
    }
    await db.enqueue('chat', jsonEncode({'text': body, 'sender': sender}));
    pendingCount = (await db.pendingOutbound()).length;
    lastResult = 'No link: message queued ($pendingCount pending)';
    notifyListeners();
  }

  /// @brief Refresh the operator's own GPS fix.
  /// @return The fix, or null (error text goes to [lastResult]).
  Future<Position?> refreshFix() async {
    try {
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
        throw Exception('Location permission denied');
      }
      fix = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high));
      notifyListeners();
      return fix;
    } catch (e) {
      lastResult = 'GPS: $e';
      notifyListeners();
      return null;
    }
  }

  /// @brief Broadcast the operator's own PLI.
  Future<void> sendPli() async {
    final pos = await refreshFix();
    if (pos == null) return;
    final body = {
      'callsign': settings.callsign,
      'lat': pos.latitude,
      'lon': pos.longitude,
      'alt': pos.altitude,
      'cot_type': settings.cotType,
      'type': 'PLI',
    };
    final t = active;
    final ok = t != null &&
        await t.sendPosition(
            callsign: settings.callsign,
            lat: pos.latitude,
            lon: pos.longitude,
            alt: pos.altitude,
            cotType: settings.cotType);
    if (ok) {
      lastResult = 'PLI sent via ${t.kind.label}';
    } else {
      await db.enqueue('beacon', jsonEncode(body));
      pendingCount = (await db.pendingOutbound()).length;
      lastResult = 'No link: PLI queued';
    }
    notifyListeners();
  }

  /// @brief Drop a tactical pin at the current fix and share it.
  /// @param label Pin label (spaces are replaced so the `PIN:` text stays parseable).
  Future<void> dropPin(String label) async {
    final pos = await refreshFix();
    if (pos == null) return;
    final clean = label.trim().replaceAll(RegExp(r'\s+'), '_');
    final pin = TacticalPin(
        label: clean.isEmpty ? 'PIN' : clean,
        lat: pos.latitude,
        lon: pos.longitude,
        alt: pos.altitude,
        author: settings.callsign,
        ts: DateTime.now().toUtc().toIso8601String());
    await db.insertPin(pin);
    pins = await db.pins();
    final t = active;
    var shared = false;
    if (t != null) {
      shared = t.kind == TransportKind.lan
          ? await _relayBeacon('PIN', pin.label, pin.lat, pin.lon, pin.alt)
          : await t.sendText('PIN:${pin.label} ${pin.lat.toStringAsFixed(6)},${pin.lon.toStringAsFixed(6)},${pin.alt.round()}',
              sender: settings.callsign);
    }
    if (!shared) {
      await db.enqueue(
          'beacon',
          jsonEncode({
            'type': 'PIN',
            'callsign': pin.label,
            'lat': pin.lat,
            'lon': pin.lon,
            'alt': pin.alt,
          }));
      pendingCount = (await db.pendingOutbound()).length;
    }
    lastResult = shared ? 'PIN ${pin.label} shared' : 'PIN ${pin.label} saved (queued to share)';
    notifyListeners();
  }

  Future<bool> _relayBeacon(String type, String cs, double lat, double lon, double alt) async {
    try {
      await relay.sendBeacon(type: type, callsign: cs, lat: lat, lon: lon, alt: alt);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// @brief Remove a pin locally.
  Future<void> deletePin(int id) async {
    await db.deletePin(id);
    pins = await db.pins();
    notifyListeners();
  }

  /// @brief Retry queued sends, oldest first, stopping at the first failure.
  /// @details Stopping early preserves ordering and avoids hammering a dead link.
  Future<void> flushQueue() async {
    final t = active;
    if (t == null) return;
    for (final item in await db.pendingOutbound()) {
      final m = jsonDecode(item.payload) as Map<String, dynamic>;
      var ok = false;
      if (item.kind == 'chat') {
        ok = await t.sendText(m['text'] as String, sender: (m['sender'] ?? settings.callsign) as String);
      } else if (m['type'] == 'PIN') {
        ok = t.kind == TransportKind.lan
            ? await _relayBeacon('PIN', m['callsign'] as String, (m['lat'] as num).toDouble(),
                (m['lon'] as num).toDouble(), (m['alt'] as num).toDouble())
            : await t.sendText(
                'PIN:${m['callsign']} ${m['lat']},${m['lon']},${(m['alt'] as num).round()}',
                sender: settings.callsign);
      } else {
        ok = await t.sendPosition(
            callsign: m['callsign'] as String,
            lat: (m['lat'] as num).toDouble(),
            lon: (m['lon'] as num).toDouble(),
            alt: (m['alt'] as num).toDouble(),
            cotType: m['cot_type'] as String?);
      }
      if (!ok) {
        await db.bumpAttempts(item.id);
        break;
      }
      await db.removeOutbound(item.id);
    }
    pendingCount = (await db.pendingOutbound()).length;
    notifyListeners();
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    relay.dispose();
    super.dispose();
  }
}
