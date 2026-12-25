#include "midi_bridge.h"

#include <alsa/asoundlib.h>
#include <poll.h>
#include <sys/eventfd.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr char kMidiChannelName[] = "baffle/midi";
constexpr size_t kMaxSysExBytes = 16384;
constexpr size_t kReadBufferBytes = 4096;
constexpr int kPollTimeoutMs = 100;
constexpr int kWriteTimeoutMs = 500;

std::string SanitizeUtf8(const char* raw) {
  if (raw == nullptr || raw[0] == '\0') {
    return "";
  }
  if (g_utf8_validate(raw, -1, nullptr)) {
    return std::string(raw);
  }
  gchar* valid = g_utf8_make_valid(raw, -1);
  std::string result(valid != nullptr ? valid : "");
  g_free(valid);
  return result;
}

FlMethodResponse* MakeErrorResponse(const char* code, const std::string& msg) {
  return FL_METHOD_RESPONSE(
      fl_method_error_response_new(code, msg.c_str(), nullptr));
}

void SignalWakeupFd(int fd) {
  if (fd < 0) {
    return;
  }
  uint64_t val = 1;
  ssize_t ignored = ::write(fd, &val, sizeof(val));
  (void)ignored;
}

}  // namespace

LinuxMidiBridge::LinuxMidiBridge(FlBinaryMessenger* messenger)
    : dispatch_state_(std::make_shared<DispatchState>()) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  dispatch_state_->channel = fl_method_channel_new(
      messenger, kMidiChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      dispatch_state_->channel, MethodCallHandler, this, nullptr);
}

LinuxMidiBridge::~LinuxMidiBridge() {
  {
    std::lock_guard<std::mutex> lock(dispatch_state_->mutex);
    dispatch_state_->alive = false;
    if (dispatch_state_->channel != nullptr) {
      fl_method_channel_set_method_call_handler(
          dispatch_state_->channel, nullptr, nullptr, nullptr);
      g_clear_object(&dispatch_state_->channel);
    }
  }
  ClosePort();
}

void LinuxMidiBridge::MethodCallHandler(FlMethodChannel* channel,
                                        FlMethodCall* method_call,
                                        gpointer user_data) {
  (void)channel;
  auto* self = static_cast<LinuxMidiBridge*>(user_data);
  self->HandleMethodCall(method_call);
}

gboolean LinuxMidiBridge::DispatchIdleEvent(gpointer user_data) {
  std::unique_ptr<IdleEvent> event(static_cast<IdleEvent*>(user_data));
  if (!event || !event->state) {
    return G_SOURCE_REMOVE;
  }

  std::lock_guard<std::mutex> lock(event->state->mutex);
  if (!event->state->alive || event->state->channel == nullptr) {
    return G_SOURCE_REMOVE;
  }

  if (event->is_disconnect) {
    g_autoptr(FlValue) arg = fl_value_new_string(event->reason.c_str());
    fl_method_channel_invoke_method(event->state->channel, "onDisconnected",
                                    arg, nullptr, nullptr, nullptr);
  } else {
    g_autoptr(FlValue) arg = fl_value_new_uint8_list(
        event->sysex_bytes.data(), event->sysex_bytes.size());
    fl_method_channel_invoke_method(event->state->channel, "onSysEx", arg,
                                    nullptr, nullptr, nullptr);
  }
  return G_SOURCE_REMOVE;
}

void LinuxMidiBridge::HandleMethodCall(FlMethodCall* method_call) {
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (std::strcmp(method, "isSupported") == 0) {
    g_autoptr(FlValue) result = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (std::strcmp(method, "listPorts") == 0) {
    response = HandleListPorts();
  } else if (std::strcmp(method, "openPort") == 0) {
    response = HandleOpenPort(args);
  } else if (std::strcmp(method, "closePort") == 0) {
    response = HandleClosePort();
  } else if (std::strcmp(method, "sendSysEx") == 0) {
    response = HandleSendSysEx(args);
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error) && error != nullptr) {
    g_warning("baffle/midi: failed to respond to '%s': %s", method,
              error->message);
  }
}

