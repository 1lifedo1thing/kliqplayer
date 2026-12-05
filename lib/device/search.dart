import 'dart:async';

import 'package:flutter/material.dart';

import '../core/library.dart';
import '../core/settings.dart';
import '../core/source.dart' show SearchKind;
import '../core/strings.dart';

/// Le clavier est dans un champ de texte : les raccourcis (T, Espace, Q…)
/// le laissent passer. Ils sont au-dessus du champ, et les touches
/// d'édition (Retour arrière, flèches) ne l'atteignent qu'en remontant
/// jusqu'aux raccourcis de l'appli.
bool typingInField() => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() != null;

/// Le résultat le plus probable, comme le « Meilleur résultat » de Spotify
/// (que son API ne donne pas) : un nom identique à la recherche (artiste,
/// puis titre, puis album), sinon un artiste dont le nom la commence, sinon
/// le premier titre.
(Track, SearchKind)? topResult(String query, Map<SearchKind, List<Track>> results) {
  String norm(String s) => s.toLowerCase().trim();
  final q = norm(query);
  Track? first(SearchKind k) => results[k]?.firstOrNull;
  for (final k in const [SearchKind.artist, SearchKind.track, SearchKind.album]) {
    if (first(k) case final t? when norm(t.title) == q) return (t, k);
  }
  if (first(SearchKind.artist) case final a? when q.isNotEmpty && norm(a.title).startsWith(q)) {
    return (a, SearchKind.artist);
  }
  for (final k in const [SearchKind.track, SearchKind.artist, SearchKind.album]) {
    if (first(k) case final t?) return (t, k);
  }
  return null;
}

/// Les recherches d'avant, la plus récente d'abord (Réglages, une par ligne).
/// On en garde une quand elle a servi (un titre lancé, un artiste ouvert).
class RecentSearches {
  static const _key = 'search.recent', _most = 8;

  static List<String> get all => [for (final q in (Settings.getString(_key) ?? '').split('\n')) if (q.isNotEmpty) q];

  static void add(String query) {
    final q = query.trim();
    if (q.isEmpty) return;
    final list = [q, ...all.where((x) => x.toLowerCase() != q.toLowerCase())].take(_most);
    Settings.setString(_key, list.join('\n'));
  }

  static void remove(String query) => Settings.setString(_key, all.where((x) => x != query).join('\n'));
}

/// Ce qu'il faut à la recherche du tiroir, venu de la source.
typedef SearchApi = ({
  Future<Map<SearchKind, List<Track>>> Function(String query, Set<SearchKind> kinds) search,
  Future<({List<Track> tracks, List<Track> albums})> Function(Track item, SearchKind kind)? details,
  Future<List<bool>> Function(List<String> ids)? saved,
  Future<void> Function(String id, bool keep)? save,
});

/// L'autre face du tiroir : une recherche dans le catalogue de la source,
/// à la manière de Spotify. Champ vide : les recherches d'avant. Sans
/// filtre : le meilleur résultat, puis les titres ; un filtre (pilule) ne
/// montre que les titres, les artistes ou les albums. Un titre se lance
/// seul (la source enchaîne d'elle-même, autoplay de Spotify) ; un artiste
/// ou un album s'ouvre (ses titres, sa discographie), avec une flèche pour
/// revenir. Un « + » ajoute un titre ou un album à la bibliothèque.
class DrawerSearch extends StatefulWidget {
  const DrawerSearch({
    super.key,
    required this.api,
    required this.play,
    required this.playUri,
    required this.focusNode,
    this.reset,
  });

  final SearchApi api;

  /// Change quand le tiroir s'est refermé : à la prochaine ouverture, champ
  /// vide (les recherches d'avant), plus de page ouverte.
  final Object? reset;

  /// Joue [list] depuis [start] ([uri] : l'album tel que la source le connaît).
  final void Function(List<Track> list, int start, {String? uri}) play;

