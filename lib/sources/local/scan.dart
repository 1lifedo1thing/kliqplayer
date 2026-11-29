import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';

import '../../core/library.dart';
import '../../core/paths.dart';
import '../../core/strings.dart';

const _audioExtensions = {'.mp3', '.flac', '.ogg', '.opus', '.m4a', '.aac', '.wav'};

/// Parcourt le dossier et lit les tags, dans un isolate séparé pour ne pas
/// bloquer l'interface. Les tags lus sont gardés ([cacheFile]) : au
/// lancement suivant, seuls les fichiers nouveaux ou modifiés sont relus.
Future<Library> scanLibrary(Directory root, {File? cacheFile}) {
  final rootPath = root.path;
  final cachePath = (cacheFile ?? File(joinPath(cacheDir(), joinPath('lecteur', 'local-library.json')))).path;
  // (Traduit ici : l'isolate ne connaît pas la langue choisie.)
  final unknown = tr('Artiste inconnu');
  return Isolate.run(() => _scan(rootPath, unknown, cachePath));
}

/// Version du cache : à changer quand ce qu'on y garde change.
const _cacheVersion = 1;

Future<Library> _scan(String rootPath, String unknownArtist, String cachePath) async {
  final m3u = <File>[];
  final root = Directory(rootPath);
  if (!root.existsSync()) return const Library([], []);

  final cached = _readCache(cachePath, rootPath);
  // Pour chaque fichier audio : date de modification et taille (sa
  // « signature » dans le cache), puis ses tags.
  final audio = <(String, int, int)>[];
  for (final entity in _files(root, {})) {
    final lower = entity.path.toLowerCase();
    final dot = lower.lastIndexOf('.');
    if (dot < 0) continue;
    final ext = lower.substring(dot);
    if (ext == '.m3u' || ext == '.m3u8') m3u.add(entity);
    if (!_audioExtensions.contains(ext)) continue;
    var modified = 0, size = 0;
    try {
      final stat = entity.statSync();
      modified = stat.modified.millisecondsSinceEpoch;
      size = stat.size;
    } catch (_) {}
    audio.add((entity.path, modified, size));
  }

  final tags = <String, Map<String, Object?>>{};
  final toRead = <String>[];
  for (final (path, modified, size) in audio) {
    final hit = cached[path];
    if (hit != null && hit['m'] == modified && hit['s'] == size) {
      tags[path] = hit;
    } else {
      toRead.add(path);
    }
  }
  // Les fichiers à lire, répartis entre plusieurs isolates (lire les tags,
  // c'est surtout attendre le disque).
  if (toRead.isNotEmpty) {
    final workers = math.min(math.max(1, Platform.numberOfProcessors), 8);
    final chunk = (toRead.length / workers).ceil();
    final parts = await Future.wait([
      for (var i = 0; i < toRead.length; i += chunk)
        if (toRead.length > 64)
          Isolate.run(() => [for (final p in toRead.sublist(i, math.min(i + chunk, toRead.length))) _readTags(p)])
        else
          Future.value([for (final p in toRead.sublist(i, math.min(i + chunk, toRead.length))) _readTags(p)]),
    ]);
    var k = 0;
    for (final part in parts) {
      for (final t in part) {
        tags[toRead[k++]] = t;
      }
    }
  }

  final tracks = <Track>[];
  // Album de chaque morceau : son titre, et l'artiste de l'album quand le
  // tag le donne (deux « Greatest Hits » ne font pas un seul album).
  final albumOf = <String, String>{};
  final keep = <String, Map<String, Object?>>{};
  for (final (path, modified, size) in audio) {
    final t = keep[path] = {...tags[path]!, 'm': modified, 's': size};
    final album = _orElse(t['al'] as String?, _basename(File(path).parent.path));
    final ms = t['d'] as int?;
    tracks.add(Track(
      id: path,
      title: _orElse(t['t'] as String?, _basename(path)),
      artist: _orElse(t['a'] as String?, unknownArtist),
      album: album,
      trackNumber: t['n'] as int?,
      discNumber: t['dn'] as int?,
      duration: ms == null ? null : Duration(milliseconds: ms),
      added: modified == 0 ? null : DateTime.fromMillisecondsSinceEpoch(modified),
      genre: t['g'] as String?,
    ));
    final albumArtist = (t['aa'] as String?)?.trim() ?? '';
    if (albumArtist.isNotEmpty) albumOf[path] = '${album.toLowerCase()}\u0000${albumArtist.toLowerCase()}';
  }
  if (toRead.isNotEmpty || keep.length != cached.length) _writeCache(cachePath, rootPath, keep);

  // Regroupement par album (tag), dans l'ordre « bibliothèque ».
  final (tracks: ordered, :albums) = groupByAlbum(tracks, albumKey: (t) => albumOf[t.id] ?? t.album.toLowerCase());
  return Library(ordered, albums, _readPlaylists(m3u, ordered));
}

