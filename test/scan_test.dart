import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lecteur/sources/local/scan.dart';

void main() {
  test('un sous-dossier illisible ou un lien en boucle ne vide pas la bibliothèque', () async {
    final root = Directory.systemTemp.createTempSync('scan');
    addTearDown(() {
      Process.runSync('chmod', ['-R', '755', root.path]);
      root.deleteSync(recursive: true);
    });
    for (final f in ['a/1.mp3', 'b/2.flac', 'ferme/3.mp3']) {
      File('${root.path}/$f').createSync(recursive: true);
    }
    Link('${root.path}/a/boucle').createSync(root.path);
    Link('${root.path}/a/casse.mp3').createSync('/nulle/part');
    Process.runSync('chmod', ['000', '${root.path}/ferme']);

    final library = await scanLibrary(root, cacheFile: File('${root.path}.cache.json'));
    expect([for (final t in library.tracks) t.title]..sort(), ['1', '2']);
    expect(library.albums.length, 2);
  }, skip: Platform.isWindows ? 'chmod' : null);

  test('tags gardés en cache : seuls les fichiers nouveaux ou modifiés sont relus', () async {
    final root = Directory.systemTemp.createTempSync('scan');
    final cache = File('${root.path}.cache.json');
    addTearDown(() {
      root.deleteSync(recursive: true);
      if (cache.existsSync()) cache.deleteSync();
    });
    // Plus de 64 : la lecture est répartie entre plusieurs isolates.
    for (var i = 0; i < 100; i++) {
      File('${root.path}/album/${i.toString().padLeft(3, '0')}.mp3').createSync(recursive: true);
    }
    final first = await scanLibrary(root, cacheFile: cache);
    expect([for (final t in first.tracks) t.title]..sort(), [for (var i = 0; i < 100; i++) i.toString().padLeft(3, '0')]);

    // Un titre changé dans le cache : c'est lui qui revient, le fichier n'est pas relu.
    final json = jsonDecode(cache.readAsStringSync()) as Map<String, dynamic>;
    (json['files'] as Map<String, dynamic>)['${root.path}/album/007.mp3']['t'] = 'Depuis le cache';
    cache.writeAsStringSync(jsonEncode(json));
    final second = await scanLibrary(root, cacheFile: cache);
    expect(second.tracks.where((t) => t.title == 'Depuis le cache').length, 1);

    // Modifié (autre taille) : relu ; nouveau : lu.
    File('${root.path}/album/007.mp3').writeAsStringSync('x');
    File('${root.path}/album/100.mp3').createSync();
    final third = await scanLibrary(root, cacheFile: cache);
    expect(third.tracks.where((t) => t.title == 'Depuis le cache'), isEmpty);
    expect(third.tracks.length, 101);
  });
}
