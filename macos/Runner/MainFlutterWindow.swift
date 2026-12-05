import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    // L'iPod flotte seul : fenêtre et vue Flutter transparentes dès le départ
    // (avant que Dart n'enlève la barre de titre), sans cadre qui clignote.
    flutterViewController.backgroundColor = .clear
    self.isOpaque = false
    self.backgroundColor = .clear
    // macOS calcule l'ombre une fois sur les pixels opaques d'une image
    // ancienne : elle laissait un contour sombre décalé autour de l'iPod.
    self.hasShadow = false
    self.styleMask = self.styleMask // sans barre de titre (voir styleMask plus bas)
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // L'appli retaille sa fenêtre par ici, au tour suivant de la boucle (voir
    // _setMacFrame) : retaillée pendant le code Dart, Flutter y attendait l'image
    // à la nouvelle taille et son rendu plantait faute de surface.
    // Arguments : zone de contenu [x, y, largeur, hauteur], origine en haut à
    // gauche de l'écran principal (comme nativeapi).
    FlutterMethodChannel(name: "lecteur/fenetre", binaryMessenger: flutterViewController.engine.binaryMessenger)
      .setMethodCallHandler { [weak self] call, result in
        guard call.method == "contentBounds", let a = call.arguments as? [Double], a.count == 4 else {
          result(FlutterMethodNotImplemented)
          return
        }
        result(nil)
        DispatchQueue.main.async {
          guard let self = self else { return }
          let screenH = NSScreen.screens.first?.frame.height ?? 0
          let content = NSRect(x: a[0], y: screenH - a[1] - a[3], width: a[2], height: a[3])
          self.setFrame(self.frameRect(forContentRect: content), display: true)
        }
      }

    super.awakeFromNib()
  }

  // Une fenêtre à barre de titre, même transparente, garde un liseré clair en
  // haut : on retire la barre à chaque changement (nativeapi la remet).
  override var styleMask: NSWindow.StyleMask {
    get { super.styleMask }
    set { super.styleMask = newValue.subtracting(.titled) }
  }

  // Sans barre de titre, macOS refuse sinon le clavier à la fenêtre.
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  // macOS ramène d'office une fenêtre dans l'écran (sous la barre des menus) :
  // on veut pouvoir laisser l'iPod à moitié sorti du bord.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    return frameRect
  }
}
