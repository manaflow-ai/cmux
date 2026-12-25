// CEF subprocess (renderer, GPU, utility, plugin, alerts). The same binary is
// copied into every "<App> Helper (Kind).app" bundle by
// scripts/cmux-next/embed-cef.sh. It enters the sandbox before loading CEF.
//
// Calls the CEF C API directly (with the same cef_api_hash version handshake as
// CefExecuteProcess) so -dead_strip drops libcef_dll_wrapper's C++ wrapper
// graph (CefAppCppToC, CefRenderProcessHandlerCppToC, CefV8*, CefFrame*, etc.)
// from all five helper bundles.

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <map>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "include/capi/cef_app_capi.h"
#include "include/capi/cef_command_line_capi.h"
#include "include/capi/cef_frame_capi.h"
#include "include/capi/cef_process_message_capi.h"
#include "include/capi/cef_render_process_handler_capi.h"
#include "include/capi/cef_scheme_capi.h"
#include "include/capi/cef_v8_capi.h"
#include "include/capi/cef_values_capi.h"
#include "include/cef_api_hash.h"
#include "include/cef_sandbox_mac.h"
#include "include/internal/cef_string.h"
#include "include/internal/cef_string_list.h"
#include "include/internal/cef_string_map.h"
#include "include/wrapper/cef_library_loader.h"

#include "cmux_page_path.h"
#include "command_line_switches.h"
#include "helper_signal_policy.h"
#include "page_call.h"

namespace {

// Keep custom scheme options identical to page_scheme_registration.h.
static_assert(cmux_shim::page_scheme_option::kStandard == CEF_SCHEME_OPTION_STANDARD);
static_assert(cmux_shim::page_scheme_option::kSecure == CEF_SCHEME_OPTION_SECURE);
static_assert(cmux_shim::page_scheme_option::kCorsEnabled == CEF_SCHEME_OPTION_CORS_ENABLED);
static_assert(cmux_shim::page_scheme_option::kFetchEnabled == CEF_SCHEME_OPTION_FETCH_ENABLED);
static_assert(cmux_shim::page_scheme_option::kCodeCache > CEF_SCHEME_OPTION_FETCH_ENABLED);
#ifdef CMUX_CEF_SCHEME_OPTION_CODE_CACHE
static_assert(cmux_shim::page_scheme_option::kCodeCache == CMUX_CEF_SCHEME_OPTION_CODE_CACHE);
#endif

static_assert(offsetof(cef_app_t, base) == 0);
static_assert(offsetof(cef_render_process_handler_t, base) == 0);

// Owning smart pointer for CEF C API ref-counted structs (`T` starts with
// `cef_base_ref_counted_t base`). Adopts an already-owned reference on
// construction; use `release()` to transfer ownership to a CEF C API call or
// `take_ref()` to pass an additional owned reference while keeping `this`.
template <typename T>
class CefRef {
 public:
  CefRef() = default;
  explicit CefRef(T* ptr) : ptr_(ptr) {}
  CefRef(const CefRef& other) : ptr_(other.ptr_) { AddRef(ptr_); }
  CefRef(CefRef&& other) noexcept : ptr_(other.ptr_) { other.ptr_ = nullptr; }
  ~CefRef() { Release(ptr_); }

  CefRef& operator=(const CefRef& other) {
    if (this != &other) {
      AddRef(other.ptr_);
      Release(ptr_);
      ptr_ = other.ptr_;
    }
    return *this;
  }

  CefRef& operator=(CefRef&& other) noexcept {
    if (this != &other) {
      Release(ptr_);
      ptr_ = other.ptr_;
      other.ptr_ = nullptr;
    }
    return *this;
  }

  T* get() const { return ptr_; }
  T* operator->() const { return ptr_; }
  explicit operator bool() const { return ptr_ != nullptr; }

  T* release() {
    T* p = ptr_;
    ptr_ = nullptr;
    return p;
  }

  T* take_ref() const {
    AddRef(ptr_);
    return ptr_;
  }

 private:
  static void AddRef(T* p) {
    if (p && p->base.add_ref) p->base.add_ref(&p->base);
  }
  static void Release(T* p) {
    if (p && p->base.release) p->base.release(&p->base);
  }

  T* ptr_ = nullptr;
};

class CefStr {
 public:
  CefStr() = default;
  explicit CefStr(std::string_view utf8) {
    if (!utf8.empty()) cef_string_from_utf8(utf8.data(), utf8.size(), &str_);
  }
  CefStr(const CefStr&) = delete;
  CefStr& operator=(const CefStr&) = delete;
  ~CefStr() { cef_string_clear(&str_); }

  const cef_string_t* get() const { return &str_; }
  cef_string_t* mutable_get() { return &str_; }

