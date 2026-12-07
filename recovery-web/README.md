# Recovery Web — Galaxy A25 5G (SM-A256E, `a25x`)

Recovery sin pantalla que se controla desde el navegador del PC por USB.
Se construye sobre el **recovery oficial de Samsung** (`A256EXXU7CYE1`): kernel, dtb, dtbo e init
son los originales; solo se sustituye `/system/bin/recovery` por `rweb`.

## Estado
| Parte | Estado |
|---|---|
| Daemon `rweb` (Go, estático arm64) | Compila; API probada en PC (modo `-dev`) |
| DHCP mínimo | Test unitario OK |
| Empaquetado | Reconstruye el stock byte a byte; imagen verificada |
| Arranque en el teléfono | v0.1 probado: arranca, red USB y panel funcionan |
| Salir de recovery / fastbootd | v0.2: limpia el BCB de `misc` y cede fastbootd/OTA/borrados al recovery stock (sin probar) |
| SELinux | Dominio `recovery` marcado permissive en `/sepolicy` (el resto sigue enforcing) |

## Funciones del panel (`http://192.168.90.1`)
- Info del dispositivo y backup rápido (EFS, sec_efs, param, boot, vbmeta, dtbo…)
- Particiones: backup (descarga) y flasheo de `.img` (con confirmación, control de tamaño y de compresión)
- Explorador de archivos con descarga y subida
- Terminal root (`sh -c`)
- Logs: rweb, dmesg, last_kmsg/pstore, getprop
- Reinicio: sistema, recovery, download, fastbootd, apagar
- Recovery stock de Samsung: menú en pantalla, borrar caché, restablecer de fábrica

## fastbootd (v0.4)
El recovery de Samsung solo permite fastbootd si el bootloader le pasa un "fastbootd token"
en `/proc/cmdline`, cosa que los equipos de venta no hacen. rweb arranca el `fastbootd` del
ramdisk directamente, usando las reglas de USB del init.rc stock (`sys.usb.config=fastboot`).
- **Desde el panel**: *Reinicio y avanzado* → *Entrar en fastbootd ahora* (sin reiniciar).
- **Reiniciando**: botón *Reiniciar a fastbootd*, `adb reboot fastboot` o `fastboot reboot fastboot`.
- Mientras está activo, el USB es fastboot y el panel no responde.
  Para volver: `fastboot reboot recovery`. Para el sistema: `fastboot reboot`.
- En Windows hace falta el driver USB de Google (18D1:4EE0).
- fastbootd exige bootloader desbloqueado (`ro.boot.flash.locked=0`).

## Alternativa: recovery STOCK con "Enter fastboot" reactivado
`dist/recovery-stock-fastboot.tar.md5`: el recovery oficial de Samsung (menú en pantalla,
SELinux y política intactos) con un único cambio de 8 bytes en `/system/bin/recovery`.

El recovery comprueba si `/proc/cmdline` contiene `androidboot.fastbootd=true`
(función en `0xf69c0` en A256EXXU7CYE1) y solo entonces permite fastbootd. La función se
sustituye por `mov w0, #1; ret`. Se usa en tres sitios, todos de fastboot: la decisión de
arranque, la entrada al modo (que además exige `verifiedbootstate=orange`, es decir,
bootloader desbloqueado) y la pantalla "Android Fastboot".

`tools/stock_fastboot.py` localiza la función por su contenido (mensaje del token y la
constante de `androidboot.fastbootd=true`), no por dirección, así que sirve para otras
versiones del firmware: `python3 tools/stock_fastboot.py recovery.img.lz4 out`.

## Kit de fastbootd: binario + librerías + init (`tools/fastbootd_kit.py`)
Extrae del recovery stock el `fastbootd` de Samsung con **todo** lo que necesita para
funcionar, lo verifica y lo puede inyectar en otro recovery (uno al que le falte, o TWRP).

```bash
pip install lz4 pyelftools
python3 tools/fastbootd_kit.py extract <recovery.img(.lz4) stock> out   # crea out/kit y out/fastbootd-kit.tar.gz
python3 tools/fastbootd_kit.py check   <recovery.img>                   # ¿tiene fastbootd completo?
python3 tools/fastbootd_kit.py inject  out/kit <recovery.img> out2      # añade lo que falte -> recovery.img + .tar.md5
```

