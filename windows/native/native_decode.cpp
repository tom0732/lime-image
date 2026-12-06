#include "lime_native.h"

#include <windows.h>
#include <objbase.h>
#include <wincodec.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <string>
#include <vector>

extern "C" {
unsigned char* stbi_load_from_memory(
    unsigned char const* buffer,
    int len,
    int* x,
    int* y,
    int* channels_in_file,
    int desired_channels);
float* stbi_loadf_from_memory(
    unsigned char const* buffer,
    int len,
    int* x,
    int* y,
    int* channels_in_file,
    int desired_channels);
void stbi_image_free(void* retval_from_stbi_load);

int LoadEXRFromMemory(
    float** out_rgba,
    int* width,
    int* height,
    const unsigned char* memory,
    size_t size,
    const char** err);
void FreeEXRErrorMessage(const char* msg);
}

namespace {

constexpr int32_t kFormatAuto = 0;
constexpr int32_t kFormatTga = 1;
constexpr int32_t kFormatExr = 2;
constexpr int32_t kFormatHdr = 3;
constexpr int32_t kFormatPsd = 4;
constexpr int32_t kFormatPnm = 5;
constexpr int32_t kFormatQoi = 6;

constexpr uint64_t kMaxFileBytes = 512ull * 1024ull * 1024ull;
constexpr int32_t kMaxDimension = 32768;
constexpr uint64_t kMaxPixels = 256ull * 1024ull * 1024ull;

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

struct DecodedPbgra {
  int32_t width = 0;
  int32_t height = 0;
  std::vector<uint8_t> pixels;
};

bool ValidDims(int64_t w, int64_t h) {
  if (w <= 0 || h <= 0 || w > kMaxDimension || h > kMaxDimension) {
    return false;
  }
  return static_cast<uint64_t>(w) * static_cast<uint64_t>(h) <= kMaxPixels;
}

uint16_t ReadLE16(const uint8_t* p) {
  return static_cast<uint16_t>(
      static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8));
}

uint32_t ReadBE32(const uint8_t* p) {
  return (static_cast<uint32_t>(p[0]) << 24) |
         (static_cast<uint32_t>(p[1]) << 16) |
         (static_cast<uint32_t>(p[2]) << 8) |
         static_cast<uint32_t>(p[3]);
}

bool ReadWholeFile(const wchar_t* path, std::vector<uint8_t>& out) {
  HANDLE h = ::CreateFileW(
      path,
      GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      nullptr,
      OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN,
      nullptr);
  if (h == INVALID_HANDLE_VALUE) {
    return false;
  }

  LARGE_INTEGER li{};
  if (!::GetFileSizeEx(h, &li) || li.QuadPart <= 0 ||
      static_cast<uint64_t>(li.QuadPart) > kMaxFileBytes) {
    ::CloseHandle(h);
    return false;
  }

  const size_t total = static_cast<size_t>(li.QuadPart);
  out.resize(total);
  size_t offset = 0;
  while (offset < total) {
    const DWORD want = static_cast<DWORD>(
        std::min<size_t>(total - offset, 16u * 1024u * 1024u));
    DWORD got = 0;
    if (!::ReadFile(h, out.data() + offset, want, &got, nullptr)) {
      ::CloseHandle(h);
      out.clear();
      return false;
    }
    if (got == 0) {
      break;
    }
    offset += got;
  }
  ::CloseHandle(h);
  if (offset != total) {
    out.resize(offset);
  }
  return !out.empty();
}

inline uint8_t LinearHdrToSrgbByte(float v) {
  if (!(v > 0.0f)) {
    return 0;
  }
  const float mapped = v / (1.0f + v);
  const float srgb = (mapped <= 0.0031308f)
                         ? (mapped * 12.92f)
                         : (1.055f * std::pow(mapped, 1.0f / 2.4f) - 0.055f);
  const int iv = static_cast<int>(srgb * 255.0f + 0.5f);
  return static_cast<uint8_t>(std::clamp(iv, 0, 255));
}