/// Les tags de [path] tels que le cache les garde (vide : illisibles, le
/// nom du fichier et du dossier en tiendront lieu).
Map<String, Object?> _readTags(String path) {
  try {
    final meta = readMetadata(File(path), getImage: false);
    return {
      't': meta.title,
      'a': meta.artist,
      'al': meta.album,
      'aa': meta.albumArtist,
      'n': meta.trackNumber,
      'dn': meta.discNumber,
      'd': meta.duration?.inMilliseconds,
      'g': _genre(meta.genres),
    };
  } catch (_) {
    return {};
  }
}

/// Le cache de [rootPath] : tags par fichier. Vide s'il manque, s'il est
/// abîmé, d'une autre version, ou d'un autre dossier.
Map<String, Map<String, Object?>> _readCache(String cachePath, String rootPath) {
  try {
    final json = jsonDecode(File(cachePath).readAsStringSync()) as Map<String, Object?>;
    if (json['v'] != _cacheVersion || json['root'] != rootPath) return {};
    return {for (final e in (json['files'] as Map<String, Object?>).entries) e.key: e.value as Map<String, Object?>};
  } catch (_) {
    return {};
  }
}

void _writeCache(String cachePath, String rootPath, Map<String, Map<String, Object?>> files) {
  try {
    final file = File(cachePath);
    file.parent.createSync(recursive: true);
    // Écrit à côté puis renommé : un cache à moitié écrit ne se lit pas.
    final tmp = File('$cachePath.tmp')..writeAsStringSync(jsonEncode({'v': _cacheVersion, 'root': rootPath, 'files': files}));
    tmp.renameSync(cachePath);
  } catch (_) {}
}

/// Tous les fichiers sous [dir]. Un dossier illisible (droits, accès refusé
/// par le système) est sauté : listSync(recursive: true) abandonnait tout au
/// premier, et la bibliothèque restait vide. Liens suivis (une bibliothèque
/// rangée ailleurs et liée ici compte) ; [seen] : les dossiers déjà lus, pour
/// ne pas tourner en rond dans un lien qui remonte.
Iterable<File> _files(Directory dir, Set<String> seen) sync* {
  final List<FileSystemEntity> entries;
  try {
    if (!seen.add(dir.resolveSymbolicLinksSync())) return;
    entries = dir.listSync();
  } catch (_) {
    return;
  }
  for (final e in entries) {
    if (e is File) {
      yield e;
    } else if (e is Directory) {
      yield* _files(e, seen);
    }
  }
}

/// Listes .m3u : une ligne par fichier, chemin absolu ou relatif à la liste.
List<SongList> _readPlaylists(List<File> files, List<Track> tracks) {
  final byPath = {for (final t in tracks) normalizePath(t.id): t};
  final lists = <SongList>[];
  for (final f in files) {
    try {
      final list = <Track>[];
      for (var line in f.readAsLinesSync()) {
        line = line.trim();
        if (line.isEmpty || line.startsWith('#')) continue;
        final path = normalizePath(isAbsolutePath(line) ? line : joinPath(f.parent.path, line));
        final t = byPath[normalizePath(File(path).absolute.path)] ?? byPath[path];
        if (t != null) list.add(t);
      }
      if (list.isNotEmpty) {
        lists.add(SongList(_basename(f.path), list));
      }
    } catch (_) {}
  }
  lists.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return lists;
}

/// Pochette du morceau : image intégrée au fichier, sinon cover.jpg /
/// folder.jpg dans le dossier.
Future<Uint8List?> loadCover(Track track) {
  final path = track.id;
  return Isolate.run(() {
    try {
      final meta = readMetadata(File(path), getImage: true);
      if (meta.pictures.isNotEmpty) return meta.pictures.first.bytes;
    } catch (_) {}
    final dir = File(path).parent;
    for (final name in const ['cover', 'folder', 'front', 'album', 'Cover', 'Folder', 'Front']) {
      for (final ext in const ['jpg', 'jpeg', 'png']) {
        final f = File('${dir.path}/$name.$ext');
        if (f.existsSync()) return f.readAsBytesSync();
      }
    }
    return null;
  });
}

String _orElse(String? value, String fallback) =>
    (value == null || value.trim().isEmpty) ? fallback : value.trim();

String _basename(String path) {
  final name = lastSegment(path);
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

/// Le premier genre donné par les tags (null : aucun).
String? _genre(List<String> genres) {
  for (final g in genres) {
    if (g.trim().isNotEmpty) return g.trim();
  }
  return null;
}