FlMethodResponse* LinuxMidiBridge::HandleListPorts() {
  g_autoptr(FlValue) list = fl_value_new_list();

  int card = -1;
  while (snd_card_next(&card) >= 0 && card >= 0) {
    std::string ctl_name = "hw:" + std::to_string(card);
    snd_ctl_t* ctl = nullptr;
    if (snd_ctl_open(&ctl, ctl_name.c_str(), 0) < 0 || ctl == nullptr) {
      continue;
    }

    int device = -1;
    while (snd_ctl_rawmidi_next_device(ctl, &device) >= 0 && device >= 0) {
      snd_rawmidi_info_t* in_info = nullptr;
      snd_rawmidi_info_t* out_info = nullptr;
      if (snd_rawmidi_info_malloc(&in_info) < 0 ||
          snd_rawmidi_info_malloc(&out_info) < 0) {
        if (in_info != nullptr) snd_rawmidi_info_free(in_info);
        if (out_info != nullptr) snd_rawmidi_info_free(out_info);
        continue;
      }

      snd_rawmidi_info_set_device(in_info, static_cast<unsigned int>(device));
      snd_rawmidi_info_set_stream(in_info, SND_RAWMIDI_STREAM_INPUT);
      snd_rawmidi_info_set_subdevice(in_info, 0);
      int in_subs = 0;
      if (snd_ctl_rawmidi_info(ctl, in_info) >= 0) {
        in_subs = static_cast<int>(snd_rawmidi_info_get_subdevices_count(in_info));
      }

      snd_rawmidi_info_set_device(out_info, static_cast<unsigned int>(device));
      snd_rawmidi_info_set_stream(out_info, SND_RAWMIDI_STREAM_OUTPUT);
      snd_rawmidi_info_set_subdevice(out_info, 0);
      int out_subs = 0;
      if (snd_ctl_rawmidi_info(ctl, out_info) >= 0) {
        out_subs =
            static_cast<int>(snd_rawmidi_info_get_subdevices_count(out_info));
      }

      const int bidir_subs = std::min(in_subs, out_subs);
      for (int sub = 0; sub < bidir_subs; ++sub) {
        snd_rawmidi_info_set_subdevice(in_info, static_cast<unsigned int>(sub));
        std::string label;
        if (snd_ctl_rawmidi_info(ctl, in_info) >= 0) {
          label = SanitizeUtf8(snd_rawmidi_info_get_subdevice_name(in_info));
          if (label.empty()) {
            label = SanitizeUtf8(snd_rawmidi_info_get_name(in_info));
          }
        }
        if (label.empty()) {
          snd_rawmidi_info_set_subdevice(out_info,
                                         static_cast<unsigned int>(sub));
          if (snd_ctl_rawmidi_info(ctl, out_info) >= 0) {
            label = SanitizeUtf8(snd_rawmidi_info_get_subdevice_name(out_info));
            if (label.empty()) {
              label = SanitizeUtf8(snd_rawmidi_info_get_name(out_info));
            }
          }
        }

        const std::string port_id = "hw:" + std::to_string(card) + "," +
                                    std::to_string(device) + "," +
                                    std::to_string(sub);
        const std::string display_name =
            label.empty() ? port_id : (label + " (" + port_id + ")");

        g_autoptr(FlValue) entry = fl_value_new_map();
        fl_value_set_string_take(entry, "id",
                                 fl_value_new_string(port_id.c_str()));
        fl_value_set_string_take(entry, "name",
                                 fl_value_new_string(display_name.c_str()));
        fl_value_set_string_take(entry, "isInput", fl_value_new_bool(TRUE));
        fl_value_set_string_take(entry, "isOutput", fl_value_new_bool(TRUE));
        fl_value_append(list, entry);
      }

      snd_rawmidi_info_free(in_info);
      snd_rawmidi_info_free(out_info);
    }

    snd_ctl_close(ctl);
  }

  return FL_METHOD_RESPONSE(fl_method_success_response_new(list));
}

