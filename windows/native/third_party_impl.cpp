// 单独编译仓库内置单头文件解码器（复用 windows/thumb/third_party/），
// 通过 CMake 为本文件关闭 /W4 /WX 以避免第三方头文件冗余警告。
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN

// stb_image：保留 PNG（为 tinyexr 提供 stbi_zlib_decode_buffer）、TGA、HDR、PSD、PNM。
#define STBI_NO_JPEG
#define STBI_NO_BMP
#define STBI_NO_GIF
#define STBI_NO_PIC
#define STBI_NO_STDIO
#define STB_IMAGE_IMPLEMENTATION
#include "../thumb/third_party/stb_image.h"

// tinyexr 只读不写，提供 stbi_zlib_compress 占位以免引入 stb_image_write.h
extern "C" unsigned char* stbi_zlib_compress(
    unsigned char* /*data*/,
    int /*data_len*/,
    int* out_len,
    int /*quality*/) {
  if (out_len) {
    *out_len = 0;
  }
  return nullptr;
}

// tinyexr：复用 stb_image 的 zlib 解压，零额外第三方压缩库依赖
#define TINYEXR_USE_MINIZ (0)
#define TINYEXR_USE_STB_ZLIB (1)
#define TINYEXR_IMPLEMENTATION
#include "../thumb/third_party/tinyexr.h"
