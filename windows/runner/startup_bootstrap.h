#ifndef RUNNER_STARTUP_BOOTSTRAP_H_
#define RUNNER_STARTUP_BOOTSTRAP_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

namespace lime_bootstrap {

enum class AppRole : uintptr_t {
  kViewer = 1,
  kBatch = 2,
};

constexpr wchar_t kRolePropName[] = L"LimeImage_Role_v1";
constexpr ULONG_PTR kCopyDataOpenFiles = 0x4C494D45;  // 'LIME'

struct WindowLaunchPlan {
  AppRole role = AppRole::kViewer;
  bool instance_reuse = true;
  int x = 0;
  int y = 0;
  int width = 1280;
  int height = 820;
  COLORREF background_color = RGB(0x18, 0x18, 0x1B);
  bool initial_bounds_applied = false;
  bool initial_stage_window = false;
  bool native_single_instance = false;
  HANDLE single_instance_mutex = nullptr;
};

// 解析 exe 同目录 settings.json 与命令行，计算物理建窗位置和单实例模式。
WindowLaunchPlan PrepareLaunchPlan(const std::vector<std::string>& args);

// 若当前模式需复用单实例且已有同角色实例，则通过 WM_COPYDATA 转发参数并返回 true
// （调用方应立即退出进程，不启动第二个 Flutter Engine）。
bool TryForwardToExistingInstance(WindowLaunchPlan* plan,
                                  const std::vector<std::string>& args);

// 为当前窗口打上角色属性，供后续实例的 EnumWindows 精确识别。
void MarkWindowRole(HWND hwnd, AppRole role);

// 在独立后台线程预读首个图片文件进 OS Page Cache，与 Flutter 引擎初始化并行。
void PrewarmFirstImageAsync(const std::vector<std::string>& args, AppRole role);

// 解析 WM_COPYDATA 负载（'\0' 分隔的 UTF-8 参数列表）。
std::vector<std::string> DecodeCopyDataArgs(const COPYDATASTRUCT* cds);

// 进程退出前释放单实例互斥体。
void ReleaseLaunchPlan(WindowLaunchPlan* plan);

}  // namespace lime_bootstrap

#endif  // RUNNER_STARTUP_BOOTSTRAP_H_
