import 'dart:math' as math;
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'core/player.dart';
import 'core/settings.dart';
import 'core/source.dart';
import 'core/version.dart';
import 'sources/local/local_source.dart';
import 'sources/spotify/librespot.dart';
import 'sources/spotify/official_app.dart';
import 'sources/spotify/spotify_source.dart';
import 'device/device.dart';
import 'device/nav.dart' show windowAllSpaces, windowOnTop;
import 'device/screen.dart';
import 'device/search.dart' show typingInField;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  checkForUpdate(); // sans attendre : la ligne apparaît dans le menu principal
  _cleanOldSettings(); // avant de lire le modèle choisi (taille de la fenêtre)
  // Fenêtre sans décor ni fond : le baladeur flotte seul sur le bureau.
  final window = _window;
  Size? asked; // taille demandée au départ (Linux, macOS)
  if (window != null) {
    window
      ..titleBarStyle = TitleBarStyle.hidden
      ..backgroundColor = Colors.transparent.toNative()
      ..title = 'KliqPlayer';
    if (Platform.isWindows) {
      // Windows dessine une ombre rectangulaire autour de chaque fenêtre :
      // autour d'une fenêtre transparente, elle trahirait le cadre. Et, faute
      // de gestionnaire qui range les fenêtres, celle-ci couvre toute la zone
      // de travail : le baladeur s'y déplace, le reste laisse voir (et cliquer) le
      // bureau.
      window.hasShadow = false;
      fillWorkArea(window);
    } else {
      final work = primaryWorkArea();
      final wanted = DeviceStage.savedModel.windowSize;
      // Linux : la place du câble est gardée en haut et en bas (25 % de la
      // hauteur chaque fois, au lieu de 20 % d'un seul côté) ; la fenêtre
      // grandit d'autant pour que le baladeur garde sa taille.
      // (Position libre : pas de place pour le câble, la fenêtre s'arrête au baladeur.)
      final free = Settings.getString('window.free') == 'on';
      final size = asked = fitWindowSize(
          Platform.isLinux ? Size(wanted.width, wanted.height * 0.8 / (free ? 1 : 0.5)) : wanted, work);
      if (Platform.isLinux && work != null) {
        // Taille et place d'un coup, au milieu de la zone de travail : centrer
        // après coup se ferait avec l'ancienne taille, et le bas du baladeur
        // sortirait d'un petit écran. (Sous Wayland, le compositeur place.)
        window.contentBounds = Rect.fromCenter(center: work.center, width: size.width, height: size.height).toNative();
      } else {
        window.setSize(size.toNative(), false);
      }
    }
    window
      ..show()
      ..focus();
    if (Platform.isMacOS) {
      void apply() {
        try {
          window
            ..isVisibleOnAllWorkspaces = windowAllSpaces.value
            ..isAlwaysOnTop = windowOnTop.value;
        } catch (_) {}
      }

      apply();
      windowAllSpaces.addListener(apply);
      windowOnTop.addListener(apply);
    }
    // Linux : le gestionnaire place (X11) et parfois agrandit (sway) la
    // fenêtre à sa guise, une fois qu'elle s'affiche (à la première image).
    // Si elle dépasse alors de l'écran, on la ramène dedans, au milieu.
    // Et nativeapi, fenêtre flottante (pas en tuile), l'agrandit de la marge de son
    // ombre (132 px de chaque côté) : on lui redemande la taille voulue.
    final work = Platform.isLinux ? primaryWorkArea() : null;
    if (work != null) {
      Future<void>.delayed(const Duration(milliseconds: 1500), () {
        try {
          // La taille de la vue Flutter, pas celle de nativeapi : fenêtre flottante, il y
          // compte la marge (invisible) qu'il garde tout autour pour son ombre.
          final view = WidgetsBinding.instance.platformDispatcher.views.first;
          final now = Rect.fromCenter(
              center: window.contentBounds.toRect().center,
              width: view.physicalSize.width / view.devicePixelRatio,
              height: view.physicalSize.height / view.devicePixelRatio);
          final size = fitWindowSize(asked ?? now.size, work);
          final grown = (now.width - size.width).abs() > 2 || (now.height - size.height).abs() > 2;
          if (grown || now.bottom > work.bottom || now.top < work.top) {
            window.contentBounds = Rect.fromCenter(center: work.center, width: size.width, height: size.height).toNative();
          }
        } catch (_) {}
      });
    }
  }

  if (Platform.environment['LECTEUR_FPS'] != null) _logFrameTimings();
  if (Platform.isLinux) WidgetsBinding.instance.addObserver(_ResizeReporter());


  final player = _player();
  // Arrêté de l'extérieur (kill, fin de session) : on enregistre quand même.
  for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint, ProcessSignal.sighup]) {
    try {
      signal.watch().listen((_) {
        _beforeExit(player);
        exit(0);
      });
    } catch (_) {
      // (Signal inconnu de ce système : Windows n'a que SIGINT.)
    }
  }
  runApp(LecteurApp(player: player));
  player.loadLibrary();
}

