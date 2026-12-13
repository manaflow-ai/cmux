// The app's side of page capture in the Screen Sharing helper (capture_client.h).

#include "capture_client.h"

#include <CommonCrypto/CommonHMAC.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <fcntl.h>
#include <servers/bootstrap.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace cmux_capture {

namespace {

// src/mac/frame_port.rs.
constexpr mach_msg_id_t kHelloId = 0x636d7800;
constexpr mach_msg_id_t kFrameId = 0x636d7801;
// Sent by this process to its own port to end the frame thread.
constexpr mach_msg_id_t kQuitId = 0x636d78ff;
constexpr uint32_t kFrameVersion = 1;
// The protocol version of hello (src/browser_capture.rs VERSION).
constexpr int kProtocolVersion = 1;

#pragma pack(push, 4)
struct HelloMessage {
  mach_msg_header_t header;
  uint32_t version;
};
struct FrameMessage {
  mach_msg_header_t header;
  mach_msg_body_t body;
  mach_msg_port_descriptor_t surface;
  uint64_t stream;
  uint64_t sequence;
  int64_t timestamp_us;
  double content_x, content_y, content_width, content_height;
  double scale;
};
#pragma pack(pop)
static_assert(sizeof(HelloMessage) == 28, "CmuxCaptureHello is 28 bytes");
static_assert(sizeof(FrameMessage) == 104, "CmuxCaptureFrame is 104 bytes");

struct ReceiveBuffer {
  union {
    mach_msg_header_t header;
    HelloMessage hello;
    FrameMessage frame;
  };
  // Room for the largest trailer the kernel appends.
  uint8_t trailer[sizeof(mach_msg_max_trailer_t)];
};

std::string Hex(const unsigned char* bytes, size_t count) {
  static const char kDigits[] = "0123456789abcdef";
  std::string out;
  out.reserve(count * 2);
  for (size_t i = 0; i < count; i++) {
    out += kDigits[bytes[i] >> 4];
    out += kDigits[bytes[i] & 15];
  }
  return out;
}

uint64_t NowMs() {
  struct timeval now;
  gettimeofday(&now, nullptr);
  return static_cast<uint64_t>(now.tv_sec) * 1000 + static_cast<uint64_t>(now.tv_usec) / 1000;
}

bool AllDigits(const std::string& text) {
  if (text.empty() || text.size() > 10) return false;
  for (char c : text) {
    if (c < '0' || c > '9') return false;
  }
  return true;
}

// The sender of a received message, from its audit trailer (MACH_RCV_TRAILER_AUDIT): the pid and
// pid version (audit token words 5 and 7, as libbsm's audit_token_to_pid and _pidversion read them).
// False when the trailer is missing.
bool Sender(const ReceiveBuffer& buffer, pid_t* pid, uint32_t* version) {
  const auto* base = reinterpret_cast<const uint8_t*>(&buffer.header);
  size_t offset = round_msg(buffer.header.msgh_size);
  if (offset + sizeof(mach_msg_audit_trailer_t) > sizeof(ReceiveBuffer)) return false;
  mach_msg_audit_trailer_t trailer;
  memcpy(&trailer, base + offset, sizeof(trailer));
  if (trailer.msgh_trailer_size < sizeof(mach_msg_audit_trailer_t)) return false;
  *pid = static_cast<pid_t>(trailer.msgh_audit.val[5]);
  *version = trailer.msgh_audit.val[7];
  return true;
}

}  // namespace

std::string ConsentMessage(const Consent& consent) {
  return "cmux-capture-v1\n" + consent.kind + "\n" + consent.source + "\n" + consent.grant + "\n" +
         std::to_string(consent.browser) + "\n" + consent.origin + "\n" + std::to_string(consent.not_after_ms);
}

std::string JsonString(const std::string& text) {
  std::string out = "\"";
  for (unsigned char c : text) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char escaped[8];
          snprintf(escaped, sizeof(escaped), "\\u%04x", c);
          out += escaped;
        } else {
          out += static_cast<char>(c);
        }
    }
  }
  return out + "\"";
}

std::string SourceKind(const std::string& source) {
  for (const char* kind : {"display", "window"}) {
    const std::string prefix = std::string(kind) + ":";
    if (source.compare(0, prefix.size(), prefix) == 0 && AllDigits(source.substr(prefix.size()))) return kind;
  }
  return std::string();
}

