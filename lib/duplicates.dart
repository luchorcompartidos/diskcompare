import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'format.dart';
import 'scanner.dart';

/// Un grupo de archivos repetidos: todos del mismo tamaño
/// (y, si [verified], con el mismo contenido).
class DupGroup {
  final int size;
  final List<Node> files;
  final bool verified;
  DupGroup(this.size, this.files, this.verified);

  /// Lo que se liberaría dejando una sola copia.
  int get wasted => size * (files.length - 1);

  /// Todos se llaman igual (sin distinguir mayúsculas).
  bool get sameName {
    final n = files.first.name.toLowerCase();
    return files.every((f) => f.name.toLowerCase() == n);
  }
}

/// Archivos con el mismo tamaño (candidatos). Ignora los de 0 bytes.
List<DupGroup> sizeGroups(Node root) {
  final bySize = <int, List<Node>>{};
  final stack = <Node>[root];
  while (stack.isNotEmpty) {
    final n = stack.removeLast();
    for (final c in n.children) {
      if (c.isDir) {
        stack.add(c);
      } else if (c.size > 0) {
        (bySize[c.size] ??= <Node>[]).add(c);
      }
    }
  }
  final out = [
    for (final e in bySize.entries)
      if (e.value.length > 1) DupGroup(e.key, e.value, false)
  ];
  sortGroups(out);
  return out;
}

void sortGroups(List<DupGroup> g) => g.sort((a, b) {
      final w = b.wasted.compareTo(a.wasted);
      return w != 0 ? w : b.size.compareTo(a.size);
    });

// ---------------------------------------------------------------------------
// Verificación por contenido (en un isolate aparte)
// ---------------------------------------------------------------------------

const _part = 64 * 1024; // primero se compara el principio y el final de cada archivo
const _chunk = 1024 * 1024;

/// Huella de 128 bits (dos cálculos de 64 bits distintos) sin paquetes externos.
/// No es criptográfica, pero dos archivos distintos con la misma huella es prácticamente imposible.
class _Hasher {
  int _a = 0x4BF29CE484222325;
  int _b = 0x2545F4914F6CDD1D;
  int _len = 0;
  static const _p1 = 0x100000001B3;
  static const _p2 = 0x5BD1E9955BD1E995;

  void add(Uint8List buf, int n) {
    final words = n >> 3;
    if (words > 0) {
      final w64 = buf.buffer.asUint64List(buf.offsetInBytes, words);
      for (var i = 0; i < words; i++) {
        final w = w64[i];
        var a = (_a ^ w) * _p1;
        _a = a ^ (a >>> 29);
        var b = (_b + w) * _p2;
        _b = b ^ (b >>> 31);
      }
    }
    for (var i = words << 3; i < n; i++) {
      _a = (_a ^ buf[i]) * _p1;
      _b = (_b + buf[i] + 1) * _p2;
    }
    _len += n;
  }

  String get key => '${(_a ^ _len).toRadixString(16)}:${(_b + _len).toRadixString(16)}';
}

class _Reader {
  final SendPort port;
  final Uint8List buf = Uint8List(_chunk); // alineado: offset 0, múltiplo de 8
  int done = 0, read = 0, errors = 0;
  int _lastRead = 0, _lastDone = 0;
  _Reader(this.port);

  void _progress({bool force = false}) {
    if (force || read - _lastRead >= 8 * _chunk || done - _lastDone >= 50) {
      _lastRead = read;
      _lastDone = done;
      port.send(['p', done, read]);
    }
  }

  int _fill(RandomAccessFile f, int want) {
    var got = 0;
    while (got < want) {
      final n = f.readIntoSync(buf, got, want);
      if (n <= 0) break;
      got += n;
    }
    read += got;
    return got;
  }