/// Le lecteur, sur la source choisie dans Réglages › Bibliothèque.
PlayerController _player() {
  PlayerController? player;
  final spotify = SpotifyAccount(installedLibrespot: Librespot.find(), app: SpotifyApp.find());
  MusicSource sourceFor(String id) => switch (id) {
        'spotify' when spotify.connected => SpotifySource(spotify),
        _ => LocalSource(player?.musicDir ?? defaultMusicDirectory().path),
      };
  return player = PlayerController(
    sourceFor(Settings.getString('library.source') ?? 'local'),
    sourceFor: sourceFor,
    accounts: [spotify],
  );
}

/// Avant de quitter, d'où que vienne l'ordre (Échap, fenêtre fermée par le
/// système, signal) : ce qui tourne en arrière-plan s'arrête, ce qui
/// n'était pas encore écrit (préférences, écoutes) l'est.
void _beforeExit(PlayerController player) {
  for (final a in player.accounts) {
    a.shutdown();
  }
  Settings.flush();
}

/// La fenêtre de l'appli (null si le système ne la donne pas).
Window? get _window {
  try {
    return WindowManager.instance.getCurrent();
  } catch (_) {
    return null;
  }
}

/// LECTEUR_FPS=1 : chaque seconde d'animation, temps de construction (UI)
/// et de rendu (raster) des images, pour traquer les saccades.
void _logFrameTimings() {
  final ui = <double>[], raster = <double>[];
  var since = DateTime.now();
  SchedulerBinding.instance.addTimingsCallback((timings) {
    for (final t in timings) {
      ui.add(t.buildDuration.inMicroseconds / 1000);
      raster.add(t.rasterDuration.inMicroseconds / 1000);
    }
    if (DateTime.now().difference(since).inMilliseconds < 1000) return;
    String stat(List<double> v) {
      final avg = v.reduce((a, b) => a + b) / v.length;
      final max = v.reduce((a, b) => a > b ? a : b);
      return 'moy ${avg.toStringAsFixed(1)} max ${max.toStringAsFixed(1)} ms';
    }
    final slow = [for (var i = 0; i < ui.length; i++) if (ui[i] > 16.7 || raster[i] > 16.7) i].length;
    stdout.writeln('[fps] ${ui.length} images · ui ${stat(ui)} · raster ${stat(raster)} · lentes $slow');
    ui.clear();
    raster.clear();
    since = DateTime.now();
  });
}

class LecteurApp extends StatefulWidget {
  const LecteurApp({super.key, required this.player});

  final PlayerController player;

  @override
  State<LecteurApp> createState() => _LecteurAppState();
}

class _LecteurAppState extends State<LecteurApp> {
  final _keys = FocusNode(debugLabel: 'raccourcis');

  /// La fenêtre fermée par le système (gestionnaire de fenêtres, Alt+F4…) :
  /// même sortie propre qu'avec Échap.
  late final _lifecycle = AppLifecycleListener(onExitRequested: () async {
    _beforeExit(widget.player);
    return AppExitResponse.exit;
  });

  @override
  void initState() {
    super.initState();
    _lifecycle; // (créé maintenant : il n'écoute qu'une fois construit)
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _keys.dispose();
    super.dispose();
  }

  /// Raccourcis globaux. Le baladeur gère lui-même ↑ ↓ ← → Entrée,
  /// Retour arrière, T et les lettres de Réglages › Touches ; ce qu'il
  /// n'utilise pas remonte jusqu'ici (en Z Q S D, Q sert à revenir : on
  /// quitte avec Échap).
  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    // (Espace, Q, Échap tapés dans la recherche du tiroir : pour le champ.)
    if (e is! KeyDownEvent || typingInField()) return KeyEventResult.ignored;
    switch (e.logicalKey) {
      case LogicalKeyboardKey.space:
        widget.player.playPause();
      case LogicalKeyboardKey.escape || LogicalKeyboardKey.keyQ:
        _beforeExit(widget.player);
        exit(0);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'KliqPlayer',
      color: Colors.transparent,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.transparent,
        canvasColor: Colors.transparent,
      ),
      // Pas de `home:` (donc pas de Navigator) : sous chaque page, le
      // Navigator pose une barrière modale ; la fenêtre étant transparente,
      // un clic qui la traverse la touche, et Windows bipe (SystemSound
      // alert → MessageBeep). Un simple Overlay suffit (OverlayPortal du
      // tiroir).
      builder: (context, _) => Overlay.wrap(
        child: Material(
          type: MaterialType.transparency,
          child: Focus(
            focusNode: _keys,
            autofocus: true,
            onKeyEvent: _onKey,
            child: _RiseIn(child: DeviceStage(player: widget.player)),
          ),
        ),
      ),
    );
  }
}

