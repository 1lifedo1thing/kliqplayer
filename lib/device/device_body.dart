part of 'device.dart';

class DeviceBody extends StatefulWidget {
  const DeviceBody({
    super.key,
    required this.model,
    required this.player,
    required this.nav,
    this.lit,
    this.onWindowDrag,
    this.onHoldBegin,
    this.onHoldUpdate,
    this.onHoldEnd,
  });

  final DeviceModel model;
  final PlayerController player;

  /// Navigation de la scène, passée d'un appareil à l'autre.
  final DeviceNav nav;

  /// Rétroéclairage des boutons, de 0 à 1 : suit le voyant de la prise.
  final ValueListenable<double>? lit;

  /// On commence à déplacer la fenêtre en tenant l'appareil.
  final VoidCallback? onWindowDrag;

  /// On tient l'appareil pour le déplacer dans la fenêtre (Windows), sans
  /// qu'elle bouge : position du pointeur dans la fenêtre, du début à la
  /// fin. [onHoldBegin] répond faux quand la scène ne s'en charge pas :
  /// c'est alors la fenêtre qu'on déplace.
  final bool Function(Offset pointer)? onHoldBegin;
  final ValueChanged<Offset>? onHoldUpdate;
  final VoidCallback? onHoldEnd;

  @override
  State<DeviceBody> createState() => _DeviceBodyState();
}

