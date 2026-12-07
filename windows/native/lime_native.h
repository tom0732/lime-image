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

// 将单个已存在文件以 CF_HDROP (+ DROPEFFECT_COPY) 写入 Windows 剪贴板，
// 用于复制 GIF 等动图到微信/QQ/资源管理器时保留完整动态文件而非首帧静态位图。
int32_t lime_copy_file_drop_to_clipboard(const wchar_t* path);

// 读取 Windows 剪贴板中 CF_HDROP 的首个文件路径（UTF-8），由调用方 lime_free 释放。
// 返回 1 表示命中，0 表示剪贴板中无有效文件路径。
int32_t lime_get_clipboard_file_path(uint8_t** out_utf8, uint32_t* out_len);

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

// 专业格式原生解码（TGA / OpenEXR / Radiance HDR / PSD 合成图 / PNM / QOI）。
// format_hint: 0=自动嗅探, 1=TGA, 2=EXR, 3=HDR, 4=PSD, 5=PNM, 6=QOI。
// target_width: >0 且小于原图宽时按比例降采样，<=0 输出原尺寸。
// 输出 32bpp 预乘 BGRA，*out_bgra 由调用方通过 lime_free() 释放。
// 返回：1 = 成功，0 = 不支持或解码失败，-1 = 参数错误。
int32_t lime_decode_image_file(
    const wchar_t* path,
    int32_t format_hint,
    int32_t target_width,
    uint8_t** out_bgra,
    int32_t* out_w,
    int32_t* out_h,
    int32_t* out_nat_w,
    int32_t* out_nat_h);

// 使用 Windows WIC 宽容解码并按 GIF 规范合成多帧动画（支持 disposal / 偏移 / 延迟 / 单帧容错）。
// max_frames <= 0 时按 1 处理；target_width > 0 且小于画布宽时按比例降采样。
// 输出紧凑缓冲（由调用方 lime_free 释放）：
//   [int32_t delay_ms[out_frame_count]][uint8_t pbgra[out_frame_count * out_w * out_h * 4]]
// 返回：1 = 成功（至少合成 1 帧），0 = 失败或不支持，-1 = 参数错误。
int32_t lime_decode_gif_file(
    const wchar_t* path,
    int32_t target_width,
    int32_t max_frames,
    uint8_t** out_buf,
    uint32_t* out_len,
    int32_t* out_w,
    int32_t* out_h,
    int32_t* out_nat_w,
    int32_t* out_nat_h,
    int32_t* out_frame_count);

// 按 EXIF 方向码 (1..8) 重排 32bpp 像素（code>=5 时输出尺寸宽高互换）。
int32_t lime_pix_orient(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t code,
    uint8_t* dst);

// 原地交换 32bpp RGBA <-> BGRA 通道。
int32_t lime_pix_rgba_to_bgra(
    uint8_t* data,
    uint32_t pixel_count);

// 将 32bpp 预乘 BGRA 像素铺到不透明背景色 (0xAARRGGBB) 上。
int32_t lime_pix_flatten(
    const uint8_t* src,
    uint32_t pixel_count,
    uint32_t argb,
    uint8_t* dst);

// 将 32bpp 预乘 BGRA 像素转换为直通 Alpha（与 Dart 版整数舍入逐位一致）。
int32_t lime_pix_unpremultiply(
    const uint8_t* src,
    uint32_t pixel_count,
    uint8_t* dst);

// 检测四周与左上角颜色容差范围内的纯色边，向 out_rect[4] 写入 x, y, w, h。
int32_t lime_pix_trim_bounds(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t tolerance,
    int32_t padding,
    int32_t* out_rect);

#ifdef __cplusplus
}
#endif
