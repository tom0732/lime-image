#pragma once

#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

// 返回 1 表示成功，0 表示失败。
int32_t lime_move_to_trash(const wchar_t* path);
int32_t lime_reveal_in_explorer(const wchar_t* path);
int32_t lime_open_with_system(const wchar_t* path);

// 将直通非预乘 RGBA 像素写入 Windows 剪贴板（CF_DIBV5 + CF_DIB）。
int32_t lime_copy_rgba_to_clipboard(
    const uint8_t* rgba, int32_t width, int32_t height);

// 直接使用 WIC 解码文件并将像素写入 Windows 剪贴板。
int32_t lime_copy_file_image_to_clipboard(const wchar_t* path);

// 释放由 lime_native.dll 分配并返回给 Dart 的缓冲区。
void lime_free(void* ptr);

#ifdef __cplusplus
}
#endif