bool ConvertRgbaToPbgra(
    const uint8_t* rgba,
    int32_t w,
    int32_t h,
    bool keep_alpha,
    DecodedPbgra& out) {
  if (!rgba || !ValidDims(w, h)) {
    return false;
  }
  const size_t count = static_cast<size_t>(w) * static_cast<size_t>(h);
  out.width = w;
  out.height = h;
  out.pixels.resize(count * 4);
  uint8_t* dst = out.pixels.data();
  for (size_t i = 0; i < count; ++i) {
    uint8_t r = rgba[i * 4 + 0];
    uint8_t g = rgba[i * 4 + 1];
    uint8_t b = rgba[i * 4 + 2];
    const uint8_t a = keep_alpha ? rgba[i * 4 + 3] : 255;
    if (a < 255) {
      r = static_cast<uint8_t>((static_cast<uint32_t>(r) * a + 127u) / 255u);
      g = static_cast<uint8_t>((static_cast<uint32_t>(g) * a + 127u) / 255u);
      b = static_cast<uint8_t>((static_cast<uint32_t>(b) * a + 127u) / 255u);
    }
    dst[i * 4 + 0] = b;
    dst[i * 4 + 1] = g;
    dst[i * 4 + 2] = r;
    dst[i * 4 + 3] = a;
  }
  return true;
}

bool ConvertFloatRgbaToPbgra(
    const float* rgba,
    int32_t w,
    int32_t h,
    bool check_alpha,
    DecodedPbgra& out) {
  if (!rgba || !ValidDims(w, h)) {
    return false;
  }
  const size_t count = static_cast<size_t>(w) * static_cast<size_t>(h);
  bool has_alpha = false;
  if (check_alpha) {
    for (size_t i = 0; i < count; ++i) {
      const float a = rgba[i * 4 + 3];
      if (a < 0.998f) {
        has_alpha = true;
        break;
      }
    }
  }
  out.width = w;
  out.height = h;
  out.pixels.resize(count * 4);
  uint8_t* dst = out.pixels.data();
  for (size_t i = 0; i < count; ++i) {
    uint8_t r = LinearHdrToSrgbByte(rgba[i * 4 + 0]);
    uint8_t g = LinearHdrToSrgbByte(rgba[i * 4 + 1]);
    uint8_t b = LinearHdrToSrgbByte(rgba[i * 4 + 2]);
    uint8_t a = 255;
    if (has_alpha) {
      const float fa = std::clamp(rgba[i * 4 + 3], 0.0f, 1.0f);
      a = static_cast<uint8_t>(fa * 255.0f + 0.5f);
      if (a < 255) {
        r = static_cast<uint8_t>((static_cast<uint32_t>(r) * a + 127u) / 255u);
        g = static_cast<uint8_t>((static_cast<uint32_t>(g) * a + 127u) / 255u);
        b = static_cast<uint8_t>((static_cast<uint32_t>(b) * a + 127u) / 255u);
      }
    }
    dst[i * 4 + 0] = b;
    dst[i * 4 + 1] = g;
    dst[i * 4 + 2] = r;
    dst[i * 4 + 3] = a;
  }
  return true;
}

bool LooksLikeTgaHeader(const uint8_t* h, size_t len) {
  if (len < 18) {
    return false;
  }
  const uint8_t cmap_type = h[1];
  const uint8_t img_type = h[2];
  if (cmap_type > 1) {
    return false;
  }
  if (img_type != 1 && img_type != 2 && img_type != 3 &&
      img_type != 9 && img_type != 10 && img_type != 11) {
    return false;
  }
  const uint16_t w = ReadLE16(h + 12);
  const uint16_t height = ReadLE16(h + 14);
  const uint8_t bpp = h[16];
  if (!ValidDims(w, height)) {
    return false;
  }
  return bpp == 8 || bpp == 15 || bpp == 16 || bpp == 24 || bpp == 32;
}

bool DecodeExr(const std::vector<uint8_t>& buf, DecodedPbgra& out) {
  float* rgba = nullptr;
  int w = 0;
  int h = 0;
  const char* err = nullptr;
  const int ret =
      LoadEXRFromMemory(&rgba, &w, &h, buf.data(), buf.size(), &err);
  if (err) {
    FreeEXRErrorMessage(err);
  }
  if (ret != 0 || !rgba) {
    if (rgba) {
      std::free(rgba);
    }
    return false;
  }
  const bool ok = ConvertFloatRgbaToPbgra(rgba, w, h, true, out);
  std::free(rgba);
  return ok;
}

