#include "lime_native.h"

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>

namespace {

constexpr size_t kTileSize = 32;

inline uint8_t AbsDiffU8(uint8_t a, uint8_t b) {
  return (a >= b) ? static_cast<uint8_t>(a - b) : static_cast<uint8_t>(b - a);
}

// 预计算 256x256 预乘->直通查表（64KB），保证与 Dart 版
// min(255, (c * 255 + a ~/ 2) ~/ a) 逐位一致且消除热循环除法。
const uint8_t* GetUnpremulLut() {
  static uint8_t lut[256 * 256];
  static std::once_flag once;
  std::call_once(once, []() {
    for (uint32_t a = 0; a < 256; ++a) {
      uint8_t* row = lut + (a << 8);
      if (a == 0 || a == 255) {
        for (uint32_t c = 0; c < 256; ++c) {
          row[c] = static_cast<uint8_t>(c);
        }
      } else {
        const uint32_t half = a >> 1;
        for (uint32_t c = 0; c < 256; ++c) {
          const uint32_t v = (c * 255u + half) / a;
          row[c] = static_cast<uint8_t>(v > 255u ? 255u : v);
        }
      }
    }
  });
  return lut;
}

}  // namespace

extern "C" int32_t lime_pix_orient(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t code,
    uint8_t* dst) {
  if (!src || !dst || width <= 0 || height <= 0) {
    return 0;
  }
  const size_t w = static_cast<size_t>(width);
  const size_t h = static_cast<size_t>(height);
  if (code <= 1 || code > 8) {
    std::memcpy(dst, src, w * h * 4u);
    return 1;
  }

  const auto* s = reinterpret_cast<const uint32_t*>(src);
  auto* d = reinterpret_cast<uint32_t*>(dst);

  switch (code) {
    case 2:  // 水平翻转
      for (size_t y = 0; y < h; ++y) {
        const uint32_t* srow = s + y * w;
        uint32_t* drow = d + y * w;
        for (size_t x = 0; x < w; ++x) {
          drow[x] = srow[w - 1u - x];
        }
      }
      return 1;

    case 3:  // 旋转 180°
      for (size_t y = 0; y < h; ++y) {
        const uint32_t* srow = s + (h - 1u - y) * w;
        uint32_t* drow = d + y * w;
        for (size_t x = 0; x < w; ++x) {
          drow[x] = srow[w - 1u - x];
        }
      }
      return 1;

    case 4:  // 垂直翻转
      for (size_t y = 0; y < h; ++y) {
        std::memcpy(d + y * w, s + (h - 1u - y) * w, w * sizeof(uint32_t));
      }
      return 1;

    case 5: {  // 转置: ow=h, oh=w, dst[y, x] = src[x, y]
      const size_t ow = h;
      const size_t oh = w;
      for (size_t by = 0; by < oh; by += kTileSize) {
        const size_t ye = std::min(oh, by + kTileSize);
        for (size_t bx = 0; bx < ow; bx += kTileSize) {
          const size_t xe = std::min(ow, bx + kTileSize);
          for (size_t y = by; y < ye; ++y) {
            uint32_t* drow = d + y * ow;
            for (size_t x = bx; x < xe; ++x) {
              drow[x] = s[x * w + y];
            }
          }
        }
      }
      return 1;
    }

    case 6: {  // 顺时针 90°: ow=h, oh=w, dst[y, x] = src[h - 1 - x, y]
      const size_t ow = h;
      const size_t oh = w;
      for (size_t by = 0; by < oh; by += kTileSize) {
        const size_t ye = std::min(oh, by + kTileSize);
        for (size_t bx = 0; bx < ow; bx += kTileSize) {
          const size_t xe = std::min(ow, bx + kTileSize);
          for (size_t y = by; y < ye; ++y) {
            uint32_t* drow = d + y * ow;
            for (size_t x = bx; x < xe; ++x) {
              drow[x] = s[(h - 1u - x) * w + y];
            }
          }
        }
      }
      return 1;
    }

    case 7: {  // 副对角线转置: ow=h, oh=w, dst[y, x] = src[h - 1 - x, w - 1 - y]
      const size_t ow = h;
      const size_t oh = w;
      for (size_t by = 0; by < oh; by += kTileSize) {
        const size_t ye = std::min(oh, by + kTileSize);
        for (size_t bx = 0; bx < ow; bx += kTileSize) {
          const size_t xe = std::min(ow, bx + kTileSize);
          for (size_t y = by; y < ye; ++y) {
            const size_t sx = w - 1u - y;
            uint32_t* drow = d + y * ow;
            for (size_t x = bx; x < xe; ++x) {
              drow[x] = s[(h - 1u - x) * w + sx];
            }
          }
        }
      }
      return 1;
    }

    case 8: {  // 逆时针 90°: ow=h, oh=w, dst[y, x] = src[x, w - 1 - y]
      const size_t ow = h;
      const size_t oh = w;
      for (size_t by = 0; by < oh; by += kTileSize) {
        const size_t ye = std::min(oh, by + kTileSize);
        for (size_t bx = 0; bx < ow; bx += kTileSize) {
          const size_t xe = std::min(ow, bx + kTileSize);
          for (size_t y = by; y < ye; ++y) {
            const size_t sx = w - 1u - y;
            uint32_t* drow = d + y * ow;
            for (size_t x = bx; x < xe; ++x) {
              drow[x] = s[x * w + sx];
            }
          }
        }
      }
      return 1;
    }

    default:
      return 0;
  }
}

