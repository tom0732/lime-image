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

// 使用 FindFirstFileExW(LARGE_FETCH) 扫描目录，打包返回文件列表（含 size 与 modified_ms）。
// ext_filter 为分号分隔的小写扩展名集合（如 L".png;.jpg"），传 nullptr 或空串表示不过滤。
// 二进制格式（小端）：
//   uint32_t count
//   repeat count:
//     uint64_t file_size
//     int64_t  modified_ms (Unix epoch ms)
//     uint32_t path_utf8_len
//     uint8_t  path_utf8[path_utf8_len]
// 成功返回 1（空目录时 *out_buf = nullptr, *out_len = 0），失败返回 0。
int32_t lime_scan_directory(
    const wchar_t* dir,
    int32_t recursive,
    int32_t include_hidden,
    const wchar_t* ext_filter,
    uint8_t** out_buf,
    uint32_t* out_len);

// 直接包装 Win32 StrCmpLogicalW，与资源管理器自然排序完全一致。
int32_t lime_natural_compare(const wchar_t* a, const wchar_t* b);

// 对紧凑 UTF-8 列表 [uint32_t len][utf8 bytes] * count 做自然排序，输出排序后的原索引到 out_indices。
// ascending != 0 为升序，0 为降序。成功返回 1，失败返回 0。
int32_t lime_sort_natural_indices(
    const uint8_t* utf8_buf,
    uint32_t buf_len,
    int32_t count,
    int32_t ascending,
    int32_t* out_indices);

// 通过 IShellItemImageFactory 获取 Windows 系统缩略图（32bpp top-down premultiplied BGRA）。
// cache_only != 0 时附加 SIIGBF_INCACHEONLY（仅查缓存 <1ms，未命中立即返回 0）。
// 返回：1 = 命中，0 = 未命中/不可用，-1 = 参数或严重错误。
int32_t lime_get_shell_thumbnail(
    const wchar_t* path,
    int32_t max_size,
    int32_t cache_only,
    uint8_t** out_bgra,
    int32_t* out_w,
    int32_t* out_h);

// 多线程并发批量探测图片宽高：先读前 64KB 快速头解析，未命中再按需走 WIC GetSize（仅读元数据）。
// utf8_buf 格式：[uint32_t len][utf8 bytes] * count。
// out_sizes 至少包含 count * 2 个 int32_t（每项 width, height；失败写 0, 0）。
// max_threads <= 0 时自动选 min(4, max(1, cpu/2))。返回成功探测数（>=0），参数错返回 -1。
int32_t lime_probe_image_sizes_batch(
    const uint8_t* utf8_buf,
    uint32_t buf_len,
    int32_t count,
    int32_t max_threads,
    int32_t* out_sizes);

#ifdef __cplusplus
}
#endif
