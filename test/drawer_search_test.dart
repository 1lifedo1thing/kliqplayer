import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lecteur/core/library.dart';
import 'package:lecteur/core/source.dart' show SearchKind;
import 'package:lecteur/core/strings.dart';
import 'package:lecteur/device/search.dart';

Track _t(String id, String title, [String artist = '']) => Track(id: id, title: title, artist: artist, album: '');

/// Une fausse source : une recherche fixe, un artiste, une bibliothèque.
class _Fake {
  final saves = <(String, bool)>[];
  bool refuse = false;
  final played = <String>[];

  SearchApi get api => (
        search: (q, kinds) async => {
              SearchKind.track: [_t('t1', 'Get Lucky', 'Daft Punk')],
              SearchKind.artist: [_t('a1', 'Daft Punk', 'Artiste')],
              SearchKind.album: [_t('al1', 'Discovery', '2001')],
            },
        details: (item, kind) async => (
              tracks: [_t('t2', 'One More Time')],
              // 25 albums, du plus récent (2024) au plus ancien (2000).
              albums: [for (var y = 2024; y >= 2000; y--) _t('al$y', 'Album $y', '$y')],
            ),
        saved: (ids) async => [for (final id in ids) id == 't1'],
        save: (id, keep) async {
          if (refuse) throw Exception('Spotify : reconnectez-vous');
          saves.add((id, keep));
        },
      );
}

Future<_Fake> _pump(WidgetTester tester, {void Function()? onShortcut}) async {
  final fake = _Fake();
  final focus = FocusNode();
  addTearDown(focus.dispose);
  await tester.pumpWidget(MaterialApp(
    home: Focus(
      // Comme les raccourcis de l'appli (T, Espace, Q…).
      onKeyEvent: (_, e) {
        if (e is! KeyDownEvent || typingInField()) return KeyEventResult.ignored;
        onShortcut?.call();
        return KeyEventResult.handled;
      },
      child: Scaffold(
        body: SizedBox(
          width: 360,
          height: 700,
          child: DrawerSearch(
            api: fake.api,
            focusNode: focus,
            play: (list, start, {uri}) => fake.played.add(list[start].id),
            playUri: fake.played.add,
          ),
        ),
      ),
    ),
  ));
  return fake;
}

Future<void> _search(WidgetTester tester, String q) async {
  await tester.enterText(find.byType(TextField), q);
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

void main() {
  testWidgets('recherche du tiroir : Retour arrière et T vont au champ, pas aux raccourcis', (tester) async {
    var shortcuts = 0;
    await _pump(tester, onShortcut: () => shortcuts++);
    await tester.enterText(find.byType(TextField), 'abc');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    expect(find.text('ab'), findsOneWidget);
    expect(shortcuts, 0);
  });

  testWidgets('un artiste s\'ouvre (titres, discographie), la flèche revient ; la recherche est gardée', (tester) async {
    final fake = await _pump(tester);
    await _search(tester, 'daft punk');
    expect(find.text('Meilleur résultat'), findsOneWidget);
    await tester.tap(find.text('Daft Punk').first); // meilleur résultat : l'artiste
    await tester.pump();
    await tester.pump();
    expect(find.text('Populaires'), findsOneWidget);
    expect(find.text('Discographie'), findsOneWidget);
    await tester.tap(find.text('One More Time'));
    expect(fake.played, ['t2']);
    await tester.tap(find.byTooltip('Retour'));
    await tester.pump();
    expect(find.text('Meilleur résultat'), findsOneWidget);
    // Champ vidé : la recherche qui a servi est proposée.
    await _search(tester, '');
    expect(find.text('Recherches récentes'), findsOneWidget);
    await tester.tap(find.text('daft punk'));
    await tester.pump(const Duration(milliseconds: 10));
    await tester.pump();
    expect(find.text('Meilleur résultat'), findsOneWidget);
  });

  testWidgets('+ : ajouté à la bibliothèque ; refusé, il revient et dit pourquoi', (tester) async {
    final fake = await _pump(tester);
    await _search(tester, 'x');
    await tester.tap(find.text('Titres').first); // la pilule
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    // Get Lucky (t1) y est déjà : ✓ ; touché, il en sort.
    expect(find.byIcon(Icons.check_circle), findsWidgets);
    await tester.tap(find.byIcon(Icons.check_circle).last);
    await tester.pump();
    expect(fake.saves, [('t1', false)]);
    fake.refuse = true;
    await tester.tap(find.byIcon(Icons.add_circle_outline).last);
    await tester.pump();
    await tester.pump();
    expect(find.text('Exception: Spotify : reconnectez-vous'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle), findsNothing);
  });

  testWidgets('discographie : 10 albums, « Afficher plus », et l\'ordre s\'inverse', (tester) async {
    await _pump(tester);
    await _search(tester, 'daft punk');
    await tester.tap(find.text('Daft Punk').first);
    await tester.pump();
    await tester.pump();
    final list = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
    Future<void> reach(Finder f, [double step = 200]) => tester.scrollUntilVisible(f, step, scrollable: list);
    await reach(find.text('Album 2015'));
    expect(find.text('Album 2014', skipOffstage: false), findsNothing, reason: 'dix seulement');
    await reach(find.text('Afficher plus'));
    await tester.drag(list, const Offset(0, -150)); // (entièrement en vue, pas coupé au bord)
    await tester.pump();
    await tester.tap(find.text('Afficher plus'));
    await tester.pump();
    await reach(find.text('Album 2005'));
    await reach(find.textContaining('Plus récents'), -200); // (plus haut)
    await tester.tap(find.textContaining('Plus récents'));
    await tester.pump();
    await reach(find.text('Album 2000'));
    expect(find.textContaining('Plus anciens'), findsOneWidget);
    expect(find.text('Album 2010', skipOffstage: false), findsNothing, reason: 'les dix plus anciens');
  });

  test('meilleur résultat : nom identique, puis artiste qui commence pareil, sinon le premier titre', () {
    final r = {
      SearchKind.track: [_t('1', 'One More Time'), _t('2', 'Daft Punk')],
      SearchKind.artist: [_t('3', 'Daft Punk')],
      SearchKind.album: [_t('4', 'Discovery')],
    };
    expect(topResult('daft punk', r), (r[SearchKind.artist]![0], SearchKind.artist));
    expect(topResult('one more time ', r), (r[SearchKind.track]![0], SearchKind.track));
    expect(topResult('discovery', r), (r[SearchKind.album]![0], SearchKind.album));
    expect(topResult('daf', r)?.$2, SearchKind.artist);
    expect(topResult('harder', r), (r[SearchKind.track]![0], SearchKind.track));
    expect(topResult('x', const {}), isNull);
  });

  testWidgets('à sa largeur minimale, les trois pilules tiennent en entier, dans chaque langue', (tester) async {
    final before = Lang.current;
    addTearDown(() => Lang.current = before);
    for (final lang in Lang.values) {
      Lang.current = lang;
      final fake = _Fake();
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final w = DrawerSearch.minWidth();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: w,
              height: 400,
              child: DrawerSearch(api: fake.api, focusNode: focus, play: (_, _, {uri}) {}, playUri: (_) {}),
            ),
          ),
        ),
      ));
      await tester.pump();
      for (final label in [tr('Titres'), tr('Artistes'), tr('Albums')]) {
        expect(tester.getRect(find.text(label)).right, lessThanOrEqualTo(w - 10), reason: '$lang : « $label » coupée');
      }
    }
  });
}
