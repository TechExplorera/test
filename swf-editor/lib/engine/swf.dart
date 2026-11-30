// Motor SWF (ShockWave Flash) sin dependencias de plataforma: parsea la cabecera y la lista de
// tags, y reempaqueta. Preserva los bytes crudos de cada tag y de la cabecera para que un archivo
// sin editar salga byte a byte idéntico; solo re-serializa lo que se cambia.
//
// Formato (SWF File Format Spec v19): firma 'FWS' (sin comprimir) / 'CWS' (zlib) / 'ZWS' (LZMA);
// luego versión (u8), FileLength (u32 LE, tamaño total sin comprimir). El cuerpo (descomprimido en
// CWS/ZWS) empieza por RECT (frame size), frameRate (fixed8, 2 bytes) y frameCount (u16 LE),
// seguido de los tags. Cada tag: u16 LE = (code<<6)|len; si len==0x3f, sigue un u32 LE con la
// longitud real (forma larga). Tag 0 = End.
import 'dart:typed_data';

import 'package:archive/archive.dart';

enum SwfCompression { none, zlib, lzma }

String swfCompressionName(SwfCompression c) => switch (c) {
      SwfCompression.none => 'FWS (sin comprimir)',
      SwfCompression.zlib => 'CWS (zlib)',
      SwfCompression.lzma => 'ZWS (LZMA)',
    };

String swfSignature(SwfCompression c) => switch (c) {
      SwfCompression.none => 'FWS',
      SwfCompression.zlib => 'CWS',
      SwfCompression.lzma => 'ZWS',
    };

class SwfRect {
  final int xmin, xmax, ymin, ymax; // en twips (1 px = 20 twips)
  const SwfRect(this.xmin, this.xmax, this.ymin, this.ymax);
  double get widthPx => (xmax - xmin) / 20.0;
  double get heightPx => (ymax - ymin) / 20.0;
}

class SwfTag {
  final int code;
  final Uint8List body;
  final bool forcedLong; // el original usó forma larga aunque len < 0x3f
  SwfTag(this.code, this.body, {this.forcedLong = false});
  int get length => body.length;
  String get name => swfTagName(code);
}

class SwfFile {
  SwfCompression compression;
  int version;
  SwfRect frameSize;
  double frameRate;
  int frameCount;
  final List<SwfTag> tags;
  int declaredFileLength; // campo FileLength leído del archivo

  // Crudos originales para round-trip byte a byte si no se edita la cabecera.
  Uint8List? rectRaw;
  Uint8List? frameRateRaw;
  Uint8List? frameCountRaw;
  bool headerDirty = false;

  SwfFile({
    required this.compression,
    required this.version,
    required this.frameSize,
    required this.frameRate,
    required this.frameCount,
    required this.tags,
    this.declaredFileLength = 0,
  });

  int get widthPx => frameSize.widthPx.round();
  int get heightPx => frameSize.heightPx.round();

  // -------- edición de cabecera --------
  void setFrameSizePx(int w, int h) {
    frameSize = SwfRect(0, w * 20, 0, h * 20);
    headerDirty = true;
  }

  void setFrameRate(double r) {
    frameRate = r;
    headerDirty = true;
  }

  /// Color de fondo (tag 9 SetBackgroundColor). null si no existe.
  (int, int, int)? get backgroundColor {
    final t = tags.where((t) => t.code == 9).firstOrNull;
    if (t == null || t.body.length < 3) return null;
    return (t.body[0], t.body[1], t.body[2]);
  }

  void setBackgroundColor(int r, int g, int b) {
    final body = Uint8List.fromList([r & 0xff, g & 0xff, b & 0xff]);
    final idx = tags.indexWhere((t) => t.code == 9);
    if (idx >= 0) {
      tags[idx] = SwfTag(9, body);
      return;
    }
    // Insertar tras FileAttributes (tag 69), que debe ir primero; si no, al inicio.
    final fa = tags.indexWhere((t) => t.code == 69);
    tags.insert(fa >= 0 ? fa + 1 : 0, SwfTag(9, body));
  }
}

// ---------------------------------------------------------------- lectura de bits

class _BitReader {
  final Uint8List data;
  int bytePos;
  int bitPos = 0;
  _BitReader(this.data, this.bytePos);
  int readUnsigned(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      final bit = (data[bytePos] >> (7 - bitPos)) & 1;
      v = (v << 1) | bit;
      bitPos++;
      if (bitPos == 8) {
        bitPos = 0;
        bytePos++;
      }
    }
    return v;
  }

  int readSigned(int n) {
    if (n == 0) return 0;
    final v = readUnsigned(n);
    final signBit = 1 << (n - 1);
    return (v & signBit) != 0 ? v - (1 << n) : v;
  }
}