Contenido del kit en A256EXXU7CYE1 (41 archivos, ~11 MB), calculado leyendo los `DT_NEEDED`
de forma recursiva, no a mano:
- `/system/bin/fastbootd` y `linker64` + `/system/etc/ld.config.txt`.
- 35 librerías NEEDED: `libfs_mgr`, `liblp`, `libgsi`, `libsparse`, `libext4_utils`, `libbootloader_message`,
  `libasyncio`, `libprotobuf-cpp-lite`, `libhidlbase`, `libselinux`, `libfec`, `libcrypto`,
  `android.hardware.{boot@1.0/1.1, fastboot@1.0/1.1, health@1.0/2.0}`, `libc/libm/libdl/ld-android`, etc.
- HAL passthrough que carga con `dlopen` (no salen en NEEDED):
  `hw/android.hardware.fastboot@1.1-impl-mock.s5e8825.so` y `hw/android.hardware.health@2.0-impl-default.so`.
  El A25 no es A/B: el stock no trae HAL de boot control y fastbootd funciona sin él.
- `fastbootd.rc`: servicio `fastbootd` (`seclabel u:r:fastbootd:s0`), montaje functionfs en
  `/dev/usb-ffs/fastboot` y los triggers `sys.usb.config=fastboot` (configfs y android_usb, PID 4EE0).
- `manifest.json`: ruta, motivo, permisos, uid/gid, sha256 y NEEDED de cada archivo.

`inject` no sobrescribe archivos existentes con otro contenido (los lista como conflicto) y solo
añade las líneas de init que el destino no tenga. Opciones:
- `--isolate`: librerías del kit en `/system/fastbootd/lib64` + `setenv LD_LIBRARY_PATH` en el servicio,
  para no pisar las del destino (TWRP). libc/libm/libdl/ld-android se usan siempre las del destino.
- `--seclabel u:r:recovery:s0`: si la sepolicy del destino no tiene el dominio `fastbootd`.
- `--force`: sobrescribe los conflictos con la versión del kit.

Probado en PC (no en el teléfono): a un recovery stock se le quitaron `fastbootd`, 5 librerías y 3 reglas
de init; `inject` restauró exactamente esos 6 archivos (idénticos byte a byte, mismos permisos) y esas
3 reglas, y `check` lo da por completo. Sobre el stock intacto no cambia nada. `--isolate` también
pasa `check`. Lo de TWRP con `--isolate` falta probarlo en el dispositivo.

Para que fastbootd se use, el recovery tiene que permitir entrar: en el stock de Samsung eso
requiere el parche de `stock_fastboot.py` (arriba) o arrancarlo desde rweb.

## Pestaña Super (v0.3)
Lee los metadatos LP de `super` y permite **backup** y **flasheo** de cada partición lógica
(`system`, `product`, `vendor`, `odm`, `vendor_dlkm`). Escribe la imagen dentro del espacio ya
asignado, sin tocar los metadatos. Acepta EROFS, ext4 o f2fs en formato raw; rechaza imágenes
sparse, comprimidas o mayores que la partición. También muestra los flags de `vbmeta`
(para arrancar con particiones modificadas hace falta la verificación desactivada, flag 2).

## System y product optimizados (debloat)
Firmware `A256EXXU7CYE1`, lista conservadora en `debloat/`:

| Imagen | Original | Optimizada |
|---|---|---|
| system | 6492 MiB | 3815 MiB (EROFS lz4hc, 27 apps menos) |
| product | 1826 MiB | 1145 MiB (EROFS lz4hc, sin DuoStub) |

Quitadas: Facebook (3), OneDrive, Link to Windows (2), AR Emoji (4), telemetría y diagnóstico
(DiagMon, DeviceQualityAgent, PhoneErrService, SilentLog, DsmsAPK, knoxanalyticsagent, HdmApk,
IpsGeofence), KnoxGuard, KLMSAgent, pruebas de fábrica (2), salvapantallas (2), EasterEgg,
KidsHome_Installer, GearManagerStub, DuoStub. No se toca Knox Core, cámara, teclado, OTA ni Google.

Proceso (`tools/build_partition.sh`), verificado archivo por archivo:
1. `erofs_meta.py dump`: dueño, permisos y xattrs (SELinux, capabilities) del original.
2. Extracción con `fsck.erofs --preserve` y eliminación de las rutas de la lista.
3. `erofs_meta.py apply`: restaura los metadatos (fsck.erofs no extrae xattrs).
4. `mkfs.erofs -zlz4hc,12`.
5. Verificación: 0 diferencias de metadatos con el original (salvo lo eliminado; los permisos
   de symlinks no cuentan, Linux los ignora), contenido idéntico, `fsck.erofs` correcto.

