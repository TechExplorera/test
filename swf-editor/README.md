# Editor SWF

Editor de archivos **.swf** (ShockWave Flash) multiplataforma (Linux de escritorio y Android),
con motor propio basado en la *SWF File Format Specification* v19. Núcleo en Dart puro, sin
dependencias de plataforma, operando sobre `Uint8List`.

## Estado

- **Etapa 1 (hecha):** motor SWF + inspector/editor de cabecera + CI.
  - Parseo de firma **FWS/CWS/ZWS**, versión, FileLength, RECT (frame size), frameRate y frameCount.
  - **FWS** (sin comprimir) y **CWS** (zlib) completos: parse y reempaquetado. Conserva los bytes
    crudos de cada tag y de la cabecera, así un archivo sin editar sale **byte a byte idéntico**;
    solo se re-serializa lo editado. FileLength se recalcula al guardar.
  - Lista completa de **tags** con nombres (SWF spec).
  - Editar **dimensiones, FPS, color de fondo** (tag SetBackgroundColor) y guardar como FWS o CWS.
  - Verificado contra un SWF real de **ffmpeg** (round-trip byte a byte) + 8 tests.
- **Pendiente (siguientes etapas):**
  - **Extraer/reemplazar recursos:** imágenes (DefineBits/JPEG2/3/4, Lossless/2), sonidos
    (DefineSound), formas, fuentes, texto, sprites. Con avisos de qué es editable vs solo-lectura.
  - **Gestores de archivos propios** (como en el Reescalador en Android y file_browser en Linux),
    en vez de introducir la ruta a mano.
  - **Vista previa** reproduciendo con **Ruffle** (servidor local + WebView/navegador).
  - **ZWS (LZMA):** lectura (hay decodificador LZMA en `archive`) y escritura.

> Honestidad: editar **ActionScript** (bytecode AVM1/AVM2) a nivel de recompilar desde código
> fuente no está en el alcance; como mucho, desensamblado/inspección en una etapa futura. Ruffle no
> es un render propio: es el reproductor open-source integrado.

## Desarrollo

```bash
cd swf-editor
flutter pub get
flutter test
flutter build linux --release
flutter build apk --release --target-platform android-arm64
```