class _BitWriter {
  final BytesBuilder out = BytesBuilder();
  int cur = 0, nbits = 0;
  void writeUnsigned(int value, int n) {
    for (var i = n - 1; i >= 0; i--) {
      final bit = (value >> i) & 1;
      cur = (cur << 1) | bit;
      nbits++;
      if (nbits == 8) {
        out.addByte(cur);
        cur = 0;
        nbits = 0;
      }
    }
  }

  void writeSigned(int value, int n) => writeUnsigned(value & ((1 << n) - 1), n);

  Uint8List take() {
    if (nbits > 0) {
      out.addByte(cur << (8 - nbits));
      cur = 0;
      nbits = 0;
    }
    return out.toBytes();
  }
}

int _signedBits(int v) {
  // nº de bits (con signo) para representar v
  var n = 1;
  if (v >= 0) {
    while (v >= (1 << (n - 1))) {
      n++;
    }
  } else {
    while (v < -(1 << (n - 1))) {
      n++;
    }
  }
  return n;
}

Uint8List encodeRect(SwfRect r) {
  final nbits = [r.xmin, r.xmax, r.ymin, r.ymax].map(_signedBits).reduce((a, b) => a > b ? a : b);
  final w = _BitWriter();
  w.writeUnsigned(nbits, 5);
  w.writeSigned(r.xmin, nbits);
  w.writeSigned(r.xmax, nbits);
  w.writeSigned(r.ymin, nbits);
  w.writeSigned(r.ymax, nbits);
  return w.take();
}

// ---------------------------------------------------------------- u16/u32 LE

int _u16(Uint8List d, int o) => d[o] | (d[o + 1] << 8);
int _u32(Uint8List d, int o) => d[o] | (d[o + 1] << 8) | (d[o + 2] << 16) | (d[o + 3] << 24);
void _addU16(BytesBuilder b, int v) => b.add([v & 0xff, (v >> 8) & 0xff]);
void _addU32(BytesBuilder b, int v) => b.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);

// ---------------------------------------------------------------- parseo

class SwfFormatException implements Exception {
  final String message;
  SwfFormatException(this.message);
  @override
  String toString() => message;
}

SwfFile parseSwf(Uint8List data) {
  if (data.length < 8) throw SwfFormatException('archivo demasiado corto');
  final sig = String.fromCharCodes(data.sublist(0, 3));
  final comp = switch (sig) {
    'FWS' => SwfCompression.none,
    'CWS' => SwfCompression.zlib,
    'ZWS' => SwfCompression.lzma,
    _ => throw SwfFormatException('no es un SWF (firma «$sig»)'),
  };
  final version = data[3];
  final declaredLen = _u32(data, 4);

  Uint8List body;
  if (comp == SwfCompression.none) {
    body = Uint8List.sublistView(data, 8);
  } else if (comp == SwfCompression.zlib) {
    body = const ZLibDecoder().decodeBytes(data.sublist(8));
  } else {
    throw SwfFormatException('ZWS (LZMA) aún no soportado en esta versión; guárdalo como FWS/CWS desde el origen');
  }

  // RECT
  final nbits = body[0] >> 3;
  final rectBits = 5 + 4 * nbits;
  final rectLen = (rectBits + 7) >> 3;
  final rectRaw = Uint8List.fromList(body.sublist(0, rectLen));
  final br = _BitReader(body, 0);
  br.readUnsigned(5);
  final xmin = br.readSigned(nbits), xmax = br.readSigned(nbits), ymin = br.readSigned(nbits), ymax = br.readSigned(nbits);

  var off = rectLen;
  final frameRateRaw = Uint8List.fromList(body.sublist(off, off + 2));
  final frameRate = body[off + 1] + body[off] / 256.0;
  off += 2;
  final frameCountRaw = Uint8List.fromList(body.sublist(off, off + 2));
  final frameCount = _u16(body, off);
  off += 2;

  final tags = <SwfTag>[];
  while (off + 2 <= body.length) {
    final th = _u16(body, off);
    off += 2;
    final code = th >> 6;
    var len = th & 0x3f;
    var forcedLong = false;
    if (len == 0x3f) {
      if (off + 4 > body.length) break;
      len = _u32(body, off);
      off += 4;
    }
    if (off + len > body.length) break;
    final tagBody = Uint8List.fromList(body.sublist(off, off + len));
    off += len;
    // forma larga forzada: el original usó 0x3f con longitud real < 0x3f
    forcedLong = (th & 0x3f) == 0x3f && len < 0x3f;
    tags.add(SwfTag(code, tagBody, forcedLong: forcedLong));
    if (code == 0) break; // End
  }

  return SwfFile(
    compression: comp,
    version: version,
    frameSize: SwfRect(xmin, xmax, ymin, ymax),
    frameRate: frameRate,
    frameCount: frameCount,
    tags: tags,
    declaredFileLength: declaredLen,
  )
    ..rectRaw = rectRaw
    ..frameRateRaw = frameRateRaw
    ..frameCountRaw = frameCountRaw;
}

