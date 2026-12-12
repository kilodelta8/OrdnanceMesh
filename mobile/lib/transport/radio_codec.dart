/// @file radio_codec.dart
/// @brief Firmware dialect codecs: Meshtastic protobuf and MeshCore Companion frames.
/// @details Transports move bytes; codecs turn those bytes into chat lines and
///          node positions (and back). Keeping them apart means BLE and serial
///          share one decoder per firmware.
/// @warning The Meshtastic codec covers text, position and node-info only. The
///          MeshCore Companion codec is written from the public companion
///          protocol notes and has NOT been verified against real hardware in
///          this repo's CI; treat it as best-effort until field-tested.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:convert';
import 'dart:typed_data';

import '../models/models.dart';
import 'proto_lite.dart';

/// @brief What a decoded radio frame turned into.
class RadioInbound {
  /// Chat line, if the frame carried text.
  final ChatMessage? chat;

  /// Node position, if the frame carried a fix.
  final NodePosition? position;
  const RadioInbound({this.chat, this.position});
}

/// @brief Firmware family spoken by the connected carry node.
enum RadioFirmware {
  /// Meshtastic (protobuf ToRadio/FromRadio).
  meshtastic,

  /// MeshCore Companion radio protocol.
  meshcore,
}

/// @brief Encode/decode contract for one firmware family.
abstract class RadioCodec {
  /// Network tag stamped on everything this codec decodes.
  MeshNet get net;

  /// @brief Bytes to send right after connecting (config / app-start handshake).
  List<int> handshake();

  /// @brief Decode one complete radio frame.
  /// @param frame One FromRadio / companion response frame.
  /// @return Zero or more inbound items.
  List<RadioInbound> decode(List<int> frame);

  /// @brief Encode an outbound broadcast text.
  /// @param text Message body.
  /// @return Bytes ready for the transport, or null if unsupported.
  List<int>? encodeText(String text);

  /// @brief Encode our own position broadcast.
  /// @param lat Latitude degrees.
  /// @param lon Longitude degrees.
  /// @param alt Altitude metres.
  /// @return Bytes for the transport, or null if this firmware path can't do it.
  List<int>? encodePosition(double lat, double lon, double alt);
}

/// @brief Meshtastic codec (text, position, node-info).
class MeshtasticCodec implements RadioCodec {
  /// Known node names (num -> long name) learned from NodeInfo packets.
  final Map<int, String> _names = {};

  /// Meshtastic broadcast destination.
  static const broadcast = 0xFFFFFFFF;

  /// PortNum values we care about.
  static const portText = 1, portPosition = 3;

  @override
  MeshNet get net => MeshNet.mt;

  @override
  List<int> handshake() {
    // want_config_id makes the node dump its DB + config; any non-zero nonce works.
    final w = ProtoWriter()..varintField(3, 0x4F4D);
    return w.toBytes();
  }

  String _name(int num) => _names[num] ?? '!${num.toRadixString(16).padLeft(8, '0')}';

  @override
  List<RadioInbound> decode(List<int> frame) {
    final out = <RadioInbound>[];
    for (final f in parseProto(frame)) {
      if (f.number == 4 && f.wireType == 2) {
        _learnNode(f.bytes);
      } else if (f.number == 2 && f.wireType == 2) {
        final r = _decodePacket(f.bytes);
        if (r != null) out.add(r);
      }
    }
    return out;
  }

  void _learnNode(Uint8List nodeInfo) {
    int? num;
    String? longName;
    for (final f in parseProto(nodeInfo)) {
      if (f.number == 1) num = f.intValue;
      if (f.number == 2 && f.wireType == 2) {
        for (final u in parseProto(f.bytes)) {
          if (u.number == 2) longName = utf8.decode(u.bytes, allowMalformed: true);
        }
      }
    }
    if (num != null && longName != null && longName.isNotEmpty) _names[num] = longName;
  }

  RadioInbound? _decodePacket(Uint8List pkt) {
    int from = 0;
    Uint8List? data;
    for (final f in parseProto(pkt)) {
      if (f.number == 1) from = f.intValue;
      if (f.number == 4 && f.wireType == 2) data = f.bytes;
    }
    if (data == null) return null;
    int port = 0;
    Uint8List payload = Uint8List(0);
    for (final f in parseProto(data)) {
      if (f.number == 1) port = f.intValue;
      if (f.number == 2) payload = f.bytes;
    }
    final now = DateTime.now().toUtc().toIso8601String();
    if (port == portText) {
      return RadioInbound(
          chat: ChatMessage(
              ts: now, net: net.tag, sender: _name(from), text: utf8.decode(payload, allowMalformed: true)));
    }
    if (port == portPosition) {
      int? lat, lon;
      int alt = 0;
      for (final f in parseProto(payload)) {
        if (f.number == 1) lat = f.asSigned32;
        if (f.number == 2) lon = f.asSigned32;
        if (f.number == 3) alt = f.asInt32;
      }
      // (0,0) is "no fix" in Meshtastic; plotting it puts every node off Africa.
      if (lat == null || lon == null || (lat == 0 && lon == 0)) return null;
      return RadioInbound(
          position: NodePosition(
              nodeId: '!${from.toRadixString(16).padLeft(8, '0')}',
              net: net.tag,
              callsign: _name(from),
              lat: lat * 1e-7,
              lon: lon * 1e-7,
              alt: alt.toDouble(),
              ts: now));
    }
    return null;
  }