std::unique_ptr<Client> Client::Prepare(Delegate delegate, std::string* error) {
  std::unique_ptr<Client> client(new Client());
  client->delegate_ = std::move(delegate);
  int fds[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) != 0) {
    *error = std::string("socketpair: ") + strerror(errno);
    return nullptr;
  }
  client->fd_ = fds[0];
  client->child_fd_ = fds[1];
  int on = 1;
  // A write after the worker ended fails with EPIPE instead of ending this process.
  setsockopt(client->fd_, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
  fcntl(client->fd_, F_SETFD, FD_CLOEXEC);
  // The child end is dup2'd onto the worker's stdin and stdout by its spawn; never inherited else.
  fcntl(client->child_fd_, F_SETFD, FD_CLOEXEC);
  arc4random_buf(client->key_, sizeof(client->key_));

  unsigned char nonce[16];
  arc4random_buf(nonce, sizeof(nonce));
  client->port_name_ = "com.cmuxterm.capture." + Hex(nonce, sizeof(nonce));
  mach_port_t port = MACH_PORT_NULL;
  kern_return_t result = bootstrap_check_in(bootstrap_port, client->port_name_.c_str(), &port);
  if (result != KERN_SUCCESS || port == MACH_PORT_NULL) {
    *error = "bootstrap_check_in failed: " + std::to_string(result);
    return nullptr;
  }
  client->port_ = port;
  // Queue limit 1: the worker drops a frame rather than queue a stale one (and keeps the last
  // few it sent retained, so a surface named by a queued message is never rewritten).
  mach_port_limits_t limits = {1};
  mach_port_set_attributes(mach_task_self(), port, MACH_PORT_LIMITS_INFO,
                           reinterpret_cast<mach_port_info_t>(&limits), MACH_PORT_LIMITS_INFO_COUNT);
  return client;
}

bool Client::Attach(pid_t pid, std::string* error) {
  if (pid <= 1 || child_fd_ < 0) {
    *error = "no worker to attach";
    return false;
  }
  pid_ = pid;
  close(child_fd_);
  child_fd_ = -1;
  reader_ = std::thread([this] { ReadLines(); });
  receiver_ = std::thread([this] { ReceiveFrames(); });
  const std::string hello = "{\"hello\":{\"version\":" + std::to_string(kProtocolVersion) + ",\"key\":\"" +
                            Hex(key_, sizeof(key_)) + "\",\"frames\":" + JsonString(port_name_) + "}}";
  if (!Send(hello)) {
    *error = "the worker's channel closed before hello";
    return false;
  }
  return true;
}

Client::~Client() {
  closing_ = true;
  if (fd_ >= 0) shutdown(fd_, SHUT_RDWR);  // the worker reads EOF; the reader thread wakes
  if (reader_.joinable()) reader_.join();
  if (receiver_.joinable()) {
    // Ends the frame thread with a message from this process (the only sender it takes besides
    // the worker). The queue gets room first, so the blocking send never waits behind frames.
    mach_port_limits_t room = {MACH_PORT_QLIMIT_DEFAULT};
    mach_port_set_attributes(mach_task_self(), port_, MACH_PORT_LIMITS_INFO,
                             reinterpret_cast<mach_port_info_t>(&room), MACH_PORT_LIMITS_INFO_COUNT);
    HelloMessage quit = {};
    quit.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MAKE_SEND, 0);
    quit.header.msgh_size = sizeof(quit);
    quit.header.msgh_remote_port = port_;
    quit.header.msgh_id = kQuitId;
    mach_msg(&quit.header, MACH_SEND_MSG, sizeof(quit), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    receiver_.join();
  }
  if (port_ != MACH_PORT_NULL) mach_port_mod_refs(mach_task_self(), port_, MACH_PORT_RIGHT_RECEIVE, -1);
  if (child_fd_ >= 0) close(child_fd_);
  if (fd_ >= 0) close(fd_);
  memset(key_, 0, sizeof(key_));
}

Consent Client::Mint(const std::string& kind, const std::string& source, int64_t browser,
                     const std::string& origin) const {
  Consent consent;
  consent.kind = kind;
  consent.source = source;
  unsigned char grant[16];
  arc4random_buf(grant, sizeof(grant));
  consent.grant = Hex(grant, sizeof(grant));
  consent.browser = browser;
  consent.origin = origin;
  consent.not_after_ms = NowMs() + kConsentLifetimeMs;
  const std::string message = ConsentMessage(consent);
  unsigned char mac[CC_SHA256_DIGEST_LENGTH];
  CCHmac(kCCHmacAlgSHA256, key_, sizeof(key_), message.data(), message.size(), mac);
  consent.token = Hex(mac, sizeof(mac));
  return consent;
}

bool Client::Send(const std::string& line) {
  std::lock_guard<std::mutex> hold(write_lock_);
  if (fd_ < 0 || closing_) return false;
  std::string text = line + "\n";
  const char* at = text.data();
  size_t left = text.size();
  while (left > 0) {
    ssize_t wrote = write(fd_, at, left);
    if (wrote < 0 && errno == EINTR) continue;
    if (wrote <= 0) return false;
    at += wrote;
    left -= static_cast<size_t>(wrote);
  }
  return true;
}

bool Client::Start(uint64_t id, const Consent& consent, int fps, int max_width) {
  std::string line = "{\"start\":{\"id\":" + std::to_string(id) + ",\"kind\":" + JsonString(consent.kind) +
                     ",\"source\":" + JsonString(consent.source) + ",\"grant\":" + JsonString(consent.grant) +
                     ",\"browser\":" + std::to_string(consent.browser) + ",\"origin\":" + JsonString(consent.origin) +
                     ",\"not_after_ms\":" + std::to_string(consent.not_after_ms) + ",\"token\":" +
                     JsonString(consent.token);
  if (fps > 0) line += ",\"fps\":" + std::to_string(fps);
  if (max_width > 0) line += ",\"max_width\":" + std::to_string(max_width);
  return Send(line + "}}");
}