class _DeviceBodyState extends State<DeviceBody> {
  DeviceNav get _nav => widget.nav;
  final _focus = FocusNode(debugLabel: 'baladeur');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
    WheelClick.instance.warmUp();
    JackStatic.instance.warmUp();
  }

  @override
  void dispose() {
    _endHold();
    _ledTimer?.cancel();
    _focus.dispose();
    _body?.image?.dispose();
    super.dispose();
  }

  /// L'interrupteur de la tranche : le verrou, sur tous les modèles.
  bool get _switchOn => _nav.locked;

  void _flipSwitch() {
    WheelClick.instance.hold();
    _nav.toggleLock();
    // Un shuffle n'a pas d'écran pour montrer le cadenas : son voyant clignote.
    if (!widget.model.hasScreen) _blink();
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyDownEvent) _nav.touch();
    // Touches › Autres attend une touche : elle est pour lui.
    if (e is KeyDownEvent && _nav.captureKey(e.logicalKey)) return KeyEventResult.handled;
    // ← → se comportent comme les côtés de la molette : appui bref pour
    // changer de morceau, appui long pour avancer / reculer.
    final side = switch (e.logicalKey) {
      LogicalKeyboardKey.arrowRight => WheelZone.next,
      LogicalKeyboardKey.arrowLeft => WheelZone.previous,
      _ => null,
    };
    if (side != null) {
      if (e is KeyDownEvent) _down(side);
      if (e is KeyUpEvent) _up(side);
      return KeyEventResult.handled;
    }
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    // Les lettres choisies dans Réglages › Touches (H J K L comme dans
    // vim, W A S D ou Z Q S D) : monter, descendre, entrer, revenir (MENU).
    final keys = _nav.keys;
    final k = e.logicalKey;
    switch (k) {
      case LogicalKeyboardKey.arrowUp:
      case _ when k == keys.up:
        _scroll(-1);
      case LogicalKeyboardKey.arrowDown:
      case _ when k == keys.down:
        _scroll(1);
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
      case _ when k == keys.enter:
        if (e is KeyRepeatEvent) return KeyEventResult.handled;
        WheelClick.instance.play();
        _press(WheelZone.center);
      case LogicalKeyboardKey.backspace:
      case _ when k == keys.back:
        if (e is KeyRepeatEvent) return KeyEventResult.handled;
        WheelClick.instance.play();
        _press(WheelZone.menu);
      default:
        // Espace, T, Échap : gérés plus haut (scène, raccourcis globaux).
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Voyant du shuffle : un éclair vert à chaque appui.
  bool _led = false;
  Timer? _ledTimer;

  void _blink() {
    _ledTimer?.cancel();
    setState(() => _led = true);
    _ledTimer = Timer(const Duration(milliseconds: 380), () {
      if (mounted) setState(() => _led = false);
    });
  }

  /// Tenu pour le déplacer (pas quand le verrou est mis).
  bool _grabbed = false;

  /// Le gestionnaire de fenêtres prend la main : la fenêtre suit le
  /// pointeur jusqu'au relâchement (sans effet sans vraie fenêtre, dans
  /// les tests).
  void _moveWindow() {
    widget.onWindowDrag?.call();
    try {
      WindowManager.instance.getCurrent()?.startDragging();
    } catch (_) {}
  }

  void _scroll(int delta) {
    _nav.touch();
    // Sans écran (shuffle), la molette de la souris règle le volume.
    if (!widget.model.hasScreen) {
      widget.player.setVolume(widget.player.volume - delta * 4);
      return;
    }
    if (_nav.scroll(delta)) WheelClick.instance.play();
  }

  // --- Appui long sur ⏮ / ⏭ : recherche dans le morceau ---------------------

  /// Délai avant qu'un appui devienne une recherche.
  static const _holdDelay = Duration(milliseconds: 450);

  Timer? _holdTimer;
  Timer? _seekTimer;
  WheelZone? _held;
  bool _seeking = false;
  final _seekClock = Stopwatch();

  /// Bouton enfoncé : le clic sonne tout de suite, l'action attend le
  /// relâchement (ou la fin du délai pour une recherche).
  void _down(WheelZone zone) {
    _nav.touch();
    if (zone == WheelZone.none || _held != null) return;
    WheelClick.instance.play();
    _held = zone;
    if (zone == WheelZone.next || zone == WheelZone.previous) {
      _holdTimer = Timer(_holdDelay, () => _startSeek(zone == WheelZone.next ? 1 : -1));
    }
  }

  void _up(WheelZone zone) {
    if (_held != zone) return;
    final wasSeeking = _seeking;
    _endHold();
    if (!wasSeeking) _press(zone);
  }

  /// Le doigt a glissé (rotation) : l'appui est annulé sans action.
  void _cancelPress() => _endHold();

  void _endHold() {
    _holdTimer?.cancel();
    _seekTimer?.cancel();
    _holdTimer = _seekTimer = null;
    _held = null;
    _seeking = false;
    _seekClock
      ..stop()
      ..reset();
  }

  /// Avance (dir = 1) ou recule de plus en plus vite tant qu'on tient :
  /// ×4 au début, ×10 après 1,5 s, ×24 après 4 s.
  void _startSeek(int dir) {
    _seeking = true;
    _seekClock.start();
    const tick = Duration(milliseconds: 80);
    _seekTimer = Timer.periodic(tick, (_) {
      final p = widget.player;
      final total = p.duration.inMilliseconds;
      if (total <= 0) return;
      final t = _seekClock.elapsedMilliseconds / 1000;
      final speed = t < 1.5 ? 4 : (t < 4 ? 10 : 24);
      final pos = p.smoothPosition.inMilliseconds + dir * speed * tick.inMilliseconds;
      p.seekProgress(pos.clamp(0, total - 500) / total);
      _nav.showScrub();
    });
  }

  void _press(WheelZone zone) {
    final p = widget.player;
    if (!widget.model.hasScreen) {
      _blink();
      // Anneau d'un shuffle : + et − en haut et en bas, ⏯ au centre.
      switch (zone) {
        case WheelZone.menu:
          p.setVolume(p.volume + 8);
        case WheelZone.playPause:
          p.setVolume(p.volume - 8);
        case WheelZone.center:
          p.playPause();
        case WheelZone.next:
          p.next();
        case WheelZone.previous:
          p.previous();
        case WheelZone.none:
      }
      return;
    }
    switch (zone) {
      case WheelZone.menu:
        _nav.menu();
      case WheelZone.next:
        p.next();
      case WheelZone.previous:
        p.previous();
      case WheelZone.playPause:
        p.playPause();
      case WheelZone.center:
        _nav.select();
      case WheelZone.none:
    }
  }

  _CachedBody? _body;

  @override
  Widget build(BuildContext context) {
    final m = widget.model;
    if (_body?.model != m) {
      _body?.image?.dispose();
      _body = _CachedBody(m);
    }
    final wheelRect = Rect.fromCircle(center: m.wheelCenter, radius: m.wheel.radius);
    final glass = m.glass;
    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKey,
      child: SizedBox.fromSize(
        size: m.size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            ?_hold(m),
            // On attrape le baladeur n'importe où (sauf la molette et les boutons,
            // posés par-dessus) pour déplacer la fenêtre.
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                // Verrou mis : il ne bouge plus (on s'en sert toujours).
                onPanStart: (d) {
                  if (_grabbed = !_nav.locked) {
                    if (!(widget.onHoldBegin?.call(d.globalPosition) ?? false)) _moveWindow();
                  }
                },
                onPanUpdate: (d) => _grabbed ? widget.onHoldUpdate?.call(d.globalPosition) : null,
                onPanEnd: (_) => _grabbed ? widget.onHoldEnd?.call() : null,
                onPanCancel: () => _grabbed ? widget.onHoldEnd?.call() : null,
                // Couche à part : un appui (bouton, molette, verrou) ne fait pas
                // redessiner le boîtier, ni ses ombres floues.
                child: RepaintBoundary(child: CustomPaint(painter: _body)),
              ),
            ),
            ?_holdTouch(m),
            if (m.led case final x?)
              Positioned(
                left: x - 7,
                top: -5,
                width: 14,
                height: 8,
                child: IgnorePointer(child: CustomPaint(painter: _LedPainter(_led))),
              ),
            if (m.hasScreen) Positioned.fromRect(
              rect: m.screen,
              // L'écran laisse passer la main jusqu'au boîtier.
              // (Sauf à l'accueil du premier lancement, où l'on clique dessus.)
              child: ListenableBuilder(
                listenable: _nav,
                builder: (context, child) => IgnorePointer(ignoring: !_nav.welcoming, child: child),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(m.screenCornerRadius),
                  // Remplit toute la fenêtre de l'écran : ses proportions, relevées
                  // sur photo, s'écartent d'un ou deux pour cent de celles de
                  // l'image affichée, et sinon des bandes restaient sur les côtés.
                  child: FittedBox(
                    fit: BoxFit.fill,
                    child: SizedBox.fromSize(
                      size: m.look.size,
                      // Couche à part : l'écran s'anime (menus, Cover Flow,
                      // progression) sans faire repeindre la coque autour.
                      child: RepaintBoundary(child: DeviceScreen(nav: _nav, player: widget.player, look: m.look)),
                    ),
                  ),
                ),
              ),
            ),
            if (glass != null)
              Positioned.fill(
                child: IgnorePointer(child: CustomPaint(painter: glass)),
              ),
            for (final b in m.buttons)
              Positioned.fromRect(
                rect: Rect.fromCircle(center: b.center, radius: b.radius),
                child: _HardButton(
                  paint: (pressed, lit) => m.buttonPainter(b, pressed: pressed, lit: lit)!,
                  lit: widget.lit,
                  onDown: () => _down(b.zone),
                  onUp: () => _up(b.zone),
                  onCancel: _cancelPress,
                ),
              ),
            Positioned.fromRect(
              rect: wheelRect,
              child: DeviceWheel(style: m.wheel, onScroll: _scroll, onDown: _down, onUp: _up, onCancel: _cancelPress),
            ),
          ],
        ),
      ),
    );
  }

  /// Le verrou, qui dépasse de la tranche.
  Widget? _hold(DeviceModel m) {
    final h = m.hold;
    if (h == null) return null;
    return Positioned(
      left: h.x - h.width / 2,
      top: h.onTop ? -HoldPainter.depth : null,
      bottom: h.onTop ? null : -HoldPainter.depth,
      width: h.width,
      height: HoldPainter.depth,
      child: ListenableBuilder(
        listenable: Listenable.merge([_nav, widget.player]),
        // Le curseur glisse d'un bout à l'autre, il ne saute pas.
        builder: (context, _) => TweenAnimationBuilder<double>(
          tween: Tween(end: _switchOn ? 1 : 0),
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          builder: (context, on, _) => CustomPaint(painter: HoldPainter(h, on: on)),
        ),
      ),
    );
  }

  /// Où on clique pour le pousser : le bord du boîtier, juste sous lui (ce
  /// qui dépasse est trop fin, et hors du boîtier). Large, facile à viser.
  Widget? _holdTouch(DeviceModel m) {
    final h = m.hold;
    if (h == null) return null;
    return Positioned(
      left: h.x - h.width / 2 - 14,
      top: h.onTop ? 0 : null,
      bottom: h.onTop ? null : 0,
      width: h.width + 28,
      height: 22,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: const ValueKey('hold'),
          behavior: HitTestBehavior.opaque,
          onTap: _flipSwitch,
        ),
      ),
    );
  }
}