 private:
  cef_string_t str_ = {};
};

std::string ToStdString(const cef_string_t* str) {
  if (!str || !str->str || str->length == 0) return {};
  cef_string_utf8_t utf8 = {};
  if (!cef_string_to_utf8(str->str, str->length, &utf8)) return {};
  std::string out(utf8.str ? utf8.str : "", utf8.length);
  cef_string_utf8_clear(&utf8);
  return out;
}

std::string ConsumeUserFreeString(cef_string_userfree_t str) {
  if (!str) return {};
  std::string out = ToStdString(str);
  cef_string_userfree_free(str);
  return out;
}

template <typename Self>
void InitRefCountedBase(cef_base_ref_counted_t* base, size_t struct_size) {
  base->size = struct_size;
  base->add_ref = [](cef_base_ref_counted_t* b) {
    reinterpret_cast<Self*>(b)->ref_count.fetch_add(1, std::memory_order_relaxed);
  };
  base->release = [](cef_base_ref_counted_t* b) -> int {
    auto* self = reinterpret_cast<Self*>(b);
    if (self->ref_count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
      delete self;
      return 1;
    }
    return 0;
  };
  base->has_one_ref = [](cef_base_ref_counted_t* b) -> int {
    return reinterpret_cast<Self*>(b)->ref_count.load(std::memory_order_acquire) == 1 ? 1 : 0;
  };
  base->has_at_least_one_ref = [](cef_base_ref_counted_t* b) -> int {
    return reinterpret_cast<Self*>(b)->ref_count.load(std::memory_order_acquire) >= 1 ? 1 : 0;
  };
}

// Restores Chromium's default `RunTasksByBatches` (8 ms task batching on macOS)
// for child processes, mirroring cmux_shim::RestoreChildProcessTaskBatching in
// command_line_apply.h via the C API.
bool RestoreChildProcessTaskBatching(cef_command_line_t* command_line) {
  if (!command_line || !command_line->has_switch || !command_line->get_switch_value ||
      !command_line->get_switches || !command_line->get_arguments || !command_line->reset ||
      !command_line->append_switch || !command_line->append_switch_with_value ||
      !command_line->append_argument) {
    return false;
  }
  CefStr disable_key("disable-features");
  if (!command_line->has_switch(command_line, disable_key.get())) return false;
  std::string current = ConsumeUserFreeString(command_line->get_switch_value(command_line, disable_key.get()));
  bool removed = false;
  std::string filtered = cmux_shim::WithoutFeature(current, "RunTasksByBatches", &removed);
  if (!removed) return false;

  cef_string_map_t switches = cef_string_map_alloc();
  if (!switches) return false;
  std::vector<std::pair<std::string, std::string>> present;
  command_line->get_switches(command_line, switches);
  const size_t switch_count = cef_string_map_size(switches);
  present.reserve(switch_count);
  for (size_t i = 0; i < switch_count; ++i) {
    CefStr key;
    CefStr value;
    if (cef_string_map_key(switches, i, key.mutable_get()) &&
        cef_string_map_value(switches, i, value.mutable_get())) {
      present.emplace_back(ToStdString(key.get()), ToStdString(value.get()));
    }
  }
  cef_string_map_free(switches);

  cef_string_list_t arg_list = cef_string_list_alloc();
  if (!arg_list) return false;
  std::vector<std::string> arguments;
  command_line->get_arguments(command_line, arg_list);
  const size_t arg_count = cef_string_list_size(arg_list);
  arguments.reserve(arg_count);
  for (size_t i = 0; i < arg_count; ++i) {
    CefStr arg;
    if (cef_string_list_value(arg_list, i, arg.mutable_get())) {
      arguments.push_back(ToStdString(arg.get()));
    }
  }
  cef_string_list_free(arg_list);

  command_line->reset(command_line);
  for (const auto& [name, value] : present) {
    if (cmux_shim::NormalizeSwitchName(name) == "disable-features") {
      if (!filtered.empty()) {
        CefStr f(filtered);
        command_line->append_switch_with_value(command_line, disable_key.get(), f.get());
      }
      continue;
    }
    CefStr k(name);
    if (value.empty()) {
      command_line->append_switch(command_line, k.get());
    } else {
      CefStr v(value);
      command_line->append_switch_with_value(command_line, k.get(), v.get());
    }
  }
  for (const std::string& argument : arguments) {
    CefStr a(argument);
    command_line->append_argument(command_line, a.get());
  }
  return true;
}

// Runs cmux page pushes (cmux_shim_page_call) in the renderer: the browser
// process sends their texts as bytes, and this decodes them and calls the push
// function here, not on the app's main thread (page_call.h).
struct PageCallHandler {
  cef_render_process_handler_t cef = {};
  std::atomic<int> ref_count{1};

  // A main frame's context and the push functions compiled in it. Pages share
  // a renderer, so one per frame.
  struct Frame {
    CefRef<cef_v8_context_t> context;
    std::map<std::string, CefRef<cef_v8_value_t>> functions;
  };

