#!/usr/bin/env python3
"""Kit de fastbootd extraído del recovery STOCK de Samsung, con todo lo que necesita.

Subcomandos:
  extract STOCK_recovery.img(.lz4) OUT_DIR
      Saca /system/bin/fastbootd y su cierre completo de dependencias:
      librerías NEEDED (recursivo), HAL passthrough que carga con dlopen
      (fastboot, health, boot) y sus dependencias, linker64, ld.config.txt
      y las reglas de init (servicio + USB/functionfs). Genera OUT_DIR/kit/,
      OUT_DIR/kit/manifest.json y OUT_DIR/fastbootd-kit.tar.gz.

  check RECOVERY.img(.lz4)
      Comprueba si un recovery tiene fastbootd funcional: binario, todas las
      librerías resueltas, HAL de fastboot, reglas de init, functionfs y el
      dominio SELinux del servicio en /sepolicy.

  inject KIT_DIR RECOVERY.img(.lz4) OUT_DIR [--force] [--isolate] [--seclabel CTX]
      Añade al ramdisk lo que le falte del kit y reconstruye recovery.img y
      recovery.tar.md5 (Odin, AP). Por defecto NO sobrescribe archivos que ya
      existan con otro contenido (los lista como conflicto).
        --force     sobrescribe los conflictos con la versión del kit.
        --isolate   pone las librerías del kit en /system/fastbootd/lib64 y
                    arranca fastbootd con LD_LIBRARY_PATH apuntando ahí, para
                    no pisar las del recovery destino (p. ej. TWRP). libc, libm,
                    libdl y ld-android siempre son las del destino (van ligadas
                    a su linker64).
        --seclabel  contexto para el servicio si el destino no tiene el dominio
                    fastbootd en su sepolicy (p. ej. u:r:recovery:s0).

Formato soportado: boot image v2 con ramdisk LZ4 legacy (recovery de Samsung).
Requiere: pip install lz4 pyelftools
"""
import argparse, hashlib, io, json, os, re, sys, tarfile, time
import importlib.util
from elftools.elf.elffile import ELFFile
from elftools.elf.dynamic import DynamicSection

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('br', os.path.join(HERE, 'build_recovery.py'))
br = importlib.util.module_from_spec(spec); spec.loader.exec_module(br)

BIN = 'system/bin/fastbootd'
LIBDIRS = ['system/lib64', 'vendor/lib64', 'system_ext/lib64', 'odm/lib64']
HAL_RE = re.compile(r'^android\.hardware\.(fastboot|health|boot)@[\d.]+-impl.*\.so$')
# Van con el linker del destino: nunca se aíslan.
CORE = {'libc.so', 'libm.so', 'libdl.so', 'ld-android.so'}
ISO_DIR = 'system/fastbootd/lib64'
EXTRA = ['system/bin/linker64', 'system/etc/ld.config.txt']
S_IFMT, S_IFDIR, S_IFREG, S_IFLNK = 0o170000, 0o040000, 0o100000, 0o120000


# ---------- ramdisk ----------
def open_recovery(path):
    hdr, ps, parts = br.parse_boot(br.load(path))
    ents = br.cpio_parse(br.lz4_legacy_decompress(parts['ramdisk']))
    return hdr, ps, parts, ents


def index(ents):
    return {e[0]: e for e in ents}


def is_reg(e):
    return e[1]['mode'] & S_IFMT == S_IFREG


def resolve(fs, path, depth=0):
    """Ruta real dentro del ramdisk siguiendo symlinks (None si no existe)."""
    e = fs.get(path)
    if e is None or depth > 8:
        return None
    if e[1]['mode'] & S_IFMT == S_IFLNK:
        t = e[2].decode()
        t = t[1:] if t.startswith('/') else os.path.join(os.path.dirname(path), t)
        return resolve(fs, os.path.normpath(t), depth + 1)
    return path


def needed(data):
    try:
        elf = ELFFile(io.BytesIO(data))
    except Exception:
        return []
    out = []
    for s in elf.iter_sections():
        if isinstance(s, DynamicSection):
            out += [t.needed for t in s.iter_tags() if t.entry.d_tag == 'DT_NEEDED']
    return out


def find_lib(fs, name, extra_dirs=()):
    for d in list(extra_dirs) + LIBDIRS:
        p = resolve(fs, f'{d}/{name}')
        if p:
            return p
    return None