FlMethodResponse* LinuxMidiBridge::HandleOpenPort(FlValue* args) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return MakeErrorResponse("invalidArgs",
                             "openPort requires a map containing 'portId'.");
  }
  FlValue* port_id_val = fl_value_lookup_string(args, "portId");
  if (port_id_val == nullptr ||
      fl_value_get_type(port_id_val) != FL_VALUE_TYPE_STRING) {
    return MakeErrorResponse("invalidArgs",
                             "openPort requires string argument 'portId'.");
  }

  const std::string port_id = fl_value_get_string(port_id_val);
  if (port_id.empty()) {
    return MakeErrorResponse("invalidArgs",
                             "openPort 'portId' must not be empty.");
  }

  ClosePort();

  snd_rawmidi_t* in_handle = nullptr;
  snd_rawmidi_t* out_handle = nullptr;
  const int err = snd_rawmidi_open(&in_handle, &out_handle, port_id.c_str(),
                                   SND_RAWMIDI_NONBLOCK);
  if (err < 0) {
    if (in_handle != nullptr) snd_rawmidi_close(in_handle);
    if (out_handle != nullptr) snd_rawmidi_close(out_handle);

    const std::string detail =
        "Failed to open ALSA RawMIDI port '" + port_id + "': " +
        std::string(snd_strerror(err));
    if (err == -EBUSY) {
      return MakeErrorResponse("portBusy", detail);
    }
    if (err == -ENOENT || err == -ENODEV || err == -ENXIO) {
      return MakeErrorResponse("portNotFound", detail);
    }
    if (err == -EACCES || err == -EPERM) {
      return MakeErrorResponse("permissionDenied", detail);
    }
    return MakeErrorResponse("openFailed", detail);
  }

  if (in_handle == nullptr || out_handle == nullptr) {
    if (in_handle != nullptr) snd_rawmidi_close(in_handle);
    if (out_handle != nullptr) snd_rawmidi_close(out_handle);
    return MakeErrorResponse(
        "openFailed",
        "ALSA RawMIDI port '" + port_id + "' did not open bidirectionally.");
  }

  const int wake_fd = ::eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  if (wake_fd < 0) {
    snd_rawmidi_close(in_handle);
    snd_rawmidi_close(out_handle);
    return MakeErrorResponse(
        "openFailed", "Failed to create eventfd for MIDI reader thread.");
  }

  {
    std::lock_guard<std::mutex> lock(lifecycle_mutex_);
    input_handle_ = in_handle;
    output_handle_ = out_handle;
    wakeup_fd_ = wake_fd;
    closing_.store(false);
    running_.store(true);
    reader_thread_ =
        std::thread(&LinuxMidiBridge::ReaderLoop, this, in_handle, wake_fd);
  }

  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

