/// @file relay_api.dart
/// @brief OrdnanceBox relay client: WebSocket live stream with HTTP fallback.
/// @details The relay (rpi5/src/ordnance.api.py) serves REST on `:8081` and a
///          WebSocket event stream on `:8082`. We prefer the socket (instant
///          chat, no polling battery drain) and reconnect with exponential
///          backoff. Only while the socket is down do we poll
///          `/api/v1/status` and `/api/v1/messages`, so an older relay that
///          lacks the WS endpoint still works.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/models.dart';

/// @brief How the client is currently talking to the relay.
enum RelayLink {
  /// Nothing reachable.
  down,

  /// Polling REST endpoints (WebSocket unavailable).
  http,

  /// Live WebSocket stream.
  websocket,
}

/// @brief One decoded event from the relay.
class RelayEvent {
  /// `chat`, `status` or `beacon`.
  final String type;

  /// Event body.
  final Map<String, dynamic> data;
  const RelayEvent(this.type, this.data);
}

/// @brief HTTP + WebSocket client for the OrdnanceBox relay.
class RelayApiClient {
  /// @param host Relay IP/hostname.
  /// @param port REST port (WebSocket is `port + 1`).
  /// @param httpClient Injectable HTTP client for tests.
  RelayApiClient({this.host = '10.88.0.1', this.port = 8081, http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  /// Relay host.
  String host;

  /// Relay REST port.
  int port;

  final http.Client _http;
  final _events = StreamController<RelayEvent>.broadcast();
  final _linkCtrl = StreamController<RelayLink>.broadcast();

  RelayLink _link = RelayLink.down;
  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _retryTimer;
  Timer? _pollTimer;
  int _attempt = 0;
  bool _running = false;
  int _lastPolledId = 0;

  /// Live relay events (chat, status, beacon).
  Stream<RelayEvent> get events => _events.stream;

  /// Link-state changes.
  Stream<RelayLink> get linkChanges => _linkCtrl.stream;

  /// Current link state.
  RelayLink get link => _link;

  /// REST base URL.
  String get baseUrl => 'http://$host:$port';

  /// WebSocket URL (companion port, one above REST).
  Uri get wsUri => Uri.parse('ws://$host:${port + 1}/api/v1/stream');

  void _setLink(RelayLink l) {
    if (l == _link) return;
    _link = l;
    _linkCtrl.add(l);
  }

  /// @brief Backoff delay for reconnect attempt [attempt] (0-based).
  /// @details 1s doubling to a 30s ceiling. The ceiling matters: field
  ///          operators walk in and out of Wi-Fi range, and anything longer
  ///          than ~30s feels broken when they come back.
  /// @param attempt Zero-based retry counter.
  /// @return Delay before the next connect try.
  static Duration backoff(int attempt) =>
      Duration(seconds: math.min(30, 1 << math.min(attempt, 5)));

  /// @brief Start streaming. Safe to call repeatedly (it restarts cleanly).
  void start() {
    stop();
    _running = true;
    _attempt = 0;
    _connectWs();
  }

  /// @brief Stop everything and drop the link.
  void stop() {
    _running = false;
    _retryTimer?.cancel();
    _pollTimer?.cancel();
    _wsSub?.cancel();
    _ws?.sink.close();
    _ws = null;
    _setLink(RelayLink.down);
  }

  /// @brief Release all resources.
  void dispose() {
    stop();
    _events.close();
    _linkCtrl.close();
    _http.close();
  }

  Future<void> _connectWs() async {
    if (!_running) return;
    try {
      final ch = WebSocketChannel.connect(wsUri);
      // `ready` throws if the upgrade is refused: that is our cue to fall back.
      await ch.ready.timeout(const Duration(seconds: 4));
      _ws = ch;
      _attempt = 0;
      _pollTimer?.cancel();
      _setLink(RelayLink.websocket);
      _wsSub = ch.stream.listen(_onWsData, onDone: _onWsLost, onError: (_) => _onWsLost());
    } catch (_) {
      _onWsLost();
    }
  }

  void _onWsData(dynamic raw) {
    try {
      final m = jsonDecode(raw as String) as Map<String, dynamic>;
      final type = (m['type'] ?? '').toString();
      final data = (m['data'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
      if (type.isNotEmpty) _events.add(RelayEvent(type, data));
    } catch (_) {
      // A garbled frame must never kill the stream; drop it and keep going.
    }
  }

  void _onWsLost() {
    _wsSub?.cancel();
    _ws = null;
    if (!_running) return;
    _startPolling();
    _retryTimer?.cancel();
    _retryTimer = Timer(backoff(_attempt++), _connectWs);
  }

  void _startPolling() {
    if (_pollTimer?.isActive ?? false) return;
    _poll();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) => _poll());
  }

  Future<void> _poll() async {
    try {
      final st = await fetchStatus();
      _setLink(_link == RelayLink.websocket ? _link : RelayLink.http);
      _events.add(RelayEvent('status', st));
      for (final m in await fetchMessages()) {
        final id = (m['id'] as num?)?.toInt() ?? 0;
        if (id > _lastPolledId) {
          _lastPolledId = id;
          _events.add(RelayEvent('chat', m));
        }
      }
    } catch (_) {
      if (_link != RelayLink.websocket) _setLink(RelayLink.down);
    }
  }

  /// @brief GET `/api/v1/status`.
  /// @return Raw status JSON.
  /// @throws Exception on non-200 or timeout.
  Future<Map<String, dynamic>> fetchStatus() async {
    final res = await _http.get(Uri.parse('$baseUrl/api/v1/status')).timeout(const Duration(seconds: 4));
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  /// @brief GET `/api/v1/messages`.
  /// @return Raw message maps, oldest first.
  /// @throws Exception on non-200 or timeout.
  Future<List<Map<String, dynamic>>> fetchMessages() async {
    final res = await _http.get(Uri.parse('$baseUrl/api/v1/messages')).timeout(const Duration(seconds: 4));
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
    final list = (jsonDecode(res.body)['messages'] as List<dynamic>? ?? []);
    return list.map((e) => (e as Map).cast<String, dynamic>()).toList();
  }

  /// @brief POST a chat message.
  /// @param sender Callsign.
  /// @param text Body (relay truncates at 240 chars).
  /// @throws Exception if the relay rejects it or is unreachable.
  Future<void> sendMessage({required String sender, required String text}) async {
    final res = await _http
        .post(Uri.parse('$baseUrl/api/v1/messages'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'sender': sender, 'text': text}))
        .timeout(const Duration(seconds: 4));
    if (res.statusCode != 200) throw Exception('Send failed (${res.statusCode})');
  }

  /// @brief POST a PLI/PIN beacon for CoT injection into OpenTAKServer.
  /// @param type `PLI` or `PIN`.
  /// @param callsign Label shown in ATAK.
  /// @param lat Latitude.
  /// @param lon Longitude.
  /// @param alt Altitude in metres.
  /// @param cotType Optional CoT type override.
  /// @return Human-readable confirmation.
  /// @throws Exception on failure.
  Future<String> sendBeacon({
    required String type,
    required String callsign,
    required double lat,
    required double lon,
    double alt = 0.0,
    String? cotType,
  }) async {
    final res = await _http
        .post(Uri.parse('$baseUrl/api/v1/beacon'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'type': type,
              'callsign': callsign,
              'lat': lat,
              'lon': lon,
              'alt': alt,
              if (cotType != null && cotType.isNotEmpty) 'cot_type': cotType,
            }))
        .timeout(const Duration(seconds: 5));
    if (res.statusCode != 200) throw Exception('Beacon failed (${res.statusCode})');
    return '$type "$callsign" injected into OpenTAKServer';
  }

  /// @brief Convenience: parse a status map into a typed [RelayStatus].
  /// @param j Status JSON.
  /// @return Typed status.
  static RelayStatus parseStatus(Map<String, dynamic> j) => RelayStatus.fromJson(j);
}