def hal_impls(fs):
    return sorted(p for p in fs if any(p.startswith(d + '/hw/') for d in LIBDIRS)
                  and HAL_RE.match(os.path.basename(p)))


def closure(fs, extra_dirs=()):
    """Devuelve ({ruta: motivo}, {lib_faltante: quién_la_pide})."""
    queue = [(BIN, 'binario')] + [(h, 'HAL passthrough (dlopen)') for h in hal_impls(fs)]
    got, missing = {}, {}
    while queue:
        p, why = queue.pop(0)
        if p in got:
            continue
        got[p] = why
        for n in needed(fs[p][2]):
            q = find_lib(fs, n, extra_dirs)
            if q:
                queue.append((q, f'NEEDED por {os.path.basename(p)}'))
            else:
                missing.setdefault(n, os.path.basename(p))
    return got, missing


# ---------- init.rc ----------
def rc_sections(text):
    """[(cabecera, [líneas])] de un .rc de init."""
    secs, cur = [], None
    for line in text.splitlines():
        s = line.strip()
        if not line[:1].isspace() and re.match(r'^(on|service|import)\s', s):
            cur = (s, [])
            secs.append(cur)
        elif cur is not None and s and not s.startswith('#'):
            cur[1].append(s)
    return secs


def rc_files(fs):
    return [p for p in sorted(fs) if p.endswith('.rc') and is_reg(fs[p])]


def sec_key(head):
    return ' '.join(head.split()[:2]) if head.startswith('service ') else head


def fastboot_rc(fs):
    """Extrae del init stock solo lo que hace falta para fastbootd."""
    out = []
    for p in rc_files(fs):
        for head, body in rc_sections(fs[p][2].decode(errors='replace')):
            if head.startswith('service fastbootd') or (head.startswith('on ') and 'fastboot' in head):
                out.append((head, body, p))
            elif head.startswith('on '):
                lines = [l for l in body if 'fastboot' in l]
                if lines:
                    out.append((head, lines, p))
    return out


def rc_text(secs):
    t = '# Generado por fastbootd_kit.py a partir del init del recovery stock\n'
    for head, body, src in secs:
        t += f'\n# origen: /{src}\n{head}\n' + ''.join(f'    {l}\n' for l in body)
    return t


def target_rc(fs):
    """sección -> set(líneas), juntando todos los .rc del destino."""
    m = {}
    for p in rc_files(fs):
        for head, body in rc_sections(fs[p][2].decode(errors='replace')):
            m.setdefault(sec_key(head), set()).update(body)
    return m


# ---------- comprobación ----------
def check_fs(fs, extra_dirs=()):
    if BIN not in fs:
        return False, ['FALTA /system/bin/fastbootd']
    ok, rep = True, []
    got, missing = closure(fs, extra_dirs)
    rep.append(f'cierre: {len(got)} archivos (binario + librerías + HAL)')
    for n, who in sorted(missing.items()):
        ok = False
        rep.append(f'FALTA librería {n} (la pide {who})')
    if not any('fastboot' in os.path.basename(h) for h in hal_impls(fs)):
        rep.append('AVISO: no hay HAL de fastboot passthrough (fastbootd arranca, pero sin '
                   'comandos OEM ni variables del HAL)')
    rc = target_rc(fs)
    alltxt = '\n'.join(l for v in rc.values() for l in v) + '\n' + '\n'.join(rc)
    for need, what in [('service fastbootd', 'servicio fastbootd en init'),
                       ('/dev/usb-ffs/fastboot', 'montaje functionfs de fastboot'),
                       ('sys.usb.config=fastboot', 'trigger sys.usb.config=fastboot')]:
        if need not in alltxt:
            ok = False
            rep.append(f'FALTA {what}')
    labels = [l.split()[1] for l in rc.get('service fastbootd', ()) if l.startswith('seclabel')]
    label = labels[0] if labels else None
    sp = fs.get('sepolicy')
    if label and sp is not None:
        dom = label.split(':')[2]
        if dom.encode() not in sp[2]:
            ok = False
            rep.append(f'FALTA el dominio SELinux "{dom}" en /sepolicy (usa --seclabel)')
    env = [l for l in rc.get('service fastbootd', ()) if l.startswith('setenv LD_LIBRARY_PATH')]
    rep.append(f'seclabel del servicio: {label or "ninguno"}' + (f'; {env[0]}' if env else ''))
    return ok, rep


