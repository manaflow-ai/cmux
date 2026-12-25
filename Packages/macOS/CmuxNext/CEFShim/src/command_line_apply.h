// Puts cmux's browser-process switches on Chromium's command line through
// cmux_shim::PlanSwitches (command_line_switches.h), for the in-process
// shim (shim_client.mm) and the Chromium host (browser_host_main.mm).
#pragma once

#include <map>
#include <string>
#include <vector>

#include "include/cef_command_line.h"

#include "command_line_switches.h"

namespace cmux_shim {

// Adds `entries` to `command_line` and removes every sandbox-weakening switch
// and guarded feature, also ones the process was started with. Returns the
// names removed (empty almost always), for the caller's log.
inline std::vector<std::string> ApplySwitches(CefRefPtr<CefCommandLine> command_line,
                                              const std::vector<std::string>& entries) {
  CefCommandLine::SwitchMap present;
  command_line->GetSwitches(present);
  std::vector<Switch> existing;
  existing.reserve(present.size());
  for (const auto& [name, value] : present) existing.push_back({name.ToString(), value.ToString()});
  std::vector<std::string> dropped;
  std::vector<Switch> planned = PlanSwitches(existing, entries, &dropped);

  // Removal needs a rebuilt command line; without one, only additions and
  // changed values are appended, as before the guard.
  bool removes = false;
  for (const Switch& s : existing) {
    bool kept = false;
    for (const Switch& p : planned) kept = kept || p.name == s.name;
    removes = removes || !kept;
  }
  if (removes || !dropped.empty()) {
    CefCommandLine::ArgumentList arguments;
    command_line->GetArguments(arguments);
    command_line->Reset();
    for (const Switch& s : planned) {
      if (s.value.empty()) {
        command_line->AppendSwitch(s.name);
      } else {
        command_line->AppendSwitchWithValue(s.name, s.value);
      }
    }
    for (const CefString& argument : arguments) command_line->AppendArgument(argument);
    return dropped;
  }
  for (const Switch& s : planned) {
    bool same = false;
    for (const Switch& e : existing) same = same || e == s;
    if (same) continue;
    if (s.value.empty()) {
      command_line->AppendSwitch(s.name);
    } else {
      command_line->AppendSwitchWithValue(s.name, s.value);
    }
  }
  return dropped;
}

// Restores Chromium's default `RunTasksByBatches` (8 ms task batching on macOS)
// for child processes (GPU/VizCompositorThread, Renderer, Utility).
//
// CEF's external-message-pump patch disables `RunTasksByBatches` on the browser
// process command line so the browser UI thread respects `--cmux-pump-time-slice-us`
// (2 ms), and Chromium copies `--disable-features` verbatim to every child
// process. Child processes run Chromium's native message pumps (never
// `MessagePumpExternal`), so inheriting `RunTasksByBatches` disabled forces
// VizCompositorThread and Renderer threads to bounce through CFRunLoop after
// every single task instead of batching, hurting 120 Hz scroll frame pacing.
inline bool RestoreChildProcessTaskBatching(CefRefPtr<CefCommandLine> command_line) {
  if (!command_line || !command_line->HasSwitch("disable-features")) return false;
  std::string current = command_line->GetSwitchValue("disable-features").ToString();
  bool removed = false;
  std::string filtered = WithoutFeature(current, "RunTasksByBatches", &removed);
  if (!removed) return false;

  CefCommandLine::SwitchMap present;
  command_line->GetSwitches(present);
  CefCommandLine::ArgumentList arguments;
  command_line->GetArguments(arguments);
  command_line->Reset();
  for (const auto& [name, value] : present) {
    std::string key = name.ToString();
    if (NormalizeSwitchName(key) == "disable-features") {
      if (!filtered.empty()) command_line->AppendSwitchWithValue("disable-features", filtered);
      continue;
    }
    if (value.empty()) {
      command_line->AppendSwitch(key);
    } else {
      command_line->AppendSwitchWithValue(key, value);
    }
  }
  for (const CefString& argument : arguments) command_line->AppendArgument(argument);
  return true;
}

}  // namespace cmux_shim
