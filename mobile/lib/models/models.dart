/// @file models.dart
/// @brief Plain-data models shared by the DB layer, transports and UI.
/// @details Everything the app persists or passes between layers lives here so
///          the SQLite schema, the relay JSON and the radio decoders all agree
///          on one vocabulary. Keep these classes dumb: no I/O, no Flutter.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

/// @brief Which mesh (or origin) a message / node came from.
/// @details The tag matches the bracket prefixes operators already see in the
///          relay logs: `[MT]` Meshtastic, `[MC]` MeshCore, `[APP]` this app.
enum MeshNet {
  /// Meshtastic radio traffic.
  mt('MT'),

  /// MeshCore radio traffic.
  mc('MC'),

  /// Typed by an operator on an app (ours or another phone via the relay).
  app('APP');

  /// @brief Wire/DB tag, always upper case.
  final String tag;
  const MeshNet(this.tag);

  /// @brief Parse a tag leniently; unknown values fall back to [MeshNet.app].
  /// @param raw Tag text such as `MT`, `[MC]` or `app`.
  /// @return Matching enum value.
  static MeshNet parse(String? raw) {
    final t = (raw ?? '').replaceAll(RegExp(r'[\[\]\s]'), '').toUpperCase();
    return MeshNet.values.firstWhere((n) => n.tag == t, orElse: () => MeshNet.app);
  }
}

/// @brief One line of mesh chat, persisted so history survives a power cut.
class ChatMessage {
  /// Local DB row id (0 before insert).
  final int id;

  /// ISO-8601 UTC timestamp.
  final String ts;

  /// Origin network tag (`MT`, `MC`, `APP`).
  final String net;

  /// Callsign / sender label.
  final String sender;

  /// Message body.
  final String text;

  /// @brief Id assigned by the relay, used to de-duplicate WebSocket+HTTP replays.
  /// @note Null for locally authored or radio-direct messages.
  final int? remoteId;

  const ChatMessage({
    this.id = 0,
    required this.ts,
    required this.net,
    required this.sender,
    required this.text,
    this.remoteId,
  });

  /// @brief Build from relay JSON (`/api/v1/messages` or a WS `chat` event).
  /// @param j Decoded JSON map.
  factory ChatMessage.fromRelayJson(Map<String, dynamic> j) => ChatMessage(
        ts: (j['ts'] ?? DateTime.now().toUtc().toIso8601String()).toString(),
        net: (j['net'] ?? 'APP').toString().toUpperCase(),
        sender: (j['sender'] ?? 'OPS').toString(),
        text: (j['text'] ?? '').toString(),
        remoteId: (j['id'] as num?)?.toInt(),
      );

  /// @brief Build from a SQLite row.
  factory ChatMessage.fromRow(Map<String, Object?> r) => ChatMessage(
        id: r['id'] as int,
        ts: r['ts'] as String,
        net: r['net'] as String,
        sender: r['sender'] as String,
        text: r['text'] as String,
        remoteId: r['remote_id'] as int?,
      );

  /// @brief Serialise for SQLite insert.
  Map<String, Object?> toRow() => {
        'ts': ts,
        'net': net,
        'sender': sender,
        'text': text,
        'remote_id': remoteId,
      };
}

/// @brief Last known position (and light telemetry) of a heard node.
class NodePosition {
  /// Stable node id (hex for Meshtastic, pubkey prefix for MeshCore, or callsign).
  final String nodeId;

  /// Origin network tag.
  final String net;

  /// Display callsign.
  final String callsign;

  /// Latitude, WGS84 degrees.
  final double lat;

  /// Longitude, WGS84 degrees.
  final double lon;

  /// Altitude in metres (HAE or MSL depending on the node; do not mix them in maths).
  final double alt;

  /// Battery percent, or -1 when unknown.
  final int battery;

  /// ISO-8601 UTC timestamp of the fix.
  final String ts;

  const NodePosition({
    required this.nodeId,
    required this.net,
    required this.callsign,
    required this.lat,
    required this.lon,
    this.alt = 0,
    this.battery = -1,
    required this.ts,
  });

  /// @brief Build from a SQLite row.
  factory NodePosition.fromRow(Map<String, Object?> r) => NodePosition(
        nodeId: r['node_id'] as String,
        net: r['net'] as String,
        callsign: r['callsign'] as String,
        lat: (r['lat'] as num).toDouble(),
        lon: (r['lon'] as num).toDouble(),
        alt: (r['alt'] as num).toDouble(),
        battery: (r['battery'] as num).toInt(),
        ts: r['ts'] as String,
      );