# ---------- extract ----------
def cmd_extract(a):
    _, _, _, ents = open_recovery(a.stock)
    fs = index(ents)
    if BIN not in fs:
        sys.exit('este recovery no contiene /system/bin/fastbootd')
    got, missing = closure(fs)
    if missing:
        sys.exit(f'dependencias sin resolver en el propio stock: {missing}')
    files = dict(got)
    for p in EXTRA:
        rp = resolve(fs, p)
        if rp:
            files.setdefault(rp, 'entorno de ejecución')
    kit = os.path.join(a.out, 'kit')
    os.makedirs(kit, exist_ok=True)
    man = {'fuente': os.path.basename(a.stock), 'archivos': [], 'rc': 'fastbootd.rc'}
    for p in sorted(files):
        e = fs[p]
        dst = os.path.join(kit, 'root', p)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        open(dst, 'wb').write(e[2])
        man['archivos'].append({'ruta': p, 'motivo': files[p], 'modo': oct(e[1]['mode'] & 0o7777),
                                'uid': e[1]['uid'], 'gid': e[1]['gid'], 'tamaño': len(e[2]),
                                'sha256': hashlib.sha256(e[2]).hexdigest(), 'needed': needed(e[2])})
    secs = fastboot_rc(fs)
    open(os.path.join(kit, 'fastbootd.rc'), 'w').write(rc_text(secs))
    ctx = []
    for p in sorted(fs):
        if p.endswith('file_contexts') and is_reg(fs[p]):
            ctx += [f'{l}    # {p}' for l in fs[p][2].decode(errors='replace').splitlines()
                    if re.search(r'fastboot|usb-ffs|functionfs', l)]
    open(os.path.join(kit, 'file_contexts.fastbootd'), 'w').write('\n'.join(ctx) + '\n')
    sp = fs.get('sepolicy')
    man['sepolicy_tiene_fastbootd'] = bool(sp and b'fastbootd' in sp[2])
    json.dump(man, open(os.path.join(kit, 'manifest.json'), 'w'), indent=1, ensure_ascii=False)

    tgz = os.path.join(a.out, 'fastbootd-kit.tar.gz')
    with tarfile.open(tgz, 'w:gz') as t:
        t.add(kit, arcname='fastbootd-kit')
    print(f'{len(files)} archivos en {kit}/root ({sum(len(fs[p][2]) for p in files)} bytes)')
    for f in man['archivos']:
        print(f"  /{f['ruta']:<62} {f['motivo']}")
    print(f'reglas init: {len(secs)} secciones -> {kit}/fastbootd.rc')
    print(f'{tgz}: sha256={hashlib.sha256(open(tgz, "rb").read()).hexdigest()}')


# ---------- check ----------
def cmd_check(a):
    _, _, _, ents = open_recovery(a.recovery)
    ok, rep = check_fs(index(ents), [ISO_DIR])
    print('\n'.join(rep))
    print('RESULTADO:', 'fastbootd completo' if ok else 'INCOMPLETO')
    sys.exit(0 if ok else 1)


# ---------- inject ----------
def add_entry(ents, fs, path, data, mode, uid=0, gid=0):
    now = int(time.time())
    parts = path.split('/')
    for i in range(1, len(parts)):
        d = '/'.join(parts[:i])
        if d not in fs:
            e = [d, {f: 0 for f in br.FIELDS} | {'mode': S_IFDIR | 0o755, 'nlink': 2, 'mtime': now}, b'']
            ents.append(e); fs[d] = e
    if path in fs:
        fs[path][2] = data
        fs[path][1] = dict(fs[path][1], mode=S_IFREG | mode, mtime=now)
    else:
        e = [path, {f: 0 for f in br.FIELDS} | {'mode': S_IFREG | mode, 'uid': uid, 'gid': gid,
                                                'nlink': 1, 'mtime': now}, data]
        ents.append(e); fs[path] = e


