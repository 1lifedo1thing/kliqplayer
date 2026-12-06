import 'dart:async';
import 'dart:convert';
import 'dart:developer' show Timeline;
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:nativeapi/nativeapi.dart' show DisplayManager, Point, WindowShape;
import 'package:window_manager/window_manager.dart';

import '../core/player.dart';
import '../core/settings.dart';
import '../core/strings.dart';
import '../physics.dart';
import 'classic.dart';
import 'click.dart';
import 'jack_static.dart';
import 'drawer.dart';
import 'jack.dart';
import 'mini.dart';
import 'nano.dart';
import 'nanos.dart';
import 'vintage.dart';
import 'model.dart';
import 'nav.dart';
import 'screen.dart';
import 'search.dart';
import 'shuffle.dart';
import 'wheel.dart';

export 'wheel.dart' show DeviceWheel, WheelStyle, WheelZone;

part 'device_bench.dart';
part 'device_demo.dart';
part 'device_body.dart';
part 'device_painters.dart';
part 'device_window.dart';

/// Un shuffle joue dans le désordre, sauf si son interrupteur est sur
/// « dans l'ordre » (retenu d'une fois sur l'autre).
/// Un shuffle (sans écran) joue toujours en aléatoire : son interrupteur est
/// le verrou, comme sur les autres.
bool _shuffles(DeviceModel m) => !m.hasScreen;


/// Tous les modèles et leurs teintes, dans l'ordre du tiroir : par date de
/// sortie.
final List<DeviceModel> deviceModels = [
  const FirstGenModel(), // 2001
  const SecondGenModel(), // 2002
  const ThirdGenModel(), // 2003
  for (final c in MiniColor.gen1) MiniModel(c), // janvier 2004
  for (final c in FourthGenColor.values) FourthGenModel(c), // juillet 2004
  const PhotoModel(), // octobre 2004
  const Shuffle1Model(), // janvier 2005
  for (final c in MiniColor.gen2s) MiniModel(c), // février 2005
  for (final c in Nano1Color.values) Nano1Model(c), // septembre 2005
  const VideoModel(), // octobre 2005
  const VideoModel(ClassicColor.noir),
  const VideoModel(ClassicColor.u2), // juin 2006
  for (final c in nano2Colors) Nano2Model(c), // septembre 2006
  for (final c in shuffle2Colors) Shuffle2Model(c), // septembre 2006
  const ClassicModel(), // septembre 2007
  const ClassicModel(ClassicColor.noir),
  for (final c in NanoColor.values) NanoModel(c), // septembre 2007
  for (final c in nano4Colors) Nano4Model(c), // 2008
  for (final c in nano5Colors) Nano5Model(c), // septembre 2009
  for (final c in shuffle4Colors) Shuffle4Model(c), // septembre 2010
];

/// Limites de la fenêtre autour de l'appareil [model], posé en [device] sur
/// l'écran [screen] (tout en coordonnées de l'écran) : la place de ses
/// poignées et de son ombre sur les côtés, jusqu'au bord de l'écran du côté
/// de son câble, et [drawerRoom] de plus du côté du tiroir ([drawerSide] :
/// 1 à droite, -1 à gauche, 0 tiroir rentré).
@visibleForTesting
Rect windowFrameFor(DeviceModel model, Rect device, Rect screen, {int drawerSide = 0, double drawerRoom = 0}) {
  final margin = model.margin;
  final side = math.max(margin.left, (model.windowSize.width - device.width) / 2);
  var left = device.left - side, right = device.right + side;
  if (drawerSide > 0) right += drawerRoom;
  if (drawerSide < 0) left -= drawerRoom;
  final top = model.jackOnTop ? math.min(screen.top, device.top - margin.top) : device.top - margin.top;
  final bottom = model.jackOnTop ? device.bottom + margin.bottom : math.max(screen.bottom, device.bottom + margin.bottom);
  return Rect.fromLTRB(left, top, right, bottom);
}

/// Faux tant que le baladeur monte à l'ouverture de l'appli (main.dart) : la
/// prise attend qu'il soit arrivé pour se brancher.
final deviceLanded = ValueNotifier(true);

/// Étapes d'un changement d'appareil.
enum _Swap {
  none,

  /// L'écran s'éteint d'abord.
  poweringOff,

  /// La prise sort d'un coup sec, puis remonte hors de la fenêtre.
  unplugging,

  /// L'appareil en main vole jusqu'à son emplacement du tiroir.
  stowing,

  /// Le nouveau sort de son emplacement et vient au centre.
  unstowing,

  /// La prise redescend et s'enfiche.
  plugging,
}

/// L'appareil qui flotte au milieu de la fenêtre, et le tiroir des autres
/// modèles qui sort du bord droit (poignée au survol du bord, ou touche T).
///
/// Sans [initial], c'est le dernier modèle choisi dans le tiroir (retenu
/// d'un lancement à l'autre) ; avec, le modèle est imposé au départ et le
/// choix n'est pas enregistré (tests).
class DeviceStage extends StatefulWidget {
  const DeviceStage({super.key, required this.player, this.initial});

  final PlayerController player;
  final DeviceModel? initial;

  /// Pour les tests : le baladeur se déplace à la main dans la fenêtre, comme
  /// sous Windows.
  @visibleForTesting
  static bool debugDragInside = false;

  /// Le modèle qui s'affichera au lancement.
  static DeviceModel get savedModel => _DeviceStageState._saved();

  @override
  State<DeviceStage> createState() => _DeviceStageState();
}

class _DeviceStageState extends State<DeviceStage> with SingleTickerProviderStateMixin, _ManagedWindow {
  static const _settingsKey = 'device.model';

  @override
  late DeviceModel _model = widget.initial ?? _saved();

  /// Navigation dans les menus : elle appartient à la scène, pas à
  /// l'appareil, si bien qu'en changeant de baladeur on reste sur le même écran.
  late final DeviceNav _nav = DeviceNav(widget.player, look: _model.look)
    ..coverPalette = _model.coverPalette
    ..coverColor = _model.coverColor;
  @override
  bool get _remember => widget.initial == null;

  late final Ticker _ticker = createTicker(_tick);
  Duration _last = Duration.zero;

  /// Ouverture du tiroir (0 fermé, 1 ouvert ; un léger rebond dépasse 1).
  final _open = Spring(0, stiffness: 230, damping: 0.78);

  /// Jeu maximal du tiroir tenu par sa poignée, en pixels : en hauteur, et
  /// vers l'extérieur une fois sorti.
  static const double _stop = 12;

  /// Côté où sort le tiroir : 1 à droite, -1 à gauche (la poignée tirée).
  @override
  int _side = 1;

  /// Les poignées derrière les coins du haut, qui dépassent un peu plus
  /// quand la souris les approche (gauche, droite).
  final _peekL = Spring(0, stiffness: 420, damping: 0.9);
  final _peekR = Spring(0, stiffness: 420, damping: 0.9);
  int _hoverSide = 0;

  /// La souris est sur la molette : les poignées du tiroir (et les boutons
  /// de déplacement dessous) restent cachées et ne prennent pas les clics (sur les petits modèles, la molette est
  /// tout près des coins).
  bool _overWheel = false;

  /// Les poignées (tiroir, déplacement, taille) restent cachées : souris sur
  /// la molette, ou verrou mis.
  bool get _handsOff => _overWheel || _nav.locked;

  /// Le verrou vient de changer : les poignées rentrent ou peuvent ressortir.
  bool _lockSeen = false;
  void _lockChanged() {
    if (_nav.locked == _lockSeen) return;
    _lockSeen = _nav.locked;
    setState(() {});
    _kick();
  }

  /// La molette à l'écran (centre et rayon), relevée à chaque construction.
  Offset _wheelAt = Offset.zero;
  double _wheelRadius = 0;

  void _trackWheel(Offset pointer) {
    // Près d'un coin du bas : sa poignée de redimensionnement apparaît.
    final dev = _devLocal;
    var grip = 0;
    if (dev != null && _canResize) {
      // Autour de la languette, au flanc, juste au-dessus de l'arrondi du coin.
      final k = _tabScale(dev), corner = _model.cornerRadius * dev.width / _model.size.width;
      final y = dev.bottom - corner - 25 * k, reach = 60 * k;
      if ((pointer - Offset(dev.left, y)).distance < reach) grip = -1;
      if ((pointer - Offset(dev.right, y)).distance < reach) grip = 1;
    }
    // Un peu de marge autour : on vise souvent le bord de la molette.
    final over = (pointer - _wheelAt).distance <= _wheelRadius + 8;
    if (over == _overWheel && grip == _nearGrip) return;
    setState(() {
      _overWheel = over;
      _nearGrip = grip;
    });
    _kick();
  }

  // --- Taille choisie à la main (position libre, Windows) --------------------

  static const _sizeKey = 'device.size';

  /// Taille de l'appareil choisie avec les poignées des coins du bas (1 : celle
  /// que la scène lui donne).
  @override
  late double _userScale = (_remember ? double.tryParse(Settings.getString(_sizeKey) ?? '') : null)?.clamp(0.5, 1.8) ?? 1;

  /// Redimensionnable : en position libre sous Windows (il se déplace dans la
  /// fenêtre, on change sa taille), sous macOS (la fenêtre, réglée par
  /// l'appli autour de lui, suit), et sous Linux (on change la taille de la
  /// fenêtre, qu'il remplit ; sans effet si le gestionnaire la range en
  /// mosaïque). Pas dans les tests, sauf [debugDragInside].
  bool get _canResize =>
      (deviceFree.value && _dragsInside) || _win != null || (_remember && Platform.isLinux && !_dragsInside);

  /// Agrandi ou rapetissé dans la scène : seulement quand il s'y déplace
  /// (Windows) ; ailleurs, c'est la fenêtre qui change de taille.
  double get _sizeScale => deviceFree.value && _dragsInside ? _userScale : 1;


  /// L'appareil dans la scène (avant le décalage de sa position libre).
  Rect? _devLocal;

  /// Coin du bas dont la poignée est visible : -1 gauche, 1 droite, 0 aucun.
  int _nearGrip = 0;
  int _resizing = 0;
  double _resizeFrom = 1, _resizeDist = 1;
  Offset _resizeCenter = Offset.zero;

  void _resizeStart(int side, DragStartDetails d) {
    final dev = _devLocal, box = _stageKey.currentContext?.findRenderObject();
    if (dev == null || box is! RenderBox) return;
    _resizeCenter = box.localToGlobal(dev.center);
    _resizeDist = math.max(20, (d.globalPosition - _resizeCenter).distance);
    _resizeFrom = _userScale;
    setState(() => _resizing = side);
    if (Platform.isLinux && !_dragsInside && _remember) {
      // Linux : sous Wayland, une appli ne peut pas se retailler elle-même ;
      // le compositeur s'en charge, depuis ce coin, jusqu'au relâchement.
      try {
        WindowManager.instance.getCurrent()?.startResizing(side < 0 ? ResizeEdge.bottomLeft : ResizeEdge.bottomRight);
      } catch (_) {}
      _resizing = 0;
    }
  }