  /// Joue un artiste ou un album entier.
  final ValueChanged<String> playUri;
  final FocusNode focusNode;

  @override
  State<DrawerSearch> createState() => _DrawerSearchState();

  /// Largeur où tiennent le champ et les trois pilules, dans la langue choisie :
  /// le tiroir n'est jamais disposé plus étroit (il rapetisse plutôt).
  static double minWidth() => _minWidth[Lang.current] ??= () {
        var w = 2 * 10.0 + 4; // marges du panneau, et un peu de jeu
        for (final k in SearchKind.values) {
          final t = TextPainter(
              text: TextSpan(text: _DrawerSearchState._label(k), style: _DrawerSearchState._text),
              textDirection: TextDirection.ltr,
              textScaler: TextScaler.noScaling)
            ..layout();
          w += t.width + 2 * 12 + 6; // marges de la pilule, écart avec la suivante
          t.dispose();
        }
        return w.ceilToDouble();
      }();
  static final _minWidth = <Lang, double>{};
}

/// Une page ouverte depuis la recherche : un artiste ou un album, et son contenu.
typedef _Page = ({Track item, SearchKind kind, Future<({List<Track> tracks, List<Track> albums})> content});

class _DrawerSearchState extends State<DrawerSearch> {
  final _input = TextEditingController();
  Timer? _debounce;
  Map<SearchKind, List<Track>> _results = const {};
  String? _error;
  bool _busy = false;

  /// Le filtre choisi ; null : aucun (meilleur résultat et titres).
  SearchKind? _filter;

  /// Artistes et albums ouverts, le dernier à l'écran (vide : la recherche).
  final _pages = <_Page>[];

  /// Dans la bibliothèque ou pas, par id (titres et albums déjà demandés).
  final _saved = <String, bool>{};

  /// Discographie de l'artiste ouvert : les plus anciens d'abord, et
  /// combien d'albums montrés (« Afficher plus » en ajoute).
  bool _oldestFirst = false;
  int _albumsShown = _albumsStep;
  static const _albumsStep = 10;

  /// Un ajout à la bibliothèque refusé : dit sous les filtres.
  String? _notice;

  /// Numéro de la dernière recherche : une réponse plus ancienne arrivée
  /// après coup est ignorée.
  int _asked = 0;

