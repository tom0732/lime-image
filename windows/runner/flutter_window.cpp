#include "flutter_window.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <imm.h>
#include <windowsx.h>

#pragma comment(lib, "comctl32.lib")

#include <algorithm>
#include <cmath>
#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWCP_DONOTROUND
#define DWMWCP_DONOTROUND 1
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_COLOR_NONE
#define DWMWA_COLOR_NONE 0xFFFFFFFE
#endif
#ifndef DWMWA_CLOAKED
#define DWMWA_CLOAKED 14
#endif

enum AccentState : DWORD {
  ACCENT_DISABLED = 0,
  ACCENT_ENABLE_GRADIENT = 1,
  ACCENT_ENABLE_TRANSPARENTGRADIENT = 2,
};

struct AccentPolicy {
  AccentState accent_state;
  DWORD accent_flags;
  DWORD gradient_color;
  DWORD animation_id;
};

struct WindowCompositionAttribData {
  DWORD attrib;
  PVOID pv_data;
  SIZE_T cb_data;
};

constexpr DWORD kWcaAccentPolicy = 19;
using SetWindowCompositionAttributeFn =
    BOOL(WINAPI*)(HWND, WindowCompositionAttribData*);

// Use one synchronous, DPI-aware hit test for both the Flutter child and
// the top-level window. Flutter must not compete with native resize cursors.
LRESULT ResizeHitTest(HWND hwnd, LPARAM position) {
  if (::IsZoomed(hwnd) ||
      !(::GetWindowLongPtr(hwnd, GWL_STYLE) & WS_THICKFRAME)) {
    return HTCLIENT;  // Maximized / fullscreen / non-resizable.
  }
  RECT rect;
  if (!::GetWindowRect(hwnd, &rect)) return HTCLIENT;
  const POINT point = {GET_X_LPARAM(position), GET_Y_LPARAM(position)};
  if (!::PtInRect(&rect, point)) return HTCLIENT;
  const UINT dpi = ::GetDpiForWindow(hwnd);
  const int edge = ::MulDiv(5, dpi, 96);
  const int corner = ::MulDiv(10, dpi, 96);
  const bool left = point.x < rect.left + edge;
  const bool right = point.x >= rect.right - edge;
  const bool top = point.y < rect.top + edge;
  const bool bottom = point.y >= rect.bottom - edge;
  if ((top && point.x < rect.left + corner) ||
      (left && point.y < rect.top + corner)) return HTTOPLEFT;
  if ((top && point.x >= rect.right - corner) ||
      (right && point.y < rect.top + corner)) return HTTOPRIGHT;
  if ((bottom && point.x < rect.left + corner) ||
      (left && point.y >= rect.bottom - corner)) return HTBOTTOMLEFT;
  if ((bottom && point.x >= rect.right - corner) ||
      (right && point.y >= rect.bottom - corner)) return HTBOTTOMRIGHT;
  if (left) return HTLEFT;
  if (right) return HTRIGHT;
  if (top) return HTTOP;
  if (bottom) return HTBOTTOM;
  return HTCLIENT;
}

void ApplyIme(HWND hwnd, bool enabled) {
  if (!hwnd) {
    return;
  }
  if (enabled) {
    ::ImmAssociateContextEx(hwnd, nullptr, IACE_DEFAULT);
  } else {
    // Detaching the input context stops the IME candidate window from
    // swallowing plain key presses.
    ::ImmAssociateContextEx(hwnd, nullptr, 0);
  }
}

BOOL CALLBACK ApplyImeToChild(HWND child, LPARAM param) {
  ApplyIme(child, param != 0);
  return TRUE;
}

bool IsPrimaryMouseButtonDown() {
  const int vk = ::GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON;
  return (::GetAsyncKeyState(vk) & 0x8000) != 0;
}

bool IsPrimaryMouseUpMessage(UINT message) {
  const UINT target =
      ::GetSystemMetrics(SM_SWAPBUTTON) ? WM_RBUTTONUP : WM_LBUTTONUP;
  return message == target;
}