  /// @brief Serialise for SQLite upsert.
  Map<String, Object?> toRow() => {
        'node_id': nodeId,
        'net': net,
        'callsign': callsign,
        'lat': lat,
        'lon': lon,
        'alt': alt,
        'battery': battery,
        'ts': ts,
      };
}

/// @brief A dropped tactical pin / waypoint.
class TacticalPin {
  /// Local DB row id (0 before insert).
  final int id;

  /// Pin label, e.g. `RALLY1`.
  final String label;

  /// Latitude, WGS84 degrees.
  final double lat;

  /// Longitude, WGS84 degrees.
  final double lon;

  /// Altitude in metres.
  final double alt;

  /// Who dropped it.
  final String author;

  /// ISO-8601 UTC timestamp.
  final String ts;

  const TacticalPin({
    this.id = 0,
    required this.label,
    required this.lat,
    required this.lon,
    this.alt = 0,
    required this.author,
    required this.ts,
  });

  /// @brief Build from a SQLite row.
  factory TacticalPin.fromRow(Map<String, Object?> r) => TacticalPin(
        id: r['id'] as int,
        label: r['label'] as String,
        lat: (r['lat'] as num).toDouble(),
        lon: (r['lon'] as num).toDouble(),
        alt: (r['alt'] as num).toDouble(),
        author: r['author'] as String,
        ts: r['ts'] as String,
      );

  /// @brief Serialise for SQLite insert.
  Map<String, Object?> toRow() => {
        'label': label,
        'lat': lat,
        'lon': lon,
        'alt': alt,
        'author': author,
        'ts': ts,
      };
}

/// @brief Queue entry for something we could not send yet (no link).
/// @details `kind` is `chat` or `beacon`; `payload` is a JSON string so new
///          kinds can be added without a schema migration.
class OutboundItem {
  /// DB row id.
  final int id;

  /// `chat` or `beacon`.
  final String kind;

  /// JSON-encoded body.
  final String payload;

  /// ISO-8601 UTC creation time.
  final String createdTs;

  /// How many sends have been attempted so far.
  final int attempts;

  const OutboundItem({
    this.id = 0,
    required this.kind,
    required this.payload,
    required this.createdTs,
    this.attempts = 0,
  });

  /// @brief Build from a SQLite row.
  factory OutboundItem.fromRow(Map<String, Object?> r) => OutboundItem(
        id: r['id'] as int,
        kind: r['kind'] as String,
        payload: r['payload'] as String,
        createdTs: r['created_ts'] as String,
        attempts: r['attempts'] as int,
      );
}

/// @brief Relay health snapshot from `/api/v1/status` or a WS `status` event.
class RelayStatus {
  /// Relay clock (UTC ISO).
  final String timestampUtc;

  /// SoC temperature, -1 if unreadable.
  final double cpuTempC;

  /// `vcgencmd get_throttled` hex string.
  final String throttledHex;

  /// WAN uplink state label.
  final String wanState;

  /// Meshtastic/MeshCore bridge service state.
  final bool bridgeActive;

  /// CoT bridge service state.
  final bool cotBridgeActive;

  /// Meshtastic radio enumerated on the relay.
  final bool meshtasticUsb;

  /// MeshCore radio enumerated on the relay.
  final bool meshcoreUsb;

  const RelayStatus({
    required this.timestampUtc,
    required this.cpuTempC,
    required this.throttledHex,
    required this.wanState,
    required this.bridgeActive,
    required this.cotBridgeActive,
    required this.meshtasticUsb,
    required this.meshcoreUsb,
  });

  /// @brief Parse relay JSON; tolerant of missing keys so older relays still work.
  factory RelayStatus.fromJson(Map<String, dynamic> j) => RelayStatus(
        timestampUtc: (j['timestamp_utc'] ?? '').toString(),
        cpuTempC: (j['cpu_temp_c'] as num?)?.toDouble() ?? -1.0,
        throttledHex: (j['throttled_hex'] ?? 'unknown').toString(),
        wanState: (j['wan_state'] ?? 'UNKNOWN').toString(),
        bridgeActive: j['bridge_active'] == true,
        cotBridgeActive: j['cot_bridge_active'] == true,
        meshtasticUsb: j['meshtastic_usb'] == true,
        meshcoreUsb: j['meshcore_usb'] == true,
      );
}