El workflow `.github/workflows/build-debloat.yml` hace lo mismo en GitHub y publica las imágenes
como artifact. Necesita el secret `FIRMWARE_URL` (enlace de descarga del ZIP del firmware).

### Flashear
1. Recovery Web → **Super**: comprueba que `vbmeta` tiene la verificación desactivada.
2. **Backup** de `system` y `product` (o conserva el firmware para reflashear con Odin).
3. **Flashear** `system.img` y `product.img`.
4. Reinicia a sistema. El primer arranque tarda más (Android reconstruye la lista de paquetes).
Para volver atrás: flashea los backups desde la pestaña Super, o el firmware completo con Odin.

## Orden de arranque (BCB)
Android y el bootloader se comunican con el recovery a través de los primeros 2048 bytes de la partición `misc`.
Mientras ahí haya `boot-recovery` o `boot-fastboot`, el teléfono arranca recovery en cada reinicio.
- Al arrancar, si el BCB pide fastbootd, una OTA o un borrado (`--fastboot`, `--wipe_data`, `--update_package`…), rweb cede el control al recovery de Samsung, que sabe hacerlo y limpia el BCB al terminar.
- Todos los botones de reinicio limpian el BCB antes de reiniciar.
- En *Reinicio y avanzado* se puede leer y limpiar el BCB a mano.

## Requisitos
- Bootloader desbloqueado y `vbmeta` con verificación desactivada (ya lo tienes si usaste TWRP).
- Firmware instalado `A256EXXU7CYE1` (bootloader U7).

## Instalación (Odin)
1. Apaga y entra en modo Download (Vol+ y Vol− a la vez, y conecta el cable USB).
2. Odin → **AP** → `out/recovery.tar.md5`. Desmarca *Auto Reboot* → Start.
3. Mantén **Vol+ y Power** hasta que entre en recovery. Si no entras directamente, Samsung puede restaurar el recovery stock al arrancar el sistema.
4. Conecta el USB al PC y abre `http://192.168.90.1`. El PC recibe la IP 192.168.90.2 por DHCP.
   - Windows: RNDIS se instala solo gracias a los descriptores MS OS. Si no, instala el driver "Remote NDIS compatible device".
   - Linux: funciona directamente. macOS no soporta RNDIS.
5. La pantalla del móvil puede quedar en negro: es lo esperado.

## Volver atrás
Odin → AP → `out/stock-recovery-A256EXXU7CYE1.tar.md5`, o reflashea tu TWRP.

## Compilar
```bash
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o build/rweb-arm64 ./cmd/rweb
pip install lz4
python3 tools/build_recovery.py <recovery.img o .img.lz4 stock> build/rweb-arm64 out
```
Prueba en PC: `go run ./cmd/rweb -dev -root /ruta/con/dev-parts -listen 127.0.0.1:8080`.

## SELinux
`rweb` corre con el contexto `u:r:recovery:s0` del init stock, que en la política de Samsung es *enforcing*.
`tools/sepolicy_permissive.c` (contra libsepol estática) marca solo ese dominio como permissive, igual que TWRP:
```bash
gcc -O2 -I libsepol/include -I libsepol/src tools/sepolicy_permissive.c libsepol/src/libsepol.a -o build/sepolicy_permissive
build/sepolicy_permissive <ramdisk>/sepolicy build/sepolicy.patched recovery
python3 tools/build_recovery.py <stock> build/rweb-arm64 out --sepolicy build/sepolicy.patched
```
libsepol se compila con `make -C libsepol/src DISABLE_CIL=y libsepol.a`.

## Seguridad
- El panel solo escucha en la interfaz USB.
- Las acciones de escritura exigen POST con la cabecera `X-RWeb`, lo que impide que otra web abierta las dispare.
- Flasheo y borrado piden confirmación escrita.

## Descargas (carpeta `dist/`)
| Archivo | Uso |
|---|---|
| [`recovery.tar.md5`](https://github.com/TechExplorera/test/raw/recovery-web/recovery-web/dist/recovery.tar.md5) | Recovery Web para Odin (AP) |
| [`stock-recovery-A256EXXU7CYE1.tar.md5`](https://github.com/TechExplorera/test/raw/recovery-web/recovery-web/dist/stock-recovery-A256EXXU7CYE1.tar.md5) | Recovery oficial de Samsung (`recovery.img.lz4` sin modificar) para volver atrás |
| [`SHA256SUMS`](dist/SHA256SUMS) | Hashes para comprobar la descarga |
