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

  // 为主看图窗口幂等施加 DWM 透明合成、禁用 Win11 圆角与去除 1px 外边框。
  void ApplyTransparentViewerStyle();

  // 开启/关闭原生手状光标锁定，绕开 Flutter Windows 未映射 grabbing 的限制。
  void SetGrabbingCursor(bool enabled);

  // 原生无闪烁桌面拖窗（拖动期间保持手状光标，不经过 WM_NCLBUTTONDOWN）。
  bool BeginWindowDrag();
  void EndWindowDrag(bool release_capture);

  // 将鼠标光标移动到窗口客户区内的指定逻辑坐标（DPI 感知，避免后台抢手）。
  bool MoveCursorToWindowLocal(double local_x, double local_y,
                               double max_drift_dip);

  // 常驻工作区舞台模式：同步可交互区域，鼠标移出图片后动态切换穿透。
  void UpdateStageInputRegion(bool enabled, bool capture_all, bool has_rect,
                              double left_dip, double top_dip, double width_dip,
                              double height_dip);
  void RefreshClickThrough();
  void SetClickThrough(bool enabled);

  bool IsGrabbingCursorActive() const {
    return grabbing_cursor_ || window_dragging_;
  }
  void ApplyGrabbingCursor();

  static LRESULT CALLBACK ResizeChildProc(HWND hwnd, UINT message,
                                          WPARAM wparam, LPARAM lparam,
                                          UINT_PTR id, DWORD_PTR reference);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Channel used by the Dart side to toggle the IME & bootstrap handoff.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  lime_bootstrap::WindowLaunchPlan launch_plan_;
  bool dart_channel_ready_ = false;
  std::vector<std::string> pending_files_;

  HWND flutter_view_hwnd_ = nullptr;
  HCURSOR hand_cursor_ = nullptr;
  HCURSOR arrow_cursor_ = nullptr;
  bool grabbing_cursor_ = false;
  bool window_dragging_ = false;
  POINT drag_start_cursor_ = {0, 0};
  RECT drag_start_window_rect_ = {0, 0, 0, 0};
  POINT last_click_cursor_ = {0, 0};
  bool has_last_click_cursor_ = false;

  // 常驻工作区透明舞台的交互热区与动态点击穿透状态。
  static constexpr UINT_PTR kStageHitTestTimerId = 1001;
  static constexpr UINT kStageHitTestIntervalMs = 16;
  bool stage_mode_enabled_ = false;
  bool stage_capture_all_ = false;
  bool has_stage_rect_ = false;
  double stage_left_dip_ = 0.0;
  double stage_top_dip_ = 0.0;
  double stage_width_dip_ = 0.0;
  double stage_height_dip_ = 0.0;
  bool stage_timer_active_ = false;
  bool click_through_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