bool DecodeHdr(const std::vector<uint8_t>& buf, DecodedPbgra& out) {
  if (buf.size() > static_cast<size_t>(std::numeric_limits<int>::max())) {
    return false;
  }
  int w = 0;
  int h = 0;
  int comp = 0;
  float* rgba = stbi_loadf_from_memory(
      buf.data(), static_cast<int>(buf.size()), &w, &h, &comp, 4);
  if (!rgba) {
    return false;
  }
  const bool ok = ConvertFloatRgbaToPbgra(rgba, w, h, false, out);
  stbi_image_free(rgba);
  return ok;
}

bool DecodeStbi8(
    const std::vector<uint8_t>& buf,
    bool preserve_alpha_when_4ch,
    DecodedPbgra& out) {
  if (buf.size() > static_cast<size_t>(std::numeric_limits<int>::max())) {
    return false;
  }
  int w = 0;
  int h = 0;
  int comp = 0;
  uint8_t* rgba = stbi_load_from_memory(
      buf.data(), static_cast<int>(buf.size()), &w, &h, &comp, 4);
  if (!rgba) {
    return false;
  }
  const bool keep_alpha = !preserve_alpha_when_4ch || comp == 4 || comp == 2;
  const bool ok = ConvertRgbaToPbgra(rgba, w, h, keep_alpha, out);
  stbi_image_free(rgba);
  return ok;
}

// ---------------------------------------------------------------------------
// QOI (Quite OK Image Format) 标准完整解码器，输出 32bpp 预乘 BGRA
// ---------------------------------------------------------------------------
bool DecodeQoi(const std::vector<uint8_t>& buf, DecodedPbgra& out) {
  if (buf.size() < 22 || std::memcmp(buf.data(), "qoif", 4) != 0) {
    return false;
  }
  const uint32_t w = ReadBE32(buf.data() + 4);
  const uint32_t h = ReadBE32(buf.data() + 8);
  const uint8_t channels = buf[12];
  const uint8_t colorspace = buf[13];
  if ((channels != 3 && channels != 4) || colorspace > 1 ||
      !ValidDims(static_cast<int64_t>(w), static_cast<int64_t>(h))) {
    return false;
  }

  struct QoiPx {
    uint8_t r;
    uint8_t g;
    uint8_t b;
    uint8_t a;
  };

  QoiPx index[64]{};
  QoiPx px{0, 0, 0, 255};

  const size_t total_px = static_cast<size_t>(w) * static_cast<size_t>(h);
  out.width = static_cast<int32_t>(w);
  out.height = static_cast<int32_t>(h);
  out.pixels.resize(total_px * 4);
  uint8_t* dst = out.pixels.data();

  const size_t data_end = buf.size() - 8;
  size_t pos = 14;
  int run = 0;

  for (size_t i = 0; i < total_px; ++i) {
    if (run > 0) {
      --run;
    } else if (pos < data_end) {
      const uint8_t b1 = buf[pos++];
      if (b1 == 0xFE) {
        if (pos + 3 > data_end) {
          return false;
        }
        px.r = buf[pos++];
        px.g = buf[pos++];
        px.b = buf[pos++];
      } else if (b1 == 0xFF) {
        if (pos + 4 > data_end) {
          return false;
        }
        px.r = buf[pos++];
        px.g = buf[pos++];
        px.b = buf[pos++];
        px.a = buf[pos++];
      } else if ((b1 & 0xC0u) == 0x00u) {
        px = index[b1 & 0x3Fu];
      } else if ((b1 & 0xC0u) == 0x40u) {
        px.r = static_cast<uint8_t>(px.r + ((b1 >> 4) & 0x03u) - 2u);
        px.g = static_cast<uint8_t>(px.g + ((b1 >> 2) & 0x03u) - 2u);
        px.b = static_cast<uint8_t>(px.b + (b1 & 0x03u) - 2u);
      } else if ((b1 & 0xC0u) == 0x80u) {
        if (pos >= data_end) {
          return false;
        }
        const uint8_t b2 = buf[pos++];
        const int vg = static_cast<int>(b1 & 0x3Fu) - 32;
        px.r = static_cast<uint8_t>(
            px.r + vg - 8 + static_cast<int>((b2 >> 4) & 0x0Fu));
        px.g = static_cast<uint8_t>(px.g + vg);
        px.b = static_cast<uint8_t>(
            px.b + vg - 8 + static_cast<int>(b2 & 0x0Fu));
      } else {
        run = static_cast<int>(b1 & 0x3Fu);
      }
      const uint32_t hash =
          (static_cast<uint32_t>(px.r) * 3u +
           static_cast<uint32_t>(px.g) * 5u +
           static_cast<uint32_t>(px.b) * 7u +
           static_cast<uint32_t>(px.a) * 11u) &
          63u;
      index[hash] = px;
    }

    uint8_t r = px.r;
    uint8_t g = px.g;
    uint8_t b = px.b;
    const uint8_t a = (channels == 4) ? px.a : 255;
    if (a < 255) {
      r = static_cast<uint8_t>((static_cast<uint32_t>(r) * a + 127u) / 255u);
      g = static_cast<uint8_t>((static_cast<uint32_t>(g) * a + 127u) / 255u);
      b = static_cast<uint8_t>((static_cast<uint32_t>(b) * a + 127u) / 255u);
    }
    dst[i * 4 + 0] = b;
    dst[i * 4 + 1] = g;
    dst[i * 4 + 2] = r;
    dst[i * 4 + 3] = a;
  }
  return true;
}

