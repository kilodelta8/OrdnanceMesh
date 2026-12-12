/// @file proto_lite.dart
/// @brief Tiny protobuf wire-format reader/writer (just what the radio codecs need).
/// @details Pulling in the full Meshtastic protobuf bundle would add hundreds of
///          generated files for the three message types we actually touch:
///          text, position and node info. This helper reads/writes the raw wire
///          format so the codec stays ~100 lines. Unknown fields are skipped, so
///          newer firmware that adds fields won't break decoding.
/// @author OrdnanceMesh Project
/// @license Apache-2.0
library;

import 'dart:typed_data';

/// @brief One decoded protobuf field.
class ProtoField {
  /// Field number.
  final int number;

  /// Wire type (0 varint, 1 64-bit, 2 length-delimited, 5 32-bit).
  final int wireType;

  /// Value for varint / fixed fields (unsigned, 32-bit fixed unsigned).
  final int intValue;

  /// Payload for length-delimited fields (empty otherwise).
  final Uint8List bytes;

  const ProtoField(this.number, this.wireType, this.intValue, this.bytes);

  /// @brief Interpret the fixed32 value as signed (sfixed32 / lat-lon fields).
  int get asSigned32 => intValue >= 0x80000000 ? intValue - 0x100000000 : intValue;

  /// @brief Interpret a varint as a signed 32-bit int (negative altitudes).
  int get asInt32 {
    final v = intValue & 0xFFFFFFFF;
    return v >= 0x80000000 ? v - 0x100000000 : v;
  }
}

/// @brief Parse a protobuf message into its top-level fields.
/// @param data Encoded message.
/// @return Fields in wire order; truncated/garbled tails are silently dropped
///         because a half-received radio frame is routine, not exceptional.
List<ProtoField> parseProto(List<int> data) {
  final out = <ProtoField>[];
  var i = 0;
  int? varint() {
    var shift = 0;
    var v = 0;
    while (i < data.length && shift < 64) {
      final b = data[i++];
      v |= (b & 0x7F) << shift;
      if (b & 0x80 == 0) return v;
      shift += 7;
    }
    return null;
  }

  while (i < data.length) {
    final key = varint();
    if (key == null) break;
    final num = key >> 3;
    final wt = key & 7;
    switch (wt) {
      case 0:
        final v = varint();
        if (v == null) return out;
        out.add(ProtoField(num, wt, v, Uint8List(0)));
      case 1:
        if (i + 8 > data.length) return out;
        i += 8;
      case 2:
        final len = varint();
        if (len == null || i + len > data.length) return out;
        out.add(ProtoField(num, wt, 0, Uint8List.fromList(data.sublist(i, i + len))));
        i += len;
      case 5:
        if (i + 4 > data.length) return out;
        final v = data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24);
        out.add(ProtoField(num, wt, v & 0xFFFFFFFF, Uint8List(0)));
        i += 4;
      default:
        return out;
    }
  }
  return out;
}

/// @brief Minimal protobuf encoder.
class ProtoWriter {
  final _b = BytesBuilder();

  void _varint(int v) {
    var x = v & 0xFFFFFFFFFFFFFFF;
    while (x > 0x7F) {
      _b.addByte((x & 0x7F) | 0x80);
      x >>= 7;
    }
    _b.addByte(x);
  }

  /// @brief Write a varint field.
  void varintField(int number, int value) {
    _varint(number << 3);
    _varint(value);
  }

  /// @brief Write a fixed32 field (little endian).
  void fixed32Field(int number, int value) {
    _varint((number << 3) | 5);
    _b.add([value & 0xFF, (value >> 8) & 0xFF, (value >> 16) & 0xFF, (value >> 24) & 0xFF]);
  }

  /// @brief Write a length-delimited field.
  void bytesField(int number, List<int> value) {
    _varint((number << 3) | 2);
    _varint(value.length);
    _b.add(value);
  }

  /// @brief Finished message bytes.
  Uint8List toBytes() => _b.toBytes();
}