  void _resizeUpdate(DragUpdateDetails d) {
    if (_resizing == 0) return;
    final ratio = (d.globalPosition - _resizeCenter).distance / _resizeDist;
    final next = (_resizeFrom * ratio).clamp(0.5, _maxUserScale);
    setState(() => _userScale = next);
    final anchor = _anchor;
    if (_win != null && anchor != null) {
      // macOS : il change de taille à l'écran, la fenêtre se refait autour.
      _anchor = Rect.fromCenter(center: anchor.center, width: _model.size.width * next, height: _model.size.height * next);
      _frame = null;
      _applyFrame();
    }
    _kick();
  }

  void _resizeEnd() {
    if (_resizing == 0) return;
    setState(() => _resizing = 0);
    if (_remember) Settings.setString(_sizeKey, _userScale.toStringAsFixed(3));
    _kick();
  }

  /// Poignée de redimensionnement, cachée derrière le coin du bas [side] de
  /// l'appareil [dev] : même languette de métal que celles du tiroir, elle
  /// glisse dehors quand la souris approche de ce coin.
  Widget _resizeGrip(int side, Rect dev, double corner, double openC) {
    final k = _tabScale(dev);
    final width = 40.0 * k, height = 30.0 * k, reach = 22.0 * k;
    final shown = _canResize && !_nav.locked && openC < 0.05 && _phase == _Swap.none && (_nearGrip == side || _resizing == side);
    final hidden = side > 0 ? 0.0 : reach, out = side > 0 ? reach : 0.0;
    return Positioned(
      left: side > 0 ? dev.right - width : dev.left - reach,
      top: dev.bottom - corner - 10 * k - height,
      width: width + reach,
      height: height,
      child: IgnorePointer(
        ignoring: !shown,
        child: Stack(
          children: [
            AnimatedPositioned(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOut,
              left: shown ? out : hidden,
              top: 0,
              width: width,
              height: height,
              // (Pas opaque : la scène doit continuer à suivre la souris, sinon
              // elle croit qu'on est parti et la languette rentre.)
              child: MouseRegion(
                opaque: false,
                // macOS n'a pas de curseur de redimensionnement en diagonale (Flutter y retombe sur la flèche).
                cursor: Platform.isMacOS
                    ? SystemMouseCursors.click
                    : side < 0 ? SystemMouseCursors.resizeUpRightDownLeft : SystemMouseCursors.resizeUpLeftDownRight,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  dragStartBehavior: DragStartBehavior.down,
                  onPanStart: (d) => _resizeStart(side, d),
                  onPanUpdate: _resizeUpdate,
                  onPanEnd: (_) => _resizeEnd(),
                  onPanCancel: _resizeEnd,
                  // Rentrée, même son ombre disparaît.
                  child: AnimatedOpacity(
                    opacity: shown ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: CustomPaint(painter: _HandlePainter(side, resize: true)),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
  bool _wantOpen = false;

  /// Le tiroir montre la recherche au lieu des modèles.
  bool _searching = false;

  /// Fermetures du tiroir : à chacune, ses emplacements reviennent sur
  /// l'appareil en main (refait tiroir rangé : sa photo est prête avant
  /// qu'il ressorte).
  int _drawerClosings = 0;
  bool _drawerWasOpen = false;
  final _searchFocus = FocusNode();

  /// Rend le clavier au baladeur (Espace, T…), sinon il irait au champ caché.
  void _releaseSearchFocus() {
    if (_searchFocus.hasFocus) _searchFocus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
  }

  // Lâché après avoir été tenu (Windows) : le baladeur glisse d'où on l'a posé
  // jusqu'à sa place. Le décalage qui reste à parcourir, ramené à zéro.
  final _backX = Spring(0, stiffness: 190, damping: 0.9);
  final _backY = Spring(0, stiffness: 190, damping: 0.9);
  Offset? _backFrom;
  Rect? _backWindow;
  Timer? _backGiveUp;

  @override
  Rect? _deviceShown;
  @override
  Size _stageSize = Size.zero;

  /// Tenu à la main, ou emporté par Windows : le décalage ne se résorbe pas.
  bool _backHeld = false;

  // Position libre (Réglages › Position, Windows) : lâché, le baladeur reste où
  // on l'a posé. Ce décalage par rapport à sa place, gardé d'un lancement à
  // l'autre.
  static const _freeKey = 'device.freeAt';
  late Offset _freeAt = () {
    final xy = (_remember ? Settings.getString(_freeKey) ?? '' : '').split(',').map(double.tryParse).toList();
    return xy.length == 2 && xy[0] != null && xy[1] != null ? Offset(xy[0]!, xy[1]!) : Offset.zero;
  }();

  /// Là où le décalage va se poser : en position libre, là où on a lâché
  /// le baladeur, tiroir sorti ou non.
  Offset get _backRest => deviceFree.value && _dragsInside ? _freeAt + Offset(_drawerNudge, 0) : Offset.zero;

  /// Position libre, tiroir sorti près d'un bord de l'écran : de combien
  /// le baladeur s'écarte du bord pour que le tiroir tienne à l'écran (il y
  /// retourne, tiroir rentré).
  double _drawerNudge = 0;

  /// Le câble change de côté : seule la marge autour de l'appareil change (pas
  /// la fenêtre : sous Linux, la place du câble est gardée des deux côtés).
  /// On le débranche, puis on le rebranche de l'autre côté (pendant un
  /// changement d'appareil, le nouveau sera branché du bon côté).
  void _cableChanged() {
    if (!mounted || _phase != _Swap.none) return;
    final before = cableShown, wasTop = _model.jackOnTop;
    cableShown = cableSide.value;
    if (_model.jackOnTop == wasTop) return; // même côté pour ce modèle : rien ne bouge
    cableShown = before; // débranché d'abord, de son côté actuel
    _cableSwap = true;
    _startUnplugging();
  }

  /// Le câble change de côté (pas d'appareil) : débranché, il revient de
  /// l'autre côté, sans vol ni écran éteint (l'appareil reste vivant, pas
  /// en photo : son écran continue de bouger).
  bool _cableSwap = false;

  void _freeChanged() {
    if (!mounted) return;
    if (_remember && Platform.isLinux && !_dragsInside) {
      _limitWindow();
      _fitLinuxWindow();
    }
    setState(_kick);
  }

  /// Linux : retaillée à la main (poignées des coins), la fenêtre ne garde
  /// pas les proportions du baladeur ; on la resserre sur lui une fois
  /// qu'elle ne bouge plus. Hyprland ignore la découpe des clics : tout le
  /// cadre de la fenêtre prend le survol, vide compris.
  /// (Aussi en changeant d'appareil ou de position, fixe ou libre.)
  Timer? _tightenTimer;
  Object? _tightenKey;
  Size? _tightenFor;

  void _tightenLater(Size s) {
    final key = (s, _model, deviceFree.value);
    if (key == _tightenKey) return;
    _tightenKey = key;
    _tightenFor = s;
    _tightenTimer?.cancel();
    _tightenTimer = Timer(const Duration(milliseconds: 400), _tightenLinuxWindow);
  }

  void _tightenLinuxWindow() {
    final s = _tightenFor;
    if (!mounted || s == null) return;
    // Tiroir sorti (il prend la place à côté du baladeur), échange en cours :
    // on réessaiera à la prochaine image.
    if (_wantOpen || _open.value != 0 || _phase != _Swap.none) {
      _tightenKey = null;
      return;
    }
    final m = _model, pad = _devicePadding(s.width, s.height);
    final f = math.min(_homeFit, math.min((s.width - pad.horizontal) / m.size.width, (s.height - pad.vertical) / m.size.height));
    // Toujours de quoi sortir le tiroir à côté de l'appareil entier, comme
    // dans une tuile : la retailler à chaque ouverture laisse voir l'ancienne
    // image étirée (Flutter n'a que 100 ms pour en peindre une à la nouvelle
    // taille, sinon GTK montre l'ancienne). Le baladeur reste au centre.
    final devW = m.size.width * f;
    final drawer = _floatDrawerW(m, devW, _drawerScaleFor(m, m.size.height * f * _sizeScale));
    final w = math.max(devW + pad.horizontal, devW + drawer - _tuck + 2 * 14);
    // La place du câble (position fixe) dépend de la hauteur : quelques tours suffisent.
    var h = s.height;
    for (var i = 0; i < 4; i++) {
      h = m.size.height * f + _devicePadding(w, h).vertical;
    }
    // (Déjà à la bonne taille : on regarde quand même si elle flotte.)
    _resizeLinuxWindow(w, h, resize: (w - s.width).abs() >= 2 || (h - s.height).abs() >= 2);
  }

  static bool _noAnim = false;

  /// Linux : la fenêtre est flottante (pas en tuile) ; elle garde alors la
  /// place du tiroir, à cette largeur ([ds] : échelle du tiroir).
  bool _floating = false;
  static double _floatDrawerW(DeviceModel m, double deviceW, double ds) {
    // Les nano fines (toutes sauf la 3G, trapue) : à leur largeur, le tiroir
    // sortirait trop peu ; on le compte sur leur hauteur, comme un Classic
    // (1,7 × sa largeur, c'est à peu près sa hauteur).
    final thin = m.family.startsWith('nano') && m.size.height > 2 * m.size.width;
    return (thin ? deviceW * m.size.height / m.size.width : deviceW * 1.7).clamp(230.0, 560.0) * ds;
  }

  void _setFloating(bool on) {
    if (on == _floating || !mounted) return;
    setState(() => _floating = on);
    _limitWindow(); // (Hyprland : taille minimale seulement en flottant)
    // La marge du câble vient de changer : la taille de la fenêtre flottante est à recalculer.
    _tightenKey = null;
    if (_tightenFor case final s?) _tightenLater(s);
  }
  static final _hyprland = Platform.isLinux && Platform.environment['HYPRLAND_INSTANCE_SIGNATURE'] != null;

  /// Linux : la fenêtre à [w] × [h], même centre.
  Future<void> _resizeLinuxWindow(double w, double h, {bool resize = true}) async {
    // Hyprland n'écoute pas la taille que demande une fenêtre flottante : on la lui donne
    // (et rien à GTK, qui la rappliquerait plus tard, par-dessus).
    if (!_hyprland) {
      _setFloating(true); // (la tuile d'un autre gestionnaire ignore la taille demandée)
      if (!resize) return;
      try {
        final win = WindowManager.instance.getCurrent();
        if (win == null) return;
        win.contentBounds = Rect.fromCenter(center: win.contentBounds.toRect().center, width: w, height: h).toNative();
      } catch (_) {}
    } else {
      final x = w.round(), y = h.round(), at = 'pid:$pid';
      return () async {
        // En tuile, la retailler changerait le partage avec ses voisines, qui la
        // retailleraient à leur tour : sans fin. On la laisse à Hyprland.
        final clients = await Process.run('hyprctl', ['-j', 'clients']);
        final me = (jsonDecode('${clients.stdout}') as List).where((c) => c['pid'] == pid);
        _setFloating(me.isNotEmpty && me.first['floating'] == true);
        if (!_floating || !resize) return;
        // Hyprland anime le changement de taille en étirant l'ancienne image
        // (molette ovale) : pas d'animation pour cette fenêtre.
        if (!_noAnim) {
          _noAnim = true;
          await Process.run('hyprctl', ['dispatch', 'hl.dsp.window.set_prop({ window = "$at", prop = "no_anim", value = "1" })']);
        }
        final r = await Process.run('hyprctl', ['dispatch', 'hl.dsp.window.resize({ x = $x, y = $y, window = "$at" })']);
        // (Configuration d'avant Lua.)
        if ('${r.stdout}'.trim() != 'ok') await Process.run('hyprctl', ['dispatch', 'resizewindowpixel', 'exact $x $y,$at']);
      }()
          .catchError((_) {});
    }
  }

  /// Linux : la fenêtre perd (position libre) ou retrouve la place du câble,
  /// en haut et en bas ; le baladeur garde sa taille.
  void _fitLinuxWindow() {
    try {
      // La vue Flutter : nativeapi compte dans contentBounds la marge de l'ombre (fenêtre flottante).
      final view = WidgetsBinding.instance.platformDispatcher.views.first;
      final now = view.physicalSize / view.devicePixelRatio;
      final m = _model.margin, room = now.height * 0.25;
      final h = deviceFree.value
          ? now.height - math.max(m.top, room) - math.max(m.bottom, room) + m.vertical
          : 2 * (now.height - m.vertical);
      _resizeLinuxWindow(now.width, h);
    } catch (_) {}
  }

  /// [at] ramené là où l'appareil ([dev], à sa place) garde au moins un
  /// quart de lui dans la fenêtre ([w] × [h]) : on peut le laisser à moitié
  /// sorti de l'écran, pas l'y perdre.
  static Offset _keepInside(Offset at, Rect dev, double w, double h) {
    final kx = dev.width / 4, ky = dev.height / 4;
    double fit(double v, double lo, double hi) => lo > hi ? 0 : v.clamp(lo, hi);
    return Offset(fit(at.dx, kx - dev.right, w - kx - dev.left), fit(at.dy, ky - dev.bottom, h - ky - dev.top));
  }

  /// Tenu : où doit être son centre (à l'écran), l'écart entre ce centre et
  /// le pointeur, le pointeur (à l'écran), et la zone quittée pour l'occasion.
  Offset? _heldCenter;
  Offset _grab = Offset.zero, _heldPointer = Offset.zero;
  Rect? _heldDock;

  /// On attrape l'appareil ([pointer] : dans la fenêtre). Faux : ce n'est
  /// pas à nous de le déplacer (c'est la fenêtre qu'on déplace).
  bool _holdBegin(Offset pointer) {
    if (!_dragsInside) return false;
    final dev = _deviceShown;
    // Tiroir sorti, échange, pas encore arrivé : il ne bouge pas.
    if (dev == null || _wantOpen || _open.value != 0 || _phase != _Swap.none || !deviceLanded.value) return true;
    final origin = _origin;
    _heldPointer = origin + pointer;
    _grab = pointer - dev.center;
    _heldCenter = _heldPointer - _grab;
    _backHeld = true;
    _backFrom = null;
    // (Rangé dans une zone, il y reste le temps qu'on le tienne : retailler
    // la fenêtre maintenant l'étirerait un instant.)
    _heldDock = _dock;
    setState(() {});
    return true;
  }

  void _holdUpdate(Offset pointer) {
    if (_heldCenter == null) return;
    _heldPointer = _origin + pointer;
    if (_atTop(_heldPointer)) {
      // Emporté par Windows : il reste sous le pointeur, tel quel.
      _heldCenter = null;
      _heldDock = null;
      _handToSystem();
      return;
    }
    final center = _heldPointer - _grab;
    final dock = _heldDock, dev = _deviceShown;
    if (dock != null && dev != null) {
      _growIfLeaving(Rect.fromCenter(center: center, width: dev.width, height: dev.height), dock);
    }
    setState(() => _heldCenter = center);
  }

  void _holdEnd() {
    final center = _heldCenter;
    if (center == null) return;
    final dock = _heldDock;
    _heldCenter = null;
    _heldDock = null;
    _dropHeld(center, _heldPointer, dock);
  }

  @override
  void _glideHome(Offset from, Rect window) {
    _backFrom = from;
    _backWindow = window;
    // (Si la fenêtre ne prend jamais cette taille, on n'attend pas.)
    _backGiveUp?.cancel();
    _backGiveUp = Timer(const Duration(seconds: 1), _settleHome);
    if (mounted) setState(() {});
  }

  @override
  bool get _dropPending => _backFrom != null;

  @override
  void _settleHome() {
    _backGiveUp?.cancel();
    _backFrom = null;
    if (!_backHeld) return;
    _backHeld = false;
    if (mounted) setState(_kick);
  }

  /// Pour les tests : comme si on venait de lâcher le baladeur en [from].
  @visibleForTesting
  void debugGlideHome(Offset from, Rect window) => _glideHome(from, window);

  /// Décalage vertical du tiroir quand on le tire de travers : un ressort
  /// le ramène toujours dans l'axe.
  final _lift = Spring(0, stiffness: 420, damping: 0.8);

  // Tiroir tenu à la main.
  bool _dragging = false;
  double _dragStart = 0;
  Offset _drag = Offset.zero;
  double _drawerW = 300;

  /// Part du tiroir qui reste engagée derrière le baladeur, ouvert.
  static const double _tuck = 28;

  /// Au tout début de l'ouverture, son bord extérieur part de ce retrait
  /// derrière le flanc du baladeur : juste à la ligne où il devient visible,
  /// pour qu'il apparaisse dès la première image.
  static const double _hideBack = _tuck + 4;

  /// Course du tiroir, de rangé à ouvert.
  double get _travel => _drawerW - _tuck + _hideBack;

  /// Un emplacement par famille, dans l'ordre de [deviceModels].
  static final List<List<DeviceModel>> _families = [
    for (final f in {for (final m in deviceModels) m.family})
      [
        for (final m in deviceModels)
          if (m.family == f) m,
      ],
  ];

  /// Teinte montrée dans l'emplacement de chaque famille : la première ;
  /// celle de l'appareil en main reste la sienne.
  late final Map<String, DeviceModel> _shown = {
    for (final f in _families) f.first.family: f.first,
    _model.family: _model,
  };

  // --- Prise jack et changement d'appareil ------------------------------------

  _Swap _phase = _Swap.none;
  @override
  DeviceModel? _incoming;

  /// Hauteur dont la prise est sortie, en unités de l'appareil (0 = enfoncée).
  final _plug = Spring(0, stiffness: 500, damping: 0.55);
  double _plugTarget = 0;
  double _plugHold = 0;
  bool _plugClicked = false;

  /// Le grésillement de la pointe qui entre a déjà été joué.
  bool _plugCrackled = false;

  /// Hauteur du « pop » quand on arrache la prise, avant qu'elle s'en aille.
  static const double _popHeight = 46;

  /// Vol d'un appareil entre le centre et le tiroir (0 → 1).
  final _fly = Spring(0, stiffness: 150, damping: 0.86);
  Rect? _natural; // où l'appareil serait sans le vol
  Rect? _flyFrom;
  Rect? _flyTo;
  bool _hideDevice = false;

  /// La fenêtre a le clavier (voyant de la prise). Tant que le système ne
  /// dit rien, on la tient pour active.
  bool _focused = (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) == AppLifecycleState.resumed;
  late final _focusWatch = AppLifecycleListener(onStateChange: (state) {
    final focused = state == AppLifecycleState.resumed;
    if (focused != _focused && mounted) {
      _focused = focused;
      _kick(); // le voyant s'allume ou s'éteint en fondu (voir _stepGlow)
    }
  });

  /// Éclat du voyant, de 0 (éteint) à 1 (allumé), qui suit [_focused].
  late double _glow = _focused ? 1 : 0;

  /// Durée du fondu du voyant.
  static const _glowTime = 0.2;

  /// Le même éclat, adouci, pour les boutons rétroéclairés (3e génération).
  late final _lit = ValueNotifier(_glow);

  void _stepGlow(double dt) {
    final target = _focused ? 1.0 : 0.0;
    if (_glow < target) _glow = math.min(target, _glow + dt / _glowTime);
    if (_glow > target) _glow = math.max(target, _glow - dt / _glowTime);
    _lit.value = Curves.easeInOut.transform(_glow);
  }

  /// Ballant du câble, relancé quand l'appareil bouge.
  final _sway = Spring(0, stiffness: 55, damping: 0.28);
  double? _lastSocketX;

  final _stageKey = GlobalKey();
  final Map<String, GlobalKey> _deviceKeys = {};
  late final Map<String, GlobalKey> _slotKeys = {for (final f in _families) f.first.family: GlobalKey()};

  GlobalKey _deviceKey(DeviceModel m) => _deviceKeys.putIfAbsent(m.id, GlobalKey.new);

  @override
  void initState() {
    super.initState();
    widget.player.setForcedShuffle(_shuffles(_model));
    if (_win != null) WidgetsBinding.instance.addPostFrameCallback((_) => _takeWindow());
    WidgetsBinding.instance.addPostFrameCallback((_) => _limitWindow());
    _takeFullWindow();
    deviceFree.addListener(_freeChanged);
    cableSide.addListener(_cableChanged);
    _nav.addListener(_lockChanged);
    _focusWatch; // (créé maintenant : il n'écoute qu'une fois construit)
    // (En position libre, il arrive tout de suite là où on l'avait laissé.)
    _backX.value = _backRest.dx;
    _backY.value = _backRest.dy;
    if (_remember) {
      // Au lancement, la prise vient se brancher, une fois le baladeur arrivé
      // (voir main.dart) ; l'écran s'allume au branchement.
      // (La cible aussi : la scène peut s'animer pendant la montée, souris
      // sur la fenêtre, et le ressort ramènerait sinon la prise jusqu'à la
      // prise femelle sans qu'on la voie, déjà branchée à l'arrivée.)
      _plug.value = _plugTarget = JackGeometry.away;
      if (deviceLanded.value) {
        _startPlugging();
      } else {
        deviceLanded.addListener(_landed);
      }
    }
    if (Platform.environment['LECTEUR_BENCH'] != null) _bench();
    if (Platform.environment['LECTEUR_DEMO'] != null) _demo();
  }

  void _landed() {
    if (!deviceLanded.value) return;
    deviceLanded.removeListener(_landed);
    if (mounted) _startPlugging();
  }

  static DeviceModel _saved() {
    final id = Settings.getString(_settingsKey);
    // Par défaut, le Classic.
    return deviceModels.firstWhere((m) => m.id == id, orElse: () => const ClassicModel());
  }

  @override
  void dispose() {
    deviceLanded.removeListener(_landed);
    deviceFree.removeListener(_freeChanged);
    cableSide.removeListener(_cableChanged);
    _nav.removeListener(_lockChanged);
    _focusWatch.dispose();
    _lit.dispose();
    _liveTimer?.cancel();
    _dragSettle?.cancel();
    _refit?.cancel();
    _tightenTimer?.cancel();
    _hiddenTooLong?.cancel();
    _backGiveUp?.cancel();
    _nav.dispose();
    _drawerSnap.dispose();
    _searchFocus.dispose();
    _deviceSnap.dispose();
    _ticker.dispose();
    super.dispose();
  }

  void _kick() {
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  void _tick(Duration elapsed) {
    final dt = ((elapsed - _last).inMicroseconds / 1e6).clamp(0.0, 1 / 30);
    _last = elapsed;
    if (!_dragging) {
      _open.step(_wantOpen ? 1 : 0, dt);
      // L'élan du lâcher ne l'emmène pas plus loin que la butée.
      final most = 1 + _stop / _travel;
      if (_open.value > most) {
        _open.value = most;
        _open.velocity = math.min(_open.velocity, 0);
      }
      _lift.step(0, dt);
      if (_open.isSettled) {
        _open.value = _wantOpen ? 1 : 0;
        if (_wantOpen) {
          _drawerWasOpen = true;
        } else if (_drawerWasOpen) {
          _drawerWasOpen = false;
          _drawerClosings++;
        }
        // Rentré : la fenêtre reprend sa taille.
        if (!_wantOpen && _frameDrawer && _phase == _Swap.none) {
          _frameDrawer = false;
          _applyFrame();
        }
      }
      if (_lift.isSettled) _lift.value = 0;
    }
    if (!_backHeld) {
      final rest = _backRest;
      for (final (back, to) in [(_backX, rest.dx), (_backY, rest.dy)]) {
        back.step(to, dt);
        if (back.isSettled) back.value = to;
      }
    }
    for (final (peek, side) in [(_peekL, -1), (_peekR, 1)]) {
      final near = _hoverSide == side && !_handsOff;
      final target = near && !_wantOpen && !_dragging ? 1.0 : 0.0;
      peek.step(target, dt);
      if (peek.isSettled) peek.value = target;
    }
    if (_geoFrom != null) {
      _morph.step(1, dt);
      // Le ressort s'approche de 1 pendant près d'une seconde, à coups de
      // fractions de pixel : chacune refait les photos du tiroir (coque,
      // mousse, parois), une vingtaine de ms de rendu. Le dernier 0,5 % se saute.
      if (_morph.isSettled || _morph.value > 0.995) {
        _morph.value = 1;
        _geoFrom = null;
      }
    }
    _stepSwap(dt);
    if (_powerOnPending && _phase == _Swap.none && !_dragging && _open.isSettled && _open.value == (_wantOpen ? 1 : 0)) {
      _powerOnPending = false;
      screenPower.value = true;
    }
    _stepSway(dt);
    _stepGlow(dt);
    if (!_wantOpen) _releaseSearchFocus();
    _updateDrawerSnap();
    setState(() {});
    if (!_dragging &&
        _phase == _Swap.none &&
        _open.isSettled &&
        _peekL.isSettled &&
        _peekR.isSettled &&
        _lift.isSettled &&
        (_backHeld || (_backX.isSettled && _backY.isSettled)) &&
        _swaySettled &&
        _glow == (_focused ? 1 : 0) &&
        _geoFrom == null &&
        _plug.isSettled) {
      _ticker.stop();
    }
  }

  // --- Changement d'appareil : débrancher, ranger, sortir, brancher ----------

  /// Rectangle d'un widget dans le repère de la scène (transformations comprises).
  Rect? _rectOf(GlobalKey? key) {
    final box = key?.currentContext?.findRenderObject();
    final stage = _stageKey.currentContext?.findRenderObject();
    if (box is! RenderBox || stage is! RenderBox || !box.attached || !box.hasSize) return null;
    return MatrixUtils.transformRect(box.getTransformTo(stage), Offset.zero & box.size);
  }

  void _startSwap(DeviceModel to) {
    _revealSlot(_model.family);
    _incoming = to;
    // La fenêtre fait la place aux deux, le temps de l'échange.
    _applyFrame();
    // L'écran s'éteint, puis on débranche : l'appareil voyage éteint, en
    // photo, sans redessiner son écran à chaque image.
    screenPower.value = false;
    _offHold = 0;
    _phase = _Swap.poweringOff;
    _kick();
  }

  double _offHold = 0;
  bool _powerOnPending = false;

  void _startUnplugging() {
    // Prise arrachée : plus de son, comme avec de vrais écouteurs.
    widget.player.unplug();
    JackStatic.instance.unplug();
    _phase = _Swap.unplugging;
    _plugTarget = _popHeight;
    _plug
      ..stiffness = 520
      ..damping = 0.5;
    _plugHold = 0;
    _kick();
  }

  /// Le tiroir défile vers l'emplacement d'où va sortir le nouvel appareil :
  /// il attend d'y être pour s'envoler.
  bool _revealing = false;

  /// Fait défiler le tiroir jusqu'à l'emplacement de [family] s'il n'est pas
  /// entièrement visible : l'appareil va s'y ranger (ou en sortir), on doit
  /// le voir.
  Future<void> _revealSlot(String family) async {
    final context = _slotKeys[family]?.currentContext;
    if (context == null) return;
    final scrollable = Scrollable.maybeOf(context);
    final slot = _rectOf(_slotKeys[family]);
    final viewport = scrollable?.context.findRenderObject();
    final stage = _stageKey.currentContext?.findRenderObject();
    if (scrollable == null || slot == null || viewport is! RenderBox || stage is! RenderBox) return;
    final view = MatrixUtils.transformRect(viewport.getTransformTo(stage), Offset.zero & viewport.size);
    if (slot.top >= view.top && slot.bottom <= view.bottom) return;
    await Scrollable.ensureVisible(
      context,
      alignment: 0.5,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeInOutCubic,
    );
  }

  void _startPlugging() {
    _phase = _Swap.plugging;
    _plugTarget = 0;
    _plugClicked = false;
    _plugCrackled = false;
    _plug
      ..stiffness = 170
      ..damping = 0.9
      ..velocity = 0;
    _kick();
  }

  void _stepSwap(double dt) {
    _plug.step(_plugTarget, dt);
    // La pointe touche les lamelles de la prise femelle : ça grésille.
    if (_phase == _Swap.plugging && !_plugCrackled && _plug.value < JackGeometry.tipLength) {
      _plugCrackled = true;
      JackStatic.instance.plugIn();
    }
    // La prise bute au fond de la prise femelle : petit rebond (sans clic,
    // le grésillement suffit).
    if (_plug.value < 0) {
      _plug.value = 0;
      if (_plug.velocity < 0) _plug.velocity = -_plug.velocity * 0.22;
      if (!_plugClicked) {
        _plugClicked = true;
        // Rebranchée : le son revient.
        widget.player.plug();
      }
    }

    switch (_phase) {
      case _Swap.none:
        break;
      case _Swap.poweringOff:
        _offHold += dt;
        if (_offHold > 0.26) _startUnplugging();
      case _Swap.unplugging:
        if (_plugTarget == _popHeight) {
          // Arrachée : elle marque un temps, puis s'en va vers le haut.
          if (_plug.value > _popHeight * 0.8) _plugHold += dt;
          if (_plugHold > 0.14) {
            _plugTarget = JackGeometry.away;
            _plug
              ..stiffness = 40
              ..damping = 1;
          }
        } else if (_plugOffscreen() || _plug.value > JackGeometry.away * 0.95) {
          if (_cableSwap) {
            setState(() => cableShown = cableSide.value);
            _startPlugging();
          } else {
            _beginFlight(stowing: true);
          }
        }
      case _Swap.stowing:
        _fly.step(1, dt);
        if (_fly.value > 0.995 && _fly.velocity.abs() < 0.2) _landStowed();
      case _Swap.unstowing:
        if (_flyFrom == null) {
          // L'appareil vient d'être construit (invisible) : on mesure, une
          // fois le tiroir arrivé sur son emplacement.
          if (!_revealing) _beginFlight(stowing: false);
        } else {
          _fly.step(1, dt);
          if (_fly.value > 0.995 && _fly.velocity.abs() < 0.2) _landOut();
        }
      case _Swap.plugging:
        if (_plugClicked && _plug.isSettled) {
          _plug.value = 0;
          _phase = _Swap.none;
          _cableSwap = false;
          // Branché : l'écran s'allumera une fois le tiroir rentré (pendant
          // qu'il rentre, l'appareil n'est qu'une photo, qui figerait
          // l'écran à moitié allumé).
          _powerOnPending = true;
          _applyFrame(); // à la mesure du nouveau
          _wantOpen = false; // le tiroir se referme une fois branché
        }
    }
  }

  /// La prise (avec sa pointe) est entièrement sortie de la fenêtre.
  bool _plugOffscreen() {
    final box = _deviceKeys[_model.id]?.currentContext?.findRenderObject();
    final stage = _stageKey.currentContext?.findRenderObject();
    if (box is! RenderBox || stage is! RenderBox || !box.hasSize) return true;
    final m = box.getTransformTo(stage);
    final scale = MatrixUtils.transformRect(m, Offset.zero & box.size).width / box.size.width;
    final socket = MatrixUtils.transformPoint(m, Offset(_model.jackX, _model.jackOnTop ? 0 : box.size.height));
    // Bout de la pointe : à la distance de sortie, moins sa longueur.
    final tipEnd = (_plug.value - JackGeometry.tipLength) * scale;
    return _model.jackOnTop ? socket.dy - tipEnd < -4 : socket.dy + tipEnd > stage.size.height + 4;
  }

  void _beginFlight({required bool stowing}) {
    final model = stowing ? _model : _incoming!;
    final natural = _rectOf(_deviceKey(model));
    final slot = _rectOf(_slotKeys[model.family]);
    if (natural == null || slot == null) {
      // Rien à mesurer (fenêtre minuscule…) : on échange sans voler.
      _flyFrom = null;
      if (stowing) {
        _landStowed();
      } else {
        _landOut();
      }
      return;
    }
    _natural = natural;
    _flyFrom = stowing ? natural : slot;
    _flyTo = stowing ? slot : natural;
    _fly
      ..value = 0
      ..velocity = 0;
    _hideDevice = false;
    _phase = stowing ? _Swap.stowing : _Swap.unstowing;
  }

  void _landStowed() {
    final incoming = _incoming!;
    cableShown = cableSide.value; // (réglage changé pendant l'échange)
    _revealing = true;
    _revealSlot(incoming.family).whenComplete(() => _revealing = false);
    _choose(incoming);
    // Le nouveau est construit au centre mais caché, le temps de le mesurer.
    _hideDevice = true;
    _flyFrom = null;
    _phase = _Swap.unstowing;
  }

  void _landOut() {
    _flyFrom = _flyTo = _natural = null;
    _hideDevice = false;
    _incoming = null;
    _startPlugging();
  }

  /// Transformation qui amène l'appareil de sa place naturelle à sa
  /// position de vol (avec un petit arc vers le haut).
  /// Le vol entre la place de l'appareil ([natural], où il est mis en page)
  /// et son emplacement dans le tiroir. Les deux bouts sont remesurés à
  /// chaque image : le tiroir peut défiler ou changer de taille en même
  /// temps.
  Matrix4? _flightTransform(Rect natural) {
    if (_flyFrom == null || _flyTo == null || _natural == null) return null;
    final model = _phase == _Swap.stowing ? _model : _incoming;
    final slot = model == null ? null : _rectOf(_slotKeys[model.family]);
    final stowing = _phase == _Swap.stowing;
    final from = stowing ? natural : (slot ?? _flyFrom!);
    final to = stowing ? (slot ?? _flyTo!) : natural;
    final t = _fly.value;
    final r = Rect.lerp(from, to, t)!.shift(Offset(0, -math.sin(t.clamp(0.0, 1.0) * math.pi) * 36));
    return Matrix4.identity()
      ..translateByDouble(r.left, r.top, 0, 1)
      ..scaleByDouble(r.width / natural.width, r.height / natural.height, 1, 1)
      ..translateByDouble(-natural.left, -natural.top, 0, 1);
  }

  /// Le câble ondule quand l'appareil se déplace.
  void _stepSway(double dt) {
    final rect = _rectOf(_deviceKeys[_model.id]);
    final x = rect?.left;
    if (x != null && _lastSocketX != null && dt > 0) {
      final v = (x - _lastSocketX!) / dt;
      _sway.velocity -= v * 0.9 * dt;
    }
    _lastSocketX = x;
    _sway.step(0, dt);
    if (_swaySettled) {
      _sway
        ..value = 0
        ..velocity = 0;
    }
  }

  /// Le câble ne bouge plus à l'œil (le ressort, très peu amorti, mettrait
  /// sinon 3 à 4 s de plus à s'arrêter tout à fait, en redessinant toute la
  /// scène à chaque image).
  bool get _swaySettled => _sway.value.abs() < 0.05 && _sway.velocity.abs() < 0.5;

  /// Câble et prise, recalculés au moment de peindre (toujours collés à
  /// l'appareil, même quand il bouge).
  JackPainter _jack() {
    final box = _deviceKeys[_model.id]?.currentContext?.findRenderObject();
    final stage = _stageKey.currentContext?.findRenderObject();
    // Pendant le vol, la prise est partie hors de la fenêtre. On ne la dessine
    // pas : sa distance suit l'échelle de l'appareil, qui rétrécit en volant
    // vers le tiroir, et la ramènerait sinon au-dessus de lui.
    // Au lancement, pas de prise tant que le baladeur monte : elle descendra
    // une fois qu'il sera arrivé.
    final flying = _phase == _Swap.stowing || _phase == _Swap.unstowing || !deviceLanded.value;
    if (flying || _hideDevice || box is! RenderBox || stage is! RenderBox || !box.hasSize) {
      return const JackPainter(socket: null, scale: 1, lift: 0, anchorX: 0, sway: 0);
    }
    final m = box.getTransformTo(stage);
    final socket = MatrixUtils.transformPoint(m, Offset(_model.jackX, _model.jackOnTop ? 0 : box.size.height));
    final scale = MatrixUtils.transformRect(m, Offset.zero & box.size).width / box.size.width;
    return JackPainter(
      socket: socket,
      scale: scale,
      lift: _plug.value,
      // Le câble pend depuis là où serait la prise, tiroir fermé.
      anchorX: socket.dx - _deviceShift * 0.7,
      sway: _sway.value,
      fromBelow: !_model.jackOnTop,
      shiftY: _backY.value,
      glow: Curves.easeInOut.transform(_glow),
      fade: _dragsInside ? 0 : stage.size.height * 0.22,
      // macOS, prise en haut : la fenêtre s'arrête au-dessus de la prise (la barre des
      // menus l'empêche de monter jusqu'au bord), le câble s'y efface toujours.
      cut: _win != null && _model.jackOnTop ? 1 : 0,
    );
  }

  // --- Tirer le tiroir à la main ---------------------------------------------

  /// On tire une poignée : le tiroir sortira de ce côté (s'il est rangé).
  void _dragBeginSide(int side, DragStartDetails d) {
    if (_open.value.abs() < 0.02 && !_wantOpen) _side = side;
    _dragBegin(d);
  }

  /// Avant que le tiroir sorte, la fenêtre s'élargit de son côté.
  void _makeRoomForDrawer() {
    if (_win == null || _frameDrawer) return;
    _frameDrawer = true;
    _applyFrame();
  }

  void _dragBegin(DragStartDetails _) {
    _makeRoomForDrawer();
    // Reprend le tiroir là où il est.
    _open.velocity = 0;
    _dragStart = _open.value;
    _drag = Offset(0, _lift.value);
    _dragging = true;
    _kick();
  }

  void _dragUpdate(DragUpdateDetails d) {
    _drag += d.delta;
    // Tirer vers l'extérieur l'ouvre.
    final raw = _dragStart + _side * _drag.dx / _travel;
    // Au-delà de la sortie, même butée qu'en hauteur : il ne se décolle pas du baladeur.
    _open.value = raw <= 1 ? raw.clamp(0.0, 1.0) : 1 + rubberBand((raw - 1) * _travel, _stop) / _travel;
    _lift.value = rubberBand(_drag.dy, _stop); // il bouge à peine en hauteur
    setState(() {});
  }

  void _dragEnd(DragEndDetails d) {
    _dragging = false;
    final v = d.velocity.pixelsPerSecond;
    // Vitesse en « tiroirs par seconde » ; on projette où l'élan l'emmène.
    final vel = (_side * v.dx / _travel).clamp(-14.0, 14.0);
    final open = _open.value + vel * 0.18 > 0.5;
    if (open != _wantOpen) {
      _wantOpen = open;
      WheelClick.instance.play();
    }
    // Le ressort repart avec la vitesse de la main : pas d'à-coup au lâcher.
    _open.velocity = vel;
    _lift.velocity = v.dy.clamp(-1500.0, 1500.0) * 0.1;
    _kick();
  }

  /// Clic sur une poignée : le tiroir sort de ce côté.
  void _openSide(int side, {bool search = false}) {
    if (!_wantOpen && _open.value.abs() < 0.02) _side = side;
    _showSearch(search);
    _setOpen(true);
  }

  /// Le tiroir montre la recherche ([on]) ou les modèles. Le clavier va au
  /// champ de recherche, ou revient au baladeur.
  void _showSearch(bool on) {
    if (_searching != on) setState(() => _searching = on);
    if (on) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _searchFocus.requestFocus());
    } else {
      _releaseSearchFocus();
    }
  }

  void _setOpen(bool open) {
    if (_wantOpen == open) return;
    if (open) _makeRoomForDrawer();
    _wantOpen = open;
    WheelClick.instance.play();
    _kick();
  }

  /// Le tiroir est une photo, sauf quand il est immobile, ouvert, avec la
  /// souris dessus : là il redevient vivant (survol des appareils et des
  /// pastilles). La photo est prise d'avance, tiroir fermé, pour que
  /// l'ouverture ne coûte rien ; repeindre en vrai à chaque image est trop
  /// lourd (Impeller ne garde rien en cache, écran à l'échelle 1,5).
  void _updateDrawerSnap() {
    final still = !_dragging && _open.isSettled && _lift.isSettled;
    // Vivant aussi pendant un échange : il défile, il change de taille.
    // (Recherche : on tape et les résultats arrivent souris ailleurs.)
    final busy = _drawerLive || _searching || _phase != _Swap.none || _geoFrom != null;
    _drawerSnap.allowSnapshotting = !(busy && still && _wantOpen);
    // Pendant l'échange (écran éteint, la prise à part), l'appareil n'est
    // qu'une photo : débranché, en vol, rebranché. Impeller repeindrait
    // sinon à chaque image tout l'appareil, ombres floues comprises.
    final flying = _phase != _Swap.none && _phase != _Swap.poweringOff && !_cableSwap;
    final moving = _dragging || !_open.isSettled;
    _deviceSnap.allowSnapshotting = (moving && _phase == _Swap.none || flying) && !_hideDevice;
  }

  void _drawerHover(bool inside) {
    _liveTimer?.cancel();
    if (inside) {
      _drawerLive = true;
      _updateDrawerSnap();
    } else {
      // On laisse finir les animations de survol avant de reprendre la photo.
      _liveTimer = Timer(const Duration(milliseconds: 450), () {
        if (!mounted) return;
        _drawerLive = false;
        _updateDrawerSnap();
      });
    }
  }

  void _setHoverSide(int side, bool inside) {
    final next = inside ? side : (_hoverSide == side ? 0 : _hoverSide);
    if (next == _hoverSide) return;
    _hoverSide = next;
    // La souris approche d'une poignée : le tiroir se prépare tout de suite
    // de ce côté (caché derrière le baladeur), pour que sa photo soit prête
    // avant le clic au lieu de coûter une image au début de l'ouverture.
    if (next != 0 && !_wantOpen && _open.value.abs() < 0.02) _side = next;
    _kick();
  }

  void _choose(DeviceModel m) {
    // Le nouveau prend la place de l'ancien à l'écran, centré au même endroit.
    final anchor = _anchor;
    if (anchor != null) {
      // (macOS : un modèle plus haut garde la taille choisie seulement s'il tient dans l'écran.)
      if (_win != null) _userScale = math.min(_userScale, _maxScaleFor(m));
      final k = _win != null ? _userScale : 1.0;
      _anchor = Rect.fromCenter(center: anchor.center, width: m.size.width * k, height: m.size.height * k);
    }
    _nav.fitLook(m.look);
    _nav.coverPalette = m.coverPalette;
    _nav.coverColor = m.coverColor;
    widget.player.setForcedShuffle(_shuffles(m));
    if (m.size != _model.size && _geoShown != null) {
      _geoFrom = _geoShown;
      _morph
        ..value = 0
        ..velocity = 0;
      _kick();
    }
    setState(() {
      _model = m;
      _shown[m.family] = m;
    });
    _limitWindow();
    if (_remember) Settings.setString(_settingsKey, m.id);
  }

  /// Clic sur un appareil du tiroir : on débranche celui en main, il se
  /// range, l'autre sort et se branche, puis le tiroir se referme.
  void _pick(DeviceModel m) {
    if (_phase != _Swap.none || _swatchPending || m.id == _model.id) return;
    setState(() => _shown[m.family] = m);
    _startSwap(m);
  }

  /// Une teinte choisie attend que l'éventail soit rangé pour partir en main.
  bool _swatchPending = false;

  /// Clic sur une pastille : prend cet appareil, dans cette teinte. Si
  /// c'est la famille en main, il change juste de teinte (tiroir ouvert).
  /// Sinon, chaque chose à son tour : l'appareil de l'emplacement prend la
  /// teinte, les autres teintes se rangent derrière lui, et seulement alors
  /// on débranche et on échange.
  void _swatch(DeviceModel m, Future<void> folded) {
    if (m.family == _model.family) {
      if (m.id == _model.id) return;
      WheelClick.instance.play();
      _choose(m);
      return;
    }
    if (_phase != _Swap.none || _swatchPending) return;
    _swatchPending = true;
    setState(() => _shown[m.family] = m);
    folded.whenComplete(() {
      _swatchPending = false;
      if (mounted) _pick(m);
    });
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    // On tape dans la recherche : tout pour le champ (Retour arrière, T,
    // Espace…), sauf Échap qui referme le tiroir.
    if (typingInField() && e.logicalKey != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
    // Débranché : Espace ne relance pas la musique dans le vide.
    if (_phase != _Swap.none && e.logicalKey == LogicalKeyboardKey.space) return KeyEventResult.handled;
    if (e.logicalKey == LogicalKeyboardKey.keyF && HardwareKeyboard.instance.isControlPressed &&
        widget.player.source.search != null) {
      _showSearch(true);
      _setOpen(true);
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.keyT) {
      _setOpen(!_wantOpen);
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.escape && _wantOpen) {
      _setOpen(false);
      return KeyEventResult.handled; // sinon Échap quitterait l'appli
    }
    return KeyEventResult.ignored;
  }

  // Widgets réutilisés d'une image à l'autre : Flutter saute alors leur
  // reconstruction pendant les animations de la scène.
  Widget? _deviceCache, _drawerCache;
  final _drawerSnap = SnapshotController(allowSnapshotting: true);
  final _deviceSnap = SnapshotController();
  bool _drawerLive = false;
  Timer? _liveTimer;
  static const double _shadowPad = 64;
  Object? _deviceCacheKey, _drawerCacheKey;

  /// Rangé, immobile, et aucune poignée en vue.
  bool get _drawerIdle =>
      !_wantOpen && !_dragging && _open.value == 0 && _open.isSettled && _hoverSide == 0 && _phase == _Swap.none;

  /// Le tiroir et tout ce qui l'entoure, construits une fois pour toutes
  /// (tant que rien ne change) : pendant qu'il glisse, seule sa position
  /// change, Flutter ne reconstruit rien d'autre.
  Widget _drawer(double width, bool right, Size layoutSize) {
    // (La langue aussi : noms des modèles et des teintes, mini-écrans.)
    final source = widget.player.source;
    final search = source.search;
    final key = (width, right, layoutSize, Lang.current, _model.id, _shown.values.map((m) => m.id).join(','),
        _searching, widget.player.source, _drawerClosings);
    if (key != _drawerCacheKey) {
      _drawerCacheKey = key;
      if (_drawerSnap.allowSnapshotting) {
        _drawerSnap.allowSnapshotting = false;
        _drawerSnap.allowSnapshotting = true;
      }
      // Impeller ne garde rien d'une image à l'autre : pendant que le tiroir
      // glisse, on fait glisser une photo de lui, prise une fois, au lieu de
      // tout repeindre (mousse, grain, ombres floues, miniatures).
      _drawerCache = SnapshotWidget(
        controller: _drawerSnap,
        mode: SnapshotMode.permissive,
        child: Padding(
          // Place pour l'ombre du tiroir.
          padding: const EdgeInsets.all(_shadowPad),
          child: MouseRegion(
            onEnter: (_) => _drawerHover(true),
            onExit: (_) => _drawerHover(false),
            // On l'attrape n'importe où : façade, coque ou mousse.
            child: GestureDetector(
              // Compte depuis le point d'appui : le tiroir colle au pointeur.
              dragStartBehavior: DragStartBehavior.down,
              onPanStart: _dragBegin,
              onPanUpdate: _dragUpdate,
              onPanEnd: _dragEnd,
              child: RepaintBoundary(
                child: DeviceDrawer(
          families: _families,
          current: _model,
          shown: Map.of(_shown),
          contentWidth: width,
          frontOnRight: right,
          onPick: _pick,
          onSwatch: _swatch,
          onFront: () => _setOpen(!_wantOpen),
          slotKeys: _slotKeys,
          layoutSize: layoutSize,
          searching: _searching,
          scrollReset: _drawerClosings,
          searchPanel: search == null
              ? null
              : DrawerSearch(
                  // Une par source : pas les résultats de l'autre.
                  key: ObjectKey(widget.player.source),
                  api: (search: search, details: source.details, saved: source.saved, save: source.save),
                  focusNode: _searchFocus,
                  reset: _drawerClosings,
                  play: (list, start, {uri}) => widget.player.playTracks(list, start, uri: uri),
                  playUri: widget.player.playUri,
                ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return _drawerCache!;
  }

  /// Décalage horizontal de l'appareil (tiroir ouvert), pour le câble.
  double _deviceShift = 0;

  /// Passage en douceur d'une mise en place à l'autre quand on change pour
  /// un modèle d'un autre format : le tiroir et l'appareil glissent vers
  /// leur nouvelle taille au lieu d'y sauter.
  final _morph = Spring(1, stiffness: 110, damping: 1);
  _Geo? _geoFrom;
  @override
  _Geo? _geoShown;

  /// Mise en place pour une fenêtre [w] × [h] : où est l'appareil au repos,
  /// la largeur du tiroir, et de combien l'appareil rétrécit et s'écarte
  /// (à droite ou à gauche) quand le tiroir est ouvert.
  /// Échelle du tiroir [ds], réduite s'il le faut pour qu'à [drawerW] (à l'écran)
  /// il soit disposé assez large pour la recherche et ses trois pilules : à
  /// l'étroit, il est affiché plus petit, jamais coupé.
  double _fitDrawer(double ds, double drawerW) {
    if (widget.player.source.search == null) return ds;
    // (Le bout caché derrière l'appareil, [_tuck], se compte en pixels d'écran.)
    return math.min(ds, (drawerW - _tuck) / (DrawerSearch.minWidth() + drawerFront));
  }

  _Geo _geometry(double w, double h) {
    // Comme la mise en page de l'appareil : centré, marges, réduit pour
    // tenir (jamais agrandi).
    final m = _model;
    final pad = _devicePadding(w, h);
    final f = math.min(_homeFit, math.min((w - pad.horizontal) / m.size.width, (h - pad.vertical) / m.size.height));
    final size = m.size * f;
    final left = (w - size.width - pad.horizontal) / 2 + pad.left;
    final top = (h - size.height - pad.vertical) / 2 + pad.top;
    final device = Rect.fromLTWH(left, top, size.width, size.height);
    // Le tiroir à la mesure de l'appareil tel qu'on le voit (rapetissé avec les poignées compris).
    final shown = device.height * _sizeScale;
    final ds = _drawerScaleFor(m, shown);

    if (_managedPadding(w, h) != null) {
      // La fenêtre fait la place au tiroir : l'appareil ne bouge pas.
      return (
        device: device,
        cornerRadius: m.cornerRadius * f,
        drawerW: _managedDrawerW(device.width),
        room: 1.0,
        shiftRight: 0.0,
        shiftLeft: 0.0,
        drawerHeight: shown * 0.9,
        drawerScale: _fitDrawer(ds, _managedDrawerW(device.width)),
      );
    }
    // L'appareil (réduit jusqu'à 55 %) et le tiroir doivent tenir côte à
    // côte avec une petite marge.
    const margin = 14.0;
    // La place libre est en pixels réels : réduite à l'échelle du tiroir [ds]
    // comme le reste, une petite fenêtre le laissait sur une seule colonne.
    var drawerW = math.max(140.0 * ds, math.min((w * 0.5).clamp(230.0, 460.0) * ds, w - 2 * margin - device.width * 0.55 + _tuck));
    // Fenêtre flottante : le tiroir prend toute la place qu'elle lui garde
    // (voir [_tightenLinuxWindow]), l'appareil restant entier.
    if (_floating) drawerW = math.max(drawerW, math.min(_floatDrawerW(m, device.width, ds), w - 2 * margin - device.width + _tuck));
    final room = ((w - 2 * margin - drawerW + _tuck) / device.width).clamp(0.55, 1.0);
    final devW = device.width * room;
    final groupLeft = (w - (devW + drawerW - _tuck)) / 2;
    final cx = w / 2;
    final scaledCx = cx + (device.center.dx - cx) * room;
    return (
      device: device,
      cornerRadius: m.cornerRadius * f,
      drawerW: drawerW,
      room: room,
      shiftRight: groupLeft + devW / 2 - scaledCx,
      shiftLeft: w - groupLeft - devW / 2 - scaledCx,
      // Un peu moins haut que l'appareil au repos : il sort de derrière lui,
      // à sa mesure (en changeant d'appareil, il grandit ou rétrécit en
      // douceur, voir [_morph]).
      // À la mesure de l'appareil une fois rétréci pour lui : jamais plus haut
      // (sauf un tout petit, un shuffle : il y serait trop court pour servir).
      drawerHeight: math.max(shown * room, math.min(shown, 180.0)) * 0.9,
      drawerScale: _fitDrawer(ds, drawerW),
    );
  }

  /// Marge autour de l'appareil : son ombre, et la place pour la prise (ou,
  /// fenêtre réglée par l'appli, ce qui le met là où il est à l'écran).
  EdgeInsets _devicePadding(double w, double h) {
    final managed = _managedPadding(w, h);
    if (managed != null) return managed;
    final m = _model, room = _cableRoom(h);
    // Linux, fenêtre flottante : la place du câble des deux côtés, pour que
    // tous les modèles tombent au même endroit, prise en haut ou en bas.
    // En tuile (Hyprland), la fenêtre ne change pas de taille : seulement du
    // côté de la prise, le baladeur en est d'autant plus grand.
    if (_remember && Platform.isLinux && (_floating || !_hyprland)) {
      return m.margin.copyWith(top: math.max(m.margin.top, room), bottom: math.max(m.margin.bottom, room));
    }
    return m.jackOnTop
        ? m.margin.copyWith(top: math.max(m.margin.top, room))
        : m.margin.copyWith(bottom: math.max(m.margin.bottom, room));
  }

  /// Taille maximale de l'appareil, en part de sa taille dessinée. En plein
  /// écran (Windows) rien ne le borne : il prend celle qu'il a dans sa propre
  /// fenêtre (Linux), où les grands modèles sont réduits pour tenir. Les
  /// modèles gardent ainsi entre eux les mêmes proportions partout.
  // (macOS : la fenêtre suit la taille choisie aux poignées, au-delà de 1 aussi ;
  // plafonné à 1, l'appareil restait au milieu d'une fenêtre trop grande.)
  double get _homeFit => _dragsInside ? _naturalFit(_model) : _win != null ? math.max(1, _userScale) : 1;

  /// Part de sa taille dessinée qu'a l'appareil [m] dans sa fenêtre de départ
  /// ([DeviceModel.windowSize]) : sa taille « normale » à l'écran.
  static double _naturalFit(DeviceModel m) {
    final win = m.windowSize, cable = win.height * 0.2;
    final pad = m.jackOnTop
        ? m.margin.copyWith(top: math.max(m.margin.top, cable))
        : m.margin.copyWith(bottom: math.max(m.margin.bottom, cable));
    return math.min(1.0, math.min((win.width - pad.horizontal) / m.size.width, (win.height - pad.vertical) / m.size.height));
  }

  /// Le tiroir suit l'appareil quand il est plus petit que sa taille normale
  /// (petite fenêtre, ou rapetissé avec les poignées), jusqu'à la moitié.
  static double _drawerScaleFor(DeviceModel m, double shownHeight) =>
      (shownHeight / (m.size.height * _naturalFit(m))).clamp(0.5, 1.0);

  /// Linux : la fenêtre ne descend pas sous la moitié de sa taille de départ
  /// (l'appareil y serait réduit à presque rien).
  void _limitWindow() {
    if (!_remember || !Platform.isLinux || _dragsInside) return;
    try {
      // Fixe pour chaque modèle (la moitié de sa fenêtre de départ), pas tirée de la
      // taille du moment : le gestionnaire de fenêtres l'applique pendant qu'on tire.
      final min = _model.windowSize * 0.5;
      // Hyprland, en tuile plus petite que ce minimum, écrase l'image pour la faire
      // tenir : on ne la lui donne que pour une fenêtre flottante.
      if (_hyprland && !_floating) {
        WindowManager.instance.getCurrent()?.minimumSize = Size.zero.toNative();
        return;
      }
      // (Position libre : sans la place du câble, qui fait la moitié de la hauteur.)
      WindowManager.instance.getCurrent()?.minimumSize =
          (deviceFree.value ? Size(min.width, min.height / 2 + _model.margin.vertical) : min).toNative();
    } catch (_) {}
  }

  /// Hauteur gardée pour le câble. En plein écran (Windows) elle est
  /// plafonnée : sur un portable (écran mis à l'échelle, peu de hauteur),
  /// le baladeur garde ainsi presque toute sa taille.
  /// Sous Linux, un peu plus, et des deux côtés (voir [_devicePadding] ; sa
  /// fenêtre de départ grandit d'autant, voir main.dart) : le câble s'y
  /// arrêtait trop court.
  /// Linux, position libre : aucune, la fenêtre se resserre sur le baladeur
  /// (Hyprland ignore la découpe des clics : seul le cadre de la fenêtre compte).
  double _cableRoom(double h) => _full != null
      ? math.min(h * 0.2, 110)
      : _remember && Platform.isLinux
          // En tuile (Hyprland), moins : la place va au baladeur, que la tuile ne laisse pas grandir.
          ? (deviceFree.value ? 0 : h * (_hyprland && !_floating ? 0.15 : 0.25))
          : h * 0.2;

  /// Taille des poignées (tiroir, déplacement) : elles suivent l'appareil quand
  /// il rapetisse à l'écran, sans descendre sous la moitié de leur taille
  /// (elles resteraient sinon trop petites à viser).
  double _tabScale(Rect dev) => (dev.height / _model.size.height).clamp(0.5, 1.0);

  /// Poignée cachée derrière un coin du haut de l'appareil [dev] : quand la
  /// souris approche de ce coin, elle glisse dehors ; cliquée ou tirée, le
  /// tiroir sort de ce côté. Tiroir ouvert, elle n'a plus lieu d'être.
  Widget _handle(int side, Rect dev, double corner, double openC, {bool search = false}) {
    final peek = (side < 0 ? _peekL : _peekR).value;
    final k = _tabScale(dev);
    final width = 40.0 * k, height = 46.0 * k, reach = 22.0 * k;
    // Zone sensible bien au-delà du flanc, même quand on ne voit rien : au
    // dessus de la poignée, et un peu en dessous.
    final zone = 60.0 * k, above = 24.0 * k, below = 4.0 * k;
    final out = peek * reach;
    // Celle de la recherche, juste sous celle du tiroir.
    final top = dev.top + corner + 10 * k + (search ? height + 6 * k : 0);
    return Positioned(
      left: side > 0 ? dev.right - width : dev.left - zone,
      top: top - above,
      width: width + zone,
      height: above + height + below,
      child: IgnorePointer(
        ignoring: openC > 0.05 || _handsOff,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => _setHoverSide(side, true),
          onExit: (_) => _setHoverSide(side, false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _openSide(side, search: search),
            dragStartBehavior: DragStartBehavior.down,
            onPanStart: (d) {
              _showSearch(search);
              _dragBeginSide(side, d);
            },
            onPanUpdate: _dragUpdate,
            onPanEnd: _dragEnd,
            child: Stack(
              children: [
                Positioned(
                  left: side > 0 ? out : zone - out,
                  top: above,
                  width: width,
                  height: height,
                  child: Opacity(
                    opacity: (peek.clamp(0.0, 1.0) * (1 - openC)).toDouble(),
                    child: CustomPaint(painter: _HandlePainter(side, search: search)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Le verrou se pousse aussi de l'extérieur : une zone juste au-dessus de
  /// lui (au-dessous pour un verrou du bas), hors du boîtier, où l'appareil
  /// lui-même ne reçoit pas les clics. Toujours là (inactive sans verrou) :
  /// la retirer décalerait la prise, dessinée après.
  Widget _holdOutside(Rect dev, double openC) {
    final h = _model.hold;
    if (h == null) return const Positioned(left: 0, top: 0, width: 0, height: 0, child: SizedBox());
    final k = dev.width / _model.size.width, reach = 18 * k;
    return Positioned(
      left: dev.left + (h.x - h.width / 2 - 14) * k,
      top: h.onTop ? dev.top - reach : dev.bottom,
      width: (h.width + 28) * k,
      height: reach,
      child: IgnorePointer(
        ignoring: openC > 0.05 || _phase != _Swap.none,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            key: const ValueKey('hold-outside'),
            behavior: HitTestBehavior.opaque,
            onTap: () => (_deviceKey(_model).currentState as _DeviceBodyState?)?._flipSwitch(),
          ),
        ),
      ),
    );
  }

  /// Sur la façade de l'appareil (qui est dessiné par-dessus les poignées),
  /// le prolongement de leurs zones sensibles vers l'intérieur, jusqu'à mordre
  /// un peu sur l'écran : la souris qui y passe fait sortir les poignées de
  /// ce coin. Survol seulement, les clics vont toujours au baladeur.
  List<Widget> _hoverInside(int side, Rect dev, double corner, double openC) {
    final k = _tabScale(dev);
    final inside = 72.0 * k;
    final top = dev.top + corner + 10 * k;
    Widget region(double from, double to, void Function(int, bool) hover) => Positioned(
          left: side > 0 ? dev.right - inside : dev.left,
          top: from,
          width: inside,
          height: to - from,
          child: IgnorePointer(
            ignoring: openC > 0.05,
            child: MouseRegion(
              opaque: false,
              hitTestBehavior: HitTestBehavior.translucent,
              onEnter: (_) => hover(side, true),
              onExit: (_) => hover(side, false),
            ),
          ),
        );
    // Mêmes bornes verticales que [_handle] (et celle de la recherche dessous).
    final below = widget.player.source.search != null ? 52 * k : 0;
    return [region(top - 24 * k, top + 50 * k + below, _setHoverSide)];
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth, h = box.maxHeight;
          final target = _geometry(w, h);
          if (_remember && Platform.isLinux && !_dragsInside) _tightenLater(Size(w, h));
          final from = _geoFrom;
          final g = _geoShown = from == null || _morph.value >= 1 ? target : _lerpGeo(from, target, _morph.value);
          final drawerW = _drawerW = g.drawerW;
          final open = _open.value;
          final openC = open.clamp(0.0, 1.0);
          final right = _side > 0;

          final devicePad = _devicePadding(w, h);
          final deviceKey = (_model.id, devicePad);
          if (deviceKey != _deviceCacheKey) {
            _deviceCacheKey = deviceKey;
            _deviceCache = Center(
              key: ValueKey(_model.id),
              child: Padding(
                // Marge pour l'ombre portée, et de la place en haut pour la
                // prise et le câble.
                padding: devicePad,
                // Couche à part : pendant que le tiroir bouge, l'appareil
                // n'est pas repeint, seulement déplacé.
                child: RepaintBoundary(
                  child: ConstrainedBox(
                    constraints: BoxConstraints.loose(_model.size * _homeFit),
                    child: FittedBox(
                    child: DeviceBody(
                        key: _deviceKey(_model),
                        model: _model,
                        player: widget.player,
                        nav: _nav,
                        lit: _lit,
                        onWindowDrag: _beginWindowDrag,
                        onHoldBegin: _holdBegin,
                        onHoldUpdate: _holdUpdate,
                        onHoldEnd: _holdEnd,
                      ),
                    ),
                  ),
                ),
              ),
            );
          }
          Widget device = AnimatedSwitcher(
            // Changement de teinte : fondu enchaîné, comme les miniatures du
            // tiroir. Pendant un échange, c'est le vol qui anime : pas de fondu.
            duration: _phase == _Swap.none ? const Duration(milliseconds: 260) : Duration.zero,
            switchInCurve: Curves.easeOut,
            // La nouvelle teinte apparaît par-dessus l'ancienne, qui reste
            // opaque dessous : pas de transparence à mi-chemin.
            transitionBuilder: (child, anim) =>
                child.key == ValueKey(_model.id) ? FadeTransition(opacity: anim, child: _FadePhoto(anim, child)) : child,
            child: _deviceCache,
          );
          // Pendant que le tiroir glisse, l'appareil rétrécit : on fait
          // rétrécir une photo de lui (ses ombres floues coûtent trop cher à
          // recalculer à chaque taille). Immobile, il redevient vivant.
          device = SnapshotWidget(controller: _deviceSnap, mode: SnapshotMode.permissive, child: device);
          // L'appareil s'écarte et rétrécit pour laisser la place au tiroir :
          // ensemble, ils restent centrés dans la fenêtre.
          // La taille choisie avec les poignées des coins du bas, autour de
          // son centre.
          final u = _sizeScale;
          if (u != 1) device = Transform.scale(scale: u, origin: g.device.center - Offset(w / 2, h / 2), child: device);
          final scale = 1 + (g.room - 1) * openC;
          final shift = _deviceShift = (right ? g.shiftRight : g.shiftLeft) * open;
          if (shift != 0 || scale != 1) {
            device = Transform.translate(
              offset: Offset(shift, 0),
              child: Transform.scale(scale: scale, child: device),
            );
          }
          // Où est l'appareil à l'écran en ce moment.
          final c = Offset(w / 2, h / 2);
          Offset place(Offset p) => c + (g.device.center + (p - g.device.center) * u - c) * scale + Offset(shift, 0);
          final dev = Rect.fromPoints(place(g.device.topLeft), place(g.device.bottomRight));
          _devLocal = dev;
          final k = dev.width / _model.size.width;
          _wheelAt = dev.topLeft + _model.wheelCenter * k;
          _wheelRadius = _model.wheel.radius * k;
          _stageSize = Size(w, h);
          // Tenu : son centre suit le pointeur. Lâché à l'instant, et la
          // fenêtre a pris sa taille : il part d'où on l'a posé.
          final held = _heldCenter, dropped = _backFrom, window = _backWindow;
          Offset? gap;
          if (held != null) {
            gap = held - (_origin + dev.center);
          } else if (dropped != null && window != null && (w - window.width).abs() < 2 && (h - window.height).abs() < 2) {
            gap = dropped - (window.topLeft + dev.center);
            if (deviceFree.value && _dragsInside) {
              // Position libre : il reste là (ramené dans la fenêtre s'il en dépassait).
              _freeAt = _keepInside(gap, dev, w, h);
              if (_remember) Settings.setString(_freeKey, '${_freeAt.dx.round()},${_freeAt.dy.round()}');
            }
            _backFrom = null;
            _backGiveUp?.cancel();
            _backHeld = false;
                    _kick();
          }
          if (gap != null) {
            _backX
              ..value = gap.dx
              ..velocity = 0;
            _backY
              ..value = gap.dy
              ..velocity = 0;
          }
          // (La fenêtre a pu rétrécir depuis : rangée dans une zone, autre écran.)
          // (Tiroir rentré seulement : sorti, l'appareil n'est pas mis en page à sa place.)
          if (held == null && !_wantOpen && open == 0) _freeAt = _keepInside(_freeAt, dev, w, h);
          // (Position libre : il ne s'écarte pas non plus pour le tiroir, qui sort d'à côté de lui.)
          final stay = deviceFree.value && _dragsInside ? Offset(-_deviceShift, 0) : Offset.zero;
          final back = Offset(_backX.value, _backY.value) + stay;
          _deviceShown = dev.shift(back);
          // L'appareil, lui, est déjà mis en page à sa nouvelle place.
          final devActual = Rect.fromPoints(place(target.device.topLeft), place(target.device.bottomRight));

          // Le tiroir sort de derrière l'appareil : son bord extérieur part
          // d'un peu en retrait de son flanc et va jusqu'à [_travel] plus loin.
          final outer = right ? dev.right - _hideBack + open * _travel : dev.left + _hideBack - open * _travel;
          final drawerAt = Rect.fromLTWH(
            right ? outer - drawerW : outer,
            // Centré sur l'appareil, sans sortir de la fenêtre.
            (dev.center.dy - g.drawerHeight / 2).clamp(14.0, math.max(14.0, h - 14 - g.drawerHeight)) + _lift.value,
            drawerW,
            g.drawerHeight,
          );
          if (!_wantOpen) {
            _drawerNudge = 0;
          } else if (open > 0) {
            // (Mesuré là où le baladeur va se poser, pas là où il est en chemin : sinon on corrigerait deux fois.)
            final rest = _backRest.dx + stay.dx;
            final over = drawerAt.right + rest - (w - 8), under = 8 - (drawerAt.left + rest);
            if (over > 0) {
              _drawerNudge -= over;
            } else if (under > 0) {
              _drawerNudge += under;
            }
          }
          final drawerRect = drawerAt.shift(
            // Rangé, il attend hors de la fenêtre, sa photo prête : rien de
            // lui (pas même son ombre) ne dépasse de derrière le baladeur.
            open == 0 ? Offset(right ? w + 2 * _shadowPad - (outer - drawerW) : -(outer + 2 * _shadowPad + drawerW), 0) : Offset.zero,
          );

          // Plein écran (Windows) : la fenêtre se découpe autour du baladeur,
          // pour laisser les clics du bureau passer à côté. Quand on le
          // tient, la découpe le suit au lieu de s'ouvrir en grand : agrandir
          // d'un coup la découpe à tout l'écran laisse voir, le temps d'une
          // image, ce que Windows avait gardé de ces zones (des éclats).
          _shapeWindow(
            w,
            h,
            // (Tenu ou en train de revenir : là où on le voit.)
            dev.shift(back),
            moving: _backHeld || !_backX.isSettled || !_backY.isSettled || _resizing != 0,
            growing: _resizing != 0,
            whole: _wantOpen ||
                open != 0 ||
                _dragging ||
                _phase != _Swap.none ||
                _geoFrom != null ||
                !deviceLanded.value,
          );

          if (_hideDevice) device = Opacity(opacity: 0, child: device);
          final flight = _flightTransform(devActual);
          if (flight != null) device = Transform(transform: flight, child: device);
          final deviceLayer = Positioned.fill(key: const ValueKey('appareil'), child: device);

          return Transform.translate(
            offset: back,
            child: IgnorePointer(
            ignoring: _phase != _Swap.none,
            child: MouseRegion(
              opaque: false,
              hitTestBehavior: HitTestBehavior.translucent,
              onHover: (e) => _trackWheel(e.localPosition),
              // (Sa vraie position : sur une poignée, la scène croit qu'on la quitte.)
              onExit: (e) => _trackWheel(e.localPosition),
              child: Stack(
              key: _stageKey,
              children: [
                // Un clic à côté du tiroir le referme. Toujours là (inactif
                // tiroir fermé) : l'ajouter ou l'enlever décalerait les
                // enfants suivants, et Flutter reconstruirait tout le tiroir
                // (et sa photo) à chaque ouverture et fermeture.
                Positioned.fill(
                  child: IgnorePointer(
                    ignoring: !_wantOpen,
                    child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => _setOpen(false)),
                  ),
                ),
                // Les deux poignées, derrière les coins du haut.
                for (final side in const [-1, 1]) _handle(side, dev, g.cornerRadius * scale * u, openC),
                if (widget.player.source.search != null)
                  for (final side in const [-1, 1]) _handle(side, dev, g.cornerRadius * scale * u, openC, search: true),
                // Derrière les coins du bas, celles qui le redimensionnent.
                for (final side in const [-1, 1]) _resizeGrip(side, dev, g.cornerRadius * scale * u, openC),
                // Le tiroir, derrière l'appareil, d'où il émerge. Coupé au
                // flanc opposé : au début de l'ouverture, son autre bout ne
                // dépasse pas de l'autre côté.
                Positioned.fill(
                  child: ClipRect(
                    clipper: _SideClip(right ? dev.left + 4 : dev.right - 4, right),
                    child: Stack(
                      children: [
                        Positioned.fromRect(
                          rect: drawerRect.inflate(_shadowPad * g.drawerScale),
                          // Rangé et au repos, il n'est pas dessiné du tout
                          // (sa photo reste prête) : l'écran qui s'anime en
                          // lecture ne le recompose pas à chaque image.
                          child: Offstage(
                            offstage: _drawerIdle,
                            // Disposé pour sa taille d'arrivée : pendant qu'il
                            // change de taille, seule la coque suit.
                            // Disposé à sa taille normale, puis réduit avec l'appareil.
                            child: FittedBox(
                              fit: BoxFit.fill,
                              // (Sa taille du moment, réduite d'autant partout : rien n'est étiré.)
                              child: SizedBox(
                                width: drawerW / g.drawerScale + 2 * _shadowPad,
                                height: g.drawerHeight / g.drawerScale + 2 * _shadowPad,
                                child: _drawer(
                                  (target.drawerW - _tuck) / target.drawerScale, // (le bout caché, [_tuck], en pixels d'écran)
                                  right,
                                  Size(target.drawerW, target.drawerHeight) / target.drawerScale,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                deviceLayer,
                for (final side in const [-1, 1]) ..._hoverInside(side, dev, g.cornerRadius * scale * u, openC),
                _holdOutside(dev, openC),
                // Le câble et la prise, par-dessus tout.
                Positioned.fill(
                  child: IgnorePointer(
                    child: RepaintBoundary(child: CustomPaint(painter: _LiveJackPainter(_jack))),
                  ),
                ),
              ],
            ),
            ),
            ),
          );
        },
      ),
    );
  }
}

/// Pendant le fondu d'un changement de teinte, l'appareil qui apparaît
/// n'est qu'une photo : fondre l'appareil vivant (ombres floues, écran)
/// obligerait à le repeindre entier dans une couche à part à chaque image.
class _FadePhoto extends StatefulWidget {
  const _FadePhoto(this.anim, this.child);

  final Animation<double> anim;
  final Widget child;

  @override
  State<_FadePhoto> createState() => _FadePhotoState();
}

class _FadePhotoState extends State<_FadePhoto> {
  final _snap = SnapshotController();

  @override
  void initState() {
    super.initState();
    widget.anim.addStatusListener(_status);
    _status(widget.anim.status);
  }

  void _status(AnimationStatus s) => _snap.allowSnapshotting = s.isAnimating;

  @override
  void dispose() {
    widget.anim.removeStatusListener(_status);
    _snap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SnapshotWidget(controller: _snap, mode: SnapshotMode.permissive, autoresize: true, child: widget.child);
}

/// Mise en place de la scène pour un modèle (voir `_geometry`).
typedef _Geo = ({
  Rect device,
  double cornerRadius,
  double drawerW,
  double room,
  double shiftRight,
  double shiftLeft,
  double drawerHeight,

  /// Le contenu du tiroir, réduit avec l'appareil (1 : sa taille normale).
  double drawerScale,
});

_Geo _lerpGeo(_Geo a, _Geo b, double t) {
  double l(double x, double y) => x + (y - x) * t;
  return (
    device: Rect.lerp(a.device, b.device, t)!,
    cornerRadius: l(a.cornerRadius, b.cornerRadius),
    drawerW: l(a.drawerW, b.drawerW),
    room: l(a.room, b.room),
    shiftRight: l(a.shiftRight, b.shiftRight),
    shiftLeft: l(a.shiftLeft, b.shiftLeft),
    drawerHeight: l(a.drawerHeight, b.drawerHeight),
    drawerScale: l(a.drawerScale, b.drawerScale),
  );
}
