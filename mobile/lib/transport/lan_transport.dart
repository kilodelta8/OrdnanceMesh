/// @file lan_transport.dart
/// @brief OrdnanceBox LAN/Wi-Fi transport (`10.88.0.1:8081` / `10.88.1.1:8081`).
/// @details A thin adapter that lets the relay look like any other radio. The
///          real work (WebSocket stream, HTTP fallback, backoff) lives in
///          [RelayApiClient].
/// @note Android quirk: when joined to the relay's Wi-Fi AP, Android sees "no
///       internet" and may silently route traffic over cellular. Users should
///       accept the "stay connected" prompt; we also whitelist cleartext HTTP
///       in the manifest because the relay has no TLS on the control port.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:async';

import '../models/models.dart';
import '../services/relay_api.dart';
import 'radio_codec.dart';
import 'radio_transport.dart';

/// @brief Relay-backed transport.
class LanTransport extends TransportBase {
  /// @param relay Shared relay client (also used for status screens).
  LanTransport(this.relay);

  /// Underlying relay client.
  final RelayApiClient relay;

  StreamSubscription<RelayEvent>? _evSub;
  StreamSubscription<RelayLink>? _linkSub;

  @override
  TransportKind get kind => TransportKind.lan;

  @override
  String? get unsupportedReason => null;

  /// @brief "Scan" just offers the two documented relay addresses.
  /// @return Wi-Fi and wired presets.
  @override
  Future<List<RadioDevice>> scan() async => const [
        RadioDevice(kind: TransportKind.lan, id: '10.88.0.1:8081', name: 'OrdnanceBox (Wi-Fi)', detail: '10.88.0.1'),
        RadioDevice(kind: TransportKind.lan, id: '10.88.1.1:8081', name: 'OrdnanceBox (Wired)', detail: '10.88.1.1'),
      ];

  @override
  Future<void> connect(RadioDevice d, {RadioFirmware? firmware}) async {
    final parts = d.id.split(':');
    relay.host = parts.first;
    relay.port = parts.length > 1 ? int.tryParse(parts[1]) ?? 8081 : 8081;
    setDevice(d);
    setState(LinkState.connecting, 'Reaching ${d.id}…');
    await _evSub?.cancel();
    await _linkSub?.cancel();
    _evSub = relay.events.listen(_onEvent);
    _linkSub = relay.linkChanges.listen(_onLink);
    relay.start();
  }

  void _onLink(RelayLink l) {
    switch (l) {
      case RelayLink.websocket:
        setState(LinkState.connected, 'WebSocket live');
      case RelayLink.http:
        setState(LinkState.connected, 'HTTP polling fallback');
      case RelayLink.down:
        setState(device == null ? LinkState.disconnected : LinkState.connecting, 'Relay unreachable, retrying…');
    }
  }

  void _onEvent(RelayEvent e) {
    if (e.type == 'chat') {
      emit([RadioInbound(chat: ChatMessage.fromRelayJson(e.data))]);
    } else if (e.type == 'beacon') {
      final lat = (e.data['lat'] as num?)?.toDouble();
      final lon = (e.data['lon'] as num?)?.toDouble();
      if (lat == null || lon == null) return;
      final cs = (e.data['callsign'] ?? 'UNKNOWN').toString();
      emit([
        RadioInbound(
            position: NodePosition(
                nodeId: 'cot-$cs',
                net: MeshNet.app.tag,
                callsign: cs,
                lat: lat,
                lon: lon,
                alt: (e.data['alt'] as num?)?.toDouble() ?? 0,
                ts: (e.data['ts'] ?? DateTime.now().toUtc().toIso8601String()).toString()))
      ]);
    }
  }

  @override
  Future<bool> sendText(String text, {required String sender}) async {
    try {
      await relay.sendMessage(sender: sender, text: text);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> sendPosition({
    required String callsign,
    required double lat,
    required double lon,
    required double alt,
    String? cotType,
  }) async {
    try {
      await relay.sendBeacon(type: 'PLI', callsign: callsign, lat: lat, lon: lon, alt: alt, cotType: cotType);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    await _evSub?.cancel();
    await _linkSub?.cancel();
    relay.stop();
    setDevice(null);
    setState(LinkState.disconnected);
  }
}
