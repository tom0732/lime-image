#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>
#include <vector>

#include "startup_bootstrap.h"
#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         const lime_bootstrap::WindowLaunchPlan& launch_plan);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Enables / disables the IME for this window and its children.
  // Disabling lets single-key shortcuts reach the app while a CJK IME is on.
  void SetImeEnabled(bool enabled);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Channel used by the Dart side to toggle the IME & bootstrap handoff.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  lime_bootstrap::WindowLaunchPlan launch_plan_;
  bool dart_channel_ready_ = false;
  std::vector<std::string> pending_files_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
