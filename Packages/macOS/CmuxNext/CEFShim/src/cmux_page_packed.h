// Packed cmux-page:// files (CMUX-570, app size), with no CEF (scripts/cmux-next/test-cmux-page-path-cpp.sh
// compiles this header alone, with zlib). The app build stores the viewers' lazy chunks
// (markdown-viewer/webviews-app/{chunks,assets} and agent-pane/chunks) as `<name>.deflate` or
// consolidated into a sibling `chunks.pack` (CMUXPK01) indexed raw-DEFLATE archive
// (scripts/cmux-next/pack-webviews-chunks.py), and the pages' `__shared` scripts the same way
// (webviews/scripts/pages/pack-pages.mjs). A request for a file the folder does not hold is served
// from its packed copy beside it, inflated in memory (shim_page_scheme.mm), as the app's own handler
// does for WebKit and the live web loop (CmuxNextPages PagePackedFile.swift). The file itself, when it
// is there, always wins.
#ifndef CMUX_SHIM_CMUX_PAGE_PACKED_H_
#define CMUX_SHIM_CMUX_PAGE_PACKED_H_

#ifdef __APPLE__
#include <dlfcn.h>
#endif
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <zlib.h>

#include <algorithm>
#include <string>

#include "cmux_page_path.h"

namespace cmux_shim {

// The suffix of a raw-DEFLATE packed file (pack-webviews-chunks.py SUFFIX, pack-pages.mjs
// PACKED_SUFFIX, PagePackedFile.suffix).
inline constexpr char kPackedPageSuffix[] = ".deflate";
// The suffix of an XZ/LZMA2 packed file (pack-webviews-chunks.py XZ_SUFFIX, PagePackedFile.xzSuffix).
inline constexpr char kPackedPageXzSuffix[] = ".xz";
// Consolidated indexed raw-DEFLATE/XZ archive (pack-webviews-chunks.py ARCHIVE_NAME, PagePackedFile.archiveName).
inline constexpr char kPackedArchiveName[] = "chunks.pack";
inline constexpr char kPackedArchiveMagic[8] = {'C', 'M', 'U', 'X', 'P', 'K', '0', '1'};
inline constexpr char kPackedArchiveV2Magic[8] = {'C', 'M', 'U', 'X', 'P', 'K', '0', '2'};
inline constexpr size_t kPackedArchiveHeaderBytes = 12;
inline constexpr size_t kPackedArchiveEntryBytes = 16;
inline constexpr size_t kPackedArchiveV2HeaderBytes = 16;
inline constexpr size_t kPackedArchiveV2EntryBytes = 20;
inline constexpr size_t kPackedArchiveV2BlockBytes = 8;
inline constexpr uint32_t kPackedArchiveV2StandaloneDeflate = 0xFFFFFFFFu;
inline constexpr uint32_t kPackedArchiveV2StandaloneXz = 0xFFFFFFFEu;
inline constexpr size_t kPackedArchiveMaxNameBytes = 1024;
// The largest file a packed copy may inflate to (the largest chunk is about 3.6 MB): a broken or
// hostile copy ends as a 404, never as an allocation without bound.
inline constexpr size_t kPackedPageMaxBytes = 64u << 20;
// The largest packed copy read.
inline constexpr size_t kPackedPageMaxStoredBytes = 32u << 20;

namespace packed_detail {

inline uint32_t ReadLE32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

struct FileCloser {
  FILE* file = nullptr;
  ~FileCloser() {
    if (file) fclose(file);
  }
};

inline bool EndsWith(const std::string& text, const char* suffix, size_t suffix_len) {
  return text.size() >= suffix_len && text.compare(text.size() - suffix_len, suffix_len, suffix) == 0;
}

struct CompressionStream {
  uint8_t* dst_ptr = nullptr;
  size_t dst_size = 0;
  const uint8_t* src_ptr = nullptr;
  size_t src_size = 0;
  void* state = nullptr;
};

struct LibCompression {
  using InitFn = int (*)(CompressionStream*, int, int);
  using ProcessFn = int (*)(CompressionStream*, int);
  using DestroyFn = int (*)(CompressionStream*);

