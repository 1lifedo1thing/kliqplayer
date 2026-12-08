part of 'device.dart';

/// La fenêtre sous Linux : sa taille minimale, flottante ou en tuile
/// (Hyprland), et resserrée sur le baladeur quand on la retaille à la main.
mixin _LinuxWindow on State<DeviceStage> {
  DeviceModel get _model;
  bool get _remember;
  bool get _dragsInside;
  bool get _wantOpen;
  Spring get _open;
  _Swap get _phase;
  double get _homeFit;
  double get _sizeScale;
  EdgeInsets _devicePadding(double w, double h);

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
    final drawer = _floatDrawerW(m, devW, _DeviceStageState._drawerScaleFor(m, m.size.height * f * _sizeScale));
    final w = math.max(devW + pad.horizontal, devW + drawer - _DeviceStageState._tuck + 2 * 14);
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
}