bool ReadEncodableDouble(const flutter::EncodableMap& map, const char* key,
                         double* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return false;
  if (const auto* d = std::get_if<double>(&it->second)) {
    *out = *d;
    return true;
  }
  if (const auto* i32 = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<double>(*i32);
    return true;
  }
  if (const auto* i64 = std::get_if<int64_t>(&it->second)) {
    *out = static_cast<double>(*i64);
    return true;
  }
  return false;
}

bool ReadEncodableBool(const flutter::EncodableMap& map, const char* key,
                       bool* out) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return false;
  if (const auto* b = std::get_if<bool>(&it->second)) {
    *out = *b;
    return true;
  }
  return false;
}

bool IsPointCoveredAbove(HWND self, POINT screen_pt) {
  for (HWND cur = ::GetWindow(self, GW_HWNDPREV); cur != nullptr;
       cur = ::GetWindow(cur, GW_HWNDPREV)) {
    if (!::IsWindowVisible(cur) || ::IsIconic(cur)) {
      continue;
    }
    if (::GetAncestor(cur, GA_ROOTOWNER) == self) {
      continue;
    }
    const LONG_PTR ex = ::GetWindowLongPtr(cur, GWL_EXSTYLE);
    if ((ex & WS_EX_TRANSPARENT) && (ex & WS_EX_LAYERED)) {
      continue;
    }
    DWORD cloaked = 0;
    if (SUCCEEDED(::DwmGetWindowAttribute(cur, DWMWA_CLOAKED, &cloaked,
                                          sizeof(cloaked))) &&
        cloaked != 0) {
      continue;
    }
    RECT rect{};
    if (::GetWindowRect(cur, &rect) && rect.right > rect.left &&
        rect.bottom > rect.top && ::PtInRect(&rect, screen_pt)) {
      return true;
    }
  }
  return false;
}

}  // namespace

