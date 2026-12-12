/// @file core_test.dart
/// @brief Unit tests for codecs, serial framing, backoff, pin parsing, DB and settings.
/// @details These cover the pieces that must be right before anyone trusts the
///          app in the field: byte-level framing, persistence and retry queue.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ordnance_mesh/models/models.dart';
import 'package:ordnance_mesh/services/app_controller.dart';
import 'package:ordnance_mesh/services/database_service.dart';
import 'package:ordnance_mesh/services/relay_api.dart';
import 'package:ordnance_mesh/services/settings_service.dart';
import 'package:ordnance_mesh/transport/proto_lite.dart';
import 'package:ordnance_mesh/transport/radio_codec.dart';
import 'package:ordnance_mesh/transport/serial_transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// @brief Build a FromRadio{packet{from, decoded{port, payload}}} frame.
List<int> fromRadio(int from, int port, List<int> payload) {
  final data = ProtoWriter()
    ..varintField(1, port)
    ..bytesField(2, payload);
  final pkt = ProtoWriter()
    ..fixed32Field(1, from)
    ..bytesField(4, data.toBytes());
  return (ProtoWriter()..bytesField(2, pkt.toBytes())).toBytes();
}

void main() {
  group('MeshtasticCodec', () {
    test('decodes text', () {
      final r = MeshtasticCodec().decode(fromRadio(0xABCD, 1, utf8.encode('ROGER')));
      expect(r.single.chat!.text, 'ROGER');
      expect(r.single.chat!.net, 'MT');
      expect(r.single.chat!.sender, '!0000abcd');
    });

    test('decodes position incl. negative lon and drops 0,0', () {
      final pos = ProtoWriter()
        ..fixed32Field(1, (38.8977 * 1e7).round())
        ..fixed32Field(2, (-77.0365 * 1e7).round() & 0xFFFFFFFF)
        ..varintField(3, 25);
      final r = MeshtasticCodec().decode(fromRadio(1, 3, pos.toBytes()));
      expect(r.single.position!.lat, closeTo(38.8977, 1e-6));
      expect(r.single.position!.lon, closeTo(-77.0365, 1e-6));
      expect(r.single.position!.alt, 25);
      final zero = ProtoWriter()
        ..fixed32Field(1, 0)
        ..fixed32Field(2, 0);
      expect(MeshtasticCodec().decode(fromRadio(1, 3, zero.toBytes())), isEmpty);
    });

    test('encodeText round-trips through parser', () {
      final bytes = MeshtasticCodec().encodeText('HELLO')!;
      final top = parseProto(bytes).single;
      expect(top.number, 1);
      expect(utf8.decode(parseProto(parseProto(top.bytes).firstWhere((f) => f.number == 4).bytes).last.bytes), 'HELLO');
    });
  });

  group('SerialDeframer', () {
    test('meshtastic frames across chunks with line noise', () {
      final d = SerialDeframer(RadioFirmware.meshtastic);
      final framed = d.frame([1, 2, 3]);
      expect(d.feed([0x41, 0x42, ...framed.sublist(0, 3)]), isEmpty);
      expect(d.feed(framed.sublist(3)), [
        [1, 2, 3]
      ]);
    });

    test('meshcore frames', () {
      final d = SerialDeframer(RadioFirmware.meshcore);
      expect(d.feed([0x3E, 2, 0, 9, 8]), [
        [9, 8]
      ]);
    });
  });

  test('relay backoff doubles and caps at 30s', () {
    expect([for (var i = 0; i < 8; i++) RelayApiClient.backoff(i).inSeconds], [1, 2, 4, 8, 16, 30, 30, 30]);
  });

  test('PIN text parsing', () {
    final p = AppController.parsePinText('PIN:RALLY1 38.5,-77.25,120', 'BRAVO')!;
    expect([p.label, p.lat, p.lon, p.alt, p.author], ['RALLY1', 38.5, -77.25, 120.0, 'BRAVO']);
    expect(AppController.parsePinText('hello', 'x'), isNull);
    expect(AppController.parsePinText('PIN:X 99,0', 'x'), isNull);
  });

  group('DatabaseService', () {
    late DatabaseService db;
    setUp(() async => db = await DatabaseService.open(path: ':memory:', useFfi: true));
    tearDown(() => db.close());

    test('messages persist and relay duplicates are ignored', () async {
      const m = ChatMessage(ts: '2026-01-01T00:00:00Z', net: 'MT', sender: 'A', text: 'hi', remoteId: 7);
      expect(await db.insertMessage(m), isTrue);
      expect(await db.insertMessage(m), isFalse);
      expect((await db.messages()).length, 1);
    });

    test('nodes upsert, pins and queue work', () async {
      const n = NodePosition(nodeId: '!1', net: 'MC', callsign: 'X', lat: 1, lon: 2, ts: 't');
      await db.upsertNode(n);
      await db.upsertNode(const NodePosition(nodeId: '!1', net: 'MC', callsign: 'X', lat: 3, lon: 4, ts: 't2'));
      expect((await db.nodes()).single.lat, 3);
      final id = await db.insertPin(const TacticalPin(label: 'P', lat: 1, lon: 1, author: 'a', ts: 't'));
      expect((await db.pins()).single.id, id);
      await db.enqueue('chat', '{}');
      final q = await db.pendingOutbound();
      expect(q.single.attempts, 0);
      await db.bumpAttempts(q.single.id);
      expect((await db.pendingOutbound()).single.attempts, 1);
      await db.removeOutbound(q.single.id);
      expect(await db.pendingOutbound(), isEmpty);
    });
  });

  test('SettingsService defaults and persistence', () async {
    SharedPreferences.setMockInitialValues({});
    final s = await SettingsService.load();
    expect(s.quickReplies, ['ROGER', 'MOVING', 'SET', 'CHECK IN']);
    expect(s.relayHost, '10.88.0.1');
    await s.setString('callsign', 'BRAVO2');
    await s.setQuickReplies([' go ', '']);
    await s.setBool('night_vision', true);
    final again = await SettingsService.load();
    expect(again.callsign, 'BRAVO2');
    expect(again.quickReplies, ['GO']);
    expect(again.nightVision, isTrue);
  });
}