bool Client::Stop(uint64_t id) {
  return Send("{\"stop\":{\"id\":" + std::to_string(id) + "}}");
}

bool Client::OpenLocation(uint64_t id, const Consent& consent) {
  return Send("{\"location_open\":{\"id\":" + std::to_string(id) + ",\"grant\":" + JsonString(consent.grant) +
              ",\"browser\":" + std::to_string(consent.browser) + ",\"origin\":" + JsonString(consent.origin) +
              ",\"not_after_ms\":" + std::to_string(consent.not_after_ms) + ",\"token\":" +
              JsonString(consent.token) + "}}");
}

bool Client::CloseLocation(const std::string& origin) {
  return Send("{\"location_close\":{\"origin\":" + JsonString(origin) + "}}");
}

bool Client::WatchLocation(bool high_accuracy) {
  return Send(std::string("{\"location_watch\":{\"high_accuracy\":") + (high_accuracy ? "true" : "false") + "}}");
}

bool Client::UnwatchLocation() {
  return Send("{\"location_unwatch\":{}}");
}

bool Client::RequestLocationPermission() {
  return Send("{\"request_permission\":{\"kind\":\"location\"}}");
}

void Client::ReadLines() {
  std::string pending;
  char chunk[4096];
  for (;;) {
    ssize_t got = read(fd_, chunk, sizeof(chunk));
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) break;
    pending.append(chunk, static_cast<size_t>(got));
    size_t newline;
    while ((newline = pending.find('\n')) != std::string::npos) {
      std::string line = pending.substr(0, newline);
      pending.erase(0, newline + 1);
      if (!line.empty() && delegate_.line) delegate_.line(line);
    }
    // The worker's lines are short (a source list is the longest); one that never ends is dropped.
    if (pending.size() > 1024 * 1024) pending.clear();
  }
  if (!closing_ && delegate_.gone) delegate_.gone();
}

void Client::ReceiveFrames() {
  bool hello_seen = false;
  const pid_t worker_pid = pid_;
  uint32_t worker_version = 0;
  for (;;) {
    ReceiveBuffer buffer;
    memset(&buffer, 0, sizeof(buffer));
    kern_return_t result =
        mach_msg(&buffer.header,
                 MACH_RCV_MSG | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
                     MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                 0, sizeof(buffer), port_, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    if (result == MACH_RCV_TOO_LARGE || result == MACH_RCV_INVALID_DATA) continue;  // the kernel dropped it
    if (result != MACH_MSG_SUCCESS) return;
    pid_t sender_pid = -1;
    uint32_t sender_version = 0;
    const bool known = Sender(buffer, &sender_pid, &sender_version);
    // A live pid names one process: only this one sends itself the quit.
    if (buffer.header.msgh_id == kQuitId && known && sender_pid == getpid()) {
      mach_msg_destroy(&buffer.header);
      return;
    }
    // Only the worker this process started: its pid, and the pid version its hello carried (a
    // worker that exec'd another program has a new one).
    bool from_worker = known && sender_pid == worker_pid && (!hello_seen || sender_version == worker_version);
    if (!from_worker) {
      mach_msg_destroy(&buffer.header);
      continue;
    }
    if (buffer.header.msgh_id == kHelloId) {
      if (!hello_seen && buffer.header.msgh_size == sizeof(HelloMessage) && buffer.hello.version == kFrameVersion) {
        hello_seen = true;
        worker_version = sender_version;
      }
      mach_msg_destroy(&buffer.header);
      continue;
    }
    const FrameMessage& frame = buffer.frame;
    bool well_formed = hello_seen && buffer.header.msgh_id == kFrameId &&
                       (buffer.header.msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 &&
                       buffer.header.msgh_size == sizeof(FrameMessage) && frame.body.msgh_descriptor_count == 1 &&
                       frame.surface.type == MACH_MSG_PORT_DESCRIPTOR &&
                       frame.surface.disposition == MACH_MSG_TYPE_PORT_SEND;
    if (!well_formed) {
      mach_msg_destroy(&buffer.header);
      continue;
    }
    mach_port_t right = frame.surface.name;
    IOSurfaceRef surface = IOSurfaceLookupFromMachPort(right);
    mach_port_deallocate(mach_task_self(), right);
    if (!surface) continue;
    // In use while handed on: the worker never rewrites a surface while a consumer holds a count.
    IOSurfaceIncrementUseCount(surface);
    FrameInfo info;
    info.stream = frame.stream;
    info.sequence = frame.sequence;
    info.timestamp_us = frame.timestamp_us;
    info.x = frame.content_x;
    info.y = frame.content_y;
    info.width = frame.content_width;
    info.height = frame.content_height;
    info.scale = frame.scale;
    if (delegate_.frame) delegate_.frame(surface, info);
    IOSurfaceDecrementUseCount(surface);
    CFRelease(surface);
  }
}

}  // namespace cmux_capture