  @override
  void didUpdateWidget(DrawerSearch old) {
    super.didUpdateWidget(old);
    if (old.reset != widget.reset) {
      _debounce?.cancel();
      _asked++;
      _input.clear();
      _pages.clear();
      _results = const {};
      _error = _notice = null;
      _busy = false;
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _input.dispose();
    super.dispose();
  }

  void _changed(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), _run);
    if (_pages.isNotEmpty) setState(_pages.clear); // on tape : retour à la recherche
  }

  /// Pilule touchée : ce filtre, ou plus aucun si c'était déjà lui.
  void _pick(SearchKind kind) {
    setState(() => _filter = _filter == kind ? null : kind);
    _run();
  }

  /// Une recherche d'avant, touchée : elle revient dans le champ.
  void _recall(String query) {
    _input.text = query;
    _input.selection = TextSelection.collapsed(offset: query.length);
    _run();
  }

  Future<void> _run() async {
    _debounce?.cancel();
    final q = _input.text.trim();
    final n = ++_asked;
    if (q.isEmpty) {
      _show(const {}, null);
      return;
    }
    setState(() => _busy = true);
    try {
      final r = await widget.api.search(q, _filter == null ? SearchKind.values.toSet() : {_filter!});
      if (mounted && n == _asked) _show(r, null);
      _checkSaved([for (final k in const [SearchKind.track, SearchKind.album]) ...?r[k]]);
    } catch (e) {
      if (mounted && n == _asked) _show(const {}, '$e');
    }
  }

  void _show(Map<SearchKind, List<Track>> results, String? error) => setState(() {
        _results = results;
        _error = error;
        _busy = false;
      });

  // --- Bibliothèque -------------------------------------------------------------

  /// Demande lesquels de [items] sont déjà dans la bibliothèque (ceux qu'on
  /// ne sait pas encore).
  Future<void> _checkSaved(List<Track> items) async {
    final saved = widget.api.saved;
    final ids = [for (final t in items) if (!_saved.containsKey(t.id) && t.id.isNotEmpty) t.id];
    if (saved == null || ids.isEmpty) return;
    try {
      final answer = await saved(ids);
      if (!mounted) return;
      setState(() {
        for (var i = 0; i < ids.length && i < answer.length; i++) {
          _saved[ids[i]] = answer[i];
        }
      });
    } catch (_) {
      // (Le « + » reste affiché ; l'ajout dira s'il y a un souci.)
    }
  }

  /// « + » ou ✓ touché : ajouté, ou retiré. Affiché tout de suite ; refusé,
  /// on revient en arrière et on dit pourquoi.
  Future<void> _toggleSaved(Track item) async {
    final save = widget.api.save;
    if (save == null) return;
    final keep = !(_saved[item.id] ?? false);
    setState(() {
      _saved[item.id] = keep;
      _notice = null;
    });
    try {
      await save(item.id, keep);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saved[item.id] = !keep;
          _notice = '$e';
        });
      }
    }
  }

  // --- Pages ------------------------------------------------------------------

  void _open(Track item, SearchKind kind) {
    final details = widget.api.details;
    if (details == null) return;
    RecentSearches.add(_input.text);
    final content = details(item, kind);
    // (Les albums en vue seulement : la discographie entière en ferait des dizaines.)
    content.then((c) => _checkSaved([...c.tracks, ...c.albums.take(_albumsStep)]), onError: (_) {});
    setState(() {
      _pages.add((item: item, kind: kind, content: content));
      if (kind == SearchKind.artist) {
        _oldestFirst = false;
        _albumsShown = _albumsStep;
      }
    });
  }

  void _back() => setState(_pages.removeLast);

  /// La discographie dans cet ordre, [shown] albums montrés (on demande à la
  /// bibliothèque ceux qui apparaissent).
  void _showAlbums(List<Track> albums, {required bool oldestFirst, required int shown}) {
    setState(() {
      _oldestFirst = oldestFirst;
      _albumsShown = shown;
    });
    _checkSaved((oldestFirst ? albums.reversed : albums).take(shown).toList());
  }

  /// Touché dans les résultats : un titre se lance seul, le reste s'ouvre.
  void _choose(Track item, SearchKind kind) {
    if (kind == SearchKind.track) {
      RecentSearches.add(_input.text);
      widget.play([item], 0);
    } else {
      _open(item, kind);
    }
  }

  // --- Dessin -----------------------------------------------------------------

  // Les couleurs de Spotify : fond presque noir, gris clair, vert.
  static const _bg = Color(0xFF121212), _field = Color(0xFF242424), _hover = Color(0xFF2A2A2A);
  static const _grey = Color(0xFFB3B3B3), _green = Color(0xFF1ED760);
  static const _text = TextStyle(fontFamily: 'Noto Sans', fontSize: 13, color: Colors.white, height: 1.25);

  static String _label(SearchKind k) => switch (k) {
        SearchKind.track => tr('Titres'),
        SearchKind.artist => tr('Artistes'),
        SearchKind.album => tr('Albums'),
      };

  @override
  Widget build(BuildContext context) {
    final page = _pages.lastOrNull;
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: ColoredBox(
        color: _bg,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 12, 10, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _searchField(),
              if (page == null) ...[
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final k in SearchKind.values)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _Pill(label: _label(k), selected: _filter == k, onTap: () => _pick(k)),
                        ),
                    ],
                  ),
                ),
              ],
              if (_notice case final n?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 8, 6, 0),
                  child: Text(n, maxLines: 2, style: _text.copyWith(color: const Color(0xFFF15E6C), fontSize: 12)),
                ),
              const SizedBox(height: 8),
              Expanded(child: page == null ? _list() : _detail(page)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _searchField() => TextField(
        controller: _input,
        focusNode: widget.focusNode,
        onChanged: _changed,
        onSubmitted: (_) => _run(),
        style: _text,
        cursorColor: Colors.white,
        decoration: InputDecoration(
          isDense: true,
          hintText: tr('Rechercher'),
          hintStyle: _text.copyWith(color: _grey),
          prefixIcon: const Icon(Icons.search, size: 20, color: _grey),
          prefixIconConstraints: const BoxConstraints(minWidth: 38),
          filled: true,
          fillColor: _field,
          hoverColor: _hover,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(500), borderSide: BorderSide.none),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(500),
            borderSide: const BorderSide(color: Colors.white, width: 1.5),
          ),
        ),
      );

  static Widget _heading(String text) => Padding(
        padding: const EdgeInsets.all(6),
        child: Text(text, style: _text.copyWith(fontSize: 16, fontWeight: FontWeight.w700)),
      );

  static Widget _spinner() => const Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.all(16),
          child: SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2, color: _grey)),
        ),
      );

  static Widget _message(String text) =>
      Padding(padding: const EdgeInsets.all(8), child: Text(text, style: _text.copyWith(color: _grey)));

  /// Le « + » (ou ✓) d'un titre ou d'un album, si la source sait l'ajouter.
  Widget? _saveButton(Track item, SearchKind kind) {
    if (widget.api.save == null || kind == SearchKind.artist) return null;
    return _SaveButton(saved: _saved[item.id] ?? false, onTap: () => _toggleSaved(item));
  }

  Widget _list() {
    if (_input.text.trim().isEmpty) return _recent();
    final shown = _filter ?? SearchKind.track;
    final items = _results[shown] ?? const [];
    final top = _filter == null ? topResult(_input.text, _results) : null;
    if (_busy && items.isEmpty) return _spinner();
    final message = _error ?? (!_busy && items.isEmpty && top == null ? tr('Aucun résultat') : null);
    if (message != null) return _message(message);
    return ListView(
      padding: const EdgeInsets.only(bottom: 8),
      children: [
        if (top case (final t, final k)) ...[
          _heading(tr('Meilleur résultat')),
          _TopCard(item: t, kind: k, onTap: () => _choose(t, k), save: _saveButton(t, k)),
          if (items.isNotEmpty) _heading(tr('Titres')),
        ],
        for (final t in items) _Row(item: t, kind: shown, onTap: () => _choose(t, shown), save: _saveButton(t, shown)),
      ],
    );
  }

  /// Champ vide : les recherches d'avant (touchée : elle revient ; × : oubliée).
  Widget _recent() {
    final recent = RecentSearches.all;
    if (recent.isEmpty) return const SizedBox();
    return ListView(
      padding: const EdgeInsets.only(bottom: 8),
      children: [
        _heading(tr('Recherches récentes')),
        for (final q in recent)
          _Tap(
            onTap: () => _recall(q),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
              child: Row(
                children: [
                  const Icon(Icons.history, size: 18, color: _grey),
                  const SizedBox(width: 10),
                  Expanded(child: Text(q, maxLines: 1, overflow: TextOverflow.ellipsis, style: _text.copyWith(fontSize: 14))),
                  IconButton(
                    icon: const Icon(Icons.close, size: 16, color: _grey),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => RecentSearches.remove(q)),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// Un artiste ou un album ouvert : en-tête (pochette, nom, lecture, +),
  /// puis ses titres, et pour un artiste sa discographie.
  Widget _detail(_Page page) {
    final (:item, :kind, :content) = page;
    return FutureBuilder(
      future: content,
      builder: (context, snap) {
        final data = snap.data;
        return ListView(
          padding: const EdgeInsets.only(bottom: 8),
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: tr('Retour'),
                  icon: const Icon(Icons.arrow_back, size: 20, color: Colors.white),
                  onPressed: _back,
                ),
                Expanded(
                  child: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: _text.copyWith(fontSize: 14, fontWeight: FontWeight.w700)),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 6, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _cover(item, kind, 112),
                  const SizedBox(height: 10),
                  // Le nom, et à sa droite le « + » (album) et la lecture.
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                                style: _text.copyWith(fontSize: 22, fontWeight: FontWeight.w700)),
                            Text(kind == SearchKind.artist ? tr('Artiste') : item.artist,
                                maxLines: 1, overflow: TextOverflow.ellipsis, style: _text.copyWith(color: _grey)),
                          ],
                        ),
                      ),
                      ?_saveButton(item, kind),
                      const SizedBox(width: 6),
                      _PlayButton(onTap: () {
                        RecentSearches.add(_input.text);
                        widget.playUri(item.id);
                      }),
                    ],
                  ),
                ],
              ),
            ),
            if (snap.hasError) _message('${snap.error}'),
            if (data == null && !snap.hasError) _spinner(),
            if (data != null) ...[
              if (kind == SearchKind.artist && data.tracks.isNotEmpty) _heading(tr('Populaires')),
              for (final (i, t) in data.tracks.indexed)
                _Row(
                  item: t,
                  kind: SearchKind.track,
                  // Sur un album : son numéro plutôt que la même pochette partout.
                  number: kind == SearchKind.album ? i + 1 : null,
                  onTap: () {
                    RecentSearches.add(_input.text);
                    widget.play(data.tracks, i, uri: kind == SearchKind.album ? item.id : null);
                  },
                  save: _saveButton(t, SearchKind.track),
                ),
              if (data.albums.isNotEmpty)
                Row(
                  children: [
                    Expanded(child: _heading(tr('Discographie'))),
                    // Ordre de la discographie : un clic l'inverse (texte seul, gris).
                    TextButton(
                      style: TextButton.styleFrom(foregroundColor: _grey),
                      onPressed: () => _showAlbums(data.albums, oldestFirst: !_oldestFirst, shown: _albumsStep),
                      child: Text(
                        '${_oldestFirst ? tr('Plus anciens') : tr('Plus récents')} ${_oldestFirst ? '↑' : '↓'}',
                        style: _text.copyWith(color: _grey),
                      ),
                    ),
                  ],
                ),
              for (final a in (_oldestFirst ? data.albums.reversed : data.albums).take(_albumsShown))
                _Row(item: a, kind: SearchKind.album, onTap: () => _open(a, SearchKind.album), save: _saveButton(a, SearchKind.album)),
              if (data.albums.length > _albumsShown)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    style: TextButton.styleFrom(foregroundColor: _grey),
                    onPressed: () => _showAlbums(data.albums, oldestFirst: _oldestFirst, shown: _albumsShown + _albumsStep),
                    child: Text(tr('Afficher plus'), style: _text.copyWith(color: _grey, fontWeight: FontWeight.w700)),
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

/// Survol et clic à la Spotify (fond un peu plus clair, sans vague).
class _Tap extends StatelessWidget {
  const _Tap({required this.onTap, required this.child});

  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        hoverColor: _DrawerSearchState._hover,
        highlightColor: const Color(0xFF333333),
        splashFactory: NoSplash.splashFactory,
        onTap: onTap,
        child: child,
      ),
    );
  }
}