// ---------------------------------------------------------------------------
// PNM / PAM (P1..P7) 轻量完整解码器
// ---------------------------------------------------------------------------
bool IsPnmSpace(uint8_t c) {
  return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' ||
         c == '\v';
}

void SkipPnmWsAndComments(const std::vector<uint8_t>& buf, size_t& pos) {
  const size_t n = buf.size();
  while (pos < n) {
    if (IsPnmSpace(buf[pos])) {
      ++pos;
    } else if (buf[pos] == '#') {
      while (pos < n && buf[pos] != '\n' && buf[pos] != '\r') {
        ++pos;
      }
    } else {
      break;
    }
  }
}

bool ReadPnmInt(const std::vector<uint8_t>& buf, size_t& pos, uint32_t& val) {
  SkipPnmWsAndComments(buf, pos);
  if (pos >= buf.size() || buf[pos] < '0' || buf[pos] > '9') {
    return false;
  }
  uint64_t acc = 0;
  while (pos < buf.size() && buf[pos] >= '0' && buf[pos] <= '9') {
    acc = acc * 10u + static_cast<uint64_t>(buf[pos] - '0');
    if (acc > 0x7FFFFFFFull) {
      return false;
    }
    ++pos;
  }
  val = static_cast<uint32_t>(acc);
  return true;
}

inline uint8_t ScalePnmSample(uint32_t sample, uint32_t maxval) {
  if (maxval == 255u) {
    return static_cast<uint8_t>(std::min<uint32_t>(sample, 255u));
  }
  if (maxval == 0u) {
    return 0;
  }
  const uint32_t clamped = std::min<uint32_t>(sample, maxval);
  return static_cast<uint8_t>((clamped * 255u + maxval / 2u) / maxval);
}