FlMethodResponse* LinuxMidiBridge::HandleClosePort() {
  ClosePort();
  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

FlMethodResponse* LinuxMidiBridge::HandleSendSysEx(FlValue* args) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return MakeErrorResponse("invalidArgs",
                             "sendSysEx requires a map containing 'bytes'.");
  }
  FlValue* bytes_val = fl_value_lookup_string(args, "bytes");
  if (bytes_val == nullptr ||
      fl_value_get_type(bytes_val) != FL_VALUE_TYPE_UINT8_LIST) {
    return MakeErrorResponse("invalidArgs",
                             "sendSysEx requires Uint8List argument 'bytes'.");
  }

  const size_t length = fl_value_get_length(bytes_val);
  const uint8_t* data = fl_value_get_uint8_list(bytes_val);
  if (data == nullptr || length < 2 || data[0] != 0xF0 ||
      data[length - 1] != 0xF7) {
    return MakeErrorResponse(
        "invalidArgs", "sendSysEx payload must be a complete F0...F7 message.");
  }

  std::lock_guard<std::mutex> write_lock(write_mutex_);
  snd_rawmidi_t* out_handle = nullptr;
  {
    std::lock_guard<std::mutex> lock(lifecycle_mutex_);
    out_handle = output_handle_;
  }
  if (out_handle == nullptr || closing_.load()) {
    return MakeErrorResponse("portClosed", "MIDI output port is not open.");
  }

  size_t offset = 0;
  int waited_ms = 0;
  while (offset < length) {
    const ssize_t written =
        snd_rawmidi_write(out_handle, data + offset, length - offset);
    if (written > 0) {
      offset += static_cast<size_t>(written);
      continue;
    }
    if (written == -EAGAIN) {
      if (waited_ms >= kWriteTimeoutMs) {
        return MakeErrorResponse(
            "sendFailed", "Timed out waiting for ALSA RawMIDI write buffer.");
      }
      const int pfd_count = snd_rawmidi_poll_descriptors_count(out_handle);
      if (pfd_count <= 0) {
        return MakeErrorResponse(
            "sendFailed", "No poll descriptors available for MIDI output.");
      }
      std::vector<struct pollfd> pfds(static_cast<size_t>(pfd_count));
      snd_rawmidi_poll_descriptors(out_handle, pfds.data(),
                                   static_cast<unsigned int>(pfd_count));
      const int pr = ::poll(pfds.data(), static_cast<nfds_t>(pfd_count), 10);
      if (pr < 0 && errno != EINTR) {
        return MakeErrorResponse(
            "sendFailed",
            std::string("MIDI output poll failed: ") + std::strerror(errno));
      }
      waited_ms += 10;
      continue;
    }
    if (written == -ENODEV || written == -EIO || written == -ENXIO) {
      PostDisconnected("MIDI device disconnected during write.");
      return MakeErrorResponse(
          "sendFailed",
          std::string("MIDI device disconnected during write: ") +
              snd_strerror(static_cast<int>(written)));
    }
    return MakeErrorResponse(
        "sendFailed", std::string("ALSA RawMIDI write failed: ") +
                          snd_strerror(static_cast<int>(written)));
  }

  const int drain_err = snd_rawmidi_drain(out_handle);
  if (drain_err < 0 && drain_err != -EAGAIN) {
    if (drain_err == -ENODEV || drain_err == -EIO || drain_err == -ENXIO) {
      PostDisconnected("MIDI device disconnected during drain.");
    }
    return MakeErrorResponse(
        "sendFailed",
        std::string("ALSA RawMIDI drain failed: ") + snd_strerror(drain_err));
  }

  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
}

void LinuxMidiBridge::ClosePort() {
  std::thread thread_to_join;
  {
    std::lock_guard<std::mutex> lock(lifecycle_mutex_);
    closing_.store(true);
    running_.store(false);
    SignalWakeupFd(wakeup_fd_);
    if (reader_thread_.joinable()) {
      thread_to_join = std::move(reader_thread_);
    }
  }

  if (thread_to_join.joinable()) {
    thread_to_join.join();
  }

  std::lock_guard<std::mutex> write_lock(write_mutex_);
  std::lock_guard<std::mutex> lock(lifecycle_mutex_);
  CloseHandlesLocked();
}

void LinuxMidiBridge::CloseHandlesLocked() {
  if (input_handle_ != nullptr) {
    snd_rawmidi_close(input_handle_);
    input_handle_ = nullptr;
  }
  if (output_handle_ != nullptr) {
    snd_rawmidi_close(output_handle_);
    output_handle_ = nullptr;
  }
  if (wakeup_fd_ >= 0) {
    ::close(wakeup_fd_);
    wakeup_fd_ = -1;
  }
}