/// Pilule de filtre : blanche une fois choisie, comme dans Spotify.
class _Pill extends StatelessWidget {
  const _Pill({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? Colors.white : _DrawerSearchState._hover,
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        splashFactory: NoSplash.splashFactory,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Text(label, style: _DrawerSearchState._text.copyWith(color: selected ? Colors.black : Colors.white)),
        ),
      ),
    );
  }
}

/// Le gros bouton vert de lecture.
class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: _DrawerSearchState._green,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: const SizedBox.square(dimension: 44, child: Icon(Icons.play_arrow_rounded, size: 30, color: Colors.black)),
      ),
    );
  }
}

/// « + » cerclé gris, ou ✓ vert une fois dans la bibliothèque.
class _SaveButton extends StatelessWidget {
  const _SaveButton({required this.saved, required this.onTap});

  final bool saved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      visualDensity: VisualDensity.compact,
      icon: Icon(
        saved ? Icons.check_circle : Icons.add_circle_outline,
        size: 20,
        color: saved ? _DrawerSearchState._green : _DrawerSearchState._grey,
      ),
      onPressed: onTap,
    );
  }
}

/// Pochette (ou photo d'artiste, ronde) de [item], de [size] de côté.
Widget _cover(Track item, SearchKind kind, double size) {
  final url = item.artworkUrl;
  final round = kind == SearchKind.artist;
  return ClipRRect(
    borderRadius: BorderRadius.circular(round ? size / 2 : 4),
    child: SizedBox.square(
      dimension: size,
      child: url == null
          ? ColoredBox(
              color: const Color(0xFF282828),
              child: Icon(round ? Icons.person : Icons.music_note, size: size / 2, color: _DrawerSearchState._grey),
            )
          : Image.network(
              url,
              fit: BoxFit.cover,
              cacheWidth: (size * 2.4).round(),
              errorBuilder: (_, _, _) => const ColoredBox(color: Color(0xFF282828)),
            ),
    ),
  );
}

