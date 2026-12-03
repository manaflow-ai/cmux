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
#include <map>
#include <vector>

namespace cmux_capture {

namespace {

// src/mac/frame_port.rs.
constexpr mach_msg_id_t kHelloId = 0x636d7800;
constexpr mach_msg_id_t kFrameId = 0x636d7801;
// Sent by this process to its own port to end the frame thread.
constexpr mach_msg_id_t kQuitId = 0x636d78ff;
constexpr uint32_t kFrameVersion = 1;
// One microphone quantum ('caud'; slice3-contract.md).
constexpr mach_msg_id_t kAudioId = 0x63617564;
// 200 ms of 10 ms quanta: the worker drops a quantum rather than wait on a full queue.
constexpr natural_t kAudioQueueLimit = 20;
// The most frames a message may carry: room for a 10 ms quantum at any rate a start takes (1920 frames at 192 kHz).
constexpr uint32_t kMaxAudioFrames = 4800;
constexpr uint32_t kMaxAudioChannels = 2;
// A gap longer than this (1 s of 10 ms quanta) is not filled: the worker stalled or the stream
// restarted, and Chromium's own timestamps carry the jump.
constexpr uint64_t kMaxSilentQuanta = 100;
// Streams whose next sequence the audio thread keeps; ids only grow, so the oldest goes first.
constexpr size_t kMaxAudioStreams = 16;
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
// The audio message's inline body before its samples: u64 stream id, u64 sequence, u32 frames,
// u32 channels, u32 rate, u32 reserved, i64 timestamp_us; then frames * channels f32 samples.
struct AudioHeader {
  mach_msg_header_t header;
  uint64_t stream;
  uint64_t sequence;
  uint32_t frames;
  uint32_t channels;
  uint32_t rate;
  uint32_t reserved;
  int64_t timestamp_us;
};
#pragma pack(pop)
static_assert(sizeof(HelloMessage) == 28, "CmuxCaptureHello is 28 bytes");
static_assert(sizeof(FrameMessage) == 104, "CmuxCaptureFrame is 104 bytes");
static_assert(sizeof(AudioHeader) == 64, "CmuxCaptureAudio's header is 64 bytes");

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
// False when the trailer is missing. `capacity`: the receive buffer's size.
bool Sender(const mach_msg_header_t& header, size_t capacity, pid_t* pid, uint32_t* version) {
  const auto* base = reinterpret_cast<const uint8_t*>(&header);
  size_t offset = round_msg(header.msgh_size);
  if (offset + sizeof(mach_msg_audit_trailer_t) > capacity) return false;
  mach_msg_audit_trailer_t trailer;
  memcpy(&trailer, base + offset, sizeof(trailer));
  if (trailer.msgh_trailer_size < sizeof(mach_msg_audit_trailer_t)) return false;
  *pid = static_cast<pid_t>(trailer.msgh_audit.val[5]);
  *version = trailer.msgh_audit.val[7];
  return true;
}

bool Sender(const ReceiveBuffer& buffer, pid_t* pid, uint32_t* version) {
  return Sender(buffer.header, sizeof(ReceiveBuffer), pid, version);
}

// The audio thread's view of the microphone streams: each one's next sequence, and silence for its gaps.
class AudioStreams {
 public:
  // Hands `audio` the quantum `info` (`samples`), after silence for each quantum the worker dropped before it (on a
  // full queue), so the stream's timing holds. A quantum already passed, or repeated, is dropped.
  void Deliver(const std::function<void(const float*, const AudioInfo&)>& audio, const float* samples,
               const AudioInfo& info) {
    auto expected = next_.find(info.stream);
    if (expected != next_.end()) {
      if (info.sequence < expected->second) return;
      const uint64_t missing = info.sequence - expected->second;
      if (missing > 0 && missing <= kMaxSilentQuanta) {
        silence_.assign(static_cast<size_t>(info.frames) * info.channels, 0.0f);
        const int64_t quantum_us = static_cast<int64_t>(info.frames) * 1000000 / info.rate;
        for (uint64_t gap = 0; gap < missing; gap++) {
          AudioInfo quiet = info;
          quiet.sequence = expected->second + gap;
          quiet.timestamp_us = info.timestamp_us - static_cast<int64_t>(missing - gap) * quantum_us;
          audio(silence_.data(), quiet);
        }
      }
    }
    next_[info.stream] = info.sequence + 1;
    // Stream ids only grow: the oldest stream's entry goes first.
    if (next_.size() > kMaxAudioStreams) next_.erase(next_.begin());
    audio(samples, info);
  }

