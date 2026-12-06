#include "lime_native.h"

#include <windows.h>
#include <objbase.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wincodec.h>

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <string>
#include <utility>
#include <vector>

namespace {

template <typename T>
class ComPtr {
 public:
  ComPtr() = default;
  ~ComPtr() { Reset(); }

  ComPtr(const ComPtr&) = delete;
  ComPtr& operator=(const ComPtr&) = delete;

  void Reset() {
    if (ptr_) {
      ptr_->Release();
      ptr_ = nullptr;
    }
  }

  T* Get() const { return ptr_; }
  T** Put() {
    Reset();
    return &ptr_;
  }
  T* operator->() const { return ptr_; }
  explicit operator bool() const { return ptr_ != nullptr; }

 private:
  T* ptr_ = nullptr;
};

struct StaThreadTask {
  int32_t (*fn)(void*);
  void* ctx;
  int32_t result;
};

DWORD WINAPI StaThreadEntry(LPVOID param) {
  auto* task = static_cast<StaThreadTask*>(param);
  const HRESULT hr = ::CoInitializeEx(
      nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
  if (SUCCEEDED(hr)) {
    task->result = task->fn(task->ctx);
    ::CoUninitialize();
  } else {
    task->result = -1;
  }
  return 0;
}

int32_t RunInSta(int32_t (*fn)(void*), void* ctx) {
  const HRESULT hr = ::CoInitializeEx(
      nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
  if (hr == RPC_E_CHANGED_MODE) {
    StaThreadTask task{fn, ctx, -1};
    HANDLE thread = ::CreateThread(nullptr, 0, StaThreadEntry, &task, 0, nullptr);
    if (!thread) {
      return -1;
    }
    ::WaitForSingleObject(thread, INFINITE);
    ::CloseHandle(thread);
    return task.result;
  }
  if (FAILED(hr)) {
    return -1;
  }
  const int32_t result = fn(ctx);
  ::CoUninitialize();
  return result;
}

struct ComInitGuard {
  bool should_uninit = false;
  bool ok = false;

  void EnsureMta() {
    if (ok) {
      return;
    }
    const HRESULT hr = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (SUCCEEDED(hr)) {
      should_uninit = true;
      ok = true;
    } else if (hr == RPC_E_CHANGED_MODE) {
      ok = true;
    }
  }

  ~ComInitGuard() {
    if (should_uninit) {
      ::CoUninitialize();
    }
  }
};

struct ShellThumbArgs {
  const wchar_t* path;
  int32_t max_size;
  int32_t cache_only;
  uint8_t** out_bgra;
  int32_t* out_w;
  int32_t* out_h;
};

int32_t GetShellThumbnailImpl(void* ctx) {
  auto* args = static_cast<ShellThumbArgs*>(ctx);

  ComPtr<IShellItemImageFactory> factory;
  HRESULT hr = ::SHCreateItemFromParsingName(
      args->path, nullptr, IID_PPV_ARGS(factory.Put()));
  if (FAILED(hr) || !factory) {
    return 0;
  }

  const int32_t size = std::clamp(args->max_size, 16, 1024);
  SIIGBF flags = SIIGBF_THUMBNAILONLY | SIIGBF_BIGGERSIZEOK;
  if (args->cache_only != 0) {
    flags = static_cast<SIIGBF>(flags | SIIGBF_INCACHEONLY);
  }

  SIZE req_size{size, size};
  HBITMAP hbmp = nullptr;
  hr = factory->GetImage(req_size, flags, &hbmp);
  if (FAILED(hr) || !hbmp) {
    return 0;
  }

  BITMAP bm{};
  if (::GetObjectW(hbmp, sizeof(bm), &bm) == 0 ||
      bm.bmWidth <= 0 || bm.bmHeight <= 0) {
    ::DeleteObject(hbmp);
    return 0;
  }

  const uint64_t pixel_bytes64 =
      static_cast<uint64_t>(bm.bmWidth) *
      static_cast<uint64_t>(bm.bmHeight) * 4u;
  if (pixel_bytes64 == 0 ||
      pixel_bytes64 > std::numeric_limits<size_t>::max()) {
    ::DeleteObject(hbmp);
    return -1;
  }
  const size_t pixel_bytes = static_cast<size_t>(pixel_bytes64);

  auto* pixels = static_cast<uint8_t*>(std::malloc(pixel_bytes));
  if (!pixels) {
    ::DeleteObject(hbmp);
    return -1;
  }

  BITMAPINFO bmi{};
  bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  bmi.bmiHeader.biWidth = bm.bmWidth;
  bmi.bmiHeader.biHeight = -bm.bmHeight;  // top-down
  bmi.bmiHeader.biPlanes = 1;
  bmi.bmiHeader.biBitCount = 32;
  bmi.bmiHeader.biCompression = BI_RGB;

  HDC hdc = ::GetDC(nullptr);
  const int scanlines = hdc
      ? ::GetDIBits(hdc, hbmp, 0, static_cast<UINT>(bm.bmHeight), pixels,
                    &bmi, DIB_RGB_COLORS)
      : 0;
  if (hdc) {
    ::ReleaseDC(nullptr, hdc);
  }
  ::DeleteObject(hbmp);

  if (scanlines <= 0) {
    std::free(pixels);
    return 0;
  }

  bool any_nonzero_alpha = false;
  bool needs_premultiply = false;
  for (size_t i = 0; i < pixel_bytes; i += 4) {
    const uint8_t a = pixels[i + 3];
    if (a != 0) {
      any_nonzero_alpha = true;
      if (pixels[i + 0] > a || pixels[i + 1] > a || pixels[i + 2] > a) {
        needs_premultiply = true;
        break;
      }
    }
  }

  if (!any_nonzero_alpha) {
    // 某些 Shell 解码器返回 BGRX（alpha 全 0），补 0xFF 避免 Skia 渲染全透明
    for (size_t i = 0; i < pixel_bytes; i += 4) {
      pixels[i + 3] = 0xFF;
    }
  } else if (needs_premultiply) {
    // 非预乘像素转换为 Skia ui.PixelFormat.bgra8888 要求的预乘格式
    for (size_t i = 0; i < pixel_bytes; i += 4) {
      const uint32_t a = pixels[i + 3];
      if (a == 0) {
        pixels[i + 0] = 0;
        pixels[i + 1] = 0;
        pixels[i + 2] = 0;
      } else if (a < 255) {
        pixels[i + 0] = static_cast<uint8_t>((pixels[i + 0] * a + 127u) / 255u);
        pixels[i + 1] = static_cast<uint8_t>((pixels[i + 1] * a + 127u) / 255u);
        pixels[i + 2] = static_cast<uint8_t>((pixels[i + 2] * a + 127u) / 255u);
      }
    }
  }

  *args->out_bgra = pixels;
  *args->out_w = static_cast<int32_t>(bm.bmWidth);
  *args->out_h = static_cast<int32_t>(bm.bmHeight);
  return 1;
}

uint16_t ReadU16BE(const uint8_t* p) {
  return static_cast<uint16_t>((static_cast<uint16_t>(p[0]) << 8) | p[1]);
}

uint16_t ReadU16LE(const uint8_t* p) {
  return static_cast<uint16_t>(p[0] | (static_cast<uint16_t>(p[1]) << 8));
}

uint32_t ReadU32BE(const uint8_t* p) {
  return (static_cast<uint32_t>(p[0]) << 24) |
         (static_cast<uint32_t>(p[1]) << 16) |
         (static_cast<uint32_t>(p[2]) << 8) |
         static_cast<uint32_t>(p[3]);
}

uint32_t ReadU32LE(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

bool ParseImageSizeHeader(
    const uint8_t* b, size_t len, int32_t& out_w, int32_t& out_h) {
  if (len < 16) {
    return false;
  }

  // PNG
  if (len >= 24 && b[0] == 0x89 && b[1] == 0x50 &&
      b[2] == 0x4E && b[3] == 0x47) {
    const uint32_t w = ReadU32BE(b + 16);
    const uint32_t h = ReadU32BE(b + 20);
    if (w > 0 && h > 0 &&
        w <= static_cast<uint32_t>(std::numeric_limits<int32_t>::max()) &&
        h <= static_cast<uint32_t>(std::numeric_limits<int32_t>::max())) {
      out_w = static_cast<int32_t>(w);
      out_h = static_cast<int32_t>(h);
      return true;
    }
    return false;
  }

  // GIF
  if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
    const int32_t w = ReadU16LE(b + 6);
    const int32_t h = ReadU16LE(b + 8);
    if (w > 0 && h > 0) {
      out_w = w;
      out_h = h;
      return true;
    }
    return false;
  }

  // BMP
  if (b[0] == 0x42 && b[1] == 0x4D && len >= 26) {
    const uint32_t dib_size = ReadU32LE(b + 14);
    int32_t w = 0;
    int32_t h = 0;
    if (dib_size == 12) {
      w = ReadU16LE(b + 18);
      h = ReadU16LE(b + 20);
    } else if (dib_size >= 40) {
      w = static_cast<int32_t>(ReadU32LE(b + 18));
      const int32_t raw_h = static_cast<int32_t>(ReadU32LE(b + 22));
      if (raw_h != std::numeric_limits<int32_t>::min()) {
        h = raw_h < 0 ? -raw_h : raw_h;
      }
    }
    if (w > 0 && h > 0) {
      out_w = w;
      out_h = h;
      return true;
    }
    return false;
  }

  // PSD
  if (len >= 26 && b[0] == 0x38 && b[1] == 0x42 &&
      b[2] == 0x50 && b[3] == 0x53) {
    const uint32_t h = ReadU32BE(b + 14);
    const uint32_t w = ReadU32BE(b + 18);
    if (w > 0 && h > 0 &&
        w <= static_cast<uint32_t>(std::numeric_limits<int32_t>::max()) &&
        h <= static_cast<uint32_t>(std::numeric_limits<int32_t>::max())) {
      out_w = static_cast<int32_t>(w);
      out_h = static_cast<int32_t>(h);
      return true;
    }
    return false;
  }

  // WebP
  if (len >= 30 &&
      b[0] == 'R' && b[1] == 'I' && b[2] == 'F' && b[3] == 'F' &&
      b[8] == 'W' && b[9] == 'E' && b[10] == 'B' && b[11] == 'P') {
    if (b[12] == 'V' && b[13] == 'P' && b[14] == '8') {
      if (b[15] == ' ') {
        const int32_t w = static_cast<int32_t>(ReadU16LE(b + 26) & 0x3FFFu);
        const int32_t h = static_cast<int32_t>(ReadU16LE(b + 28) & 0x3FFFu);
        if (w > 0 && h > 0) {
          out_w = w;
          out_h = h;
          return true;
        }
      } else if (b[15] == 'L') {
        const uint32_t bits = ReadU32LE(b + 21);
        const int32_t w = static_cast<int32_t>((bits & 0x3FFFu) + 1u);
        const int32_t h = static_cast<int32_t>(((bits >> 14) & 0x3FFFu) + 1u);
        out_w = w;
        out_h = h;
        return true;
      } else if (b[15] == 'X') {
        const int32_t w =
            static_cast<int32_t>(b[24] | (b[25] << 8) | (b[26] << 16)) + 1;
        const int32_t h =
            static_cast<int32_t>(b[27] | (b[28] << 8) | (b[29] << 16)) + 1;
        if (w > 0 && h > 0) {
          out_w = w;
          out_h = h;
          return true;
        }
      }
    }
    return false;
  }

  // JPEG
  if (b[0] == 0xFF && b[1] == 0xD8) {
    size_t i = 2;
    while (i + 1 < len) {
      if (b[i] != 0xFF) {
        ++i;
        continue;
      }
      while (i + 1 < len && b[i + 1] == 0xFF) {
        ++i;
      }
      if (i + 1 >= len) {
        break;
      }
      const uint8_t marker = b[i + 1];
      if (marker == 0xD8 || marker == 0x01 ||
          (marker >= 0xD0 && marker <= 0xD7)) {
        i += 2;
        continue;
      }
      if (marker == 0xDA || marker == 0xD9) {
        break;
      }
      if (i + 4 > len) {
        break;
      }
      const uint16_t seg_len = ReadU16BE(b + i + 2);
      if (seg_len < 2) {
        break;
      }
      if (marker >= 0xC0 && marker <= 0xCF &&
          marker != 0xC4 && marker != 0xC8 && marker != 0xCC) {
        if (i + 9 > len) {
          break;
        }
        const int32_t h = ReadU16BE(b + i + 5);
        const int32_t w = ReadU16BE(b + i + 7);
        if (w > 0 && h > 0) {
          out_w = w;
          out_h = h;
          return true;
        }
        break;
      }
      if (static_cast<size_t>(seg_len) + 2u > len - i) {
        break;
      }
      i += 2u + static_cast<size_t>(seg_len);
    }
    return false;
  }

  // TIFF
  const bool tiff_le = (b[0] == 'I' && b[1] == 'I' && b[2] == 0x2A && b[3] == 0x00);
  const bool tiff_be = (b[0] == 'M' && b[1] == 'M' && b[2] == 0x00 && b[3] == 0x2A);
  if (tiff_le || tiff_be) {
    auto u16 = [tiff_le](const uint8_t* p) {
      return tiff_le ? ReadU16LE(p) : ReadU16BE(p);
    };
    auto u32 = [tiff_le](const uint8_t* p) {
      return tiff_le ? ReadU32LE(p) : ReadU32BE(p);
    };
    const uint32_t ifd = u32(b + 4);
    if (ifd <= len - 2) {
      const uint16_t count = u16(b + ifd);
      const size_t entries_end =
          static_cast<size_t>(ifd) + 2u + static_cast<size_t>(count) * 12u;
      if (entries_end <= len) {
        uint32_t w = 0;
        uint32_t h = 0;
        for (uint16_t k = 0; k < count; ++k) {
          const size_t off = static_cast<size_t>(ifd) + 2u + k * 12u;
          const uint16_t tag = u16(b + off);
          const uint16_t type = u16(b + off + 2);
          const uint32_t val =
              (type == 3) ? u16(b + off + 8) : u32(b + off + 8);
          if (tag == 0x0100) {
            w = val;
          } else if (tag == 0x0101) {
            h = val;
          }
        }
        if (w > 0 && h > 0 &&
            w <= static_cast<uint32_t>(std::numeric_limits<int32_t>::max()) &&
            h <= static_cast<uint32_t>(std::numeric_limits<int32_t>::max())) {
          out_w = static_cast<int32_t>(w);
          out_h = static_cast<int32_t>(h);
          return true;
        }
      }
    }
  }

  return false;
}

bool ProbeSingleFile(
    const wchar_t* path,
    std::vector<uint8_t>& head_buf,
    ComInitGuard& com,
    ComPtr<IWICImagingFactory>& factory,
    int32_t& out_w,
    int32_t& out_h) {
  out_w = 0;
  out_h = 0;
  if (!path || path[0] == L'\0') {
    return false;
  }

  HANDLE file = ::CreateFileW(
      path, GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      nullptr, OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return false;
  }

  DWORD bytes_read = 0;
  const BOOL read_ok = ::ReadFile(
      file, head_buf.data(), static_cast<DWORD>(head_buf.size()),
      &bytes_read, nullptr);
  ::CloseHandle(file);

  if (read_ok && bytes_read > 0 &&
      ParseImageSizeHeader(head_buf.data(), bytes_read, out_w, out_h)) {
    return true;
  }

  // 头部快速解析未命中时，按需懒初始化 WIC 仅读取帧元数据宽高
  com.EnsureMta();
  if (!com.ok) {
    return false;
  }
  if (!factory) {
    const HRESULT hr = ::CoCreateInstance(
        CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
        IID_PPV_ARGS(factory.Put()));
    if (FAILED(hr) || !factory) {
      return false;
    }
  }

  ComPtr<IWICBitmapDecoder> decoder;
  HRESULT hr = factory->CreateDecoderFromFilename(
      path, nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand,
      decoder.Put());
  if (FAILED(hr) || !decoder) {
    return false;
  }

  ComPtr<IWICBitmapFrameDecode> frame;
  hr = decoder->GetFrame(0, frame.Put());
  if (FAILED(hr) || !frame) {
    return false;
  }

  UINT w = 0;
  UINT h = 0;
  hr = frame->GetSize(&w, &h);
  if (FAILED(hr) || w == 0 || h == 0 ||
      w > static_cast<UINT>(std::numeric_limits<int32_t>::max()) ||
      h > static_cast<UINT>(std::numeric_limits<int32_t>::max())) {
    return false;
  }

  out_w = static_cast<int32_t>(w);
  out_h = static_cast<int32_t>(h);
  return true;
}

struct ProbeBatchContext {
  const std::vector<std::wstring>* paths;
  int32_t* out_sizes;
  std::atomic<int32_t> next_index{0};
  std::atomic<int32_t> ok_count{0};
};

void ProbeWorkerLoop(ProbeBatchContext* ctx) {
  std::vector<uint8_t> head_buf(65536);
  ComInitGuard com;
  ComPtr<IWICImagingFactory> factory;
  const int32_t total = static_cast<int32_t>(ctx->paths->size());

  while (true) {
    const int32_t idx = ctx->next_index.fetch_add(1, std::memory_order_relaxed);
    if (idx >= total) {
      break;
    }
    int32_t w = 0;
    int32_t h = 0;
    if (ProbeSingleFile(
            (*ctx->paths)[static_cast<size_t>(idx)].c_str(),
            head_buf, com, factory, w, h)) {
      ctx->out_sizes[idx * 2 + 0] = w;
      ctx->out_sizes[idx * 2 + 1] = h;
      ctx->ok_count.fetch_add(1, std::memory_order_relaxed);
    }
  }
}

DWORD WINAPI ProbeWorkerEntry(LPVOID param) {
  ProbeWorkerLoop(static_cast<ProbeBatchContext*>(param));
  return 0;
}

bool UnpackUtf8Paths(
    const uint8_t* utf8_buf,
    uint32_t buf_len,
    int32_t count,
    std::vector<std::wstring>& out_paths) {
  out_paths.clear();
  out_paths.reserve(static_cast<size_t>(count));
  uint32_t offset = 0;
  for (int32_t i = 0; i < count; ++i) {
    if (buf_len - offset < 4u) {
      return false;
    }
    const uint32_t str_len = ReadU32LE(utf8_buf + offset);
    offset += 4u;
    if (str_len > buf_len - offset) {
      return false;
    }
    if (str_len == 0) {
      out_paths.emplace_back();
      continue;
    }
    if (str_len > static_cast<uint32_t>(std::numeric_limits<int>::max())) {
      return false;
    }
    const char* src = reinterpret_cast<const char*>(utf8_buf + offset);
    const int src_len = static_cast<int>(str_len);
    const int wide_len = ::MultiByteToWideChar(
        CP_UTF8, 0, src, src_len, nullptr, 0);
    if (wide_len <= 0) {
      out_paths.emplace_back();
      offset += str_len;
      continue;
    }
    std::wstring wide(static_cast<size_t>(wide_len), L'\0');
    const int written = ::MultiByteToWideChar(
        CP_UTF8, 0, src, src_len, wide.data(), wide_len);
    if (written != wide_len) {
      out_paths.emplace_back();
    } else {
      out_paths.push_back(std::move(wide));
    }
    offset += str_len;
  }
  return true;
}

}  // namespace

extern "C" {

int32_t lime_get_shell_thumbnail(
    const wchar_t* path,
    int32_t max_size,
    int32_t cache_only,
    uint8_t** out_bgra,
    int32_t* out_w,
    int32_t* out_h) {
  if (out_bgra) {
    *out_bgra = nullptr;
  }
  if (out_w) {
    *out_w = 0;
  }
  if (out_h) {
    *out_h = 0;
  }
  if (!path || path[0] == L'\0' || !out_bgra || !out_w || !out_h) {
    return -1;
  }

  ShellThumbArgs args{path, max_size, cache_only, out_bgra, out_w, out_h};
  return RunInSta(GetShellThumbnailImpl, &args);
}

int32_t lime_probe_image_sizes_batch(
    const uint8_t* utf8_buf,
    uint32_t buf_len,
    int32_t count,
    int32_t max_threads,
    int32_t* out_sizes) {
  if (count == 0) {
    return 0;
  }
  if (count < 0 || !utf8_buf || !out_sizes) {
    return -1;
  }
  std::memset(out_sizes, 0, static_cast<size_t>(count) * 2u * sizeof(int32_t));

  std::vector<std::wstring> paths;
  if (!UnpackUtf8Paths(utf8_buf, buf_len, count, paths)) {
    return -1;
  }

  int32_t threads = max_threads;
  if (threads <= 0) {
    SYSTEM_INFO si{};
    ::GetSystemInfo(&si);
    const int32_t half_cores = static_cast<int32_t>(si.dwNumberOfProcessors) / 2;
    threads = std::min<int32_t>(4, std::max<int32_t>(1, half_cores));
  }
  if (count <= 4) {
    threads = 1;
  } else {
    threads = std::min<int32_t>(threads, count);
    threads = std::max<int32_t>(1, threads);
  }

  ProbeBatchContext ctx{};
  ctx.paths = &paths;
  ctx.out_sizes = out_sizes;

  std::vector<HANDLE> handles;
  if (threads > 1) {
    handles.reserve(static_cast<size_t>(threads - 1));
    for (int32_t i = 0; i < threads - 1; ++i) {
      HANDLE h = ::CreateThread(nullptr, 0, ProbeWorkerEntry, &ctx, 0, nullptr);
      if (h) {
        handles.push_back(h);
      }
    }
  }

  ProbeWorkerLoop(&ctx);

  if (!handles.empty()) {
    ::WaitForMultipleObjects(
        static_cast<DWORD>(handles.size()), handles.data(), TRUE, INFINITE);
    for (HANDLE h : handles) {
      ::CloseHandle(h);
    }
  }

  return ctx.ok_count.load(std::memory_order_relaxed);
}

}  // extern "C"
