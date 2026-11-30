import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'engine/swf.dart';

void main() => runApp(const SwfEditorApp());

class SwfEditorApp extends StatelessWidget {
  const SwfEditorApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Editor SWF',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: const Color(0xFFB4541F), useMaterial3: true, brightness: Brightness.dark),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _pathCtl = TextEditingController();
  SwfFile? _swf;
  String? _loadedPath;
  String _status = '';
  bool _dirty = false;

  Future<void> _open() async {
    final p = _pathCtl.text.trim();
    if (p.isEmpty) return;
    try {
      final bytes = Uint8List.fromList(await File(p).readAsBytes());
      final swf = parseSwf(bytes);
      setState(() {
        _swf = swf;
        _loadedPath = p;
        _dirty = false;
        _status = 'Abierto: ${bytes.length} bytes · ${swf.tags.length} tags';
      });
    } catch (e) {
      setState(() {
        _swf = null;
        _status = 'Error: $e';
      });
    }
  }

  Future<void> _save(SwfCompression? comp) async {
    final swf = _swf;
    if (swf == null) return;
    final src = _loadedPath ?? 'salida.swf';
    final dot = src.lastIndexOf('.');
    final out = '${dot > 0 ? src.substring(0, dot) : src}_editado.swf';
    try {
      final bytes = buildSwf(swf, compression: comp);
      await File(out).writeAsBytes(bytes);
      setState(() {
        _dirty = false;
        _status = 'Guardado: $out (${bytes.length} bytes)';
      });
    } catch (e) {
      setState(() => _status = 'Error al guardar: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final swf = _swf;
    return Scaffold(
      appBar: AppBar(title: const Text('Editor SWF'), actions: [
        if (swf != null)
          PopupMenuButton<SwfCompression?>(
            tooltip: 'Guardar como',
            icon: const Icon(Icons.save),
            onSelected: _save,
            itemBuilder: (_) => const [
              PopupMenuItem(value: null, child: Text('Guardar (misma compresión)')),
              PopupMenuItem(value: SwfCompression.none, child: Text('Guardar como FWS (sin comprimir)')),
              PopupMenuItem(value: SwfCompression.zlib, child: Text('Guardar como CWS (zlib)')),
            ],
          ),
      ]),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Abrir archivo .swf', style: tt.titleMedium),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _pathCtl,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      isDense: true,
                      hintText: '/ruta/al/archivo.swf',
                    ),
                    onSubmitted: (_) => _open(),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(onPressed: _open, icon: const Icon(Icons.folder_open), label: const Text('Abrir')),
              ]),
              if (_status.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_status, style: tt.bodySmall)),
            ]),
          ),
        ),
        if (swf != null) ...[
          _headerCard(swf, cs, tt),
          _tagsCard(swf, cs, tt),
        ],
      ]),
    );
  }

  Widget _headerCard(SwfFile swf, ColorScheme cs, TextTheme tt) {
    final bg = swf.backgroundColor;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Text('Cabecera', style: tt.titleMedium),
            const Spacer(),
            if (_dirty) Chip(label: const Text('editado'), backgroundColor: cs.tertiaryContainer, visualDensity: VisualDensity.compact),
          ]),
          const SizedBox(height: 6),
          _kv('Compresión', swfCompressionName(swf.compression)),
          _kv('Versión', '${swf.version}'),
          _kv('FileLength', '${swf.declaredFileLength} bytes'),
          _kv('Dimensiones', '${swf.widthPx} × ${swf.heightPx} px'),
          _kv('FPS', swf.frameRate.toStringAsFixed(2)),
          _kv('Frames', '${swf.frameCount}'),
          _kv('Fondo', bg == null ? '—' : '#${_hex(bg.$1)}${_hex(bg.$2)}${_hex(bg.$3)}'),
          const Divider(height: 20),
          Text('Editar cabecera', style: tt.labelLarge),
          const SizedBox(height: 8),
          Wrap(spacing: 12, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
            _numField('Ancho', swf.widthPx, (v) => setState(() {
                  swf.setFrameSizePx(v, swf.heightPx);
                  _dirty = true;
                })),
            _numField('Alto', swf.heightPx, (v) => setState(() {
                  swf.setFrameSizePx(swf.widthPx, v);
                  _dirty = true;
                })),
            _numField('FPS', swf.frameRate.round(), (v) => setState(() {
                  swf.setFrameRate(v.toDouble());
                  _dirty = true;
                })),
            OutlinedButton.icon(
              icon: const Icon(Icons.palette),
              label: const Text('Color de fondo'),
              onPressed: () => _editBg(swf),
            ),
          ]),
        ]),
      ),
    );
  }

  Widget _tagsCard(SwfFile swf, ColorScheme cs, TextTheme tt) {
    final counts = <int, int>{};
    for (final t in swf.tags) {
      counts[t.code] = (counts[t.code] ?? 0) + 1;
    }
    final sorted = counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Tags (${swf.tags.length})', style: tt.titleMedium),
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final e in sorted)
              Chip(
                visualDensity: VisualDensity.compact,
                label: Text('${swfTagName(e.key)} ×${e.value}'),
              ),
          ]),
          const Divider(height: 20),
          Text('Secuencia', style: tt.labelLarge),
          const SizedBox(height: 4),
          for (var i = 0; i < swf.tags.length && i < 400; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text('${i.toString().padLeft(3)}  ${swf.tags[i].name}  ·  ${swf.tags[i].length} B',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            ),
        ]),
      ),
    );
  }

  Future<void> _editBg(SwfFile swf) async {
    final bg = swf.backgroundColor ?? (0, 0, 0);
    final ctl = TextEditingController(text: '${_hex(bg.$1)}${_hex(bg.$2)}${_hex(bg.$3)}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Color de fondo (hex RRGGBB)'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(prefixText: '#', border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Aplicar')),
        ],
      ),
    );
    if (ok != true) return;
    final v = int.tryParse(ctl.text.replaceAll('#', '').trim(), radix: 16);
    if (v == null) return;
    setState(() {
      swf.setBackgroundColor((v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff);
      _dirty = true;
    });
  }

  Widget _numField(String label, int value, void Function(int) onChanged) {
    final ctl = TextEditingController(text: '$value');
    return SizedBox(
      width: 110,
      child: TextField(
        controller: ctl,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder()),
        onSubmitted: (s) {
          final v = int.tryParse(s.trim());
          if (v != null && v > 0) onChanged(v);
        },
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(children: [
          SizedBox(width: 120, child: Text(k, style: const TextStyle(fontWeight: FontWeight.w600))),
          Expanded(child: Text(v)),
        ]),
      );

  String _hex(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();
}