  /// Principio + final (o el archivo entero si es chico).
  String? partial(String path, int size) {
    try {
      final f = File(path).openSync();
      try {
        final h = _Hasher();
        if (size <= 2 * _part) {
          h.add(buf, _fill(f, size)); // size <= 128 KB < _chunk
        } else {
          h.add(buf, _fill(f, _part));
          f.setPositionSync(size - _part);
          h.add(buf, _fill(f, _part));
        }
        return h.key;
      } finally {
        f.closeSync();
      }
    } catch (_) {
      errors++;
      return null;
    }
  }

  /// Todo el contenido.
  String? full(String path) {
    try {
      final f = File(path).openSync();
      try {
        final h = _Hasher();
        while (true) {
          final n = _fill(f, _chunk);
          if (n <= 0) break;
          h.add(buf, n);
          _progress();
          if (n < _chunk) break;
        }
        return h.key;
      } finally {
        f.closeSync();
      }
    } catch (_) {
      errors++;
      return null;
    }
  }
}

Map<String, List<int>> _split(List<int> idx, String? Function(int) keyOf) {
  final m = <String, List<int>>{};
  for (final i in idx) {
    final k = keyOf(i);
    if (k != null) (m[k] ??= <int>[]).add(i);
  }
  m.removeWhere((_, v) => v.length < 2);
  return m;
}

/// args: [SendPort, List<[tamaño, List<ruta>]>]. Devuelve por cada grupo los subgrupos idénticos (índices).
void _verifyEntry(List<Object> args) {
  final port = args[0] as SendPort;
  final groups = args[1] as List<List<Object>>;
  final r = _Reader(port);
  final out = <List<List<int>>>[];
  for (final g in groups) {
    final size = g[0] as int;
    final paths = g[1] as List<String>;
    final all = [for (var i = 0; i < paths.length; i++) i];
    final same = <List<int>>[];
    final first = _split(all, (i) {
      final k = r.partial(paths[i], size);
      r.done++;
      r._progress();
      return k;
    });
    for (final sub in first.values) {
      if (size <= 2 * _part) {
        same.add(sub); // ya se leyó entero
      } else {
        same.addAll(_split(sub, (i) => r.full(paths[i])).values);
      }
    }
    out.add(same);
  }
  r._progress(force: true);
  Isolate.exit(port, [out, r.errors]);
}

/// Resultado de verificar el contenido.
class DupCheck {
  final List<DupGroup> groups;
  final int errors; // archivos que no se pudieron leer
  const DupCheck(this.groups, this.errors);
}

/// Lee los candidatos y se queda con los que tienen el mismo contenido.
class DupFinder {
  Isolate? _iso;
  ReceivePort? _rp;
  Completer<DupCheck?>? _done;

  Future<DupCheck?> run(List<DupGroup> cands, String Function(Node) pathOf,
      void Function(int files, int bytes) onProgress) async {
    final rp = ReceivePort();
    final done = Completer<DupCheck?>();
    _rp = rp;
    _done = done;
    rp.listen((m) {
      if (m is List && m.length == 3 && m[0] == 'p') {
        onProgress(m[1] as int, m[2] as int);
      } else if (m is List && m.length == 2 && m[0] is List) {
        final res = m[0] as List;
        final groups = <DupGroup>[];
        for (var g = 0; g < res.length; g++) {
          for (final sub in res[g] as List) {
            groups.add(DupGroup(
                cands[g].size, [for (final i in sub as List) cands[g].files[i as int]], true));
          }
        }
        sortGroups(groups);
        _finish(DupCheck(groups, m[1] as int));
      } else if (m is List) {
        _fail('${m.isEmpty ? 'Error desconocido' : m.first}');
      }
    });
    final payload = <List<Object>>[
      for (final g in cands) [g.size, <String>[for (final f in g.files) pathOf(f)]]
    ];
    _iso = await Isolate.spawn(_verifyEntry, <Object>[rp.sendPort, payload], onError: rp.sendPort);
    return done.future;
  }