FlutterWindow::FlutterWindow(
    const flutter::DartProject& project,
    const lime_bootstrap::WindowLaunchPlan& launch_plan)
    : project_(project), launch_plan_(launch_plan) {}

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
  lime_bootstrap::MarkWindowRole(GetHandle(), launch_plan_.role);
  flutter_view_hwnd_ = flutter_controller_->view()->GetNativeWindow();
  hand_cursor_ = ::LoadCursor(nullptr, IDC_HAND);
  arrow_cursor_ = ::LoadCursor(nullptr, IDC_ARROW);
  ::SetWindowSubclass(flutter_view_hwnd_, FlutterWindow::ResizeChildProc, 1,
                      reinterpret_cast<DWORD_PTR>(this));

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "limeimage/platform",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setImeEnabled") {
          bool enabled = true;
          if (const auto* value = std::get_if<bool>(call.arguments())) {
            enabled = *value;
          }
          SetImeEnabled(enabled);
          result->Success();
        } else if (call.method_name() == "applyTransparentViewerStyle") {
          ApplyTransparentViewerStyle();
          result->Success();
        } else if (call.method_name() == "setGrabbingCursor") {
          bool enabled = false;
          if (const auto* value = std::get_if<bool>(call.arguments())) {
            enabled = *value;
          }
          SetGrabbingCursor(enabled);
          result->Success();
        } else if (call.method_name() == "beginWindowDrag") {
          dart_channel_ready_ = true;
          const bool started = BeginWindowDrag();
          result->Success(flutter::EncodableValue(started));
        } else if (call.method_name() == "moveCursorToWindowLocal") {
          bool moved = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            double x = 0.0;
            double y = 0.0;
            double max_drift = 18.0;
            ReadEncodableDouble(*args, "maxDrift", &max_drift);
            if (ReadEncodableDouble(*args, "x", &x) &&
                ReadEncodableDouble(*args, "y", &y)) {
              moved = MoveCursorToWindowLocal(x, y, max_drift);
            }
          }
          result->Success(flutter::EncodableValue(moved));
        } else if (call.method_name() == "setStageInputRegion") {
          bool enabled = false;
          bool capture_all = false;
          double x = 0.0;
          double y = 0.0;
          double width = 0.0;
          double height = 0.0;
          bool has_rect = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            ReadEncodableBool(*args, "enabled", &enabled);
            ReadEncodableBool(*args, "captureAll", &capture_all);
            if (ReadEncodableDouble(*args, "x", &x) &&
                ReadEncodableDouble(*args, "y", &y) &&
                ReadEncodableDouble(*args, "width", &width) &&
                ReadEncodableDouble(*args, "height", &height) &&
                width > 0.0 && height > 0.0) {
              has_rect = true;
            }
          }
          UpdateStageInputRegion(enabled, capture_all, has_rect, x, y, width,
                                 height);
          result->Success();
        } else if (call.method_name() == "consumePendingFiles") {
          dart_channel_ready_ = true;
          flutter::EncodableList list;
          list.reserve(pending_files_.size());
          for (const auto& f : pending_files_) {
            list.emplace_back(f);
          }
          pending_files_.clear();
          result->Success(flutter::EncodableValue(std::move(list)));
        } else if (call.method_name() == "getBootstrapInfo") {
          flutter::EncodableMap info;
          info[flutter::EncodableValue("nativeSingleInstance")] =
              flutter::EncodableValue(launch_plan_.native_single_instance);
          info[flutter::EncodableValue("initialBoundsApplied")] =
              flutter::EncodableValue(launch_plan_.initial_bounds_applied);
          info[flutter::EncodableValue("initialStageWindow")] =
              flutter::EncodableValue(launch_plan_.initial_stage_window);
          result->Success(flutter::EncodableValue(std::move(info)));
        } else {
          result->NotImplemented();
        }
      });

  // Disable the IME by default: single-key shortcuts win over CJK input.
  SetImeEnabled(false);
  ApplyTransparentViewerStyle();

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
  window_dragging_ = false;
  grabbing_cursor_ = false;
  stage_mode_enabled_ = false;
  stage_capture_all_ = false;
  has_stage_rect_ = false;
  if (HWND hwnd = GetHandle()) {
    if (stage_timer_active_) {
      ::KillTimer(hwnd, kStageHitTestTimerId);
      stage_timer_active_ = false;
    }
  }
  click_through_ = false;
  if (flutter_view_hwnd_) {
    ::RemoveWindowSubclass(flutter_view_hwnd_, FlutterWindow::ResizeChildProc,
                           1);
    flutter_view_hwnd_ = nullptr;
  }
  if (HWND hwnd = GetHandle()) {
    ::RemovePropW(hwnd, lime_bootstrap::kRolePropName);
  }
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
    channel_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_COPYDATA) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds && cds->dwData == lime_bootstrap::kCopyDataOpenFiles) {
      auto incoming = lime_bootstrap::DecodeCopyDataArgs(cds);
      // 仅当窗口已显示时才在原生侧立刻恢复置前，避免在 Batch 初始化居中前闪现。
      if (::IsWindowVisible(hwnd)) {
        SetClickThrough(false);
        if (::IsIconic(hwnd)) {
          ::ShowWindow(hwnd, SW_RESTORE);
        }
        ::SetForegroundWindow(hwnd);
      }
      if (!incoming.empty()) {
        if (dart_channel_ready_ && channel_) {
          flutter::EncodableList list;
          list.reserve(incoming.size());
          for (const auto& f : incoming) {
            list.emplace_back(f);
          }
          channel_->InvokeMethod(
              "openFiles",
              std::make_unique<flutter::EncodableValue>(std::move(list)));
        } else {
          pending_files_.insert(pending_files_.end(), incoming.begin(),
                                incoming.end());
        }
      }
      return TRUE;
    }
  }

  // 主看图窗口彻底接管非客户区计算，绕过 window_manager 的 8px 边框内缩，
  // 实现真正的 0px 纯图片窗口，同时在最大化时精准贴齐工作区；
  // 尺寸变化时通过 WVR_VALIDRECTS 原位钉住交集像素，避免旧帧跳往新左上角闪烁。
  if (launch_plan_.role == lime_bootstrap::AppRole::kViewer &&
      message == WM_NCCALCSIZE && wparam == TRUE) {
    auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
    if (::IsZoomed(hwnd) &&
        (::GetWindowLongPtr(hwnd, GWL_STYLE) & WS_THICKFRAME)) {
      HMONITOR monitor =
          ::MonitorFromRect(&params->rgrc[0], MONITOR_DEFAULTTONEAREST);
      MONITORINFO mi{};
      mi.cbSize = sizeof(mi);
      if (monitor && ::GetMonitorInfoW(monitor, &mi)) {
        params->rgrc[0] = mi.rcWork;
      }
      return 0;
    }
    const RECT new_rect = params->rgrc[0];
    const RECT old_rect = params->rgrc[1];
    const bool size_changed =
        (new_rect.right - new_rect.left) != (old_rect.right - old_rect.left) ||
        (new_rect.bottom - new_rect.top) != (old_rect.bottom - old_rect.top);
    if (size_changed) {
      RECT overlap{};
      if (::IntersectRect(&overlap, &params->rgrc[0], &params->rgrc[2])) {
        params->rgrc[1] = overlap;
        params->rgrc[2] = overlap;
        return WVR_VALIDRECTS;
      }
    }
    return 0;
  }

  if (message == WM_TIMER && wparam == kStageHitTestTimerId) {
    RefreshClickThrough();
    return 0;
  }

  if (message == WM_NCHITTEST && !stage_mode_enabled_) {
    const LRESULT hit = ResizeHitTest(hwnd, lparam);
    if (hit != HTCLIENT) return hit;
  }

  if (message == WM_SETCURSOR && IsGrabbingCursorActive()) {
    if (window_dragging_ || LOWORD(lparam) == HTCLIENT) {
      ApplyGrabbingCursor();
      return TRUE;
    }
  }

  if (window_dragging_) {
    switch (message) {
      case WM_MOUSEMOVE: {
        if (!IsPrimaryMouseButtonDown()) {
          EndWindowDrag(true);
          return 0;
        }
        POINT cur = {0, 0};
        if (::GetCursorPos(&cur)) {
          const int dx = cur.x - drag_start_cursor_.x;
          const int dy = cur.y - drag_start_cursor_.y;
          ::SetWindowPos(hwnd, nullptr, drag_start_window_rect_.left + dx,
                         drag_start_window_rect_.top + dy, 0, 0,
                         SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
        }
        ApplyGrabbingCursor();
        return 0;
      }
      case WM_LBUTTONUP:
        EndWindowDrag(true);
        return 0;
      case WM_RBUTTONDOWN:
      case WM_CANCELMODE:
        EndWindowDrag(true);
        break;
      case WM_CAPTURECHANGED:
        EndWindowDrag(false);
        break;
      default:
        break;
    }
  } else if (grabbing_cursor_ &&
             (message == WM_CANCELMODE || message == WM_KILLFOCUS ||
              (message == WM_ACTIVATE && LOWORD(wparam) == WA_INACTIVE))) {
    grabbing_cursor_ = false;
  }

  if (!window_dragging_ && IsPrimaryMouseUpMessage(message)) {
    if (::GetCursorPos(&last_click_cursor_)) {
      has_last_click_cursor_ = true;
    }
  }

  if (stage_mode_enabled_ &&
      (message == WM_ACTIVATE || message == WM_SHOWWINDOW)) {
    RefreshClickThrough();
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

void FlutterWindow::SetImeEnabled(bool enabled) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  ApplyIme(hwnd, enabled);
  ::EnumChildWindows(hwnd, ApplyImeToChild, enabled ? 1 : 0);
}

void FlutterWindow::ApplyTransparentViewerStyle() {
  if (launch_plan_.role != lime_bootstrap::AppRole::kViewer) {
    return;
  }
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  // 去掉 WS_CAPTION 彻底杜绝 Win10/11 原生标题栏与右上角按钮透出，
  // 保留 WS_THICKFRAME / 最小化 / 最大化 / 任务栏菜单能力。
  const LONG_PTR style = ::GetWindowLongPtr(hwnd, GWL_STYLE);
  const LONG_PTR desired_style = style & ~WS_CAPTION;
  if (desired_style != style) {
    ::SetWindowLongPtr(hwnd, GWL_STYLE, desired_style);
  }

  const DWORD corner_pref = DWMWCP_DONOTROUND;
  ::DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                          sizeof(corner_pref));

  const COLORREF border_none = DWMWA_COLOR_NONE;
  ::DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border_none,
                          sizeof(border_none));

  // 使用 0 边距避免 DWM 玻璃帧在无边框窗口上引入阴影外晕或原生按钮。
  const MARGINS margins = {0, 0, 0, 0};
  ::DwmExtendFrameIntoClientArea(hwnd, &margins);

  if (HMODULE user32 = ::GetModuleHandleW(L"user32.dll")) {
    auto set_wca = reinterpret_cast<SetWindowCompositionAttributeFn>(
        ::GetProcAddress(user32, "SetWindowCompositionAttribute"));
    if (set_wca) {
      // 先重置再施加 AccentFlags=2，使 DWM 严格按 0x00000000 全透明合成，
      // 防止 AccentFlags=0 时回退成系统主题强调色（蓝色）。
      AccentPolicy reset = {ACCENT_DISABLED, 2, 0x00000000, 0};
      WindowCompositionAttribData reset_data = {
          kWcaAccentPolicy,
          &reset,
          sizeof(reset),
      };
      set_wca(hwnd, &reset_data);

      AccentPolicy policy = {
          ACCENT_ENABLE_TRANSPARENTGRADIENT,
          2,
          0x00000000,
          0,
      };
      WindowCompositionAttribData data = {
          kWcaAccentPolicy,
          &policy,
          sizeof(policy),
      };
      set_wca(hwnd, &data);
    }
  }

  ::SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);
}

