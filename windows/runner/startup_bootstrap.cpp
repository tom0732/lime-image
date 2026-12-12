#include "startup_bootstrap.h"

#include <flutter_windows.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <cwchar>

namespace lime_bootstrap {
namespace {

constexpr wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr wchar_t kViewerMutexName[] = L"Local\\LimeImage_Viewer_Instance_v1";
constexpr wchar_t kBatchMutexName[] = L"Local\\LimeImage_Batch_Instance_v1";

struct StartupSettings {
  bool instance_reuse = true;
  bool placement_remember = false;
  double default_width = 1280.0;
  double default_height = 820.0;
  bool has_saved_x = false;
  bool has_saved_y = false;
  bool has_saved_w = false;
  bool has_saved_h = false;
  double saved_x = 0.0;
  double saved_y = 0.0;
  double saved_w = 0.0;
  double saved_h = 0.0;
  std::string theme = "dark";
};

bool IsSystemLightTheme() {
  DWORD light_mode = 0;
  DWORD size = sizeof(light_mode);
  const LSTATUS status = ::RegGetValueW(
      HKEY_CURRENT_USER,
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
      L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &light_mode, &size);
  return status == ERROR_SUCCESS && light_mode != 0;
}

std::wstring GetSettingsFilePath() {
  wchar_t module_path[MAX_PATH] = {};
  const DWORD len = ::GetModuleFileNameW(nullptr, module_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) {
    return std::wstring();
  }
  std::wstring full(module_path, len);
  const size_t slash = full.find_last_of(L"\\/");
  if (slash == std::wstring::npos) {
    return std::wstring();
  }
  return full.substr(0, slash + 1) + L"settings.json";
}

std::string ReadSmallFileUtf8(const std::wstring& path) {
  if (path.empty()) return std::string();
  HANDLE file = ::CreateFileW(
      path.c_str(), GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return std::string();
  }
  LARGE_INTEGER file_size{};
  std::string content;
  if (::GetFileSizeEx(file, &file_size) && file_size.QuadPart > 0 &&
      file_size.QuadPart <= 512 * 1024) {
    content.resize(static_cast<size_t>(file_size.QuadPart));
    DWORD read = 0;
    if (!::ReadFile(file, content.data(), static_cast<DWORD>(content.size()),
                    &read, nullptr)) {
      content.clear();
    } else {
      content.resize(read);
    }
  }
  ::CloseHandle(file);
  return content;
}

void SkipWs(const std::string& s, size_t* pos) {
  while (*pos < s.size()) {
    const char c = s[*pos];
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
      ++(*pos);
    } else {
      break;
    }
  }
}

bool ParseJsonString(const std::string& s, size_t* pos, std::string* out) {
  if (*pos >= s.size() || s[*pos] != '"') return false;
  ++(*pos);
  std::string result;
  while (*pos < s.size()) {
    const char c = s[(*pos)++];
    if (c == '"') {
      if (out) *out = std::move(result);
      return true;
    }
    if (c == '\\') {
      if (*pos >= s.size()) return false;
      const char esc = s[(*pos)++];
      switch (esc) {
        case '"':
        case '\\':
        case '/':
          result.push_back(esc);
          break;
        case 'b':
          result.push_back('\b');
          break;
        case 'f':
          result.push_back('\f');
          break;
        case 'n':
          result.push_back('\n');
          break;
        case 'r':
          result.push_back('\r');
          break;
        case 't':
          result.push_back('\t');
          break;
        case 'u':
          if (*pos + 4 <= s.size()) {
            *pos += 4;
          }
          break;
        default:
          result.push_back(esc);
          break;
      }
    } else {
      result.push_back(c);
    }
  }
  return false;
}

// 区域设置无关的轻量 JSON 数字解析器（不使用异常、不受 locale 影响）。
bool ParseJsonNumber(const std::string& s, size_t* pos, double* out) {
  const size_t start = *pos;
  bool neg = false;
  if (*pos < s.size() && s[*pos] == '-') {
    neg = true;
    ++(*pos);
  }
  double val = 0.0;
  bool has_digits = false;
  while (*pos < s.size() && s[*pos] >= '0' && s[*pos] <= '9') {
    val = val * 10.0 + static_cast<double>(s[*pos] - '0');
    has_digits = true;
    ++(*pos);
  }
  if (*pos < s.size() && s[*pos] == '.') {
    ++(*pos);
    double frac = 0.1;
    while (*pos < s.size() && s[*pos] >= '0' && s[*pos] <= '9') {
      val += static_cast<double>(s[*pos] - '0') * frac;
      frac *= 0.1;
      has_digits = true;
      ++(*pos);
    }
  }
  if (!has_digits) {
    *pos = start;
    return false;
  }
  if (*pos < s.size() && (s[*pos] == 'e' || s[*pos] == 'E')) {
    ++(*pos);
    bool exp_neg = false;
    if (*pos < s.size() && (s[*pos] == '+' || s[*pos] == '-')) {
      exp_neg = (s[*pos] == '-');
      ++(*pos);
    }
    int exp = 0;
    while (*pos < s.size() && s[*pos] >= '0' && s[*pos] <= '9') {
      if (exp < 300) exp = exp * 10 + (s[*pos] - '0');
      ++(*pos);
    }
    val *= std::pow(10.0, exp_neg ? -exp : exp);
  }
  *out = neg ? -val : val;
  return std::isfinite(*out);
}

void SkipJsonValue(const std::string& s, size_t* pos) {
  SkipWs(s, pos);
  if (*pos >= s.size()) return;
  const char c = s[*pos];
  if (c == '"') {
    ParseJsonString(s, pos, nullptr);
    return;
  }
  if (c == '{' || c == '[') {
    int depth = 0;
    while (*pos < s.size()) {
      const char ch = s[*pos];
      if (ch == '"') {
        ParseJsonString(s, pos, nullptr);
        continue;
      }
      if (ch == '{' || ch == '[') {
        ++depth;
      } else if (ch == '}' || ch == ']') {
        --depth;
        ++(*pos);
        if (depth <= 0) return;
        continue;
      }
      ++(*pos);
    }
    return;
  }
  while (*pos < s.size()) {
    const char ch = s[*pos];
    if (ch == ',' || ch == '}' || ch == ']' || ch == ' ' || ch == '\t' ||
        ch == '\r' || ch == '\n') {
      break;
    }
    ++(*pos);
  }
}

StartupSettings LoadStartupSettings() {
  StartupSettings cfg;
  const std::string json = ReadSmallFileUtf8(GetSettingsFilePath());
  if (json.empty()) return cfg;

  size_t pos = 0;
  // 跳过可选 UTF-8 BOM
  if (json.size() >= 3 && static_cast<unsigned char>(json[0]) == 0xEF &&
      static_cast<unsigned char>(json[1]) == 0xBB &&
      static_cast<unsigned char>(json[2]) == 0xBF) {
    pos = 3;
  }
  SkipWs(json, &pos);
  if (pos >= json.size() || json[pos] != '{') return cfg;
  ++pos;

  while (pos < json.size()) {
    SkipWs(json, &pos);
    if (pos >= json.size() || json[pos] == '}') break;
    if (json[pos] == ',') {
      ++pos;
      continue;
    }
    std::string key;
    if (!ParseJsonString(json, &pos, &key)) break;
    SkipWs(json, &pos);
    if (pos >= json.size() || json[pos] != ':') break;
    ++pos;
    SkipWs(json, &pos);

    if (key == "instanceMode") {
      std::string v;
      if (ParseJsonString(json, &pos, &v)) {
        cfg.instance_reuse = (v == "reuse");
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "startupPlacement") {
      std::string v;
      if (ParseJsonString(json, &pos, &v)) {
        cfg.placement_remember = (v == "remember");
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "theme") {
      std::string v;
      if (ParseJsonString(json, &pos, &v)) {
        cfg.theme = v;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "defaultWidth") {
      double n = 0.0;
      if (ParseJsonNumber(json, &pos, &n) && n >= 420.0) {
        cfg.default_width = n;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "defaultHeight") {
      double n = 0.0;
      if (ParseJsonNumber(json, &pos, &n) && n >= 320.0) {
        cfg.default_height = n;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "savedX") {
      double n = 0.0;
      if (ParseJsonNumber(json, &pos, &n)) {
        cfg.saved_x = n;
        cfg.has_saved_x = true;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "savedY") {
      double n = 0.0;
      if (ParseJsonNumber(json, &pos, &n)) {
        cfg.saved_y = n;
        cfg.has_saved_y = true;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "savedWidth") {
      double n = 0.0;
      if (ParseJsonNumber(json, &pos, &n) && n >= 420.0) {
        cfg.saved_w = n;
        cfg.has_saved_w = true;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else if (key == "savedHeight") {
      double n = 0.0;
      if (ParseJsonNumber(json, &pos, &n) && n >= 320.0) {
        cfg.saved_h = n;
        cfg.has_saved_h = true;
      } else {
        SkipJsonValue(json, &pos);
      }
    } else {
      SkipJsonValue(json, &pos);
    }
  }
  return cfg;
}

bool HasLaunchTarget(const std::vector<std::string>& args) {
  for (const auto& a : args) {
    if (!a.empty() && a[0] != '-') {
      return true;
    }
  }
  return false;
}

void WorkAreaForMonitor(HMONITOR monitor,
                        int* out_x,
                        int* out_y,
                        int* out_w,
                        int* out_h) {
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  RECT work{0, 0, 1920, 1080};
  if (monitor && ::GetMonitorInfoW(monitor, &mi)) {
    work = mi.rcWork;
  }
  *out_x = static_cast<int>(work.left);
  *out_y = static_cast<int>(work.top);
  *out_w = std::max(420, static_cast<int>(work.right - work.left));
  *out_h = std::max(320, static_cast<int>(work.bottom - work.top));
}

void CenterOnCursorMonitor(double logical_w,
                           double logical_h,
                           int* out_x,
                           int* out_y,
                           int* out_w,
                           int* out_h) {
  POINT cursor{};
  if (!::GetCursorPos(&cursor)) {
    cursor = {0, 0};
  }
  HMONITOR monitor = ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  RECT work{0, 0, 1920, 1080};
  if (monitor && ::GetMonitorInfoW(monitor, &mi)) {
    work = mi.rcWork;
  }
  const UINT dpi = monitor ? ::FlutterDesktopGetDpiForMonitor(monitor) : 96;
  const double scale = static_cast<double>(dpi > 0 ? dpi : 96) / 96.0;
  const int work_w = std::max(420, static_cast<int>(work.right - work.left));
  const int work_h = std::max(320, static_cast<int>(work.bottom - work.top));

  const int phys_w = std::min(
      work_w, std::max(420, static_cast<int>(std::lround(logical_w * scale))));
  const int phys_h = std::min(
      work_h, std::max(320, static_cast<int>(std::lround(logical_h * scale))));
  *out_w = phys_w;
  *out_h = phys_h;
  *out_x = static_cast<int>(work.left) + (work_w - phys_w) / 2;
  *out_y = static_cast<int>(work.top) + (work_h - phys_h) / 2;
}

struct EnumRoleContext {
  AppRole role;
  HWND found;
};

BOOL CALLBACK FindWindowByRoleProc(HWND hwnd, LPARAM param) {
  auto* ctx = reinterpret_cast<EnumRoleContext*>(param);
  wchar_t cls[64] = {};
  if (::GetClassNameW(hwnd, cls, 64) == 0) return TRUE;
  if (std::wcscmp(cls, kWindowClassName) != 0) return TRUE;
  const HANDLE prop = ::GetPropW(hwnd, kRolePropName);
  if (reinterpret_cast<uintptr_t>(prop) == static_cast<uintptr_t>(ctx->role)) {
    ctx->found = hwnd;
    return FALSE;
  }
  return TRUE;
}

HWND FindExistingRoleWindow(AppRole role) {
  EnumRoleContext ctx{role, nullptr};
  ::EnumWindows(FindWindowByRoleProc, reinterpret_cast<LPARAM>(&ctx));
  return ctx.found;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  const int need = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (need <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(need), L'\0');
  ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out.data(), need);
  return out;
}

DWORD WINAPI PrewarmFileThread(LPVOID param) {
  auto* wide_path = static_cast<std::wstring*>(param);
  if (wide_path && !wide_path->empty()) {
    HANDLE file = ::CreateFileW(
        wide_path->c_str(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
    if (file != INVALID_HANDLE_VALUE) {
      constexpr DWORD kChunkSize = 256 * 1024;
      constexpr DWORD kMaxBytes = 8 * 1024 * 1024;
      std::vector<char> buf(kChunkSize);
      DWORD total = 0;
      DWORD read = 0;
      while (total < kMaxBytes &&
             ::ReadFile(file, buf.data(), kChunkSize, &read, nullptr) &&
             read > 0) {
        total += read;
      }
      ::CloseHandle(file);
    }
  }
  delete wide_path;
  return 0;
}

}  // namespace

WindowLaunchPlan PrepareLaunchPlan(const std::vector<std::string>& args) {
  WindowLaunchPlan plan;
  const bool is_batch = !args.empty() && args.front() == "--batch";
  plan.role = is_batch ? AppRole::kBatch : AppRole::kViewer;

  const StartupSettings cfg = LoadStartupSettings();
  plan.instance_reuse = is_batch ? true : cfg.instance_reuse;

  const bool use_light =
      (cfg.theme == "light") || (cfg.theme == "system" && IsSystemLightTheme());
  plan.background_color = is_batch
                              ? (use_light ? RGB(0xF7, 0xF7, 0xF8)
                                           : RGB(0x18, 0x18, 0x1B))
                              : RGB(0x00, 0x00, 0x00);

  if (is_batch) {
    CenterOnCursorMonitor(
        1440.0, 900.0, &plan.x, &plan.y, &plan.width, &plan.height);
    plan.initial_bounds_applied = true;
    return plan;
  }

  // 双击图片 / 带目标路径启动看图器时，直接以目标显示器工作区建窗作为常驻透明舞台，
  // 避免打开首图、缩放、翻页时触发任何 OS 窗口尺寸重建闪烁。
  if (HasLaunchTarget(args)) {
    HMONITOR target_monitor = nullptr;
    if (cfg.placement_remember && cfg.has_saved_x && cfg.has_saved_y &&
        cfg.has_saved_w && cfg.has_saved_h) {
      const POINT approx{
          static_cast<LONG>(std::lround(cfg.saved_x + cfg.saved_w / 2.0)),
          static_cast<LONG>(std::lround(cfg.saved_y + cfg.saved_h / 2.0)),
      };
      HMONITOR approx_mon =
          ::MonitorFromPoint(approx, MONITOR_DEFAULTTONEAREST);
      const UINT dpi =
          approx_mon ? ::FlutterDesktopGetDpiForMonitor(approx_mon) : 96;
      const double scale = static_cast<double>(dpi > 0 ? dpi : 96) / 96.0;
      const int px = static_cast<int>(std::lround(cfg.saved_x * scale));
      const int py = static_cast<int>(std::lround(cfg.saved_y * scale));
      const int pw =
          std::max(420, static_cast<int>(std::lround(cfg.saved_w * scale)));
      const int ph =
          std::max(320, static_cast<int>(std::lround(cfg.saved_h * scale)));
      const POINT center{px + pw / 2, py + ph / 2};
      target_monitor = ::MonitorFromPoint(center, MONITOR_DEFAULTTONULL);
    }
    if (!target_monitor) {
      POINT cursor{};
      if (!::GetCursorPos(&cursor)) {
        cursor = {0, 0};
      }
      target_monitor = ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
    }
    WorkAreaForMonitor(target_monitor, &plan.x, &plan.y, &plan.width,
                       &plan.height);
    plan.initial_bounds_applied = true;
    plan.initial_stage_window = true;
    return plan;
  }

  if (cfg.placement_remember && cfg.has_saved_x && cfg.has_saved_y &&
      cfg.has_saved_w && cfg.has_saved_h) {
    // 先用主屏或近似位置所在显示器 DPI 将逻辑坐标换算为物理坐标，再核验可见性。
    const POINT approx{
        static_cast<LONG>(std::lround(cfg.saved_x + cfg.saved_w / 2.0)),
        static_cast<LONG>(std::lround(cfg.saved_y + cfg.saved_h / 2.0)),
    };
    HMONITOR mon = ::MonitorFromPoint(approx, MONITOR_DEFAULTTONEAREST);
    const UINT dpi = mon ? ::FlutterDesktopGetDpiForMonitor(mon) : 96;
    const double scale = static_cast<double>(dpi > 0 ? dpi : 96) / 96.0;
    const int px = static_cast<int>(std::lround(cfg.saved_x * scale));
    const int py = static_cast<int>(std::lround(cfg.saved_y * scale));
    const int pw = std::max(420, static_cast<int>(std::lround(cfg.saved_w * scale)));
    const int ph = std::max(320, static_cast<int>(std::lround(cfg.saved_h * scale)));
    const POINT center{px + pw / 2, py + ph / 2};
    if (::MonitorFromPoint(center, MONITOR_DEFAULTTONULL) != nullptr) {
      plan.x = px;
      plan.y = py;
      plan.width = pw;
      plan.height = ph;
      plan.initial_bounds_applied = true;
      return plan;
    }
  }

  CenterOnCursorMonitor(cfg.default_width, cfg.default_height, &plan.x,
                        &plan.y, &plan.width, &plan.height);
  plan.initial_bounds_applied = true;
  return plan;
}

bool TryForwardToExistingInstance(WindowLaunchPlan* plan,
                                  const std::vector<std::string>& args) {
  if (!plan || !plan->instance_reuse) {
    return false;
  }
  const wchar_t* mutex_name =
      plan->role == AppRole::kBatch ? kBatchMutexName : kViewerMutexName;
  HANDLE mutex = ::CreateMutexW(nullptr, FALSE, mutex_name);
  if (!mutex) {
    return false;
  }
  const DWORD err = ::GetLastError();
  if (err != ERROR_ALREADY_EXISTS) {
    plan->single_instance_mutex = mutex;
    plan->native_single_instance = true;
    return false;
  }

  // 已存在同角色实例：等待其顶层窗口打上属性后用 WM_COPYDATA 秒级转发。
  HWND target = nullptr;
  const int max_attempts = plan->role == AppRole::kBatch ? 35 : 20;
  for (int i = 0; i < max_attempts; ++i) {
    target = FindExistingRoleWindow(plan->role);
    if (target) break;
    ::Sleep(30);
  }
  if (!target) {
    // 找不到存活窗口（可能刚退出），继续作为主实例启动。
    plan->single_instance_mutex = mutex;
    plan->native_single_instance = true;
    return false;
  }

  std::string payload;
  const size_t start_idx =
      (plan->role == AppRole::kBatch && !args.empty() && args.front() == "--batch")
          ? 1
          : 0;
  for (size_t i = start_idx; i < args.size(); ++i) {
    payload.append(args[i]);
    payload.push_back('\0');
  }

  DWORD target_pid = 0;
  ::GetWindowThreadProcessId(target, &target_pid);
  if (target_pid != 0) {
    ::AllowSetForegroundWindow(target_pid);
  }

  COPYDATASTRUCT cds{};
  cds.dwData = kCopyDataOpenFiles;
  cds.cbData = static_cast<DWORD>(payload.size());
  cds.lpData = payload.empty() ? nullptr : payload.data();

  DWORD_PTR res = 0;
  const LRESULT sent = ::SendMessageTimeoutW(
      target, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds),
      SMTO_ABORTIFHUNG | SMTO_BLOCK, 2000, &res);
  ::CloseHandle(mutex);
  if (sent != 0) {
    return true;
  }
  return false;
}

void MarkWindowRole(HWND hwnd, AppRole role) {
  if (!hwnd) return;
  ::SetPropW(hwnd, kRolePropName,
             reinterpret_cast<HANDLE>(static_cast<uintptr_t>(role)));
}

void PrewarmFirstImageAsync(const std::vector<std::string>& args,
                            AppRole role) {
  if (role != AppRole::kViewer) return;
  for (const auto& a : args) {
    if (a.empty() || a[0] == '-') continue;
    auto* wide = new std::wstring(Utf8ToWide(a));
    if (wide->empty()) {
      delete wide;
      return;
    }
    HANDLE thread =
        ::CreateThread(nullptr, 0, PrewarmFileThread, wide, 0, nullptr);
    if (thread) {
      ::CloseHandle(thread);
    } else {
      delete wide;
    }
    return;
  }
}

std::vector<std::string> DecodeCopyDataArgs(const COPYDATASTRUCT* cds) {
  std::vector<std::string> out;
  if (!cds || cds->dwData != kCopyDataOpenFiles || !cds->lpData ||
      cds->cbData == 0) {
    return out;
  }
  const auto* data = static_cast<const char*>(cds->lpData);
  const size_t len = static_cast<size_t>(cds->cbData);
  size_t start = 0;
  for (size_t i = 0; i < len; ++i) {
    if (data[i] == '\0') {
      if (i > start) {
        out.emplace_back(data + start, i - start);
      }
      start = i + 1;
    }
  }
  if (start < len) {
    out.emplace_back(data + start, len - start);
  }
  return out;
}

void ReleaseLaunchPlan(WindowLaunchPlan* plan) {
  if (!plan) return;
  if (plan->single_instance_mutex) {
    ::CloseHandle(plan->single_instance_mutex);
    plan->single_instance_mutex = nullptr;
  }
}

}  // namespace lime_bootstrap
