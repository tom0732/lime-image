#include "lime_native.h"

#include <windows.h>
#include <shlwapi.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

namespace {

wchar_t AsciiLower(wchar_t ch) {
  if (ch >= L'A' && ch <= L'Z') {
    return static_cast<wchar_t>(ch + (L'a' - L'A'));
  }
  return ch;
}

std::wstring ToAsciiLower(const wchar_t* s, size_t len) {
  std::wstring out;
  out.reserve(len);
  for (size_t i = 0; i < len; ++i) {
    out.push_back(AsciiLower(s[i]));
  }
  return out;
}

std::wstring NormalizeDirPath(const wchar_t* dir) {
  std::wstring out(dir);
  for (wchar_t& ch : out) {
    if (ch == L'/') {
      ch = L'\\';
    }
  }
  while (out.size() > 1 && out.back() == L'\\') {
    if (out.size() == 3 && out[1] == L':') {
      break;
    }
    if (out.size() == 2 && out[0] == L'\\' && out[1] == L'\\') {
      break;
    }
    out.pop_back();
  }
  return out;
}

std::unordered_set<std::wstring> ParseExtFilter(const wchar_t* ext_filter) {
  std::unordered_set<std::wstring> set;
  if (!ext_filter || ext_filter[0] == L'\0') {
    return set;
  }
  const wchar_t* cur = ext_filter;
  while (*cur != L'\0') {
    while (*cur == L';') {
      ++cur;
    }
    if (*cur == L'\0') {
      break;
    }
    const wchar_t* start = cur;
    while (*cur != L'\0' && *cur != L';') {
      ++cur;
    }
    const size_t len = static_cast<size_t>(cur - start);
    if (len > 0) {
      std::wstring ext = ToAsciiLower(start, len);
      if (ext[0] != L'.') {
        ext.insert(ext.begin(), L'.');
      }
      set.insert(std::move(ext));
    }
  }
  return set;
}

bool MatchesExtension(
    const wchar_t* filename,
    const std::unordered_set<std::wstring>& exts) {
  if (exts.empty()) {
    return true;
  }
  const wchar_t* dot = ::wcsrchr(filename, L'.');
  if (!dot) {
    return false;
  }
  const std::wstring lower_ext = ToAsciiLower(dot, ::wcslen(dot));
  return exts.find(lower_ext) != exts.end();
}

void AppendU32LE(std::vector<uint8_t>& buf, uint32_t v) {
  buf.push_back(static_cast<uint8_t>(v & 0xFFu));
  buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFFu));
  buf.push_back(static_cast<uint8_t>((v >> 16) & 0xFFu));
  buf.push_back(static_cast<uint8_t>((v >> 24) & 0xFFu));
}

void AppendU64LE(std::vector<uint8_t>& buf, uint64_t v) {
  for (int i = 0; i < 8; ++i) {
    buf.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFFu));
  }
}

void AppendI64LE(std::vector<uint8_t>& buf, int64_t v) {
  AppendU64LE(buf, static_cast<uint64_t>(v));
}

uint32_t ReadU32LE(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

int64_t FileTimeToUnixMs(const FILETIME& ft) {
  const uint64_t ticks =
      (static_cast<uint64_t>(ft.dwHighDateTime) << 32) |
      static_cast<uint64_t>(ft.dwLowDateTime);
  constexpr uint64_t kEpochDiff = 116444736000000000ULL;
  if (ticks < kEpochDiff) {
    return 0;
  }
  return static_cast<int64_t>((ticks - kEpochDiff) / 10000ULL);
}

bool AppendUtf8PathEntry(
    std::vector<uint8_t>& buf,
    const std::wstring& full_path,
    uint64_t file_size,
    int64_t modified_ms) {
  if (full_path.empty() ||
      full_path.size() >
          static_cast<size_t>(std::numeric_limits<int>::max())) {
    return false;
  }
  const int wide_len = static_cast<int>(full_path.size());
  const int utf8_len = ::WideCharToMultiByte(
      CP_UTF8, 0, full_path.data(), wide_len, nullptr, 0, nullptr, nullptr);
  if (utf8_len <= 0) {
    return false;
  }
  AppendU64LE(buf, file_size);
  AppendI64LE(buf, modified_ms);
  AppendU32LE(buf, static_cast<uint32_t>(utf8_len));
  const size_t old_size = buf.size();
  buf.resize(old_size + static_cast<size_t>(utf8_len));
  const int written = ::WideCharToMultiByte(
      CP_UTF8, 0, full_path.data(), wide_len,
      reinterpret_cast<char*>(buf.data() + old_size), utf8_len,
      nullptr, nullptr);
  if (written != utf8_len) {
    buf.resize(old_size);
    return false;
  }
  return true;
}

bool UnpackUtf8Strings(
    const uint8_t* utf8_buf,
    uint32_t buf_len,
    int32_t count,
    std::vector<std::wstring>& out_strings) {
  out_strings.clear();
  out_strings.reserve(static_cast<size_t>(count));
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
      out_strings.emplace_back();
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
      return false;
    }
    std::wstring wide(static_cast<size_t>(wide_len), L'\0');
    const int written = ::MultiByteToWideChar(
        CP_UTF8, 0, src, src_len, wide.data(), wide_len);
    if (written != wide_len) {
      return false;
    }
    out_strings.push_back(std::move(wide));
    offset += str_len;
  }
  return true;
}

}  // namespace

