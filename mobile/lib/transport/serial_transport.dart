/// @file serial_transport.dart
/// @brief USB-Serial link to carry nodes (Android OTG, Linux/RPi, macOS, Windows).
/// @details Android uses `usb_serial` (USB host API); desktop uses
///          `flutter_libserialport`. iOS is deliberately unsupported: Apple only
///          exposes external accessories to MFi-certified hardware, and the
///          CP2102/CH340/native-USB chips on these nodes are not MFi, so there
///          is no sanctioned way in. The UI explains this instead of hiding it.
/// @note Port naming: Linux `/dev/ttyUSB*` + `/dev/ttyACM*`, macOS `/dev/cu.*`
///       (never `tty.*`, which blocks waiting for carrier detect), Windows `COM*`.
/// @warning Cheap CP2102 boards often ship with identical serial numbers, so we
///          key devices by port *name*, never by USB serial.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_libserialport/flutter_libserialport.dart';
import 'package:usb_serial/usb_serial.dart';

import 'radio_codec.dart';
import 'radio_transport.dart';

/// @brief Reassembles radio frames from a raw serial byte stream.
/// @details Meshtastic: `0x94 0xC3 len_hi len_lo payload`. MeshCore Companion:
///          `'>' len_lo len_hi payload` (radio to app). Bytes that don't fit
///          the preamble are boot logs from the firmware console; skip them.
class SerialDeframer {
  /// @param firmware Which framing to expect.
  SerialDeframer(this.firmware);

  /// Firmware dialect.
  final RadioFirmware firmware;

  final List<int> _buf = [];

  /// Largest frame we will believe. Meshtastic caps at 512; anything bigger is noise.
  static const maxFrame = 512;

  /// @brief Feed raw bytes.
  /// @param bytes Chunk from the port.
  /// @return Zero or more complete frame payloads.
  List<List<int>> feed(List<int> bytes) {
    _buf.addAll(bytes);
    final out = <List<int>>[];
    while (true) {
      final mt = firmware == RadioFirmware.meshtastic;
      final start = mt
          ? _indexOfPair(0x94, 0xC3)
          : _buf.indexOf(0x3E);
      if (start < 0) {
        // Keep one byte: it could be the first half of a preamble.
        if (_buf.length > 1) _buf.removeRange(0, _buf.length - 1);
        break;
      }
      if (start > 0) _buf.removeRange(0, start);
      final hdr = mt ? 4 : 3;
      if (_buf.length < hdr) break;
      final len = mt ? (_buf[2] << 8) | _buf[3] : _buf[1] | (_buf[2] << 8);
      if (len > maxFrame) {
        _buf.removeAt(0); // false sync; slide forward and rescan
        continue;
      }
      if (_buf.length < hdr + len) break;
      out.add(_buf.sublist(hdr, hdr + len));
      _buf.removeRange(0, hdr + len);
    }
    return out;
  }

  int _indexOfPair(int a, int b) {
    for (var i = 0; i + 1 < _buf.length; i++) {
      if (_buf[i] == a && _buf[i + 1] == b) return i;
    }
    return -1;
  }

  /// @brief Wrap an outbound payload in this firmware's serial framing.
  /// @param payload Encoded ToRadio / command bytes.
  /// @return Framed bytes.
  List<int> frame(List<int> payload) {
    final n = payload.length;
    return firmware == RadioFirmware.meshtastic
        ? [0x94, 0xC3, (n >> 8) & 0xFF, n & 0xFF, ...payload]
        : [0x3C, n & 0xFF, (n >> 8) & 0xFF, ...payload];
  }
}

/// @brief Serial implementation of [RadioTransport].
class SerialTransport extends TransportBase {
  SerialPort? _port;
  SerialPortReader? _reader;
  UsbPort? _usb;
  StreamSubscription<Uint8List>? _sub;
  SerialDeframer? _deframer;
  RadioCodec? _codec;

  @override
  TransportKind get kind => TransportKind.serial;

  @override
  String? get unsupportedReason => Platform.isIOS
      ? 'iOS only allows USB accessories that are Apple MFi-certified. Meshtastic/MeshCore '
          'nodes are not, so use Bluetooth LE or the OrdnanceBox LAN link on iPhone/iPad.'
      : null;