def cmd_inject(a):
    man = json.load(open(os.path.join(a.kit, 'manifest.json')))
    hdr, ps, parts, ents = open_recovery(a.recovery)
    fs = index(ents)
    added, same, conflicts, forced = [], [], [], []
    for f in man['archivos']:
        data = open(os.path.join(a.kit, 'root', f['ruta']), 'rb').read()
        if hashlib.sha256(data).hexdigest() != f['sha256']:
            sys.exit(f'kit dañado: {f["ruta"]}')
        name, dst = os.path.basename(f['ruta']), f['ruta']
        if f['ruta'] in EXTRA and resolve(fs, dst):
            continue  # el destino ya trae su linker/config
        if a.isolate and dst.endswith('.so') and '/hw/' not in dst:
            if name in CORE:
                continue
            dst = f'{ISO_DIR}/{name}'
        cur = resolve(fs, dst)
        if cur and fs[cur][2] == data:
            same.append(dst); continue
        if cur and not a.force:
            conflicts.append(dst); continue
        (forced if cur else added).append(dst)
        add_entry(ents, fs, cur or dst, data, int(f['modo'], 8), f['uid'], f['gid'])

    # Reglas de init: solo lo que el destino no tenga ya
    have = target_rc(fs)
    out_secs = []
    for head, body in rc_sections(open(os.path.join(a.kit, man['rc'])).read()):
        key = sec_key(head)
        svc = key == 'service fastbootd'
        if svc and key in have:
            continue
        lines = [l for l in body if l not in have.get(key, set())]
        if svc:
            if a.seclabel:
                lines = [l for l in lines if not l.startswith('seclabel')] + [f'seclabel {a.seclabel}']
            if a.isolate:
                lines.append(f'setenv LD_LIBRARY_PATH /{ISO_DIR}')
        if lines:
            out_secs.append((head, lines, 'kit'))
    rc_path = 'system/etc/init/fastbootd-kit.rc'
    if out_secs:
        add_entry(ents, fs, rc_path, rc_text(out_secs).encode(), 0o644)

    ok, rep = check_fs(fs, [ISO_DIR] if a.isolate else [])
    print(f'añadidos: {len(added)}  idénticos: {len(same)}  sobrescritos: {len(forced)}  '
          f'conflictos sin tocar: {len(conflicts)}')
    for tag, lst in [('  +', added), ('  !', forced), ('  conflicto:', conflicts)]:
        for p in lst:
            print(tag, p)
    print(f'reglas init añadidas: {len(out_secs)} secciones' + (f' en /{rc_path}' if out_secs else ''))
    print('\n'.join(rep))
    if not ok and not a.allow_incomplete:
        sys.exit('el resultado no tiene fastbootd completo; revisa conflictos (--force/--isolate) '
                 'o --seclabel. Para generarlo igualmente: --allow-incomplete')

    new_cpio = br.cpio_write(ents)
    parts['ramdisk'] = br.lz4_legacy_compress(new_cpio)
    assert br.lz4_legacy_decompress(parts['ramdisk']) == new_cpio
    img = br.build_boot(hdr, ps, parts)
    if len(img) > a.max_size:
        sys.exit(f'la imagen ({len(img)}) supera la partición ({a.max_size})')
    _, _, p2 = br.parse_boot(img)
    fs2 = index(br.cpio_parse(br.lz4_legacy_decompress(p2['ramdisk'])))
    assert all(fs2[k][2] == fs[k][2] for k in fs), 'verificación del ramdisk fallida'
    assert p2['kernel'] == parts['kernel'] and p2['dtb'] == parts['dtb']

    os.makedirs(a.out, exist_ok=True)
    ip = os.path.join(a.out, 'recovery.img')
    open(ip, 'wb').write(img)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w', format=tarfile.USTAR_FORMAT) as t:
        ti = tarfile.TarInfo('recovery.img')
        ti.size, ti.mode, ti.mtime = len(img), 0o644, int(time.time())
        t.addfile(ti, io.BytesIO(img))
    tar = buf.getvalue()
    tp = os.path.join(a.out, 'recovery.tar.md5')
    open(tp, 'wb').write(tar + f'{hashlib.md5(tar).hexdigest()}  recovery.tar\n'.encode())
    print(f'{ip}: {len(img)} bytes sha256={hashlib.sha256(img).hexdigest()}')
    print(f'{tp}: sha256={hashlib.sha256(open(tp, "rb").read()).hexdigest()}')


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    e = sub.add_parser('extract'); e.add_argument('stock'); e.add_argument('out')
    c = sub.add_parser('check'); c.add_argument('recovery')
    i = sub.add_parser('inject'); i.add_argument('kit'); i.add_argument('recovery'); i.add_argument('out')
    i.add_argument('--force', action='store_true')
    i.add_argument('--isolate', action='store_true')
    i.add_argument('--seclabel')
    i.add_argument('--allow-incomplete', action='store_true')
    i.add_argument('--max-size', type=int, default=100663296)
    a = ap.parse_args()
    {'extract': cmd_extract, 'check': cmd_check, 'inject': cmd_inject}[a.cmd](a)


if __name__ == '__main__':
    main()
