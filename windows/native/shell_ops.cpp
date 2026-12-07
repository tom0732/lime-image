#include "lime_native.h"

#include <windows.h>
#include <objbase.h>
#include <oleidl.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wincodec.h>

#include <cstdlib>
#include <cstring>
#include <limits>
#include <string>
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
    task->result = 0;
  }
  return 0;
}

// 保证 Shell COM 接口（IFileOperation / SHOpenFolderAndSelectItems 等）运行在 STA 线程上。
// 若当前线程已是 MTA（如后台 worker isolate），自动在短命 STA 线程中执行，绝不污染调用方线程模型。
int32_t RunInSta(int32_t (*fn)(void*), void* ctx) {
  const HRESULT hr = ::CoInitializeEx(
      nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
  if (hr == RPC_E_CHANGED_MODE) {
    StaThreadTask task{fn, ctx, 0};
    HANDLE thread = ::CreateThread(nullptr, 0, StaThreadEntry, &task, 0, nullptr);
    if (!thread) {
      return 0;
    }
    ::WaitForSingleObject(thread, INFINITE);
    ::CloseHandle(thread);
    return task.result;
  }
  if (FAILED(hr)) {
    return 0;
  }
  const int32_t result = fn(ctx);
  ::CoUninitialize();
  return result;
}

struct ComInitGuard {
  bool should_uninit = false;
  bool ok = false;

  ComInitGuard() {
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

int32_t MoveToTrashImpl(void* ctx) {
  const wchar_t* path = static_cast<const wchar_t*>(ctx);
  if (!path || path[0] == L'\0') {
    return 0;
  }

  ComPtr<IShellItem> item;
  HRESULT hr = ::SHCreateItemFromParsingName(
      path, nullptr, IID_PPV_ARGS(item.Put()));
  if (FAILED(hr) || !item) {
    return 0;
  }

  ComPtr<IFileOperation> op;
  hr = ::CoCreateInstance(
      CLSID_FileOperation, nullptr, CLSCTX_ALL, IID_PPV_ARGS(op.Put()));
  if (FAILED(hr) || !op) {
    return 0;
  }

  const DWORD flags = FOF_ALLOWUNDO | FOF_SILENT | FOF_NOCONFIRMATION |
                      FOF_NOERRORUI | FOFX_RECYCLEONDELETE;
  hr = op->SetOperationFlags(flags);
  if (FAILED(hr)) {
    return 0;
  }

  hr = op->DeleteItem(item.Get(), nullptr);
  if (FAILED(hr)) {
    return 0;
  }

  hr = op->PerformOperations();
  if (FAILED(hr)) {
    return 0;
  }

  BOOL aborted = FALSE;
  if (SUCCEEDED(op->GetAnyOperationsAborted(&aborted)) && aborted) {
    return 0;
  }
  return 1;
}

int32_t RevealInExplorerImpl(void* ctx) {
  const wchar_t* path = static_cast<const wchar_t*>(ctx);
  if (!path || path[0] == L'\0') {
    return 0;
  }

  PIDLIST_ABSOLUTE pidl = nullptr;
  HRESULT hr = ::SHParseDisplayName(path, nullptr, &pidl, 0, nullptr);
  if (FAILED(hr) || !pidl) {
    return 0;
  }

  hr = ::SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
  ::CoTaskMemFree(pidl);
  return SUCCEEDED(hr) ? 1 : 0;
}

bool SetBgraToClipboard(
    const uint8_t* bgra_top_down, int32_t width, int32_t height) {
  if (!bgra_top_down || width <= 0 || height <= 0) {
    return false;
  }
  const uint64_t row_bytes64 = static_cast<uint64_t>(width) * 4u;
  const uint64_t pixel_bytes64 = row_bytes64 * static_cast<uint64_t>(height);
  if (pixel_bytes64 == 0 ||
      pixel_bytes64 > static_cast<uint64_t>(std::numeric_limits<size_t>::max()) -
                          sizeof(BITMAPV5HEADER)) {
    return false;
  }

  const size_t row_bytes = static_cast<size_t>(row_bytes64);
  const size_t pixel_bytes = static_cast<size_t>(pixel_bytes64);

  HGLOBAL dibv5_mem = ::GlobalAlloc(
      GMEM_MOVEABLE, sizeof(BITMAPV5HEADER) + pixel_bytes);
  if (!dibv5_mem) {
    return false;
  }
  HGLOBAL dib_mem = ::GlobalAlloc(
      GMEM_MOVEABLE, sizeof(BITMAPINFOHEADER) + pixel_bytes);
  if (!dib_mem) {
    ::GlobalFree(dibv5_mem);
    return false;
  }

  auto* v5_ptr = static_cast<uint8_t*>(::GlobalLock(dibv5_mem));
  auto* dib_ptr = static_cast<uint8_t*>(::GlobalLock(dib_mem));
  if (!v5_ptr || !dib_ptr) {
    if (v5_ptr) ::GlobalUnlock(dibv5_mem);
    if (dib_ptr) ::GlobalUnlock(dib_mem);
    ::GlobalFree(dibv5_mem);
    ::GlobalFree(dib_mem);
    return false;
  }

  BITMAPV5HEADER v5{};
  v5.bV5Size = sizeof(BITMAPV5HEADER);
  v5.bV5Width = width;
  v5.bV5Height = height;  // 正值表示自底向上（兼容性最广）
  v5.bV5Planes = 1;
  v5.bV5BitCount = 32;
  v5.bV5Compression = BI_BITFIELDS;
  v5.bV5SizeImage = static_cast<DWORD>(pixel_bytes);
  v5.bV5RedMask = 0x00FF0000;
  v5.bV5GreenMask = 0x0000FF00;
  v5.bV5BlueMask = 0x000000FF;
  v5.bV5AlphaMask = 0xFF000000;
  v5.bV5CSType = LCS_sRGB;
  v5.bV5Intent = LCS_GM_IMAGES;
  std::memcpy(v5_ptr, &v5, sizeof(v5));

  BITMAPINFOHEADER bih{};
  bih.biSize = sizeof(BITMAPINFOHEADER);
  bih.biWidth = width;
  bih.biHeight = height;
  bih.biPlanes = 1;
  bih.biBitCount = 32;
  bih.biCompression = BI_RGB;
  bih.biSizeImage = static_cast<DWORD>(pixel_bytes);
  std::memcpy(dib_ptr, &bih, sizeof(bih));

  uint8_t* v5_dst = v5_ptr + sizeof(BITMAPV5HEADER);
  uint8_t* dib_dst = dib_ptr + sizeof(BITMAPINFOHEADER);

  // 顶部到底部 -> 底部到顶部，CF_DIB 与 CF_DIBV5 同步填充
  for (int32_t y = 0; y < height; ++y) {
    const uint8_t* src_row =
        bgra_top_down + static_cast<size_t>(height - 1 - y) * row_bytes;
    const size_t dst_off = static_cast<size_t>(y) * row_bytes;
    std::memcpy(v5_dst + dst_off, src_row, row_bytes);
    std::memcpy(dib_dst + dst_off, src_row, row_bytes);
  }

  ::GlobalUnlock(dibv5_mem);
  ::GlobalUnlock(dib_mem);

  bool opened = false;
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (::OpenClipboard(nullptr)) {
      opened = true;
      break;
    }
    ::Sleep(10);
  }
  if (!opened) {
    ::GlobalFree(dibv5_mem);
    ::GlobalFree(dib_mem);
    return false;
  }

  ::EmptyClipboard();
  const bool ok_v5 = (::SetClipboardData(CF_DIBV5, dibv5_mem) != nullptr);
  if (!ok_v5) {
    ::GlobalFree(dibv5_mem);
  }
  const bool ok_dib = (::SetClipboardData(CF_DIB, dib_mem) != nullptr);
  if (!ok_dib) {
    ::GlobalFree(dib_mem);
  }
  ::CloseClipboard();
  return ok_v5 || ok_dib;
}

}  // namespace

extern "C" {

int32_t lime_move_to_trash(const wchar_t* path) {
  return RunInSta(MoveToTrashImpl, const_cast<wchar_t*>(path));
}

int32_t lime_reveal_in_explorer(const wchar_t* path) {
  return RunInSta(RevealInExplorerImpl, const_cast<wchar_t*>(path));
}

int32_t lime_open_with_system(const wchar_t* path) {
  if (!path || path[0] == L'\0') {
    return 0;
  }
  const HINSTANCE res =
      ::ShellExecuteW(nullptr, L"open", path, nullptr, nullptr, SW_SHOWNORMAL);
  return reinterpret_cast<INT_PTR>(res) > 32 ? 1 : 0;
}

int32_t lime_copy_rgba_to_clipboard(
    const uint8_t* rgba, int32_t width, int32_t height) {
  if (!rgba || width <= 0 || height <= 0) {
    return 0;
  }
  const uint64_t total_pixels =
      static_cast<uint64_t>(width) * static_cast<uint64_t>(height);
  if (total_pixels == 0 ||
      total_pixels >
          static_cast<uint64_t>(std::numeric_limits<size_t>::max()) / 4u) {
    return 0;
  }

  const size_t byte_count = static_cast<size_t>(total_pixels * 4u);
  std::vector<uint8_t> bgra(byte_count);
  for (size_t i = 0; i < byte_count; i += 4) {
    bgra[i + 0] = rgba[i + 2];  // B
    bgra[i + 1] = rgba[i + 1];  // G
    bgra[i + 2] = rgba[i + 0];  // R
    bgra[i + 3] = rgba[i + 3];  // A
  }
  return SetBgraToClipboard(bgra.data(), width, height) ? 1 : 0;
}

int32_t lime_copy_file_image_to_clipboard(const wchar_t* path) {
  if (!path || path[0] == L'\0') {
    return 0;
  }
  ComInitGuard com;
  if (!com.ok) {
    return 0;
  }

  ComPtr<IWICImagingFactory> factory;
  HRESULT hr = ::CoCreateInstance(
      CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
      IID_PPV_ARGS(factory.Put()));
  if (FAILED(hr) || !factory) {
    return 0;
  }

  ComPtr<IWICBitmapDecoder> decoder;
  hr = factory->CreateDecoderFromFilename(
      path, nullptr, GENERIC_READ, WICDecodeMetadataCacheOnDemand,
      decoder.Put());
  if (FAILED(hr) || !decoder) {
    return 0;
  }

  ComPtr<IWICBitmapFrameDecode> frame;
  hr = decoder->GetFrame(0, frame.Put());
  if (FAILED(hr) || !frame) {
    return 0;
  }

  UINT w = 0;
  UINT h = 0;
  hr = frame->GetSize(&w, &h);
  if (FAILED(hr) || w == 0 || h == 0 ||
      w > static_cast<UINT>(std::numeric_limits<int32_t>::max()) ||
      h > static_cast<UINT>(std::numeric_limits<int32_t>::max())) {
    return 0;
  }

  ComPtr<IWICFormatConverter> converter;
  hr = factory->CreateFormatConverter(converter.Put());
  if (FAILED(hr) || !converter) {
    return 0;
  }

  hr = converter->Initialize(
      frame.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone,
      nullptr, 0.0, WICBitmapPaletteTypeMedianCut);
  if (FAILED(hr)) {
    return 0;
  }

  const uint64_t stride64 = static_cast<uint64_t>(w) * 4u;
  const uint64_t size64 = stride64 * static_cast<uint64_t>(h);
  if (size64 == 0 ||
      size64 > static_cast<uint64_t>(std::numeric_limits<UINT>::max())) {
    return 0;
  }

  std::vector<uint8_t> bgra(static_cast<size_t>(size64));
  hr = converter->CopyPixels(
      nullptr, static_cast<UINT>(stride64), static_cast<UINT>(size64),
      bgra.data());
  if (FAILED(hr)) {
    return 0;
  }

  return SetBgraToClipboard(
             bgra.data(), static_cast<int32_t>(w), static_cast<int32_t>(h))
             ? 1
             : 0;
}

int32_t lime_copy_file_drop_to_clipboard(const wchar_t* path) {
  if (!path || path[0] == L'\0') {
    return 0;
  }

  const DWORD attr = ::GetFileAttributesW(path);
  if (attr == INVALID_FILE_ATTRIBUTES || (attr & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    return 0;
  }

  // 统一规范为 Windows 反斜杠绝对路径，避免正斜杠或相对路径被微信/Shell 拒收
  const DWORD needed = ::GetFullPathNameW(path, 0, nullptr, nullptr);
  if (needed == 0) {
    return 0;
  }
  std::wstring full_path(static_cast<size_t>(needed), L'\0');
  const DWORD written = ::GetFullPathNameW(path, needed, full_path.data(), nullptr);
  if (written == 0 || written >= needed) {
    return 0;
  }
  full_path.resize(static_cast<size_t>(written));

  const size_t path_bytes = (full_path.size() + 2u) * sizeof(wchar_t);
  const size_t total_bytes = sizeof(DROPFILES) + path_bytes;
  HGLOBAL hdrop = ::GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, total_bytes);
  if (!hdrop) {
    return 0;
  }

  auto* drop_ptr = static_cast<uint8_t*>(::GlobalLock(hdrop));
  if (!drop_ptr) {
    ::GlobalFree(hdrop);
    return 0;
  }
  auto* df = reinterpret_cast<DROPFILES*>(drop_ptr);
  df->pFiles = sizeof(DROPFILES);
  df->pt.x = 0;
  df->pt.y = 0;
  df->fNC = FALSE;
  df->fWide = TRUE;
  std::memcpy(
      drop_ptr + sizeof(DROPFILES),
      full_path.c_str(),
      full_path.size() * sizeof(wchar_t));
  // GMEM_ZEROINIT 已保证末尾双 NUL 终止
  ::GlobalUnlock(hdrop);

  HGLOBAL heffect = ::GlobalAlloc(GMEM_MOVEABLE, sizeof(DWORD));
  if (heffect) {
    auto* effect_ptr = static_cast<DWORD*>(::GlobalLock(heffect));
    if (effect_ptr) {
      *effect_ptr = DROPEFFECT_COPY;
      ::GlobalUnlock(heffect);
    } else {
      ::GlobalFree(heffect);
      heffect = nullptr;
    }
  }

  bool opened = false;
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (::OpenClipboard(nullptr)) {
      opened = true;
      break;
    }
    ::Sleep(10);
  }
  if (!opened) {
    ::GlobalFree(hdrop);
    if (heffect) {
      ::GlobalFree(heffect);
    }
    return 0;
  }

  ::EmptyClipboard();
  const bool ok_drop = (::SetClipboardData(CF_HDROP, hdrop) != nullptr);
  if (!ok_drop) {
    ::GlobalFree(hdrop);
  }
  if (heffect) {
    const UINT cf_effect =
        ::RegisterClipboardFormatW(CFSTR_PREFERREDDROPEFFECT);
    if (!ok_drop || cf_effect == 0 ||
        ::SetClipboardData(cf_effect, heffect) == nullptr) {
      ::GlobalFree(heffect);
    }
  }
  ::CloseClipboard();
  return ok_drop ? 1 : 0;
}

int32_t lime_get_clipboard_file_path(uint8_t** out_utf8, uint32_t* out_len) {
  if (!out_utf8 || !out_len) {
    return 0;
  }
  *out_utf8 = nullptr;
  *out_len = 0;

  if (!::IsClipboardFormatAvailable(CF_HDROP)) {
    return 0;
  }

  bool opened = false;
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (::OpenClipboard(nullptr)) {
      opened = true;
      break;
    }
    ::Sleep(10);
  }
  if (!opened) {
    return 0;
  }

  std::wstring first_path;
  HANDLE data = ::GetClipboardData(CF_HDROP);
  if (data) {
    auto hdrop = static_cast<HDROP>(data);
    const UINT count = ::DragQueryFileW(hdrop, 0xFFFFFFFFu, nullptr, 0);
    if (count > 0) {
      const UINT chars = ::DragQueryFileW(hdrop, 0, nullptr, 0);
      if (chars > 0) {
        first_path.resize(static_cast<size_t>(chars) + 1u, L'\0');
        const UINT copied = ::DragQueryFileW(hdrop, 0, first_path.data(), chars + 1u);
        if (copied > 0) {
          first_path.resize(static_cast<size_t>(copied));
        } else {
          first_path.clear();
        }
      }
    }
  }
  ::CloseClipboard();

  if (first_path.empty()) {
    return 0;
  }

  const int utf8_len = ::WideCharToMultiByte(
      CP_UTF8,
      0,
      first_path.c_str(),
      static_cast<int>(first_path.size()),
      nullptr,
      0,
      nullptr,
      nullptr);
  if (utf8_len <= 0) {
    return 0;
  }

  auto* buf = static_cast<uint8_t*>(std::malloc(static_cast<size_t>(utf8_len)));
  if (!buf) {
    return 0;
  }
  const int written = ::WideCharToMultiByte(
      CP_UTF8,
      0,
      first_path.c_str(),
      static_cast<int>(first_path.size()),
      reinterpret_cast<char*>(buf),
      utf8_len,
      nullptr,
      nullptr);
  if (written != utf8_len) {
    std::free(buf);
    return 0;
  }

  *out_utf8 = buf;
  *out_len = static_cast<uint32_t>(utf8_len);
  return 1;
}

void lime_free(void* ptr) {
  std::free(ptr);
}

}  // extern "C"