bool DecodePamP7(const std::vector<uint8_t>& buf, DecodedPbgra& out) {
  size_t pos = 2;
  const size_t n = buf.size();
  while (pos < n && buf[pos] != '\n') {
    ++pos;
  }
  if (pos >= n) {
    return false;
  }
  ++pos;

  uint32_t w = 0;
  uint32_t h = 0;
  uint32_t depth = 0;
  uint32_t maxval = 0;
  std::string tupltype;
  bool found_end = false;

  while (pos < n) {
    size_t line_end = pos;
    while (line_end < n && buf[line_end] != '\n') {
      ++line_end;
    }
    size_t clean_end = line_end;
    if (clean_end > pos && buf[clean_end - 1] == '\r') {
      --clean_end;
    }
    std::string line(
        reinterpret_cast<const char*>(buf.data() + pos), clean_end - pos);
    pos = (line_end < n) ? (line_end + 1) : n;

    if (line.empty() || line[0] == '#') {
      continue;
    }
    if (line == "ENDHDR") {
      found_end = true;
      break;
    }
    const size_t sp = line.find_first_of(" \t");
    if (sp == std::string::npos) {
      continue;
    }
    const std::string key = line.substr(0, sp);
    size_t vs = line.find_first_not_of(" \t", sp);
    if (vs == std::string::npos) {
      continue;
    }
    const std::string val = line.substr(vs);
    if (key == "WIDTH") {
      w = static_cast<uint32_t>(std::strtoul(val.c_str(), nullptr, 10));
    } else if (key == "HEIGHT") {
      h = static_cast<uint32_t>(std::strtoul(val.c_str(), nullptr, 10));
    } else if (key == "DEPTH") {
      depth = static_cast<uint32_t>(std::strtoul(val.c_str(), nullptr, 10));
    } else if (key == "MAXVAL") {
      maxval = static_cast<uint32_t>(std::strtoul(val.c_str(), nullptr, 10));
    } else if (key == "TUPLTYPE") {
      tupltype = val;
    }
  }

  if (!found_end || !ValidDims(w, h) || depth < 1 || depth > 4 ||
      maxval < 1 || maxval > 65535u) {
    return false;
  }

  const size_t bps = (maxval > 255u) ? 2u : 1u;
  const size_t total_px = static_cast<size_t>(w) * static_cast<size_t>(h);
  const size_t need = total_px * static_cast<size_t>(depth) * bps;
  if (pos + need > n) {
    return false;
  }

  auto read_sample = [&](size_t& p) -> uint8_t {
    if (bps == 1u) {
      return ScalePnmSample(buf[p++], maxval);
    }
    const uint32_t v =
        (static_cast<uint32_t>(buf[p]) << 8) | static_cast<uint32_t>(buf[p + 1]);
    p += 2;
    return ScalePnmSample(v, maxval);
  };

  out.width = static_cast<int32_t>(w);
  out.height = static_cast<int32_t>(h);
  out.pixels.resize(total_px * 4);
  uint8_t* dst = out.pixels.data();
  const bool bw_invert = (tupltype == "BLACKANDWHITE" && maxval == 1u);

  for (size_t i = 0; i < total_px; ++i) {
    uint8_t r = 0;
    uint8_t g = 0;
    uint8_t b = 0;
    uint8_t a = 255;
    if (depth == 1u) {
      uint8_t v = read_sample(pos);
      if (bw_invert) {
        v = (v == 0) ? 0 : 255;
      }
      r = g = b = v;
    } else if (depth == 2u) {
      const uint8_t v = read_sample(pos);
      a = read_sample(pos);
      r = g = b = v;
    } else if (depth == 3u) {
      r = read_sample(pos);
      g = read_sample(pos);
      b = read_sample(pos);
    } else {
      r = read_sample(pos);
      g = read_sample(pos);
      b = read_sample(pos);
      a = read_sample(pos);
    }
    if (a < 255) {
      r = static_cast<uint8_t>((static_cast<uint32_t>(r) * a + 127u) / 255u);
      g = static_cast<uint8_t>((static_cast<uint32_t>(g) * a + 127u) / 255u);
      b = static_cast<uint8_t>((static_cast<uint32_t>(b) * a + 127u) / 255u);
    }
    dst[i * 4 + 0] = b;
    dst[i * 4 + 1] = g;
    dst[i * 4 + 2] = r;
    dst[i * 4 + 3] = a;
  }
  return true;
}