/// Restes d'anciennes versions. Les réglages de l'appareil ont changé de
/// préfixe : seul endroit où l'ancien reste écrit, pour les retrouver.
void _cleanOldSettings() {
  const old = 'ipod.';
  const moved = ['model', 'place', 'freeAt', 'keys', 'customKeys', 'backlight', 'clicker', 'clickPitch'];
  for (final key in moved) {
    final value = Settings.getString('$old$key');
    if (value != null && Settings.getString('device.$key') == null) Settings.setString('device.$key', value);
  }
  Settings.remove(['deck', '${old}zoom', 'spotify.device', 'device.place', 'shuffle.order', for (final key in moved) '$old$key']);
}

/// Au lancement, le baladeur monte du bas de la fenêtre jusqu'à sa place.
///
/// Pendant la montée, le baladeur est une photo (SnapshotWidget) : chaque image
/// ne fait que déplacer cette photo au lieu de redessiner tout l'appareil.
/// Le baladeur monte débranché, écran éteint ; une fois arrivé, la prise
/// descend se brancher et l'écran s'allume au clic.
/// La montée attend que la première image soit affichée, pour ne pas se
/// disputer le démarrage (compilation des shaders, chargement de la
/// bibliothèque) et sauter des images.
/// Montée naturelle : la vitesse suit une cloche de Gauss (un peu
/// penchée vers l'avant). Départ tout en douceur, une vraie poussée au
/// milieu, et une longue arrivée feutrée — bien plus contrastée qu'un
/// easeInOutSine, sans le départ brutal d'un easeOutCubic.
class _GaussianRise extends Curve {
  const _GaussianRise();

  /// Sommet de la vitesse, et largeur de la cloche avant/après.
  static const _peak = 0.38, _rising = 0.13, _settling = 0.21;
  static const _steps = 512;

  /// Position cumulée (intégrale de la cloche), normalisée de 0 à 1.
  static final List<double> _table = () {
    double speed(double t) {
      final d = (t - _peak) / (t < _peak ? _rising : _settling);
      return math.exp(-0.5 * d * d);
    }

    final table = List<double>.filled(_steps + 1, 0);
    for (var i = 1; i <= _steps; i++) {
      final a = (i - 1) / _steps, b = i / _steps;
      table[i] = table[i - 1] + (speed(a) + speed(b)) / 2;
    }
    final first = table.first, total = table.last - first;
    // Les queues de la cloche ne valent pas tout à fait zéro : on recale
    // pour finir exactement à 0 et 1.
    return [for (final v in table) (v - first) / total];
  }();

  @override
  double transformInternal(double t) {
    final x = t * _steps;
    final i = x.floor().clamp(0, _steps - 1);
    return _table[i] + (_table[i + 1] - _table[i]) * (x - i);
  }
}

class _RiseIn extends StatefulWidget {
  const _RiseIn({required this.child});

  final Widget child;

  @override
  State<_RiseIn> createState() => _RiseInState();
}

class _RiseInState extends State<_RiseIn> with SingleTickerProviderStateMixin {
  late final _rise = AnimationController(vsync: this, duration: const Duration(milliseconds: 1000));
  late final _offset = Tween(begin: const Offset(0, 1), end: Offset.zero)
      .animate(CurvedAnimation(parent: _rise, curve: const _GaussianRise()));
  final _snap = SnapshotController(allowSnapshotting: true);

  @override
  void initState() {
    super.initState();
    screenPower.value = false;
    deviceLanded.value = false;
    _rise.addStatusListener((s) {
      if (s != AnimationStatus.completed) return;
      _snap.allowSnapshotting = false;
      deviceLanded.value = true; // la prise descend, l'écran s'allumera au clic
    });
    WidgetsBinding.instance.waitUntilFirstFrameRasterized.then((_) async {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (mounted) _rise.forward();
    });
  }

  @override
  void dispose() {
    _rise.dispose();
    _snap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SlideTransition(
      position: _offset,
      child: SnapshotWidget(
        controller: _snap,
        mode: SnapshotMode.permissive,
        // La fenêtre prend sa taille définitive pendant la montée : la photo
        // est reprise, sinon elle serait étirée.
        autoresize: true,
        child: widget.child,
      ),
    );
  }
}

/// Linux : après un agrandissement brusque de la fenêtre, le lanceur GTK ne
/// dessine plus rien (sinon l'ancienne image se répète en mosaïque) tant
/// qu'on ne lui a pas dit qu'une image à la nouvelle taille est prête.
class _ResizeReporter with WidgetsBindingObserver {
  static const _channel = MethodChannel('kliqplayer/window');

  @override
  void didChangeMetrics() {
    // Deux images : la première est construite à la nouvelle taille, la
    // seconde n'arrive qu'une fois la première rendue.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      SchedulerBinding.instance.addPostFrameCallback((_) => _channel.invokeMethod<void>('drawn').ignore());
      SchedulerBinding.instance.scheduleFrame();
    });
  }
}