  std::map<std::string, Frame> frames;

  PageCallHandler() {
    InitRefCountedBase<PageCallHandler>(&cef.base, sizeof(cef_render_process_handler_t));
    cef.on_context_released = &OnContextReleased;
    cef.on_process_message_received = &OnProcessMessageReceived;
  }

  static int CEF_CALLBACK OnProcessMessageReceived(cef_render_process_handler_t* self_raw,
                                                   cef_browser_t* browser_raw,
                                                   cef_frame_t* frame_raw,
                                                   cef_process_id_t source,
                                                   cef_process_message_t* message_raw) {
    CefRef<cef_browser_t> browser(browser_raw);
    CefRef<cef_frame_t> frame(frame_raw);
    CefRef<cef_process_message_t> message(message_raw);
    if (!self_raw || !frame || !message || source != PID_BROWSER) return 0;
    const std::string name =
        message->get_name ? ConsumeUserFreeString(message->get_name(message.get())) : std::string();
    if (name != cmux_shim::kPageCallMessage) return 0;

    CefRef<cef_list_value_t> args(message->get_argument_list ? message->get_argument_list(message.get()) : nullptr);
    const size_t arg_count = (args && args->get_size) ? args->get_size(args.get()) : 0;
    const int id = (arg_count > 0 && args->get_int) ? args->get_int(args.get(), 0) : 0;
    bool ran = false;
    if (arg_count >= 3 && args->get_string && args->get_binary) {
      const std::string declaration = ConsumeUserFreeString(args->get_string(args.get(), 1));
      CefRef<cef_binary_value_t> packed(args->get_binary(args.get(), 2));
      ran = reinterpret_cast<PageCallHandler*>(self_raw)->Run(frame.get(), declaration, packed.get());
    }

    CefStr done_name(cmux_shim::kPageCallDoneMessage);
    CefRef<cef_process_message_t> done(cef_process_message_create(done_name.get()));
    if (done) {
      if (done->get_argument_list) {
        CefRef<cef_list_value_t> done_args(done->get_argument_list(done.get()));
        if (done_args) {
          if (done_args->set_int) done_args->set_int(done_args.get(), 0, id);
          if (done_args->set_bool) done_args->set_bool(done_args.get(), 1, ran ? 1 : 0);
        }
      }
      if (frame->send_process_message) {
        frame->send_process_message(frame.get(), PID_BROWSER, done.release());
      }
    }
    return 1;
  }

  static void CEF_CALLBACK OnContextReleased(cef_render_process_handler_t* self_raw,
                                             cef_browser_t* browser_raw,
                                             cef_frame_t* frame_raw,
                                             cef_v8_context_t* context_raw) {
    CefRef<cef_browser_t> browser(browser_raw);
    CefRef<cef_frame_t> frame(frame_raw);
    CefRef<cef_v8_context_t> context(context_raw);
    if (!self_raw || !frame || !context || !frame->get_identifier) return;
    auto* self = reinterpret_cast<PageCallHandler*>(self_raw);
    auto found = self->frames.find(ConsumeUserFreeString(frame->get_identifier(frame.get())));
    if (found != self->frames.end() && found->second.context && found->second.context->is_same &&
        found->second.context->is_same(found->second.context.get(), context.take_ref())) {
      self->frames.erase(found);
    }
  }

  // Calls `declaration` with the texts as one array argument in the frame's
  // main world. One function per declaration text and context, so a push
  // compiles no new script (RFD 0062).
  bool Run(cef_frame_t* frame, const std::string& declaration, cef_binary_value_t* packed) {
    if (!frame || !frame->is_main || !frame->is_main(frame) || !packed) return false;
    const size_t size = packed->get_size ? packed->get_size(packed) : 0;
    std::vector<uint8_t> bytes(size);
    if (!bytes.empty()) {
      if (!packed->get_data) return false;
      packed->get_data(packed, bytes.data(), bytes.size(), 0);
    }
    std::vector<std::string> texts;
    if (!cmux_shim::UnpackPageCallTexts(bytes.data(), bytes.size(), &texts)) return false;

    CefRef<cef_v8_context_t> context(frame->get_v8_context ? frame->get_v8_context(frame) : nullptr);
    if (!context || !context->enter || !context->exit || !context->enter(context.get())) return false;

    const std::string frame_id = frame->get_identifier ? ConsumeUserFreeString(frame->get_identifier(frame)) : "";
    Frame& kept = frames[frame_id];
    if (!kept.context || !kept.context->is_same ||
        !kept.context->is_same(kept.context.get(), context.take_ref())) {
      kept = Frame{context, {}};
    }

    bool ran = false;
    CefRef<cef_v8_value_t> function = Function(kept, declaration);
    if (function && function->execute_function) {
      CefRef<cef_v8_value_t> array(cef_v8_value_create_array(static_cast<int>(texts.size())));
      if (array && array->set_value_byindex) {
        for (size_t i = 0; i < texts.size(); ++i) {
          CefStr s(texts[i]);
          CefRef<cef_v8_value_t> elem(cef_v8_value_create_string(s.get()));
          if (elem) array->set_value_byindex(array.get(), static_cast<int>(i), elem.release());
        }
        CefRef<cef_v8_value_t> global(context->get_global ? context->get_global(context.get()) : nullptr);
        cef_v8_value_t* arg = array.release();
        CefRef<cef_v8_value_t> result(function->execute_function(function.get(), global.release(), 1, &arg));
        ran = static_cast<bool>(result);
      }
    }
    context->exit(context.get());
    return ran;
  }

