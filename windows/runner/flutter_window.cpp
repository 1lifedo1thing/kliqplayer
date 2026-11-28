#include "flutter_window.h"

#include <commctrl.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

// Un clic que Windows juge hors d'une zone cliquable (HTERROR) le fait biper.
bool IsBeepingClick(UINT const message, LPARAM const lparam) {
  if (message != WM_SETCURSOR || LOWORD(lparam) != static_cast<WORD>(HTERROR)) {
    return false;
  }
  const UINT mouse = HIWORD(lparam);
  return mouse == WM_LBUTTONDOWN || mouse == WM_RBUTTONDOWN || mouse == WM_MBUTTONDOWN;
}

// La vue Flutter est une fenêtre enfant : le message lui arrive d'abord, et
// elle peut biper sans le passer à la fenêtre principale. On le tait aussi là.
LRESULT CALLBACK QuietView(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam,
                           UINT_PTR, DWORD_PTR) {
  if (IsBeepingClick(message, lparam)) {
    return TRUE;
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  SetWindowSubclass(flutter_controller_->view()->GetNativeWindow(), QuietView, 1, 0);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Un clic que Windows juge hors d'une zone cliquable (HTERROR) le fait
  // biper à chaque fois ; la fenêtre, transparente et découpée autour de
  // l'iPod, en reçoit à chaque clic. On le tait : le clic suit son cours.
  if (IsBeepingClick(message, lparam)) {
    return TRUE;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