bool DecodePnm(const std::vector<uint8_t>& buf, DecodedPbgra& out) {
  if (buf.size() < 3 || buf[0] != 'P') {
    return false;
  }
  const uint8_t kind = buf[1];
  if (kind == '7') {
    return DecodePamP7(buf, out);
  }
  if (kind < '1' || kind > '6') {
    return false;
  }

  size_t pos = 2;
  uint32_t w = 0;
  uint32_t h = 0;
  if (!ReadPnmInt(buf, pos, w) || !ReadPnmInt(buf, pos, h) ||
      !ValidDims(w, h)) {
    return false;
  }

  uint32_t maxval = 1;
  if (kind != '1' && kind != '4') {
    if (!ReadPnmInt(buf, pos, maxval) || maxval < 1 || maxval > 65535u) {
      return false;
    }
  }

  // 二进制 P4/P5/P6 头部结束后必须恰好跳过一个空白字符
  if (kind == '4' || kind == '5' || kind == '6') {
    if (pos >= buf.size() || !IsPnmSpace(buf[pos])) {
      return false;
    }
    ++pos;
  }

  const size_t total_px = static_cast<size_t>(w) * static_cast<size_t>(h);
  out.width = static_cast<int32_t>(w);
  out.height = static_cast<int32_t>(h);
  out.pixels.resize(total_px * 4);
  uint8_t* dst = out.pixels.data();

  if (kind == '1') {
    for (size_t i = 0; i < total_px; ++i) {
      SkipPnmWsAndComments(buf, pos);
      if (pos >= buf.size()) {
        return false;
      }
      const uint8_t ch = buf[pos++];
      if (ch != '0' && ch != '1') {
        return false;
      }
      const uint8_t v = (ch == '1') ? 0 : 255;
      dst[i * 4 + 0] = v;
      dst[i * 4 + 1] = v;
      dst[i * 4 + 2] = v;
      dst[i * 4 + 3] = 255;
    }
    return true;
  }

  if (kind == '2') {
    for (size_t i = 0; i < total_px; ++i) {
      uint32_t v = 0;
      if (!ReadPnmInt(buf, pos, v)) {
        return false;
      }
      const uint8_t g = ScalePnmSample(v, maxval);
      dst[i * 4 + 0] = g;
      dst[i * 4 + 1] = g;
      dst[i * 4 + 2] = g;
      dst[i * 4 + 3] = 255;
    }
    return true;
  }

  if (kind == '3') {
    for (size_t i = 0; i < total_px; ++i) {
      uint32_t r = 0;
      uint32_t g = 0;
      uint32_t b = 0;
      if (!ReadPnmInt(buf, pos, r) || !ReadPnmInt(buf, pos, g) ||
          !ReadPnmInt(buf, pos, b)) {
        return false;
      }
      dst[i * 4 + 0] = ScalePnmSample(b, maxval);
      dst[i * 4 + 1] = ScalePnmSample(g, maxval);
      dst[i * 4 + 2] = ScalePnmSample(r, maxval);
      dst[i * 4 + 3] = 255;
    }
    return true;
  }

  if (kind == '4') {
    const size_t row_bytes = (static_cast<size_t>(w) + 7u) / 8u;
    if (pos + row_bytes * static_cast<size_t>(h) > buf.size()) {
      return false;
    }
    for (uint32_t y = 0; y < h; ++y) {
      const uint8_t* row = buf.data() + pos + static_cast<size_t>(y) * row_bytes;
      for (uint32_t x = 0; x < w; ++x) {
        const uint8_t bit = (row[x >> 3] >> (7u - (x & 7u))) & 1u;
        const uint8_t v = bit ? 0 : 255;
        const size_t idx =
            (static_cast<size_t>(y) * static_cast<size_t>(w) + x) * 4u;
        dst[idx + 0] = v;
        dst[idx + 1] = v;
        dst[idx + 2] = v;
        dst[idx + 3] = 255;
      }
    }
    return true;
  }

  const size_t bps = (maxval > 255u) ? 2u : 1u;
  const size_t channels = (kind == '6') ? 3u : 1u;
  if (pos + total_px * channels * bps > buf.size()) {
    return false;
  }

  auto read_bin = [&](size_t& p) -> uint8_t {
    if (bps == 1u) {
      return ScalePnmSample(buf[p++], maxval);
    }
    const uint32_t v =
        (static_cast<uint32_t>(buf[p]) << 8) | static_cast<uint32_t>(buf[p + 1]);
    p += 2;
    return ScalePnmSample(v, maxval);
  };

  if (kind == '5') {
    for (size_t i = 0; i < total_px; ++i) {
      const uint8_t g = read_bin(pos);
      dst[i * 4 + 0] = g;
      dst[i * 4 + 1] = g;
      dst[i * 4 + 2] = g;
      dst[i * 4 + 3] = 255;
    }
    return true;
  }

  for (size_t i = 0; i < total_px; ++i) {
    const uint8_t r = read_bin(pos);
    const uint8_t g = read_bin(pos);
    const uint8_t b = read_bin(pos);
    dst[i * 4 + 0] = b;
    dst[i * 4 + 1] = g;
    dst[i * 4 + 2] = r;
    dst[i * 4 + 3] = 255;
  }
  return true;
}

