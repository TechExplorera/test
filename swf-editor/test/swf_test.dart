import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:swf_editor/engine/swf.dart';

void main() {
  // Fixture real hecho por ffmpeg (no por nuestro propio escritor): FWS v6, 32×24, 1 fps, 1 frame.
  final fws = Uint8List.fromList(File('test/fixtures/ffmpeg_fws.swf').readAsBytesSync());

  test('parsea el SWF real de ffmpeg', () {
    final f = parseSwf(fws);
    expect(f.compression, SwfCompression.none);
    expect(f.version, 6);
    expect(f.declaredFileLength, fws.length);
    expect(f.widthPx, 32);
    expect(f.heightPx, 24);
    expect(f.frameRate, closeTo(1.0, 0.001));
    expect(f.frameCount, 1);
    expect(f.tags.any((t) => t.code == 60), isTrue, reason: 'debe tener DefineVideoStream');
    expect(f.tags.last.code, 0, reason: 'termina en End');
    expect(f.tags.firstWhere((t) => t.code == 60).length, 10);
  });

  test('round-trip FWS byte a byte idéntico', () {
    final out = buildSwf(parseSwf(fws));
    expect(out, orderedEquals(fws));
  });

  test('CWS: descomprime y reproduce la misma cabecera/tags', () {
    // Construimos un CWS independiente (zlib del cuerpo real) y comprobamos que lo leemos igual.
    final body = fws.sublist(8);
    final comp = const ZLibEncoder().encodeBytes(body);
    final cws = BytesBuilder()
      ..add('CWS'.codeUnits)
      ..addByte(fws[3])
      ..add([fws[4], fws[5], fws[6], fws[7]])
      ..add(comp);
    final f = parseSwf(cws.toBytes());
    expect(f.compression, SwfCompression.zlib);
    expect(f.widthPx, 32);
    expect(f.frameCount, 1);
    // Reempaquetado como FWS reproduce el original byte a byte.
    expect(buildSwf(f, compression: SwfCompression.none), orderedEquals(fws));
  });

  test('CWS round-trip vuelve a descomprimir al mismo cuerpo', () {
    final f = parseSwf(fws);
    final cws = buildSwf(f, compression: SwfCompression.zlib);
    expect(String.fromCharCodes(cws.sublist(0, 3)), 'CWS');
    final back = parseSwf(cws);
    expect(buildSwf(back, compression: SwfCompression.none), orderedEquals(fws));
  });

  test('editar frameRate y tamaño se refleja al reparsear', () {
    final f = parseSwf(fws)
      ..setFrameRate(24)
      ..setFrameSizePx(100, 80);
    final back = parseSwf(buildSwf(f));
    expect(back.frameRate, closeTo(24, 0.01));
    expect(back.widthPx, 100);
    expect(back.heightPx, 80);
    expect(back.frameCount, 1); // no tocado
  });

  test('color de fondo: inserta/edita SetBackgroundColor', () {
    final f = parseSwf(fws);
    f.setBackgroundColor(0x12, 0x34, 0x56);
    final back = parseSwf(buildSwf(f));
    expect(back.backgroundColor, (0x12, 0x34, 0x56));
    // editar de nuevo no duplica el tag
    back.setBackgroundColor(1, 2, 3);
    expect(back.tags.where((t) => t.code == 9).length, 1);
  });

  test('encodeRect round-trip', () {
    const r = SwfRect(-123, 4567, 0, 8912);
    final bytes = encodeRect(r);
    // reparsear vía un SWF mínimo editado
    final f = parseSwf(fws)..frameSize = r;
    f.headerDirty = true;
    final back = parseSwf(buildSwf(f));
    expect(back.frameSize.xmin, -123);
    expect(back.frameSize.xmax, 4567);
    expect(back.frameSize.ymax, 8912);
    expect(bytes.isNotEmpty, isTrue);
  });

  test('no-SWF lanza excepción', () {
    expect(() => parseSwf(Uint8List.fromList('no es swf!!'.codeUnits)), throwsA(isA<SwfFormatException>()));
  });
}
