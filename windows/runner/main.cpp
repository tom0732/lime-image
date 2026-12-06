#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "startup_bootstrap.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  // 最早期冷启动接管：在启动 Flutter Engine 之前完成单实例秒转发与配置读取。
  lime_bootstrap::WindowLaunchPlan launch_plan =
      lime_bootstrap::PrepareLaunchPlan(command_line_arguments);
  if (lime_bootstrap::TryForwardToExistingInstance(&launch_plan,
                                                   command_line_arguments)) {
    return EXIT_SUCCESS;
  }

  // 与 Flutter 引擎初始化并行，在后台线程提前把首图读入 Windows Page Cache。
  lime_bootstrap::PrewarmFirstImageAsync(command_line_arguments,
                                         launch_plan.role);

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, launch_plan);
  const bool transparent_viewer =
      launch_plan.role == lime_bootstrap::AppRole::kViewer;
  const bool created =
      launch_plan.initial_bounds_applied
          ? window.CreatePhysical(L"lime image", launch_plan.x, launch_plan.y,
                                  launch_plan.width, launch_plan.height,
                                  launch_plan.background_color,
                                  transparent_viewer)
          : window.Create(L"lime image", Win32Window::Point(10, 10),
                          Win32Window::Size(1280, 720), transparent_viewer);
  if (!created) {
    lime_bootstrap::ReleaseLaunchPlan(&launch_plan);
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  lime_bootstrap::ReleaseLaunchPlan(&launch_plan);
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