void FlutterWindow::SetGrabbingCursor(bool enabled) {
  if (!enabled && window_dragging_) {
    return;
  }
  grabbing_cursor_ = enabled;
  if (enabled) {
    ApplyGrabbingCursor();
    return;
  }
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  POINT pt = {0, 0};
  if (::GetCursorPos(&pt) &&
      ResizeHitTest(hwnd, MAKELPARAM(pt.x, pt.y)) == HTCLIENT) {
    if (!arrow_cursor_) {
      arrow_cursor_ = ::LoadCursor(nullptr, IDC_ARROW);
    }
    if (arrow_cursor_) {
      ::SetCursor(arrow_cursor_);
    }
  }
}

bool FlutterWindow::BeginWindowDrag() {
  HWND hwnd = GetHandle();
  if (!hwnd || ::IsZoomed(hwnd)) {
    return false;
  }
  if (!IsPrimaryMouseButtonDown()) {
    return false;
  }
  if (!::GetCursorPos(&drag_start_cursor_) ||
      !::GetWindowRect(hwnd, &drag_start_window_rect_)) {
    return false;
  }
  window_dragging_ = true;
  grabbing_cursor_ = true;
  ::SetCapture(hwnd);
  ApplyGrabbingCursor();
  return true;
}

void FlutterWindow::EndWindowDrag(bool release_capture) {
  if (!window_dragging_) {
    return;
  }
  window_dragging_ = false;
  grabbing_cursor_ = false;
  HWND hwnd = GetHandle();
  if (release_capture && hwnd && ::GetCapture() == hwnd) {
    ::ReleaseCapture();
  }
  if (!arrow_cursor_) {
    arrow_cursor_ = ::LoadCursor(nullptr, IDC_ARROW);
  }
  if (arrow_cursor_) {
    ::SetCursor(arrow_cursor_);
  }
  if (channel_) {
    channel_->InvokeMethod("windowDragEnded", nullptr);
  }
}