// ---------------------------------------------------------------- serialización

Uint8List _buildBody(SwfFile f) {
  final b = BytesBuilder();
  // RECT
  if (!f.headerDirty && f.rectRaw != null) {
    b.add(f.rectRaw!);
  } else {
    b.add(encodeRect(f.frameSize));
  }
  // frameRate
  if (!f.headerDirty && f.frameRateRaw != null) {
    b.add(f.frameRateRaw!);
  } else {
    final intPart = f.frameRate.floor();
    final frac = ((f.frameRate - intPart) * 256).round() & 0xff;
    b.add([frac, intPart & 0xff]);
  }
  // frameCount
  if (!f.headerDirty && f.frameCountRaw != null) {
    b.add(f.frameCountRaw!);
  } else {
    _addU16(b, f.frameCount);
  }
  // tags
  for (final t in f.tags) {
    final len = t.body.length;
    if (len >= 0x3f || t.forcedLong) {
      _addU16(b, (t.code << 6) | 0x3f);
      _addU32(b, len);
    } else {
      _addU16(b, (t.code << 6) | len);
    }
    b.add(t.body);
  }
  return b.toBytes();
}

/// Reempaqueta el SWF. [compression] fuerza FWS/CWS; null conserva el original (ZWS no soportado al
/// guardar: usa CWS). Recalcula FileLength (tamaño total sin comprimir).
Uint8List buildSwf(SwfFile f, {SwfCompression? compression}) {
  var comp = compression ?? f.compression;
  if (comp == SwfCompression.lzma) comp = SwfCompression.zlib; // guardar ZWS aún no soportado
  final body = _buildBody(f);
  final totalLen = 8 + body.length;
  final out = BytesBuilder();
  out.add(swfSignature(comp).codeUnits);
  out.addByte(f.version);
  _addU32(out, totalLen);
  if (comp == SwfCompression.none) {
    out.add(body);
  } else {
    out.add(const ZLibEncoder().encodeBytes(body));
  }
  return out.toBytes();
}

// ---------------------------------------------------------------- nombres de tags

String swfTagName(int code) => _tagNames[code] ?? 'Desconocido ($code)';

const _tagNames = <int, String>{
  0: 'End',
  1: 'ShowFrame',
  2: 'DefineShape',
  4: 'PlaceObject',
  5: 'RemoveObject',
  6: 'DefineBits',
  7: 'DefineButton',
  8: 'JPEGTables',
  9: 'SetBackgroundColor',
  10: 'DefineFont',
  11: 'DefineText',
  12: 'DoAction',
  13: 'DefineFontInfo',
  14: 'DefineSound',
  15: 'StartSound',
  17: 'DefineButtonSound',
  18: 'SoundStreamHead',
  19: 'SoundStreamBlock',
  20: 'DefineBitsLossless',
  21: 'DefineBitsJPEG2',
  22: 'DefineShape2',
  23: 'DefineButtonCxform',
  24: 'Protect',
  26: 'PlaceObject2',
  28: 'RemoveObject2',
  32: 'DefineShape3',
  33: 'DefineText2',
  34: 'DefineButton2',
  35: 'DefineBitsJPEG3',
  36: 'DefineBitsLossless2',
  37: 'DefineEditText',
  39: 'DefineSprite',
  41: 'ProductInfo',
  43: 'FrameLabel',
  45: 'SoundStreamHead2',
  46: 'DefineMorphShape',
  48: 'DefineFont2',
  56: 'ExportAssets',
  57: 'ImportAssets',
  58: 'EnableDebugger',
  59: 'DoInitAction',
  60: 'DefineVideoStream',
  61: 'VideoFrame',
  62: 'DefineFontInfo2',
  64: 'EnableDebugger2',
  65: 'ScriptLimits',
  66: 'SetTabIndex',
  69: 'FileAttributes',
  70: 'PlaceObject3',
  71: 'ImportAssets2',
  73: 'DefineFontAlignZones',
  74: 'CSMTextSettings',
  75: 'DefineFont3',
  76: 'SymbolClass',
  77: 'Metadata',
  78: 'DefineScalingGrid',
  82: 'DoABC',
  83: 'DefineShape4',
  84: 'DefineMorphShape2',
  86: 'DefineSceneAndFrameLabelData',
  87: 'DefineBinaryData',
  88: 'DefineFontName',
  89: 'StartSound2',
  90: 'DefineBitsJPEG4',
  91: 'DefineFont4',
};