extern "C" {

int32_t lime_scan_directory(
    const wchar_t* dir,
    int32_t recursive,
    int32_t include_hidden,
    const wchar_t* ext_filter,
    uint8_t** out_buf,
    uint32_t* out_len) {
  if (out_buf) {
    *out_buf = nullptr;
  }
  if (out_len) {
    *out_len = 0;
  }
  if (!dir || dir[0] == L'\0' || !out_buf || !out_len) {
    return 0;
  }

  const std::wstring root = NormalizeDirPath(dir);
  const DWORD root_attrs = ::GetFileAttributesW(root.c_str());
  if (root_attrs == INVALID_FILE_ATTRIBUTES ||
      (root_attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    return 0;
  }

  const std::unordered_set<std::wstring> exts = ParseExtFilter(ext_filter);
  const bool filter_ext =
      (ext_filter != nullptr && ext_filter[0] != L'\0' && !exts.empty());

  std::vector<uint8_t> buf(4, 0);
  uint32_t count = 0;
  std::vector<std::wstring> pending_dirs;
  pending_dirs.push_back(root);

  bool is_root = true;
  while (!pending_dirs.empty()) {
    std::wstring current = std::move(pending_dirs.back());
    pending_dirs.pop_back();

    std::wstring pattern = current;
    if (!pattern.empty() && pattern.back() != L'\\') {
      pattern.push_back(L'\\');
    }
    pattern.push_back(L'*');

    WIN32_FIND_DATAW ffd{};
    HANDLE find_handle = ::FindFirstFileExW(
        pattern.c_str(), FindExInfoBasic, &ffd, FindExSearchNameMatch, nullptr,
        FIND_FIRST_EX_LARGE_FETCH);
    if (find_handle == INVALID_HANDLE_VALUE) {
      const DWORD err = ::GetLastError();
      const bool root_failed = is_root;
      is_root = false;
      if (root_failed && err != ERROR_FILE_NOT_FOUND) {
        return 0;
      }
      continue;
    }
    is_root = false;

    do {
      if (ffd.cFileName[0] == L'.' &&
          (ffd.cFileName[1] == L'\0' ||
           (ffd.cFileName[1] == L'.' && ffd.cFileName[2] == L'\0'))) {
        continue;
      }

      if (!include_hidden &&
          ((ffd.dwFileAttributes & FILE_ATTRIBUTE_HIDDEN) != 0 ||
           ffd.cFileName[0] == L'.')) {
        continue;
      }

      std::wstring full_path = current;
      if (!full_path.empty() && full_path.back() != L'\\') {
        full_path.push_back(L'\\');
      }
      full_path.append(ffd.cFileName);

      if ((ffd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        if (recursive != 0 &&
            (ffd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0) {
          pending_dirs.push_back(std::move(full_path));
        }
        continue;
      }

      if (filter_ext && !MatchesExtension(ffd.cFileName, exts)) {
        continue;
      }

      const uint64_t file_size =
          (static_cast<uint64_t>(ffd.nFileSizeHigh) << 32) |
          static_cast<uint64_t>(ffd.nFileSizeLow);
      const int64_t modified_ms = FileTimeToUnixMs(ffd.ftLastWriteTime);
      if (AppendUtf8PathEntry(buf, full_path, file_size, modified_ms)) {
        if (count == std::numeric_limits<uint32_t>::max()) {
          ::FindClose(find_handle);
          return 0;
        }
        ++count;
      }
    } while (::FindNextFileW(find_handle, &ffd));

    ::FindClose(find_handle);
  }

  if (count == 0) {
    *out_buf = nullptr;
    *out_len = 0;
    return 1;
  }

  if (buf.size() > std::numeric_limits<uint32_t>::max()) {
    return 0;
  }

  buf[0] = static_cast<uint8_t>(count & 0xFFu);
  buf[1] = static_cast<uint8_t>((count >> 8) & 0xFFu);
  buf[2] = static_cast<uint8_t>((count >> 16) & 0xFFu);
  buf[3] = static_cast<uint8_t>((count >> 24) & 0xFFu);

  auto* raw = static_cast<uint8_t*>(std::malloc(buf.size()));
  if (!raw) {
    return 0;
  }
  std::memcpy(raw, buf.data(), buf.size());
  *out_buf = raw;
  *out_len = static_cast<uint32_t>(buf.size());
  return 1;
}

int32_t lime_natural_compare(const wchar_t* a, const wchar_t* b) {
  if (a == b) {
    return 0;
  }
  if (!a) {
    return -1;
  }
  if (!b) {
    return 1;
  }
  return ::StrCmpLogicalW(a, b);
}

int32_t lime_sort_natural_indices(
    const uint8_t* utf8_buf,
    uint32_t buf_len,
    int32_t count,
    int32_t ascending,
    int32_t* out_indices) {
  if (count == 0) {
    return 1;
  }
  if (count < 0 || !utf8_buf || !out_indices) {
    return 0;
  }

  std::vector<std::wstring> names;
  if (!UnpackUtf8Strings(utf8_buf, buf_len, count, names)) {
    return 0;
  }

  for (int32_t i = 0; i < count; ++i) {
    out_indices[i] = i;
  }

  std::stable_sort(
      out_indices, out_indices + count,
      [&names, ascending](int32_t a, int32_t b) {
        const int cmp = ::StrCmpLogicalW(
            names[static_cast<size_t>(a)].c_str(),
            names[static_cast<size_t>(b)].c_str());
        return ascending != 0 ? (cmp < 0) : (cmp > 0);
      });
  return 1;
}

}  // extern "C"
