/// @file radio_transport.dart
/// @brief Unified `RadioTransport` abstraction over BLE, USB-Serial and OrdnanceBox LAN.
/// @details The UI never cares *how* bytes reach the mesh. It scans, connects,
///          sends text/positions and listens to [RadioTransport.inbound]. Each
///          concrete transport hides its own quirks (BLE GATT draining, serial
///          framing, relay WebSockets).
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:async';

import 'radio_codec.dart';

/// @brief Physical/logical path to the mesh.
enum TransportKind {
  /// Bluetooth Low Energy to a carry node.
  ble('Bluetooth LE'),

  /// USB-Serial to a carry node.
  serial('USB-Serial'),

  /// OrdnanceBox relay over Wi-Fi/LAN.
  lan('OrdnanceBox LAN');

  /// Human label.
  final String label;
  const TransportKind(this.label);
}

/// @brief Connection lifecycle shown in the link-status banner.
enum LinkState { disconnected, scanning, connecting, connected, error }

/// @brief A discoverable endpoint (BLE peripheral, serial port, or relay).
class RadioDevice {
  /// Transport this device belongs to.
  final TransportKind kind;

  /// Stable id: BLE remote id, serial port name, or `host:port`.
  final String id;

  /// Display name.
  final String name;

  /// Extra hint (RSSI, VID:PID, firmware guess).
  final String detail;

  /// Firmware guess, when we can tell from advertising data.
  final RadioFirmware? firmware;

  const RadioDevice({
    required this.kind,
    required this.id,
    required this.name,
    this.detail = '',
    this.firmware,
  });
}

/// @brief Contract every transport implements.
abstract class RadioTransport {
  /// Which path this transport provides.
  TransportKind get kind;

  /// @brief Non-null explains why this transport is unavailable on this OS.
  /// @note iOS returns an MFi explanation for USB-Serial.
  String? get unsupportedReason;

  /// Current lifecycle state.
  LinkState get state;

  /// State change stream.
  Stream<LinkState> get stateStream;

  /// Connected device, if any.
  RadioDevice? get device;

  /// Human-readable status detail (last error, firmware, etc).
  String get detail;

  /// Decoded chat / position traffic.
  Stream<RadioInbound> get inbound;

  /// @brief Find devices to connect to.
  /// @return Candidates (possibly empty).
  Future<List<RadioDevice>> scan();

  /// @brief Open a link.
  /// @param d Device from [scan].
  /// @param firmware Firmware override (serial can't be sniffed reliably).
  /// @throws Exception on failure; [state] becomes [LinkState.error].
  Future<void> connect(RadioDevice d, {RadioFirmware? firmware});

  /// @brief Broadcast a chat line.
  /// @param text Body.
  /// @param sender Operator callsign (used by relay transports).
  /// @return True if the bytes were handed to the link.
  Future<bool> sendText(String text, {required String sender});

  /// @brief Broadcast our own position.
  /// @return True if sent.
  Future<bool> sendPosition({
    required String callsign,
    required double lat,
    required double lon,
    required double alt,
    String? cotType,
  });

  /// @brief Close the link.
  Future<void> disconnect();
}

/// @brief Shared state/stream plumbing for concrete transports.
abstract class TransportBase implements RadioTransport {
  final _stateCtrl = StreamController<LinkState>.broadcast();
  final _inboundCtrl = StreamController<RadioInbound>.broadcast();
  LinkState _state = LinkState.disconnected;
  String _detail = '';
  RadioDevice? _device;

  @override
  LinkState get state => _state;
  @override
  Stream<LinkState> get stateStream => _stateCtrl.stream;
  @override
  Stream<RadioInbound> get inbound => _inboundCtrl.stream;
  @override
  RadioDevice? get device => _device;
  @override
  String get detail => _detail;

  /// @brief Update state and notify listeners.
  /// @param s New state.
  /// @param detail Optional status text.
  void setState(LinkState s, [String detail = '']) {
    _state = s;
    _detail = detail;
    if (!_stateCtrl.isClosed) _stateCtrl.add(s);
  }

  /// @brief Remember the connected device.
  void setDevice(RadioDevice? d) => _device = d;

  /// @brief Publish decoded traffic.
  void emit(Iterable<RadioInbound> items) {
    if (_inboundCtrl.isClosed) return;
    for (final i in items) {
      _inboundCtrl.add(i);
    }
  }

  /// @brief Tear down streams.
  void dispose() {
    _stateCtrl.close();
    _inboundCtrl.close();
  }
}
