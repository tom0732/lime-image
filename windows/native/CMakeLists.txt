cmake_minimum_required(VERSION 3.14)
if(POLICY CMP0091)
  cmake_policy(SET CMP0091 NEW)
endif()
project(lime_native LANGUAGES CXX)

add_library(lime_native SHARED
  "shell_ops.cpp"
  "dir_scan.cpp"
  "shell_thumb.cpp"
  "native_decode.cpp"
  "pixel_ops.cpp"
  "third_party_impl.cpp"
  "lime_native.def"
)

target_compile_features(lime_native PRIVATE cxx_std_17)

# 静态链接 CRT，确保绿色便携版在无 VC++ Redistributable 的机器上可直接运行
set_property(TARGET lime_native PROPERTY
  MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>"
)

target_compile_definitions(lime_native PRIVATE
  "UNICODE"
  "_UNICODE"
  "NOMINMAX"
  "WIN32_LEAN_AND_MEAN"
  "_WIN32_WINNT=0x0A00"
  "NTDDI_VERSION=0x0A000000"
)

# 自有源码保持严格 /W4 /WX；仓库内置单头文件解码器单独降级警告级别
set_source_files_properties(
  "shell_ops.cpp"
  "dir_scan.cpp"
  "shell_thumb.cpp"
  "native_decode.cpp"
  "pixel_ops.cpp"
  PROPERTIES COMPILE_OPTIONS "/W4;/WX;/utf-8;/EHsc"
)
set_source_files_properties(
  "third_party_impl.cpp"
  PROPERTIES COMPILE_OPTIONS "/W0;/utf-8;/EHsc"
)
target_include_directories(lime_native PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

target_link_libraries(lime_native PRIVATE
  "gdi32.lib"
  "ole32.lib"
  "shell32.lib"
  "shlwapi.lib"
  "user32.lib"
  "windowscodecs.lib"
)