extern "C" int32_t lime_pix_rgba_to_bgra(
    uint8_t* data,
    uint32_t pixel_count) {
  if (!data) {
    return 0;
  }
  auto* words = reinterpret_cast<uint32_t*>(data);
  for (uint32_t i = 0; i < pixel_count; ++i) {
    const uint32_t p = words[i];
    words[i] = (p & 0xFF00FF00u) |
               ((p & 0x00FF0000u) >> 16) |
               ((p & 0x000000FFu) << 16);
  }
  return 1;
}

extern "C" int32_t lime_pix_flatten(
    const uint8_t* src,
    uint32_t pixel_count,
    uint32_t argb,
    uint8_t* dst) {
  if (!src || !dst) {
    return 0;
  }
  const uint32_t br = (argb >> 16) & 0xFFu;
  const uint32_t bg = (argb >> 8) & 0xFFu;
  const uint32_t bb = argb & 0xFFu;

  uint8_t add_b[256];
  uint8_t add_g[256];
  uint8_t add_r[256];
  for (uint32_t a = 0; a < 256; ++a) {
    const uint32_t inv = 255u - a;
    add_b[a] = static_cast<uint8_t>((bb * inv + 127u) / 255u);
    add_g[a] = static_cast<uint8_t>((bg * inv + 127u) / 255u);
    add_r[a] = static_cast<uint8_t>((br * inv + 127u) / 255u);
  }

  const size_t n = static_cast<size_t>(pixel_count);
  for (size_t i = 0; i < n; ++i) {
    const size_t off = i * 4u;
    const uint8_t a = src[off + 3u];
    if (a == 255u) {
      dst[off + 0u] = src[off + 0u];
      dst[off + 1u] = src[off + 1u];
      dst[off + 2u] = src[off + 2u];
    } else {
      const uint32_t b = static_cast<uint32_t>(src[off + 0u]) + add_b[a];
      const uint32_t g = static_cast<uint32_t>(src[off + 1u]) + add_g[a];
      const uint32_t r = static_cast<uint32_t>(src[off + 2u]) + add_r[a];
      dst[off + 0u] = static_cast<uint8_t>(b > 255u ? 255u : b);
      dst[off + 1u] = static_cast<uint8_t>(g > 255u ? 255u : g);
      dst[off + 2u] = static_cast<uint8_t>(r > 255u ? 255u : r);
    }
    dst[off + 3u] = 255u;
  }
  return 1;
}

