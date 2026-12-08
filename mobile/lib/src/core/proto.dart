// Minimal Protocol Buffers wire-format reader and writer.
//
// The bridge only needs a handful of Meshtastic messages and fields, so rather
// than pulling in protoc-generated code for the whole Meshtastic schema (tens
// of thousands of lines) we read and write those few fields by hand. The
// format is documented at https://protobuf.dev/programming-guides/encoding/.
//
// Everything here is bounds-checked: radio data is untrusted, and a malformed
// buffer must raise a FormatException rather than read past the end.

import 'dart:convert';
import 'dart:typed_data';

/// Protobuf wire types we understand.
class WireType {
  static const varint = 0;
  static const fixed64 = 1;
  static const lengthDelimited = 2;
  static const fixed32 = 5;
}

/// Builds a protobuf message field by field.
class ProtoWriter {
  final BytesBuilder _out = BytesBuilder(copy: false);

  void _rawVarint(int value) {
    // Dart ints are 64-bit on Android/iOS. Negative numbers would need 10-byte
    // two's-complement encoding; no field we write is signed, so reject them.
    if (value < 0) throw ArgumentError.value(value, 'value', 'must be >= 0');
    while (value >= 0x80) {
      _out.addByte((value & 0x7F) | 0x80);
      value >>= 7;
    }
    _out.addByte(value);
  }

  void _tag(int field, int wireType) => _rawVarint((field << 3) | wireType);

  /// uint32 / uint64 / enum / bool field.
  void varint(int field, int value) {
    _tag(field, WireType.varint);
    _rawVarint(value);
  }

  void boolean(int field, bool value) => varint(field, value ? 1 : 0);

  /// fixed32 field (little-endian 4 bytes).
  void fixed32(int field, int value) {
    _tag(field, WireType.fixed32);
    final b = ByteData(4)..setUint32(0, value & 0xFFFFFFFF, Endian.little);
    _out.add(b.buffer.asUint8List());
  }

  void bytes(int field, List<int> value) {
    _tag(field, WireType.lengthDelimited);
    _rawVarint(value.length);
    _out.add(value);
  }

  void string(int field, String value) => bytes(field, utf8.encode(value));

  void message(int field, ProtoWriter sub) => bytes(field, sub.toBytes());

  /// Already-encoded fields, copied as they are (e.g. a radio's own settings
  /// that we send back with a few fields appended).
  void rawBytes(List<int> encoded) => _out.add(encoded);

  Uint8List toBytes() => _out.toBytes();
}

/// One decoded field. Exactly one of [intValue] / [bytesValue] is meaningful,
/// depending on [wireType].
class ProtoField {
  final int number;
  final int wireType;
  final int intValue;
  final Uint8List? bytesValue;

  const ProtoField(this.number, this.wireType, this.intValue, this.bytesValue);

  Uint8List get asBytes => bytesValue ?? Uint8List(0);

  /// Decodes a string field. Invalid UTF-8 is replaced rather than thrown,
  /// because node names come from strangers on the mesh.
  String get asString => utf8.decode(asBytes, allowMalformed: true);
}

/// Iterates over the fields of a protobuf message.
class ProtoReader {
  final Uint8List _buf;
  int _pos = 0;

  ProtoReader(this._buf);

  bool get hasMore => _pos < _buf.length;

  int _readVarint() {
    var result = 0;
    var shift = 0;
    for (var i = 0; i < 10; i++) {
      if (_pos >= _buf.length) throw const FormatException('truncated varint');
      final byte = _buf[_pos++];
      // Bits beyond 63 cannot be represented; they only occur for negative
      // int32/int64 values, which we never interpret.
      if (shift < 64) result |= (byte & 0x7F) << shift;
      if (byte < 0x80) return result;
      shift += 7;
    }
    throw const FormatException('varint too long');
  }

  /// Reads the next field. Unknown fields are returned too, so callers can
  /// simply ignore numbers they do not care about.
  ProtoField next() {
    final tag = _readVarint();
    final number = tag >> 3;
    final wireType = tag & 7;
    if (number == 0) throw const FormatException('field number 0');
    switch (wireType) {
      case WireType.varint:
        return ProtoField(number, wireType, _readVarint(), null);
      case WireType.fixed64:
        _need(8);
        final v = ByteData.sublistView(_buf, _pos, _pos + 8).getUint64(0, Endian.little);
        _pos += 8;
        return ProtoField(number, wireType, v, null);
      case WireType.fixed32:
        _need(4);
        final v = ByteData.sublistView(_buf, _pos, _pos + 4).getUint32(0, Endian.little);
        _pos += 4;
        return ProtoField(number, wireType, v, null);
      case WireType.lengthDelimited:
        final len = _readVarint();
        if (len < 0) throw const FormatException('negative length');
        _need(len);
        final v = Uint8List.sublistView(_buf, _pos, _pos + len);
        _pos += len;
        return ProtoField(number, wireType, 0, v);
      default:
        // Wire types 3/4 (groups) are obsolete and never used by Meshtastic.
        throw FormatException('unsupported wire type $wireType');
    }
  }

  void _need(int n) {
    if (n > _buf.length - _pos) throw const FormatException('truncated field');
  }
}
