import 'dart:convert';

final _httpCharset = RegExp(
  r'''(?:^|;)\s*charset\s*=\s*["']?([\w.-]+)''',
  caseSensitive: false,
);
final _xmlEncoding = RegExp(
  r'''^\s*<\?xml\s+[^?]*?encoding\s*=\s*["']([\w.-]+)["']''',
  caseSensitive: false,
);

String decodeDocumentText(
  List<int> bytes, {
  String? contentType,
  bool allowMalformed = false,
}) {
  if (bytes.length >= 2) {
    if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(bytes, offset: 2, littleEndian: true);
    }
    if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(bytes, offset: 2, littleEndian: false);
    }
  }
  if (bytes.length >= 4) {
    if (bytes[0] == 0x3C && bytes[1] == 0 && bytes[2] != 0 && bytes[3] == 0) {
      return _decodeUtf16(bytes, offset: 0, littleEndian: true);
    }
    if (bytes[0] == 0 && bytes[1] == 0x3C && bytes[2] == 0 && bytes[3] != 0) {
      return _decodeUtf16(bytes, offset: 0, littleEndian: false);
    }
  }
  final offset =
      bytes.length >= 3 &&
          bytes[0] == 0xEF &&
          bytes[1] == 0xBB &&
          bytes[2] == 0xBF
      ? 3
      : 0;
  if (offset == 0) {
    final prefix = String.fromCharCodes(bytes.take(512));
    final charset =
        (_httpCharset.firstMatch(contentType ?? '')?.group(1) ??
                _xmlEncoding.firstMatch(prefix)?.group(1))
            ?.toLowerCase();
    if (charset == 'utf-16le' || charset == 'utf-16be') {
      return _decodeUtf16(
        bytes,
        offset: 0,
        littleEndian: charset == 'utf-16le',
      );
    }
    if (charset == 'windows-1252' || charset == 'cp1252') {
      const controls =
          '€\u0081‚ƒ„…†‡ˆ‰Š‹Œ\u008dŽ\u008f\u0090‘’“”•–—˜™š›œ\u009džŸ';
      return String.fromCharCodes(
        bytes.map(
          (byte) => byte >= 128 && byte < 160
              ? controls.codeUnitAt(byte - 128)
              : byte,
        ),
      );
    }
    if (charset == 'iso-8859-1' ||
        charset == 'latin1' ||
        charset == 'latin-1') {
      return latin1.decode(bytes);
    }
  }
  return utf8.decode(
    offset == 0 ? bytes : bytes.sublist(offset),
    allowMalformed: allowMalformed,
  );
}

String _decodeUtf16(
  List<int> bytes, {
  required int offset,
  required bool littleEndian,
}) {
  if ((bytes.length - offset).isOdd) {
    throw const FormatException('That file has invalid UTF-16 text.');
  }
  final codeUnits = <int>[];
  for (var index = offset; index < bytes.length; index += 2) {
    final first = bytes[index];
    final second = bytes[index + 1];
    codeUnits.add(littleEndian ? first | (second << 8) : (first << 8) | second);
  }
  return String.fromCharCodes(codeUnits);
}