void FlutterWindow::ApplyGrabbingCursor() {
  if (!hand_cursor_) {
    hand_cursor_ = ::LoadCursor(nullptr, IDC_HAND);
  }
  if (hand_cursor_) {
    ::SetCursor(hand_cursor_);
  }
}

bool FlutterWindow::MoveCursorToWindowLocal(double local_x, double local_y,
                                            double max_drift_dip) {
  HWND hwnd = GetHandle();
  if (!hwnd || !::IsWindowVisible(hwnd) || ::IsIconic(hwnd)) {
    return false;
  }
  if (::GetForegroundWindow() != hwnd || window_dragging_ ||
      IsPrimaryMouseButtonDown()) {
    return false;
  }
  const UINT raw_dpi = ::GetDpiForWindow(hwnd);
  const double scale = (raw_dpi > 0 ? static_cast<double>(raw_dpi) : 96.0) /
                       96.0;
  if (has_last_click_cursor_ && max_drift_dip > 0.0) {
    POINT cur = {0, 0};
    if (!::GetCursorPos(&cur)) {
      return false;
    }
    const double max_drift_px = max_drift_dip * scale;
    const double dx = static_cast<double>(cur.x - last_click_cursor_.x);
    const double dy = static_cast<double>(cur.y - last_click_cursor_.y);
    if (dx * dx + dy * dy > max_drift_px * max_drift_px) {
      return false;
    }
  }
  RECT client = {0, 0, 0, 0};
  if (!::GetClientRect(hwnd, &client)) {
    return false;
  }
  const int cw = client.right - client.left;
  const int ch = client.bottom - client.top;
  if (cw <= 0 || ch <= 0) {
    return false;
  }
  const int edge = std::max(1, static_cast<int>(std::lround(6.0 * scale)));
  const int min_x = std::min(edge, cw / 2);
  const int max_x = std::max(min_x, cw - 1 - min_x);
  const int min_y = std::min(edge, ch / 2);
  const int max_y = std::max(min_y, ch - 1 - min_y);
  POINT pt = {
      std::clamp(static_cast<int>(std::lround(local_x * scale)), min_x, max_x),
      std::clamp(static_cast<int>(std::lround(local_y * scale)), min_y, max_y),
  };
  if (!::ClientToScreen(hwnd, &pt)) {
    return false;
  }
  if (!::SetCursorPos(pt.x, pt.y)) {
    return false;
  }
  last_click_cursor_ = pt;
  has_last_click_cursor_ = true;
  return true;
}

