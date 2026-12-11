// Checks cmux_shim's frame identifier parse (CEFShim/src/frame_identifier.h):
// CEF writes the renderer's host id in hex, so client 49 is "31-..." and a page
// on it must read 49, not 31 (scripts/cmux-next/test-shim-frame-identifier-cpp.sh).
#include <iostream>
#include <string>

#include "../src/frame_identifier.h"

static int g_cases = 0;
static int g_failures = 0;

static void Expect(const std::string& identifier, int want) {
  ++g_cases;
  const int got = cmux_shim::FrameIdentifierRendererClientId(identifier);
  if (got != want) {
    ++g_failures;
    std::cerr << "FAIL " << identifier << ": got " << got << ", want " << want << "\n";
  }
}

int main() {
  const std::string token = "-0123456789ABCDEF0123456789ABCDEF";
  Expect("31" + token, 49);     // what a NIGHTLY page on --renderer-client-id=49 reports
  Expect("11" + token, 17);
  Expect("A" + token, 10);      // a letter-only host id, which the decimal parse dropped
  Expect("7F" + token, 127);
  Expect("1a" + token, 26);
  Expect("7FFFFFFF" + token, 2147483647);
  Expect("80000000" + token, 0);  // past int
  Expect("123456789" + token, 0); // longer than an int's hex
  Expect("0" + token, 0);
  Expect(token, 0);               // no host id
  Expect("31", 0);                // no dash
  Expect("", 0);
  Expect("G1" + token, 0);
  Expect("-1" + token, 0);
  if (g_failures) {
    std::cerr << g_failures << " of " << g_cases << " frame identifier cases failed\n";
    return 1;
  }
  std::cout << g_cases << " frame identifier cases passed\n";
  return 0;
}