void LinuxMidiBridge::ReaderLoop(snd_rawmidi_t* input_handle, int wakeup_fd) {
  const int alsa_count = snd_rawmidi_poll_descriptors_count(input_handle);
  std::vector<struct pollfd> pfds(
      static_cast<size_t>(std::max(alsa_count, 0)) + 1);
  std::vector<uint8_t> read_buf(kReadBufferBytes);
  std::vector<uint8_t> sysex_buf;
  sysex_buf.reserve(1024);
  bool in_sysex = false;

  while (running_.load()) {
    const int filled =
        alsa_count > 0
            ? snd_rawmidi_poll_descriptors(input_handle, pfds.data(),
                                           static_cast<unsigned int>(alsa_count))
            : 0;
    const size_t wake_idx = static_cast<size_t>(std::max(filled, 0));
    pfds[wake_idx].fd = wakeup_fd;
    pfds[wake_idx].events = POLLIN;
    pfds[wake_idx].revents = 0;

    const int ready =
        ::poll(pfds.data(), static_cast<nfds_t>(wake_idx + 1), kPollTimeoutMs);
    if (!running_.load()) {
      break;
    }
    if (ready < 0) {
      if (errno == EINTR) {
        continue;
      }
      PostDisconnected(std::string("MIDI read poll error: ") +
                       std::strerror(errno));
      break;
    }
    if (ready == 0) {
      continue;
    }
    if ((pfds[wake_idx].revents & POLLIN) != 0) {
      uint64_t dummy = 0;
      ssize_t ignored = ::read(wakeup_fd, &dummy, sizeof(dummy));
      (void)ignored;
      if (!running_.load()) {
        break;
      }
    }

    if (filled > 0) {
      unsigned short revents = 0;
      if (snd_rawmidi_poll_descriptors_revents(
              input_handle, pfds.data(), static_cast<unsigned int>(filled),
              &revents) < 0) {
        if (!closing_.load()) {
          PostDisconnected("MIDI device poll state failed.");
        }
        break;
      }
      if ((revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
        if (!closing_.load()) {
          PostDisconnected("MIDI device disconnected.");
        }
        break;
      }
      if ((revents & POLLIN) == 0) {
        continue;
      }
    }

    while (running_.load()) {
      const ssize_t n =
          snd_rawmidi_read(input_handle, read_buf.data(), read_buf.size());
      if (n > 0) {
        ProcessIncomingBytes(read_buf.data(), static_cast<size_t>(n),
                             &sysex_buf, &in_sysex);
        continue;
      }
      if (n == -EAGAIN || n == 0) {
        break;
      }
      if (!closing_.load()) {
        PostDisconnected(std::string("MIDI read failed: ") +
                         snd_strerror(static_cast<int>(n)));
      }
      running_.store(false);
      break;
    }
  }
}

void LinuxMidiBridge::ProcessIncomingBytes(const uint8_t* data,
                                           size_t count,
                                           std::vector<uint8_t>* sysex_buffer,
                                           bool* in_sysex) {
  for (size_t i = 0; i < count; ++i) {
    const uint8_t b = data[i];
    // Real-time MIDI bytes (0xF8..0xFF) may legally interleave inside SysEx.
    if (b >= 0xF8) {
      continue;
    }
    if (b == 0xF0) {
      sysex_buffer->clear();
      sysex_buffer->push_back(b);
      *in_sysex = true;
    } else if (b == 0xF7) {
      if (*in_sysex) {
        sysex_buffer->push_back(b);
        PostSysEx(*sysex_buffer);
        sysex_buffer->clear();
        *in_sysex = false;
      }
    } else if (b >= 0x80) {
      // Non-realtime status byte resets any partial SysEx message.
      sysex_buffer->clear();
      *in_sysex = false;
    } else if (*in_sysex) {
      if (sysex_buffer->size() >= kMaxSysExBytes) {
        sysex_buffer->clear();
        *in_sysex = false;
      } else {
        sysex_buffer->push_back(b);
      }
    }
  }
}

void LinuxMidiBridge::PostSysEx(std::vector<uint8_t> bytes) {
  auto* event = new IdleEvent();
  event->state = dispatch_state_;
  event->is_disconnect = false;
  event->sysex_bytes = std::move(bytes);
  g_idle_add(DispatchIdleEvent, event);
}

void LinuxMidiBridge::PostDisconnected(const std::string& reason) {
  auto* event = new IdleEvent();
  event->state = dispatch_state_;
  event->is_disconnect = true;
  event->reason = reason;
  g_idle_add(DispatchIdleEvent, event);
}

