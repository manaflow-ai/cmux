// The renderer a CEF frame identifier names. No CEF needed, so
// CEFShim/tests/frame_identifier_test.cpp compiles it alone
// (scripts/cmux-next/test-shim-frame-identifier-cpp.sh).
#pragma once

#include <string>

namespace cmux_shim {

// A frame identifier is "<render process host id in upper-case hex>-<frame token>"
// (CEF libcef/common/frame_util.cc MakeFrameIdentifier: "%X-%s"; ParseFrameIdentifier
// reads it back with HexStringToInt). The host id is the renderer's decimal
// `--renderer-client-id`, so `cmux app renderers` matches a page to its process
// through it. 0 when the identifier names no renderer.
inline int FrameIdentifierRendererClientId(const std::string& identifier) {
  const size_t dash = identifier.find('-');
  if (dash == std::string::npos || dash == 0 || dash > 8) return 0;
  long long id = 0;
  for (size_t i = 0; i < dash; ++i) {
    const char c = identifier[i];
    int digit;
    if (c >= '0' && c <= '9') digit = c - '0';
    else if (c >= 'A' && c <= 'F') digit = c - 'A' + 10;
    else if (c >= 'a' && c <= 'f') digit = c - 'a' + 10;
    else return 0;
    id = id * 16 + digit;
  }
  return id > 0 && id <= 0x7fffffff ? static_cast<int>(id) : 0;
}

}  // namespace cmux_shim