  @override
  List<int>? encodeText(String text) {
    final data = ProtoWriter()
      ..varintField(1, portText)
      ..bytesField(2, utf8.encode(text));
    final pkt = ProtoWriter()
      ..fixed32Field(2, broadcast)
      ..bytesField(4, data.toBytes());
    return (ProtoWriter()..bytesField(1, pkt.toBytes())).toBytes();
  }

  @override
  List<int>? encodePosition(double lat, double lon, double alt) {
    final pos = ProtoWriter()
      ..fixed32Field(1, (lat * 1e7).round() & 0xFFFFFFFF)
      ..fixed32Field(2, (lon * 1e7).round() & 0xFFFFFFFF)
      ..varintField(3, alt.round() & 0xFFFFFFFF);
    final data = ProtoWriter()
      ..varintField(1, portPosition)
      ..bytesField(2, pos.toBytes());
    final pkt = ProtoWriter()
      ..fixed32Field(2, broadcast)
      ..bytesField(4, data.toBytes());
    return (ProtoWriter()..bytesField(1, pkt.toBytes())).toBytes();
  }
}

/// @brief MeshCore Companion codec (best-effort, see file warning).
class MeshCoreCodec implements RadioCodec {
  static const _cmdAppStart = 0x01, _cmdSendChannelTxt = 0x03, _cmdSyncNext = 0x0A;
  static const _respContactMsg = 0x07, _respChannelMsg = 0x08;
  static const _respContactMsgV3 = 0x10, _respChannelMsgV3 = 0x11;
  static const _pushMsgWaiting = 0x83;

  @override
  MeshNet get net => MeshNet.mc;

  @override
  List<int> handshake() => [
        _cmdAppStart, 3, 0, 0, 0, 0, 0, 0, // app version + 6 reserved bytes
        ...utf8.encode('OrdnanceMesh'),
      ];

  /// @brief Command that pulls the next queued message off the node.
  List<int> syncNext() => [_cmdSyncNext];

  @override
  List<RadioInbound> decode(List<int> frame) {
    if (frame.isEmpty) return const [];
    final code = frame[0];
    final now = DateTime.now().toUtc().toIso8601String();
    // v3 responses carry SNR + 2 reserved bytes before the common header.
    final v3 = code == _respContactMsgV3 || code == _respChannelMsgV3;
    final skip = v3 ? 3 : 0;
    if (code == _respContactMsg || code == _respContactMsgV3) {
      final o = 1 + skip;
      if (frame.length < o + 12) return const [];
      final who = frame.sublist(o, o + 6).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final text = utf8.decode(frame.sublist(o + 12), allowMalformed: true);
      return [RadioInbound(chat: ChatMessage(ts: now, net: net.tag, sender: who, text: text))];
    }
    if (code == _respChannelMsg || code == _respChannelMsgV3) {
      final o = 1 + skip;
      if (frame.length < o + 8) return const [];
      final text = utf8.decode(frame.sublist(o + 7), allowMalformed: true);
      return [RadioInbound(chat: ChatMessage(ts: now, net: net.tag, sender: 'CH${frame[o]}', text: text))];
    }
    return const [];
  }

  /// @brief True if [frame] is a "messages waiting" push that needs a sync poll.
  bool isMessageWaiting(List<int> frame) => frame.isNotEmpty && frame[0] == _pushMsgWaiting;

  @override
  List<int>? encodePosition(double lat, double lon, double alt) => null;

  @override
  List<int>? encodeText(String text) {
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final b = BytesBuilder()
      ..addByte(_cmdSendChannelTxt)
      ..addByte(0) // plain text
      ..addByte(0) // channel 0 = public
      ..add([ts & 0xFF, (ts >> 8) & 0xFF, (ts >> 16) & 0xFF, (ts >> 24) & 0xFF])
      ..add(utf8.encode(text));
    return b.toBytes();
  }
}

/// @brief Factory for a codec by firmware.
/// @param fw Firmware family.
/// @return Fresh codec instance (codecs keep per-connection state).
RadioCodec codecFor(RadioFirmware fw) =>
    fw == RadioFirmware.meshtastic ? MeshtasticCodec() : MeshCoreCodec();
