// A cmux page push (cmux_shim_page_call) as a process message from the browser process to the page's
// renderer, which runs it in the main frame's main world and answers with a done message.
//
// Why not DevTools: Runtime.callFunctionOn sends the push as one JSON envelope, and Chromium
// transcodes the whole envelope (JSON to CBOR) on its UI thread, the app's main thread, before
// the renderer sees it: 42% of the main thread's busy time in the 2026-11-21 trace of a streaming
// chat. A process message carries the texts as one binary value, so the main thread copies bytes
// and parses nothing; the renderer decodes them (RFD 0226, RFD 0192).
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace cmux_shim {

// Browser to renderer: [0] int id, [1] string function declaration, [2] binary packed texts.
inline constexpr const char kPageCallMessage[] = "cmux.page_call";
// Renderer to browser: [0] int id, [1] bool ran.
inline constexpr const char kPageCallDoneMessage[] = "cmux.page_call.done";

// Texts packed as a 32-bit little-endian byte length then the UTF-8 bytes, one after another.
// Returns false when `size` bytes are not whole texts.
inline bool UnpackPageCallTexts(const uint8_t* bytes, size_t size, std::vector<std::string>* texts) {
  size_t at = 0;
  while (at < size) {
    if (size - at < 4) return false;
    const uint32_t length = static_cast<uint32_t>(bytes[at]) | (static_cast<uint32_t>(bytes[at + 1]) << 8) |
                            (static_cast<uint32_t>(bytes[at + 2]) << 16) | (static_cast<uint32_t>(bytes[at + 3]) << 24);
    at += 4;
    if (size - at < length) return false;
    texts->emplace_back(reinterpret_cast<const char*>(bytes + at), length);
    at += length;
  }
  return true;
}

}  // namespace cmux_shim