extern "C" int32_t lime_pix_unpremultiply(
    const uint8_t* src,
    uint32_t pixel_count,
    uint8_t* dst) {
  if (!src || !dst) {
    return 0;
  }
  const uint8_t* lut = GetUnpremulLut();
  const auto* sw = reinterpret_cast<const uint32_t*>(src);
  auto* dw = reinterpret_cast<uint32_t*>(dst);
  const size_t n = static_cast<size_t>(pixel_count);
  for (size_t i = 0; i < n; ++i) {
    const size_t off = i * 4u;
    const uint8_t a = src[off + 3u];
    if (a == 255u || a == 0u) {
      dw[i] = sw[i];
    } else {
      const uint8_t* row = lut + (static_cast<size_t>(a) << 8);
      dst[off + 0u] = row[src[off + 0u]];
      dst[off + 1u] = row[src[off + 1u]];
      dst[off + 2u] = row[src[off + 2u]];
      dst[off + 3u] = a;
    }
  }
  return 1;
}

extern "C" int32_t lime_pix_trim_bounds(
    const uint8_t* src,
    int32_t width,
    int32_t height,
    int32_t tolerance,
    int32_t padding,
    int32_t* out_rect) {
  if (!src || !out_rect || width <= 0 || height <= 0) {
    return 0;
  }
  const int32_t tol = std::max<int32_t>(0, tolerance);
  const uint8_t b0 = src[0];
  const uint8_t g0 = src[1];
  const uint8_t r0 = src[2];
  const uint8_t a0 = src[3];

  uint32_t ref_word = 0;
  std::memcpy(&ref_word, src, sizeof(ref_word));
  const auto* words = reinterpret_cast<const uint32_t*>(src);

  auto same_px = [&](size_t px_idx) -> bool {
    if (tol == 0) {
      return words[px_idx] == ref_word;
    }
    const size_t off = px_idx * 4u;
    return AbsDiffU8(src[off + 0u], b0) <= tol &&
           AbsDiffU8(src[off + 1u], g0) <= tol &&
           AbsDiffU8(src[off + 2u], r0) <= tol &&
           AbsDiffU8(src[off + 3u], a0) <= tol;
  };

  auto row_same = [&](int32_t y) -> bool {
    const size_t base = static_cast<size_t>(y) * static_cast<size_t>(width);
    if (tol == 0) {
      const uint32_t* row = words + base;
      for (int32_t x = 0; x < width; ++x) {
        if (row[x] != ref_word) {
          return false;
        }
      }
      return true;
    }
    for (int32_t x = 0; x < width; ++x) {
      if (!same_px(base + static_cast<size_t>(x))) {
        return false;
      }
    }
    return true;
  };

  auto col_same = [&](int32_t x, int32_t top, int32_t bottom) -> bool {
    for (int32_t y = top; y <= bottom; ++y) {
      const size_t idx =
          static_cast<size_t>(y) * static_cast<size_t>(width) +
          static_cast<size_t>(x);
      if (!same_px(idx)) {
        return false;
      }
    }
    return true;
  };

  int32_t top = 0;
  while (top < height - 1 && row_same(top)) {
    ++top;
  }
  int32_t bottom = height - 1;
  while (bottom > top && row_same(bottom)) {
    --bottom;
  }
  int32_t left = 0;
  while (left < width - 1 && col_same(left, top, bottom)) {
    ++left;
  }
  int32_t right = width - 1;
  while (right > left && col_same(right, top, bottom)) {
    --right;
  }

  if (top == 0 && left == 0 && bottom == height - 1 && right == width - 1) {
    out_rect[0] = 0;
    out_rect[1] = 0;
    out_rect[2] = width;
    out_rect[3] = height;
    return 1;
  }

  const int32_t x0 = std::max<int32_t>(0, left - padding);
  const int32_t y0 = std::max<int32_t>(0, top - padding);
  const int32_t x1 = std::min<int32_t>(width, right + 1 + padding);
  const int32_t y1 = std::min<int32_t>(height, bottom + 1 + padding);
  out_rect[0] = x0;
  out_rect[1] = y0;
  out_rect[2] = x1 - x0;
  out_rect[3] = y1 - y0;
  return 1;
}