 private:
  std::map<uint64_t, uint64_t> next_;
  std::vector<float> silence_;
};

// A receive right checked in under a fresh random bootstrap name, with `limit` messages queued at
// most. MACH_PORT_NULL (and `error` set) when it could not be made.
mach_port_t CheckIn(std::string* name, natural_t limit, std::string* error) {
  unsigned char nonce[16];
  arc4random_buf(nonce, sizeof(nonce));
  *name = "com.cmuxterm.capture." + Hex(nonce, sizeof(nonce));
  mach_port_t port = MACH_PORT_NULL;
  kern_return_t result = bootstrap_check_in(bootstrap_port, name->c_str(), &port);
  if (result != KERN_SUCCESS || port == MACH_PORT_NULL) {
    *error = "bootstrap_check_in failed: " + std::to_string(result);
    return MACH_PORT_NULL;
  }
  mach_port_limits_t limits = {limit};
  mach_port_set_attributes(mach_task_self(), port, MACH_PORT_LIMITS_INFO, reinterpret_cast<mach_port_info_t>(&limits),
                           MACH_PORT_LIMITS_INFO_COUNT);
  return port;
}

// Ends a receiver thread with a message from this process (the only sender it takes besides the
// worker). The queue gets room first, so the blocking send never waits behind the worker's messages:
// the largest limit, above every port's own (the frame port's 1, the audio port's 20), never below it.
void StopReceiver(mach_port_t port, std::thread* thread) {
  if (!thread->joinable()) return;
  mach_port_limits_t room = {MACH_PORT_QLIMIT_MAX};
  mach_port_set_attributes(mach_task_self(), port, MACH_PORT_LIMITS_INFO, reinterpret_cast<mach_port_info_t>(&room),
                           MACH_PORT_LIMITS_INFO_COUNT);
  HelloMessage quit = {};
  quit.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MAKE_SEND, 0);
  quit.header.msgh_size = sizeof(quit);
  quit.header.msgh_remote_port = port;
  quit.header.msgh_id = kQuitId;
  mach_msg(&quit.header, MACH_SEND_MSG, sizeof(quit), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
  thread->join();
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

  // Queue limit 1: the worker drops a frame rather than queue a stale one (and keeps the last
  // few it sent retained, so a surface named by a queued message is never rewritten).
  client->port_ = CheckIn(&client->port_name_, 1, error);
  if (client->port_ == MACH_PORT_NULL) return nullptr;
  if (client->delegate_.audio) {
    client->audio_port_ = CheckIn(&client->audio_name_, kAudioQueueLimit, error);
    if (client->audio_port_ == MACH_PORT_NULL) return nullptr;
  }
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
  if (audio_port_ != MACH_PORT_NULL) audio_receiver_ = std::thread([this] { ReceiveAudio(); });
  std::string hello = "{\"hello\":{\"version\":" + std::to_string(kProtocolVersion) + ",\"key\":\"" +
                      Hex(key_, sizeof(key_)) + "\",\"frames\":" + JsonString(port_name_);
  if (audio_port_ != MACH_PORT_NULL) hello += ",\"audio\":" + JsonString(audio_name_);
  hello += "}}";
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
  StopReceiver(port_, &receiver_);
  StopReceiver(audio_port_, &audio_receiver_);
  if (port_ != MACH_PORT_NULL) mach_port_mod_refs(mach_task_self(), port_, MACH_PORT_RIGHT_RECEIVE, -1);
  if (audio_port_ != MACH_PORT_NULL) mach_port_mod_refs(mach_task_self(), audio_port_, MACH_PORT_RIGHT_RECEIVE, -1);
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

bool Client::Start(uint64_t id, const Consent& consent, const StartOptions& options) {
  std::string line = "{\"start\":{\"id\":" + std::to_string(id) + ",\"kind\":" + JsonString(consent.kind) +
                     ",\"source\":" + JsonString(consent.source) + ",\"grant\":" + JsonString(consent.grant) +
                     ",\"browser\":" + std::to_string(consent.browser) + ",\"origin\":" + JsonString(consent.origin) +
                     ",\"not_after_ms\":" + std::to_string(consent.not_after_ms) + ",\"token\":" +
                     JsonString(consent.token);
  if (options.fps > 0) line += ",\"fps\":" + std::to_string(options.fps);
  if (options.max_width > 0) line += ",\"max_width\":" + std::to_string(options.max_width);
  if (options.max_height > 0) line += ",\"max_height\":" + std::to_string(options.max_height);
  if (options.rate > 0) line += ",\"rate\":" + std::to_string(options.rate);
  if (options.channels > 0) line += ",\"channels\":" + std::to_string(options.channels);
  return Send(line + "}}");
}

bool Client::Start(uint64_t id, const Consent& consent, int fps, int max_width) {
  StartOptions options;
  options.fps = fps;
  options.max_width = max_width;
  return Start(id, consent, options);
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

bool Client::PinWorkerVersion(uint32_t version) {
  uint64_t unpinned = 0;
  const uint64_t pinned = (uint64_t{1} << 32) | version;
  return pinned_.compare_exchange_strong(unpinned, pinned) || unpinned == pinned;
}

bool Client::IsWorkerVersion(uint32_t version) const {
  const uint64_t pinned = pinned_.load();
  return pinned != 0 && static_cast<uint32_t>(pinned) == version;
}

void Client::ReceiveFrames() {
  bool hello_seen = false;
  const pid_t worker_pid = pid_;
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
    // Only the worker this process started: its pid, and the pid version its first hello carried
    // (a worker that exec'd another program has a new one).
    bool from_worker = known && sender_pid == worker_pid && (!hello_seen || IsWorkerVersion(sender_version));
    if (!from_worker) {
      mach_msg_destroy(&buffer.header);
      continue;
    }
    if (buffer.header.msgh_id == kHelloId) {
      if (!hello_seen && buffer.header.msgh_size == sizeof(HelloMessage) && buffer.hello.version == kFrameVersion &&
          PinWorkerVersion(sender_version)) {
        hello_seen = true;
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

void Client::ReceiveAudio() {
  const pid_t worker_pid = pid_;
  // One message at most: its header, the samples, and the largest trailer the kernel appends.
  std::vector<uint64_t> storage(
      (sizeof(AudioHeader) + kMaxAudioFrames * kMaxAudioChannels * sizeof(float) + sizeof(mach_msg_max_trailer_t)) /
          sizeof(uint64_t) +
      1);
  const size_t capacity = storage.size() * sizeof(uint64_t);
  auto* header = reinterpret_cast<mach_msg_header_t*>(storage.data());
  AudioStreams streams;
  for (;;) {
    memset(header, 0, sizeof(AudioHeader));
    kern_return_t result = mach_msg(header,
                                    MACH_RCV_MSG | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
                                        MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                                    0, static_cast<mach_msg_size_t>(capacity), audio_port_, MACH_MSG_TIMEOUT_NONE,
                                    MACH_PORT_NULL);
    if (result == MACH_RCV_TOO_LARGE || result == MACH_RCV_INVALID_DATA) continue;  // the kernel dropped it
    if (result != MACH_MSG_SUCCESS) return;
    pid_t sender_pid = -1;
    uint32_t sender_version = 0;
    const bool known = Sender(*header, capacity, &sender_pid, &sender_version);
    if (header->msgh_id == kQuitId && known && sender_pid == getpid()) {
      mach_msg_destroy(header);
      return;
    }
    // Only the worker this process started, at the pid version of its first hello (on either port).
    const bool worker = known && sender_pid == worker_pid;
    if (worker && header->msgh_id == kHelloId && header->msgh_size == sizeof(HelloMessage)) {
      HelloMessage hello;
      memcpy(&hello, header, sizeof(hello));
      if (hello.version == kFrameVersion) PinWorkerVersion(sender_version);
      mach_msg_destroy(header);
      continue;
    }
    if (!worker || !IsWorkerVersion(sender_version) || header->msgh_id != kAudioId ||
        (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 || header->msgh_size < sizeof(AudioHeader)) {
      mach_msg_destroy(header);
      continue;
    }
    AudioHeader fixed;
    memcpy(&fixed, header, sizeof(fixed));
    const bool well_formed = fixed.frames > 0 && fixed.frames <= kMaxAudioFrames && fixed.channels > 0 &&
                             fixed.channels <= kMaxAudioChannels && fixed.rate >= 8000 && fixed.rate <= 192000 &&
                             header->msgh_size == sizeof(AudioHeader) + fixed.frames * fixed.channels * sizeof(float);
    if (well_formed && delegate_.audio) {
      AudioInfo info;
      info.stream = fixed.stream;
      info.sequence = fixed.sequence;
      info.frames = fixed.frames;
      info.channels = fixed.channels;
      info.rate = fixed.rate;
      info.timestamp_us = fixed.timestamp_us;
      const auto* samples = reinterpret_cast<const uint8_t*>(storage.data()) + sizeof(AudioHeader);
      streams.Deliver(delegate_.audio, reinterpret_cast<const float*>(samples), info);
    }
    // The samples are inline: this frees only the header's port rights, never the buffer.
    mach_msg_destroy(header);
  }
}

}  // namespace cmux_capture