// ---------------------------------------------------------------------------
// 降采样：优先 WIC Fant，失败时回退内置 C++ 双线性缩放
// ---------------------------------------------------------------------------
bool ScalePbgraWic(
    const uint8_t* src,
    int32_t src_w,
    int32_t src_h,
    int32_t dst_w,
    int32_t dst_h,
    uint8_t* dst) {
  const HRESULT hr_init = ::CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  const bool need_uninit = SUCCEEDED(hr_init);
  if (FAILED(hr_init) && hr_init != RPC_E_CHANGED_MODE) {
    return false;
  }

  bool ok = false;
  {
    ComPtr<IWICImagingFactory> factory;
    if (SUCCEEDED(::CoCreateInstance(
            CLSID_WICImagingFactory,
            nullptr,
            CLSCTX_INPROC_SERVER,
            IID_PPV_ARGS(factory.Put())))) {
      ComPtr<IWICBitmap> bmp;
      const UINT src_stride = static_cast<UINT>(src_w) * 4u;
      if (SUCCEEDED(factory->CreateBitmapFromMemory(
              static_cast<UINT>(src_w),
              static_cast<UINT>(src_h),
              GUID_WICPixelFormat32bppPBGRA,
              src_stride,
              src_stride * static_cast<UINT>(src_h),
              const_cast<BYTE*>(src),
              bmp.Put()))) {
        ComPtr<IWICBitmapScaler> scaler;
        if (SUCCEEDED(factory->CreateBitmapScaler(scaler.Put())) &&
            SUCCEEDED(scaler->Initialize(
                bmp.Get(),
                static_cast<UINT>(dst_w),
                static_cast<UINT>(dst_h),
                WICBitmapInterpolationModeFant))) {
          const UINT dst_stride = static_cast<UINT>(dst_w) * 4u;
          ok = SUCCEEDED(scaler->CopyPixels(
              nullptr,
              dst_stride,
              dst_stride * static_cast<UINT>(dst_h),
              dst));
        }
      }
    }
  }

  if (need_uninit) {
    ::CoUninitialize();
  }
  return ok;
}

void ScalePbgraFallback(
    const uint8_t* src,
    int32_t src_w,
    int32_t src_h,
    int32_t dst_w,
    int32_t dst_h,
    uint8_t* dst) {
  const float sx = static_cast<float>(src_w) / static_cast<float>(dst_w);
  const float sy = static_cast<float>(src_h) / static_cast<float>(dst_h);
  for (int32_t y = 0; y < dst_h; ++y) {
    const float fy = (static_cast<float>(y) + 0.5f) * sy - 0.5f;
    const int32_t y0 = std::clamp(static_cast<int32_t>(std::floor(fy)), 0, src_h - 1);
    const int32_t y1 = std::min(y0 + 1, src_h - 1);
    const float wy = std::clamp(fy - static_cast<float>(y0), 0.0f, 1.0f);
    for (int32_t x = 0; x < dst_w; ++x) {
      const float fx = (static_cast<float>(x) + 0.5f) * sx - 0.5f;
      const int32_t x0 = std::clamp(static_cast<int32_t>(std::floor(fx)), 0, src_w - 1);
      const int32_t x1 = std::min(x0 + 1, src_w - 1);
      const float wx = std::clamp(fx - static_cast<float>(x0), 0.0f, 1.0f);

      const uint8_t* p00 = src + (static_cast<size_t>(y0) * src_w + x0) * 4u;
      const uint8_t* p10 = src + (static_cast<size_t>(y0) * src_w + x1) * 4u;
      const uint8_t* p01 = src + (static_cast<size_t>(y1) * src_w + x0) * 4u;
      const uint8_t* p11 = src + (static_cast<size_t>(y1) * src_w + x1) * 4u;
      uint8_t* out = dst + (static_cast<size_t>(y) * dst_w + x) * 4u;

      const float w00 = (1.0f - wx) * (1.0f - wy);
      const float w10 = wx * (1.0f - wy);
      const float w01 = (1.0f - wx) * wy;
      const float w11 = wx * wy;
      for (int c = 0; c < 4; ++c) {
        const float v = p00[c] * w00 + p10[c] * w10 + p01[c] * w01 + p11[c] * w11;
        out[c] = static_cast<uint8_t>(std::clamp(static_cast<int>(v + 0.5f), 0, 255));
      }
    }
  }
}