void FlutterWindow::UpdateStageInputRegion(bool enabled, bool capture_all,
                                           bool has_rect, double left_dip,
                                           double top_dip, double width_dip,
                                           double height_dip) {
  if (launch_plan_.role != lime_bootstrap::AppRole::kViewer) {
    return;
  }
  HWND hwnd = GetHandle();
  stage_mode_enabled_ = enabled;
  stage_capture_all_ = capture_all;
  has_stage_rect_ = has_rect;
  if (has_rect) {
    stage_left_dip_ = left_dip;
    stage_top_dip_ = top_dip;
    stage_width_dip_ = width_dip;
    stage_height_dip_ = height_dip;
  }
  if (!enabled) {
    if (hwnd && stage_timer_active_) {
      ::KillTimer(hwnd, kStageHitTestTimerId);
      stage_timer_active_ = false;
    }
    SetClickThrough(false);
    return;
  }
  if (hwnd && !stage_timer_active_) {
    if (::SetTimer(hwnd, kStageHitTestTimerId, kStageHitTestIntervalMs,
                   nullptr) != 0) {
      stage_timer_active_ = true;
    }
  }
  RefreshClickThrough();
}

void FlutterWindow::RefreshClickThrough() {
  HWND hwnd = GetHandle();
  if (!hwnd || launch_plan_.role != lime_bootstrap::AppRole::kViewer) {
    return;
  }
  if (!stage_mode_enabled_ || stage_capture_all_ || !has_stage_rect_ ||
      window_dragging_ || ::IsIconic(hwnd) || ::IsZoomed(hwnd) ||
      !::IsWindowVisible(hwnd)) {
    SetClickThrough(false);
    return;
  }
  if (::GetCapture() == hwnd ||
      (flutter_view_hwnd_ && ::GetCapture() == flutter_view_hwnd_)) {
    SetClickThrough(false);
    return;
  }
  POINT pt = {0, 0};
  if (!::GetCursorPos(&pt)) {
    return;
  }
  if (IsPointCoveredAbove(hwnd, pt)) {
    SetClickThrough(true);
    return;
  }
  POINT client_pt = pt;
  if (!::ScreenToClient(hwnd, &client_pt)) {
    return;
  }
  RECT client_rect = {0, 0, 0, 0};
  if (::GetClientRect(hwnd, &client_rect) &&
      !::PtInRect(&client_rect, client_pt)) {
    SetClickThrough(true);
    return;
  }
  const UINT raw_dpi = ::GetDpiForWindow(hwnd);
  const double scale =
      (raw_dpi > 0 ? static_cast<double>(raw_dpi) : 96.0) / 96.0;
  constexpr int kPadPx = 2;
  const int left =
      static_cast<int>(std::floor(stage_left_dip_ * scale)) - kPadPx;
  const int top = static_cast<int>(std::floor(stage_top_dip_ * scale)) - kPadPx;
  const int right =
      static_cast<int>(std::ceil((stage_left_dip_ + stage_width_dip_) * scale)) +
      kPadPx;
  const int bottom =
      static_cast<int>(std::ceil((stage_top_dip_ + stage_height_dip_) * scale)) +
      kPadPx;
  const bool inside = client_pt.x >= left && client_pt.x < right &&
                      client_pt.y >= top && client_pt.y < bottom;
  SetClickThrough(!inside);
}