/// Le meilleur résultat : grande pochette, nom en gros, sa sorte dessous.
class _TopCard extends StatelessWidget {
  const _TopCard({required this.item, required this.kind, required this.onTap, this.save});

  final Track item;
  final SearchKind kind;
  final VoidCallback onTap;
  final Widget? save;

  @override
  Widget build(BuildContext context) {
    const text = _DrawerSearchState._text, grey = _DrawerSearchState._grey;
    final sort = switch (kind) {
      SearchKind.track => '${tr('Titre')} • ${item.artist}',
      SearchKind.artist => tr('Artiste'),
      SearchKind.album => '${tr('Album')} • ${item.artist}',
    };
    return Material(
      color: const Color(0xFF181818),
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        hoverColor: _DrawerSearchState._hover,
        splashFactory: NoSplash.splashFactory,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _cover(item, kind, 72),
              const SizedBox(height: 10),
              Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: text.copyWith(fontSize: 22, fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Row(
                children: [
                  Expanded(child: Text(sort, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.copyWith(color: grey))),
                  ?save,
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Une ligne, comme dans Spotify : pochette (ou numéro sur un album), nom,
/// sous-titre, « + », durée (titres).
class _Row extends StatelessWidget {
  const _Row({required this.item, required this.kind, required this.onTap, this.save, this.number});

  final Track item;
  final SearchKind kind;
  final VoidCallback onTap;
  final Widget? save;
  final int? number;

  static String _time(Duration? d) {
    if (d == null || d == Duration.zero) return '';
    final s = d.inSeconds;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    const text = _DrawerSearchState._text, grey = _DrawerSearchState._grey;
    return _Tap(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(6, 6, 0, 6),
        child: Row(
          children: [
            if (number case final n?)
              SizedBox(width: 26, child: Text('$n', textAlign: TextAlign.center, style: text.copyWith(color: grey)))
            else
              _cover(item, kind, 40),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.copyWith(fontSize: 14)),
                  Text(item.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.copyWith(color: grey)),
                ],
              ),
            ),
            ?save,
            if (kind == SearchKind.track)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text(_time(item.duration), style: text.copyWith(color: grey, fontSize: 12)),
              ),
          ],
        ),
      ),
    );
  }
}