int32_t DetectFormat(const std::vector<uint8_t>& buf, int32_t hint) {
  const size_t n = buf.size();
  const uint8_t* h = buf.data();
  if (n >= 4 && h[0] == 0x76 && h[1] == 0x2F && h[2] == 0x31 && h[3] == 0x01) {
    return kFormatExr;
  }
  if ((n >= 10 && std::memcmp(h, "#?RADIANCE", 10) == 0) ||
      (n >= 6 && std::memcmp(h, "#?RGBE", 6) == 0)) {
    return kFormatHdr;
  }
  if (n >= 4 && std::memcmp(h, "qoif", 4) == 0) {
    return kFormatQoi;
  }
  if (n >= 4 && std::memcmp(h, "8BPS", 4) == 0) {
    return kFormatPsd;
  }
  if (n >= 3 && h[0] == 'P' && h[1] >= '1' && h[1] <= '7' &&
      (IsPnmSpace(h[2]) || h[2] == '#')) {
    return kFormatPnm;
  }
  if (hint != kFormatAuto) {
    return hint;
  }
  if (LooksLikeTgaHeader(h, n)) {
    return kFormatTga;
  }
  return kFormatAuto;
}

}  // namespace

extern "C" int32_t lime_decode_image_file(
    const wchar_t* path,
    int32_t format_hint,
    int32_t target_width,
    uint8_t** out_bgra,
    int32_t* out_w,
    int32_t* out_h,
    int32_t* out_nat_w,
    int32_t* out_nat_h) {
  if (!path || !out_bgra || !out_w || !out_h || !out_nat_w || !out_nat_h) {
    return -1;
  }
  *out_bgra = nullptr;
  *out_w = 0;
  *out_h = 0;
  *out_nat_w = 0;
  *out_nat_h = 0;

  std::vector<uint8_t> buf;
  if (!ReadWholeFile(path, buf)) {
    return 0;
  }

  const int32_t fmt = DetectFormat(buf, format_hint);
  DecodedPbgra decoded;
  bool ok = false;

  switch (fmt) {
    case kFormatExr:
      ok = DecodeExr(buf, decoded);
      break;
    case kFormatHdr:
      ok = DecodeHdr(buf, decoded);
      break;
    case kFormatQoi:
      ok = DecodeQoi(buf, decoded);
      break;
    case kFormatPnm:
      ok = DecodePnm(buf, decoded);
      if (!ok) {
        ok = DecodeStbi8(buf, true, decoded);
      }
      break;
    case kFormatPsd:
      ok = DecodeStbi8(buf, false, decoded);
      break;
    case kFormatTga:
      if (LooksLikeTgaHeader(buf.data(), buf.size())) {
        ok = DecodeStbi8(buf, true, decoded);
      }
      break;
    default:
      return 0;
  }

  if (!ok || !ValidDims(decoded.width, decoded.height)) {
    return 0;
  }

  const int32_t nat_w = decoded.width;
  const int32_t nat_h = decoded.height;
  int32_t dst_w = nat_w;
  int32_t dst_h = nat_h;

  if (target_width > 0 && nat_w > target_width) {
    dst_w = target_width;
    const int64_t scaled_h =
        (static_cast<int64_t>(nat_h) * dst_w + nat_w / 2) / nat_w;
    dst_h = static_cast<int32_t>(std::max<int64_t>(1, scaled_h));
  }

  if (!ValidDims(dst_w, dst_h)) {
    return 0;
  }

  const size_t out_bytes =
      static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h) * 4u;
  auto* result = static_cast<uint8_t*>(std::malloc(out_bytes));
  if (!result) {
    return 0;
  }

  if (dst_w == nat_w && dst_h == nat_h) {
    std::memcpy(result, decoded.pixels.data(), out_bytes);
  } else if (!ScalePbgraWic(
                 decoded.pixels.data(), nat_w, nat_h, dst_w, dst_h, result)) {
    ScalePbgraFallback(
        decoded.pixels.data(), nat_w, nat_h, dst_w, dst_h, result);
  }

  *out_bgra = result;
  *out_w = dst_w;
  *out_h = dst_h;
  *out_nat_w = nat_w;
  *out_nat_h = nat_h;
  return 1;
}