void FlutterWindow::SetClickThrough(bool enabled) {
  if (click_through_ == enabled) {
    return;
  }
  HWND hwnd = GetHandle();
  if (!hwnd) {
    click_through_ = false;
    return;
  }
  LONG_PTR ex = ::GetWindowLongPtr(hwnd, GWL_EXSTYLE);
  if (enabled) {
    ex |= (WS_EX_TRANSPARENT | WS_EX_LAYERED);
  } else {
    ex &= ~(WS_EX_TRANSPARENT | WS_EX_LAYERED);
  }
  ::SetWindowLongPtr(hwnd, GWL_EXSTYLE, ex);
  click_through_ = enabled;
}

// static
LRESULT CALLBACK FlutterWindow::ResizeChildProc(HWND hwnd, UINT message,
                                                WPARAM wparam, LPARAM lparam,
                                                UINT_PTR id,
                                                DWORD_PTR reference) {
  auto* self = reinterpret_cast<FlutterWindow*>(reference);
  if (message == WM_NCHITTEST && self && !self->stage_mode_enabled_ &&
      self->GetHandle() && ResizeHitTest(self->GetHandle(), lparam) != HTCLIENT) {
    // Let the parent handle the native sizing loop, not Flutter gestures.
    return HTTRANSPARENT;
  }
  if (message == WM_MOUSEMOVE && self && self->stage_mode_enabled_ &&
      !self->click_through_) {
    self->RefreshClickThrough();
  }
  if (message == WM_SETCURSOR && self && self->IsGrabbingCursorActive()) {
    self->ApplyGrabbingCursor();
    return TRUE;
  }
  if (self && !self->window_dragging_ && IsPrimaryMouseUpMessage(message)) {
    if (::GetCursorPos(&self->last_click_cursor_)) {
      self->has_last_click_cursor_ = true;
    }
  }
  if (message == WM_NCDESTROY) {
    ::RemoveWindowSubclass(hwnd, FlutterWindow::ResizeChildProc, id);
  }
  return ::DefSubclassProc(hwnd, message, wparam, lparam);
}