/// Bouton rond à part (3e génération) : enfoncé dès qu'on appuie, action
/// au relâchement (ou appui long), comme les côtés de la molette.
class _HardButton extends StatefulWidget {
  const _HardButton({required this.paint, this.lit, required this.onDown, required this.onUp, required this.onCancel});

  final CustomPainter Function(bool pressed, double lit) paint;
  final ValueListenable<double>? lit;
  final VoidCallback onDown;
  final VoidCallback onUp;
  final VoidCallback onCancel;

  @override
  State<_HardButton> createState() => _HardButtonState();
}

class _HardButtonState extends State<_HardButton> {
  bool _pressed = false;
  Offset _downAt = Offset.zero;

  void _cancel() {
    if (!_pressed) return;
    setState(() => _pressed = false);
    widget.onCancel();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        if (e.buttons != kPrimaryButton) return;
        _downAt = e.localPosition;
        setState(() => _pressed = true);
        widget.onDown();
      },
      onPointerMove: (e) {
        if ((e.localPosition - _downAt).distance > 8) _cancel();
      },
      onPointerUp: (_) {
        if (!_pressed) return;
        setState(() => _pressed = false);
        widget.onUp();
      },
      onPointerCancel: (_) => _cancel(),
      child: switch (widget.lit) {
        null => CustomPaint(painter: widget.paint(_pressed, 0)),
        final lit => ValueListenableBuilder<double>(
            valueListenable: lit,
            builder: (context, value, _) => CustomPaint(painter: widget.paint(_pressed, value)),
          ),
      },
    );
  }
}

/// Le boîtier, dessiné une fois dans une image puis recopié : rejoué tel quel
/// à chaque image (dégradés, clips, flous), il coûtait jusqu'à 8 ms (nano).
class _CachedBody extends CustomPainter {
  _CachedBody(this.model);

  final DeviceModel model;
  ui.Image? image;

  /// Comme le Classic : 3 × la taille de base, pour rester net agrandi.
  static const _resolution = 3.0;

  /// Les ombres portées débordent sous le boîtier (au plus ~106 px, vintage).
  static const _margin = 112.0;

  @override
  void paint(Canvas canvas, Size size) {
    final img = image ??= _render(size);
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      (Offset.zero & size).inflate(_margin),
      Paint()..filterQuality = FilterQuality.medium,
    );
  }

  ui.Image _render(Size size) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)
      ..scale(_resolution)
      ..translate(_margin, _margin);
    model.body.paint(canvas, size);
    final picture = recorder.endRecording();
    final img = picture.toImageSync(
      ((size.width + 2 * _margin) * _resolution).round(),
      ((size.height + 2 * _margin) * _resolution).round(),
    );
    picture.dispose();
    return img;
  }

  @override
  bool shouldRepaint(covariant _CachedBody old) => old.model != model;
}