  void cancel() {
    _iso?.kill(priority: Isolate.immediate);
    _finish(null);
  }

  void _finish(DupCheck? r) {
    _rp?.close();
    _iso = null;
    final d = _done;
    if (d != null && !d.isCompleted) d.complete(r);
  }

  void _fail(String msg) {
    _rp?.close();
    _iso?.kill(priority: Isolate.immediate);
    _iso = null;
    final d = _done;
    if (d != null && !d.isCompleted) d.completeError(Exception(msg));
  }
}

// ---------------------------------------------------------------------------
// Estado por árbol (sobrevive al cambiar de pestaña)
// ---------------------------------------------------------------------------

class DupState extends ChangeNotifier {
  final Node root;
  DupState(this.root);

  late final List<DupGroup> candidates = sizeGroups(root);
  late final int candFiles = candidates.fold(0, (a, g) => a + g.files.length);
  late final int candBytes = candidates.fold(0, (a, g) => a + g.size * g.files.length);

  DupCheck? check;
  String? error;
  final _finder = DupFinder();
  bool running = false;
  int files = 0, bytes = 0;

  static final _cache = Expando<DupState>();
  static DupState of(Node root) => _cache[root] ??= DupState(root);

  Future<void> verify() async {
    if (running) return;
    running = true;
    error = null;
    files = 0;
    bytes = 0;
    notifyListeners();
    try {
      final r = await _finder.run(candidates, (n) => n.path, (f, b) {
        files = f;
        bytes = b;
        notifyListeners();
      });
      if (r != null) check = r;
    } catch (e) {
      error = '$e';
    } finally {
      running = false;
      notifyListeners();
    }
  }

  void cancel() => _finder.cancel();
}

// ---------------------------------------------------------------------------
// Pestaña "Duplicados"
// ---------------------------------------------------------------------------

class DuplicatesTab extends StatefulWidget {
  final Node root;

  /// true: los archivos están en este equipo y se puede verificar el contenido.
  /// false (PC): solo se muestran candidatos por tamaño.
  final bool localFiles;
  final void Function(Node) onOpen;
  const DuplicatesTab({super.key, required this.root, required this.localFiles, required this.onOpen});

  @override
  State<DuplicatesTab> createState() => _DuplicatesTabState();
}

class _DuplicatesTabState extends State<DuplicatesTab> {
  static const _mins = [0, 1 << 20, 10 << 20, 100 << 20];
  static const _minLabels = ['Todos', '1 MB o más', '10 MB o más', '100 MB o más'];
  static int _min = 0; // se recuerda mientras la app está abierta

  late final DupState _s = DupState.of(widget.root);

  String _folderOf(Node n) {
    final p = n.parent?.path.replaceFirst(widget.root.name, '') ?? '';
    return p.isEmpty ? '(carpeta principal)' : p;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _s,
      builder: (context, _) {
        final verified = _s.check != null;
        final src = verified ? _s.check!.groups : _s.candidates;
        final list = src.where((g) => g.size >= _mins[_min]).toList();
        final wasted = list.fold<int>(0, (a, g) => a + g.wasted);
        final nFiles = list.fold<int>(0, (a, g) => a + g.files.length);
        final small = Theme.of(context).textTheme.bodySmall;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _header(context),
            SizedBox(
              height: 52,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                children: [
                  for (var i = 0; i < _mins.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: ChoiceChip(
                        label: Text(_minLabels[i]),
                        selected: _min == i,
                        onSelected: (_) => setState(() => _min = i),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                '${fmtInt(list.length)} grupos · ${fmtInt(nFiles)} archivos · '
                '${fmtSize(wasted)} ${verified ? 'recuperables' : 'posibles'} dejando una copia',
                style: small,
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: list.isEmpty
                  ? Center(
                      child: Text(src.isEmpty
                          ? (verified ? 'No hay archivos con el mismo contenido' : 'No hay archivos con el mismo tamaño')
                          : 'Ninguno de este tamaño'))
                  : ListView.builder(
                      itemCount: list.length,
                      itemBuilder: (_, i) => _group(list[i]),
                    ),
            ),
          ],
        );
      },
    );
  }