  static CefRef<cef_v8_value_t> Function(Frame& frame, const std::string& key) {
    auto found = frame.functions.find(key);
    if (found != frame.functions.end()) return found->second;
    if (!frame.context || !frame.context->eval) return {};
    CefStr code("(" + key + ")");
    CefStr empty_url;
    cef_v8_value_t* raw_value = nullptr;
    cef_v8_exception_t* raw_exception = nullptr;
    const int ok =
        frame.context->eval(frame.context.get(), code.get(), empty_url.get(), 0, &raw_value, &raw_exception);
    CefRef<cef_v8_value_t> value(raw_value);
    CefRef<cef_v8_exception_t> exception(raw_exception);
    if (!ok || !value || !value->is_function || !value->is_function(value.get())) return {};
    // The bridge uses one declaration per push body, a handful per page.
    if (frame.functions.size() >= 32) frame.functions.clear();
    frame.functions.emplace(key, value);
    return value;
  }
};

static_assert(offsetof(PageCallHandler, cef) == 0);

// The custom schemes, which every process must register the same way as the
// browser process (page_scheme_registration.h), and the quit-signal rule.
struct HelperApp {
  cef_app_t cef = {};
  std::atomic<int> ref_count{1};
  CefRef<cef_render_process_handler_t> page_calls;

  HelperApp() : page_calls(&(new PageCallHandler())->cef) {
    InitRefCountedBase<HelperApp>(&cef.base, sizeof(cef_app_t));
    cef.on_before_command_line_processing = &OnBeforeCommandLineProcessing;
    cef.on_register_custom_schemes = &OnRegisterCustomSchemes;
    cef.get_render_process_handler = &GetRenderProcessHandler;
  }

  // Runs in BasicStartupComplete, after Chromium reset this process's signals
  // to their defaults (content_main.cc SetupSignalHandlers), so the rule
  // stays: a quit signal from anyone but the browser (pkill or killall by
  // name, Ctrl-C to the app's group) no longer ends this helper before the
  // app, which made Chromium show "uBlock Origin has crashed" while the app
  // quit (helper_signal_policy.h).
  static void CEF_CALLBACK OnBeforeCommandLineProcessing(cef_app_t*,
                                                         const cef_string_t*,
                                                         cef_command_line_t* command_line_raw) {
    CefRef<cef_command_line_t> command_line(command_line_raw);
    cmux_shim::InstallHelperQuitSignalPolicy();
    RestoreChildProcessTaskBatching(command_line.get());
  }

  static void CEF_CALLBACK OnRegisterCustomSchemes(cef_app_t*, cef_scheme_registrar_t* registrar) {
    if (!registrar) return;
    if (registrar->add_custom_scheme) {
      CefStr scheme(cmux_shim::kCmuxPageScheme);
      registrar->add_custom_scheme(registrar, scheme.get(), cmux_shim::kCmuxPageSchemeOptions);
    }
    if (registrar->base.del) {
      registrar->base.del(&registrar->base);
    }
  }

  static cef_render_process_handler_t* CEF_CALLBACK GetRenderProcessHandler(cef_app_t* self_raw) {
    if (!self_raw) return nullptr;
    return reinterpret_cast<HelperApp*>(self_raw)->page_calls.take_ref();
  }
};

static_assert(offsetof(HelperApp, cef) == 0);

}  // namespace

int main(int argc, char* argv[]) {
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }
  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) {
    return 1;
  }
  // Configure the framework's CEF API version and verify header/library parity
  // the same way CefExecuteProcess() does, without pulling in CefAppCppToC.
  const char* api_hash = cef_api_hash(CEF_API_VERSION, 0);
  if (!api_hash || std::strcmp(api_hash, CEF_API_HASH_PLATFORM) != 0) {
    return 1;
  }
  cef_main_args_t main_args = {};
  main_args.argc = argc;
  main_args.argv = argv;
  CefRef<cef_app_t> app(&(new HelperApp())->cef);
  return cef_execute_process(&main_args, app.release(), nullptr);
}