  @override
  Future<List<RadioDevice>> scan() async {
    if (unsupportedReason != null) return const [];
    setState(LinkState.scanning, 'Looking for serial ports…');
    final out = <RadioDevice>[];
    try {
      if (Platform.isAndroid) {
        for (final d in await UsbSerial.listDevices()) {
          out.add(RadioDevice(
            kind: TransportKind.serial,
            id: d.deviceName,
            name: d.productName ?? d.deviceName,
            detail: 'VID ${d.vid?.toRadixString(16)} PID ${d.pid?.toRadixString(16)}',
          ));
        }
      } else {
        final re = Platform.isWindows
            ? RegExp(r'^COM\d+$', caseSensitive: false)
            : Platform.isMacOS
                ? RegExp(r'^/dev/cu\.(usb|wch|SLAB|Mesh)', caseSensitive: false)
                : RegExp(r'^/dev/tty(USB|ACM)\d+$');
        for (final name in SerialPort.availablePorts.where(re.hasMatch)) {
          final p = SerialPort(name);
          out.add(RadioDevice(
            kind: TransportKind.serial,
            id: name,
            name: p.description ?? name,
            detail: '$name · VID ${p.vendorId?.toRadixString(16) ?? '?'} PID ${p.productId?.toRadixString(16) ?? '?'}',
          ));
          p.dispose();
        }
      }
      setState(LinkState.disconnected, '${out.length} port(s) found');
    } catch (e) {
      setState(LinkState.error, 'Serial scan failed: $e');
    }
    return out;
  }

  @override
  Future<void> connect(RadioDevice d, {RadioFirmware? firmware}) async {
    await disconnect();
    final fw = firmware ?? d.firmware ?? RadioFirmware.meshtastic;
    setState(LinkState.connecting, 'Opening ${d.id}…');
    _codec = codecFor(fw);
    _deframer = SerialDeframer(fw);
    try {
      void onBytes(Uint8List b) {
        for (final f in _deframer!.feed(b)) {
          emit(_codec!.decode(f));
        }
      }

      if (Platform.isAndroid) {
        final devs = await UsbSerial.listDevices();
        final dev = devs.firstWhere((x) => x.deviceName == d.id);
        _usb = await dev.create();
        if (_usb == null || !await _usb!.open()) {
          throw Exception('USB permission denied or port busy');
        }
        await _usb!.setPortParameters(115200, UsbPort.DATABITS_8, UsbPort.STOPBITS_1, UsbPort.PARITY_NONE);
        _sub = _usb!.inputStream?.listen(onBytes);
      } else {
        final p = SerialPort(d.id);
        if (!p.openReadWrite()) throw Exception(SerialPort.lastError?.message ?? 'open failed');
        // 115200 8N1 is the Meshtastic/MeshCore default; flow control off or some CP210x hang.
        p.config = SerialPortConfig()
          ..baudRate = 115200
          ..bits = 8
          ..parity = SerialPortParity.none
          ..stopBits = 1
          ..setFlowControl(SerialPortFlowControl.none);
        _port = p;
        _reader = SerialPortReader(p);
        _sub = _reader!.stream.listen(onBytes);
      }
      // Meshtastic wants a run of 0xC3 to flush any half-parsed frame before the handshake.
      if (fw == RadioFirmware.meshtastic) await _write(List.filled(32, 0xC3));
      await _write(_deframer!.frame(_codec!.handshake()));
      setDevice(d);
      setState(LinkState.connected, '${fw.name} over serial');
    } catch (e) {
      await disconnect();
      setState(LinkState.error, 'Serial connect failed: $e');
      rethrow;
    }
  }

  Future<void> _write(List<int> bytes) async {
    final data = Uint8List.fromList(bytes);
    if (_usb != null) {
      await _usb!.write(data);
    } else {
      _port?.write(data);
    }
  }

  @override
  Future<bool> sendText(String text, {required String sender}) async {
    final b = _codec?.encodeText(text);
    if (b == null || _deframer == null) return false;
    try {
      await _write(_deframer!.frame(b));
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
    final b = _codec?.encodePosition(lat, lon, alt);
    if (b == null || _deframer == null) return false;
    try {
      await _write(_deframer!.frame(b));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    await _sub?.cancel();
    _sub = null;
    _reader?.close();
    _reader = null;
    try {
      _port?.close();
      _port?.dispose();
    } catch (_) {}
    _port = null;
    try {
      await _usb?.close();
    } catch (_) {}
    _usb = null;
    _codec = null;
    _deframer = null;
    setDevice(null);
    if (state != LinkState.error) setState(LinkState.disconnected);
  }
}