  Widget _header(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final small = Theme.of(context).textTheme.bodySmall;
    final Widget body;
    if (!widget.localFiles) {
      body = Text(
        'Archivos de la PC con el mismo tamaño: son posibles duplicados, el contenido no se verifica '
        '(habría que leerlos todos por WiFi). La verificación llega con el indexador de la PC (Etapa 2b). '
        '"Mismo nombre" marca los grupos más probables.',
        style: small,
      );
    } else if (_s.running) {
      final pct = _s.candFiles > 0 ? (_s.files / _s.candFiles).clamp(0.0, 1.0) : 0.0;
      body = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Comparando el contenido…', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 6),
        LinearProgressIndicator(value: pct),
        const SizedBox(height: 4),
        Row(children: [
          Expanded(
            child: Text('${fmtInt(_s.files)} de ${fmtInt(_s.candFiles)} archivos · ${fmtSize(_s.bytes)} leídos',
                style: small),
          ),
          TextButton(onPressed: _s.cancel, child: const Text('Cancelar')),
        ]),
      ]);
    } else if (_s.check != null) {
      final e = _s.check!.errors;
      body = Row(children: [
        Icon(Icons.verified_outlined, color: scheme.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Contenido verificado: cada grupo tiene archivos idénticos (mismo tamaño y mismo contenido), '
            'aunque se llamen distinto.${e > 0 ? ' No se pudieron leer ${fmtInt(e)} archivos.' : ''}',
            style: small,
          ),
        ),
        IconButton(tooltip: 'Verificar de nuevo', icon: const Icon(Icons.refresh), onPressed: _s.verify),
      ]);
    } else {
      body = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
          _s.candidates.isEmpty
              ? 'No hay archivos con el mismo tamaño.'
              : 'Hay ${fmtInt(_s.candFiles)} archivos que comparten tamaño con otro. '
                  'Para confirmar cuáles son idénticos hay que comparar su contenido: primero el principio '
                  'y el final de cada uno, y el archivo entero solo si coinciden '
                  '(hasta ${fmtSize(_s.candBytes)} a leer).',
          style: small,
        ),
        if (_s.error != null)
          Text('No se pudo verificar: ${_s.error}', style: small?.copyWith(color: scheme.error)),
        if (_s.candidates.isNotEmpty) ...[
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _s.verify,
            icon: const Icon(Icons.fact_check_outlined),
            label: const Text('Verificar contenido'),
          ),
        ],
        const SizedBox(height: 4),
        Text('Usa el último análisis: si borraste o moviste archivos, volvé a analizar. No borra nada.',
            style: small),
      ]);
    }
    return Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 4), child: body);
  }

  Widget _group(DupGroup g) {
    final kind = kindOf(g.files.first.name);
    final small = Theme.of(context).textTheme.bodySmall;
    final names = g.sameName;
    return ExpansionTile(
      key: PageStorageKey<Node>(g.files.first),
      leading: Icon(kind.icon, color: kind.color, size: 28),
      title: Text(names ? g.files.first.name : '${g.files.first.name} y otros nombres',
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${g.files.length} copias · ${fmtSize(g.size)} c/u · ${fmtSize(g.wasted)} de más'
        '${!g.verified && names ? ' · mismo nombre' : ''}',
        style: small,
      ),
      childrenPadding: const EdgeInsets.only(left: 16),
      children: [
        for (final f in g.files)
          ListTile(
            dense: true,
            title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text('${_folderOf(f)}${f.mtime > 0 ? ' · ${fmtDate(f.mtime)}' : ''}',
                maxLines: 2, overflow: TextOverflow.ellipsis),
            onTap: () => widget.onOpen(f),
          ),
      ],
    );
  }
}