  InitFn init = nullptr;
  ProcessFn process = nullptr;
  DestroyFn destroy = nullptr;

  bool ready() const { return init && process && destroy; }
};

inline const LibCompression& LoadLibCompression() {
  // Loaded dynamically via dlopen so standalone test harnesses (test-cmux-page-path-cpp.sh) need no
  // extra linker flags; /usr/lib/libcompression.dylib ships in macOS since OS X 10.11.
  static const LibCompression kLib = []() {
    LibCompression lib;
#ifdef __APPLE__
    void* handle = dlopen("/usr/lib/libcompression.dylib", RTLD_LAZY);
    if (!handle) return lib;
    auto init = reinterpret_cast<LibCompression::InitFn>(dlsym(handle, "compression_stream_init"));
    auto process = reinterpret_cast<LibCompression::ProcessFn>(dlsym(handle, "compression_stream_process"));
    auto destroy = reinterpret_cast<LibCompression::DestroyFn>(dlsym(handle, "compression_stream_destroy"));
    if (!init || !process || !destroy) {
      dlclose(handle);
      return lib;
    }
    lib.init = init;
    lib.process = process;
    lib.destroy = destroy;
#endif
    return lib;
  }();
  return kLib;
}

inline bool LookupArchiveEntry(FILE* file, uint64_t file_len, uint64_t count, uint64_t table_end,
                               const std::string& entry_name, std::string* stored) {
  if (entry_name.empty() || entry_name.size() > kPackedArchiveMaxNameBytes) return false;
  uint64_t lo = 0;
  uint64_t hi = count;
  uint8_t rec[kPackedArchiveEntryBytes];
  std::string name_buf;
  while (lo < hi) {
    const uint64_t mid = lo + (hi - lo) / 2;
    const uint64_t rec_off = kPackedArchiveHeaderBytes + mid * kPackedArchiveEntryBytes;
    if (fseeko(file, static_cast<off_t>(rec_off), SEEK_SET) != 0) return false;
    if (fread(rec, 1, sizeof(rec), file) != sizeof(rec)) return false;
    const uint64_t name_off = ReadLE32(rec);
    const uint64_t name_len = ReadLE32(rec + 4);
    if (name_off < table_end || name_len > kPackedArchiveMaxNameBytes || name_off > file_len ||
        name_len > file_len - name_off) {
      return false;
    }
    name_buf.resize(static_cast<size_t>(name_len));
    if (name_len > 0) {
      if (fseeko(file, static_cast<off_t>(name_off), SEEK_SET) != 0) return false;
      if (fread(&name_buf[0], 1, static_cast<size_t>(name_len), file) != static_cast<size_t>(name_len)) {
        return false;
      }
    }
    const size_t shared = std::min(name_buf.size(), entry_name.size());
    int cmp = shared > 0 ? memcmp(name_buf.data(), entry_name.data(), shared) : 0;
    if (cmp == 0 && name_buf.size() != entry_name.size()) {
      cmp = name_buf.size() < entry_name.size() ? -1 : 1;
    }
    if (cmp == 0) {
      const uint64_t data_off = ReadLE32(rec + 8);
      const uint64_t data_len = ReadLE32(rec + 12);
      if (data_off < table_end || data_len > kPackedPageMaxStoredBytes || data_off > file_len ||
          data_len > file_len - data_off) {
        return false;
      }
      stored->assign(static_cast<size_t>(data_len), '\0');
      if (data_len > 0) {
        if (fseeko(file, static_cast<off_t>(data_off), SEEK_SET) != 0) return false;
        if (fread(&(*stored)[0], 1, static_cast<size_t>(data_len), file) != static_cast<size_t>(data_len)) {
          return false;
        }
      }
      return true;
    } else if (cmp < 0) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return false;
}

}  // namespace packed_detail

// For a request ResolvePagePath answers 404: the packed copy of the file `url_path` names, by the same
// rules (below the real root, no escape, a regular file). Checks `<name>.deflate` then `<name>.xz`.
// Its real name must be the file's name plus the suffix (a link may not make it stand for a file of
// another name), and that name must have a type in the MIME table: writes the packed copy's real path
// and the file's MIME type and returns true. False otherwise, with both outputs empty.
inline bool ResolvePackedPagePath(const std::string& root, const std::string& url_path, std::string* packed,
                                  std::string* mime) {
  packed->clear();
  mime->clear();
  std::string decoded;
  if (!page_detail::PercentDecode(url_path, &decoded)) return false;
  const size_t slash = decoded.rfind('/');
  if (slash == std::string::npos) return false;
  std::string name = decoded.substr(slash + 1);
  if (name.empty()) name = "index.html";
  const char* type = PageMimeType(name);
  if (!type) return false;
  for (const char* suffix : {kPackedPageSuffix, kPackedPageXzSuffix}) {
    std::string real;
    if (!page_detail::ResolvePageFile(root, url_path, suffix, &real)) continue;
    const std::string want = "/" + name + suffix;
    if (real.size() <= want.size() || real.compare(real.size() - want.size(), want.size(), want) != 0) continue;
    *packed = real;
    *mime = type;
    return true;
  }
  return false;
}

// For a request neither ResolvePagePath nor ResolvePackedPagePath found: a sibling `chunks.pack`
// archive in the requested file's directory (below the real root, same resolved directory, regular
// file, requested filename has a MIME type in the table and is not itself `.deflate` or `chunks.pack`).
inline bool ResolvePackedArchivePagePath(const std::string& root, const std::string& url_path, std::string* archive,
                                         std::string* entry_name, std::string* mime) {
  archive->clear();
  entry_name->clear();
  mime->clear();
  if (url_path.empty() || url_path[0] != '/') return false;
  std::string decoded;
  if (!page_detail::PercentDecode(url_path, &decoded)) return false;
  if (decoded.find('\\') != std::string::npos) return false;

  std::vector<std::string> parts;
  size_t start = 1;
  while (start <= decoded.size()) {
    size_t slash = decoded.find('/', start);
    std::string part = decoded.substr(start, slash == std::string::npos ? std::string::npos : slash - start);
    if (part == "." || part == "..") return false;
    if (!part.empty()) parts.push_back(std::move(part));
    if (slash == std::string::npos) break;
    start = slash + 1;
  }
  if (decoded.back() == '/') parts.push_back("index.html");
  if (parts.empty()) return false;

  const std::string name = parts.back();
  if (name.empty() || name == kPackedArchiveName ||
      packed_detail::EndsWith(name, kPackedPageSuffix, sizeof(kPackedPageSuffix) - 1) ||
      packed_detail::EndsWith(name, kPackedPageXzSuffix, sizeof(kPackedPageXzSuffix) - 1)) {
    return false;
  }
  const char* type = PageMimeType(name);
  if (!type) return false;

  std::string parent_rel;
  for (size_t i = 0; i + 1 < parts.size(); ++i) {
    if (!parent_rel.empty()) parent_rel.push_back('/');
    parent_rel += parts[i];
  }
  const std::string archive_url =
      parent_rel.empty() ? (std::string("/") + kPackedArchiveName) : ("/" + parent_rel + "/" + kPackedArchiveName);
  std::string real_archive;
  if (!page_detail::ResolvePageFile(root, archive_url, "", &real_archive)) return false;

  // Containment: chunks.pack must live in the exact resolved parent directory (never a symlink to
  // another folder or another file name, even inside `root`).
  std::string real_root;
  if (!page_detail::RealPath(root, &real_root)) return false;
  std::string real_parent;
  const std::string parent_path = parent_rel.empty() ? real_root : (real_root + "/" + parent_rel);
  if (!page_detail::RealPath(parent_path, &real_parent)) return false;
  const std::string expected_archive =
      (real_parent == "/" ? "/" : (real_parent + "/")) + std::string(kPackedArchiveName);
  if (real_archive != expected_archive) return false;

  *archive = real_archive;
  *entry_name = name;
  *mime = type;
  return true;
}

// Inflates raw DEFLATE (RFC 1951, no zlib header: node's deflateRawSync, Python's wbits -15) into
// *out. False for a stream that is broken, does not end, has bytes after its end, or inflates past
// `max` bytes (*out is then empty).
inline bool InflateRawPage(const std::string& stored, std::string* out, size_t max = kPackedPageMaxBytes) {
  out->clear();
  z_stream stream{};
  if (inflateInit2(&stream, -15) != Z_OK) return false;
  stream.next_in = reinterpret_cast<Bytef*>(const_cast<char*>(stored.data()));
  stream.avail_in = static_cast<uInt>(stored.size());
  // Text inflates about three to four times; start there and double.
  std::string buffer(std::min(max, std::max<size_t>(stored.size() * 4, 4096)), '\0');
  size_t produced = 0;
  int status = Z_OK;
  while (true) {
    if (produced == buffer.size()) {
      if (buffer.size() >= max) break;
      buffer.resize(std::min(max, buffer.size() * 2));
    }
    stream.next_out = reinterpret_cast<Bytef*>(&buffer[produced]);
    stream.avail_out = static_cast<uInt>(buffer.size() - produced);
    status = inflate(&stream, Z_NO_FLUSH);
    produced = buffer.size() - stream.avail_out;
    if (status != Z_OK) break;
    if (stream.avail_in == 0 && stream.avail_out != 0) break;  // input ran out before the end
  }
  const bool ok = status == Z_STREAM_END && stream.avail_in == 0;
  inflateEnd(&stream);
  if (!ok) return false;
  buffer.resize(produced);
  *out = std::move(buffer);
  return true;
}

// Decompresses an XZ/LZMA2 stream (Python `lzma.FORMAT_XZ`, Apple Compression's COMPRESSION_LZMA)
// into *out. False for a stream that is empty, broken, truncated, has trailing bytes, or expands
// past `max` bytes (*out is then empty).
inline bool DecompressXZPage(const std::string& stored, std::string* out, size_t max = kPackedPageMaxBytes) {
  out->clear();
  if (stored.empty()) return false;
  const packed_detail::LibCompression& lib = packed_detail::LoadLibCompression();
  if (!lib.ready()) return false;

  constexpr int kCompressionStreamDecode = 1;
  constexpr int kCompressionLzma = 0x306;
  constexpr int kCompressionStreamFinalize = 1;
  constexpr int kCompressionStatusOk = 0;
  constexpr int kCompressionStatusEnd = 1;

  packed_detail::CompressionStream stream{};
  if (lib.init(&stream, kCompressionStreamDecode, kCompressionLzma) != kCompressionStatusOk) return false;
  struct StreamGuard {
    packed_detail::CompressionStream* s;
    packed_detail::LibCompression::DestroyFn destroy;
    ~StreamGuard() { destroy(s); }
  } guard{&stream, lib.destroy};

  stream.src_ptr = reinterpret_cast<const uint8_t*>(stored.data());
  stream.src_size = stored.size();

  std::string buffer;
  buffer.reserve(std::min(max, std::max<size_t>(stored.size() * 4, 4096)));
  uint8_t chunk[64 * 1024];
  while (true) {
    stream.dst_ptr = chunk;
    stream.dst_size = sizeof(chunk);
    const size_t src_before = stream.src_size;
    const int status = lib.process(&stream, kCompressionStreamFinalize);
    const size_t written = sizeof(chunk) - stream.dst_size;
    if (written > max || buffer.size() > max - written) return false;
    buffer.append(reinterpret_cast<const char*>(chunk), written);
    if (status == kCompressionStatusEnd) {
      if (stream.src_size != 0) return false;
      *out = std::move(buffer);
      return true;
    }
    if (status != kCompressionStatusOk) return false;
    if (written == 0 && stream.src_size == src_before) return false;
  }
}

// Reads the packed copy `path` (ResolvePackedPagePath) and decompresses it into *out.
inline bool ReadPackedPage(const std::string& path, std::string* out) {
  out->clear();
  packed_detail::FileCloser closer{fopen(path.c_str(), "rb")};
  if (!closer.file) return false;
  std::string stored;
  char chunk[64 * 1024];
  size_t read = 0;
  bool ok = true;
  while ((read = fread(chunk, 1, sizeof(chunk), closer.file)) > 0) {
    if (stored.size() + read > kPackedPageMaxStoredBytes) {
      ok = false;
      break;
    }
    stored.append(chunk, read);
  }
  if (ferror(closer.file)) ok = false;
  if (!ok) return false;
  if (packed_detail::EndsWith(path, kPackedPageXzSuffix, sizeof(kPackedPageXzSuffix) - 1)) {
    return DecompressXZPage(stored, out);
  }
  return InflateRawPage(stored, out);
}

// Stateless O(log N) binary search over a CMUXPK02 solid-block/standalone `chunks.pack` archive.
inline bool ReadPackedArchivePageV2(FILE* file, uint64_t file_len, const uint8_t header[kPackedArchiveV2HeaderBytes],
                                    const std::string& entry_name, std::string* out) {
  const uint64_t count = packed_detail::ReadLE32(header + 8);
  const uint64_t block_count = packed_detail::ReadLE32(header + 12);
  if (count == 0 || count > (file_len - kPackedArchiveV2HeaderBytes) / kPackedArchiveV2EntryBytes) return false;
  const uint64_t entries_end = kPackedArchiveV2HeaderBytes + count * kPackedArchiveV2EntryBytes;
  if (block_count > (file_len - entries_end) / kPackedArchiveV2BlockBytes) return false;
  const uint64_t tables_end = entries_end + block_count * kPackedArchiveV2BlockBytes;

  uint64_t lo = 0;
  uint64_t hi = count;
  std::string name_buf;
  while (lo < hi) {
    const uint64_t mid = lo + (hi - lo) / 2;
    const uint64_t rec_off = kPackedArchiveV2HeaderBytes + mid * kPackedArchiveV2EntryBytes;
    if (fseeko(file, static_cast<off_t>(rec_off), SEEK_SET) != 0) return false;
    uint8_t rec[kPackedArchiveV2EntryBytes];
    if (fread(rec, 1, sizeof(rec), file) != sizeof(rec)) return false;

    const uint64_t name_off = packed_detail::ReadLE32(rec);
    const uint64_t name_len = packed_detail::ReadLE32(rec + 4);
    if (name_off < tables_end || name_len > kPackedArchiveMaxNameBytes || name_len > file_len - name_off) {
      return false;
    }
    name_buf.resize(static_cast<size_t>(name_len));
    if (name_len > 0) {
      if (fseeko(file, static_cast<off_t>(name_off), SEEK_SET) != 0) return false;
      if (fread(&name_buf[0], 1, static_cast<size_t>(name_len), file) != static_cast<size_t>(name_len)) return false;
    }
    const int cmp = name_buf.compare(entry_name);
    if (cmp == 0) {
      const uint32_t block_idx = packed_detail::ReadLE32(rec + 8);
      const uint64_t data_off = packed_detail::ReadLE32(rec + 12);
      const uint64_t data_len = packed_detail::ReadLE32(rec + 16);
      if (block_idx == kPackedArchiveV2StandaloneDeflate || block_idx == kPackedArchiveV2StandaloneXz) {
        if (data_off < tables_end || data_len > kPackedPageMaxStoredBytes || data_len > file_len - data_off) {
          return false;
        }
        std::string stored;
        stored.resize(static_cast<size_t>(data_len));
        if (data_len > 0) {
          if (fseeko(file, static_cast<off_t>(data_off), SEEK_SET) != 0) return false;
          if (fread(&stored[0], 1, static_cast<size_t>(data_len), file) != static_cast<size_t>(data_len)) return false;
        }
        return block_idx == kPackedArchiveV2StandaloneXz ? DecompressXZPage(stored, out)
                                                         : InflateRawPage(stored, out);
      }
      if (static_cast<uint64_t>(block_idx) >= block_count) return false;
      const uint64_t blk_rec_off = entries_end + static_cast<uint64_t>(block_idx) * kPackedArchiveV2BlockBytes;
      if (fseeko(file, static_cast<off_t>(blk_rec_off), SEEK_SET) != 0) return false;
      uint8_t brec[kPackedArchiveV2BlockBytes];
      if (fread(brec, 1, sizeof(brec), file) != sizeof(brec)) return false;
      const uint64_t block_off = packed_detail::ReadLE32(brec);
      const uint64_t block_len = packed_detail::ReadLE32(brec + 4);
      if (block_off < tables_end || block_len == 0 || block_len > kPackedPageMaxStoredBytes ||
          block_len > file_len - block_off) {
        return false;
      }
      std::string stored;
      stored.resize(static_cast<size_t>(block_len));
      if (fseeko(file, static_cast<off_t>(block_off), SEEK_SET) != 0) return false;
      if (fread(&stored[0], 1, static_cast<size_t>(block_len), file) != static_cast<size_t>(block_len)) return false;
      std::string block_raw;
      if (!DecompressXZPage(stored, &block_raw)) return false;
      if (data_off > block_raw.size() || data_len > block_raw.size() - data_off) return false;
      out->assign(block_raw.data() + static_cast<size_t>(data_off), static_cast<size_t>(data_len));
      return true;
    }
    if (cmp < 0) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return false;
}

// Stateless O(log N) binary search over a CMUXPK01/CMUXPK02 `chunks.pack` archive and XZ/raw-DEFLATE decode.
inline bool ReadPackedArchivePage(const std::string& archive_path, const std::string& entry_name, std::string* out) {
  out->clear();
  if (entry_name.empty() || entry_name.size() > kPackedArchiveMaxNameBytes) return false;
  packed_detail::FileCloser closer{fopen(archive_path.c_str(), "rb")};
  if (!closer.file) return false;
  if (fseeko(closer.file, 0, SEEK_END) != 0) return false;
  const off_t end_off = ftello(closer.file);
  if (end_off < static_cast<off_t>(kPackedArchiveHeaderBytes)) return false;
  const uint64_t file_len = static_cast<uint64_t>(end_off);
  if (fseeko(closer.file, 0, SEEK_SET) != 0) return false;

  uint8_t magic[8];
  if (fread(magic, 1, sizeof(magic), closer.file) != sizeof(magic)) return false;
  if (fseeko(closer.file, 0, SEEK_SET) != 0) return false;

  if (memcmp(magic, kPackedArchiveV2Magic, sizeof(kPackedArchiveV2Magic)) == 0) {
    if (file_len < kPackedArchiveV2HeaderBytes) return false;
    uint8_t header[kPackedArchiveV2HeaderBytes];
    if (fread(header, 1, sizeof(header), closer.file) != sizeof(header)) return false;
    return ReadPackedArchivePageV2(closer.file, file_len, header, entry_name, out);
  }
  if (memcmp(magic, kPackedArchiveMagic, sizeof(kPackedArchiveMagic)) != 0) return false;

  uint8_t header[kPackedArchiveHeaderBytes];
  if (fread(header, 1, sizeof(header), closer.file) != sizeof(header)) return false;
  const uint64_t count = packed_detail::ReadLE32(header + 8);
  if (count == 0 || count > (file_len - kPackedArchiveHeaderBytes) / kPackedArchiveEntryBytes) return false;
  const uint64_t table_end = kPackedArchiveHeaderBytes + count * kPackedArchiveEntryBytes;

  std::string stored;
  if (packed_detail::LookupArchiveEntry(closer.file, file_len, count, table_end,
                                        entry_name + kPackedPageXzSuffix, &stored)) {
    return DecompressXZPage(stored, out);
  }
  if (packed_detail::LookupArchiveEntry(closer.file, file_len, count, table_end, entry_name, &stored)) {
    return InflateRawPage(stored, out);
  }
  return false;
}

}  // namespace cmux_shim

#endif  // CMUX_SHIM_CMUX_PAGE_PACKED_H_
