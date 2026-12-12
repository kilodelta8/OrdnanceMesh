/// @file ble_transport.dart
/// @brief Direct Bluetooth LE link to Meshtastic / MeshCore carry nodes.
/// @details Meshtastic exposes a GATT service where we write ToRadio, then drain
///          FromRadio whenever FromNum notifies. MeshCore Companion uses the
///          Nordic UART service (notify = from radio, write = to radio).
///          Works for SenseCAP T1000-E, RAK4631 WisBlock and T-Deck Plus.
/// @note `flutter_blue_plus` ships Android/iOS/macOS backends. Desktop Linux/
///       Windows builds depend on the host stack; if the plugin is missing the
///       call throws and we surface a readable error instead of crashing.
/// @warning Never leave a BLE scan running: it drains phones fast and blocks
///          connects on some Android stacks. We cap scans at 8 seconds.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:async';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'radio_codec.dart';
import 'radio_transport.dart';

/// @brief BLE implementation of [RadioTransport].
class BleTransport extends TransportBase {
  static final _mtService = Guid('6ba1b218-15a8-461f-9fa8-5dcae273eafd');
  static final _mtToRadio = Guid('f75c76d2-129e-4dad-a1dd-7866844310e0');
  static final _mtFromRadio = Guid('2c55e69e-4993-11ed-b878-0242ac120002');
  static final _mtFromNum = Guid('ed9da18c-a800-4f66-a670-aa7547e34453');
  static final _nusService = Guid('6e400001-b5a3-f393-e0a9-e50e24dcca9e');
  static final _nusRx = Guid('6e400002-b5a3-f393-e0a9-e50e24dcca9e');
  static final _nusTx = Guid('6e400003-b5a3-f393-e0a9-e50e24dcca9e');

  BluetoothDevice? _dev;
  BluetoothCharacteristic? _toRadio;
  BluetoothCharacteristic? _fromRadio;
  RadioCodec? _codec;
  final _subs = <StreamSubscription<dynamic>>[];
  bool _draining = false;

  @override
  TransportKind get kind => TransportKind.ble;

  @override
  String? get unsupportedReason => null;

  @override
  Future<List<RadioDevice>> scan() async {
    setState(LinkState.scanning, 'Scanning for carry nodes…');
    final found = <String, RadioDevice>{};
    try {
      if (!await FlutterBluePlus.isSupported) {
        setState(LinkState.error, 'Bluetooth LE not available on this device');
        return const [];
      }
      final sub = FlutterBluePlus.onScanResults.listen((results) {
        for (final r in results) {
          final uuids = r.advertisementData.serviceUuids;
          final isMt = uuids.contains(_mtService);
          final isNus = uuids.contains(_nusService);
          final name = r.advertisementData.advName.isNotEmpty ? r.advertisementData.advName : r.device.platformName;
          final looksMesh = RegExp(r'meshtastic|meshcore|t1000|rak|t-deck|tdeck', caseSensitive: false).hasMatch(name);
          if (!isMt && !isNus && !looksMesh) continue;
          found[r.device.remoteId.str] = RadioDevice(
            kind: TransportKind.ble,
            id: r.device.remoteId.str,
            name: name.isEmpty ? r.device.remoteId.str : name,
            detail: '${isMt ? 'Meshtastic' : isNus ? 'MeshCore/UART' : 'mesh-like'} · ${r.rssi} dBm',
            firmware: isMt
                ? RadioFirmware.meshtastic
                : isNus
                    ? RadioFirmware.meshcore
                    : null,
          );
        }
      });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
      await FlutterBluePlus.isScanning.where((s) => !s).first;
      await sub.cancel();
      setState(LinkState.disconnected, '${found.length} node(s) found');
    } catch (e) {
      setState(LinkState.error, 'BLE scan failed: $e');
    }
    return found.values.toList();
  }

  @override
  Future<void> connect(RadioDevice d, {RadioFirmware? firmware}) async {
    await disconnect();
    setState(LinkState.connecting, 'Pairing ${d.name}…');
    try {
      final dev = BluetoothDevice.fromId(d.id);
      // 15 s: T1000-E wakes slowly from deep sleep and the first connect often needs it.
      await dev.connect(timeout: const Duration(seconds: 15));
      final services = await dev.discoverServices();
      final mt = services.where((s) => s.uuid == _mtService).toList();
      final nus = services.where((s) => s.uuid == _nusService).toList();
      _dev = dev;
      _subs.add(dev.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected && state == LinkState.connected) {
          setState(LinkState.disconnected, 'Radio dropped the link');
        }
      }));
      if (mt.isNotEmpty && firmware != RadioFirmware.meshcore) {
        await _setupMeshtastic(mt.first);
      } else if (nus.isNotEmpty) {
        await _setupMeshCore(nus.first);
      } else {
        throw Exception('No Meshtastic or MeshCore GATT service on ${d.name}');
      }
      setDevice(d);
      setState(LinkState.connected, '${_codec is MeshtasticCodec ? 'Meshtastic' : 'MeshCore'} over BLE');
    } catch (e) {
      await disconnect();
      setState(LinkState.error, 'BLE connect failed: $e');
      rethrow;
    }
  }

  Future<void> _setupMeshtastic(BluetoothService s) async {
    _codec = MeshtasticCodec();
    _toRadio = s.characteristics.firstWhere((c) => c.uuid == _mtToRadio);
    _fromRadio = s.characteristics.firstWhere((c) => c.uuid == _mtFromRadio);
    final fromNum = s.characteristics.firstWhere((c) => c.uuid == _mtFromNum);
    await fromNum.setNotifyValue(true);
    _subs.add(fromNum.onValueReceived.listen((_) => _drain()));
    await _toRadio!.write(_codec!.handshake(), withoutResponse: false);
    await _drain();
  }

  /// @brief Pull FromRadio until it returns empty.
  /// @details The characteristic is a queue, not a stream; one notify can mean
  ///          dozens of pending packets (the whole node DB right after config).
  Future<void> _drain() async {
    if (_draining || _fromRadio == null) return;
    _draining = true;
    try {
      while (true) {
        final bytes = await _fromRadio!.read();
        if (bytes.isEmpty) break;
        emit(_codec!.decode(bytes));
      }
    } catch (_) {
      // Link hiccup mid-drain; the next FromNum notify restarts us.
    } finally {
      _draining = false;
    }
  }

  Future<void> _setupMeshCore(BluetoothService s) async {
    final mc = MeshCoreCodec();
    _codec = mc;
    _toRadio = s.characteristics.firstWhere((c) => c.uuid == _nusRx);
    final tx = s.characteristics.firstWhere((c) => c.uuid == _nusTx);
    await tx.setNotifyValue(true);
    _subs.add(tx.onValueReceived.listen((v) async {
      if (mc.isMessageWaiting(v)) {
        await _toRadio?.write(mc.syncNext());
        return;
      }
      emit(mc.decode(v));
    }));
    await _toRadio!.write(mc.handshake());
  }

  @override
  Future<bool> sendText(String text, {required String sender}) async {
    final bytes = _codec?.encodeText(text);
    if (bytes == null || _toRadio == null) return false;
    try {
      await _toRadio!.write(bytes);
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
    final bytes = _codec?.encodePosition(lat, lon, alt);
    if (bytes == null || _toRadio == null) return false;
    try {
      await _toRadio!.write(bytes);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    try {
      await _dev?.disconnect();
    } catch (_) {}
    _dev = null;
    _toRadio = null;
    _fromRadio = null;
    _codec = null;
    setDevice(null);
    if (state != LinkState.error) setState(LinkState.disconnected);
  }
}
