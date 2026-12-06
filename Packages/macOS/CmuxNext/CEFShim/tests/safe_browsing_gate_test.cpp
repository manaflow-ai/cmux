// scripts/cmux-next/test-shim-safe-browsing-cpp.sh
#include <cstdio>
#include <cstdlib>
#include <string>

#include "../src/safe_browsing_gate.h"

using cmux_shim::SafeBrowsingChecksURL;
using Gate = cmux_shim::SafeBrowsingGate<std::string>;

static int failures = 0;

#define EXPECT(condition)                                              \
  do {                                                                 \
    if (!(condition)) {                                                \
      std::fprintf(stderr, "%s:%d: FAILED: %s\n", __FILE__, __LINE__, #condition); \
      ++failures;                                                      \
    }                                                                  \
  } while (0)

int main() {
  // Only a document's load to a web address waits.
  EXPECT(SafeBrowsingChecksURL("http://testsafebrowsing.appspot.com/s/phishing.html"));
  EXPECT(SafeBrowsingChecksURL("HTTPS://example.com/"));
  EXPECT(!SafeBrowsingChecksURL("cmux-page://history/"));
  EXPECT(!SafeBrowsingChecksURL("chrome-extension://abc/popup.html"));
  EXPECT(!SafeBrowsingChecksURL("data:text/html,hi"));
  EXPECT(!SafeBrowsingChecksURL("blob:https://example.com/1"));
  EXPECT(!SafeBrowsingChecksURL("about:blank"));
  EXPECT(!SafeBrowsingChecksURL("http:relative"));
  EXPECT(!SafeBrowsingChecksURL(""));

  Gate gate;
  const int first = gate.Hold("first");
  const int second = gate.Hold("second");
  EXPECT(first != 0 && second != 0 && first != second);
  EXPECT(gate.size() == 2);

  // A refusal hands the callback back once, marked refused.
  std::string callback;
  EXPECT(gate.Take(first, true, &callback) == Gate::Answer::kRefuse);
  EXPECT(callback == "first");
  EXPECT(gate.Take(first, false, &callback) == Gate::Answer::kUnknown);

  // A go-ahead, then nothing waits.
  EXPECT(gate.Take(second, false, &callback) == Gate::Answer::kContinue);
  EXPECT(callback == "second");
  EXPECT(gate.size() == 0);

  // Shutdown releases what still waits; a late answer finds nothing.
  const int late = gate.Hold("late");
  gate.Clear();
  EXPECT(gate.Take(late, false, &callback) == Gate::Answer::kUnknown);

  if (failures) {
    std::fprintf(stderr, "%d failure(s)\n", failures);
    return EXIT_FAILURE;
  }
  std::puts("safe_browsing_gate_test: ok");
  return EXIT_SUCCESS;
}
