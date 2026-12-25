#include "midi_bridge.h"

#include <flutter/standard_method_codec.h>

#include <cwchar>
#include <limits>
#include <utility>

namespace {

constexpr char kMidiChannelName[] = "baffle/midi";
constexpr DWORD kMaxSendWaitMs = 2000;

std::string WideToUtf8(const wchar_t* wide, size_t max_chars) {
  if (wide == nullptr || max_chars == 0) {
    return "";
  }
  const size_t len = wcsnlen(wide, max_chars);
  if (len == 0) {
    return "";
  }
  const int utf8_len = ::WideCharToMultiByte(
      CP_UTF8, 0, wide, static_cast<int>(len), nullptr, 0, nullptr, nullptr);
  if (utf8_len <= 0) {
    return "";
  }
  std::string out(static_cast<size_t>(utf8_len), '\0');
  const int converted = ::WideCharToMultiByte(
      CP_UTF8, 0, wide, static_cast<int>(len), out.data(), utf8_len, nullptr,
      nullptr);
  if (converted <= 0) {
    return "";
  }
  return out;
}

bool ParseUnsignedInt(const std::string& text, UINT* out_value) {
  if (text.empty() || out_value == nullptr) {
    return false;
  }
  uint64_t value = 0;
  for (char ch : text) {
    if (ch < '0' || ch > '9') {
      return false;
    }
    value = value * 10u + static_cast<uint64_t>(ch - '0');
    if (value > static_cast<uint64_t>(std::numeric_limits<UINT>::max())) {
      return false;
    }
  }
  *out_value = static_cast<UINT>(value);
  return true;
}

bool ParseBidirectionalPortId(const std::string& port_id,
                              UINT* out_in_index,
                              UINT* out_out_index) {
  const size_t sep = port_id.find(':');
  if (sep == std::string::npos || sep == 0 || sep + 1 >= port_id.size()) {
    return false;
  }
  const std::string left = port_id.substr(0, sep);
  const std::string right = port_id.substr(sep + 1);
  if (left == "in" || left == "out") {
    return false;
  }
  return ParseUnsignedInt(left, out_in_index) &&
         ParseUnsignedInt(right, out_out_index);
}

std::string FormatMmResultError(const char* prefix, MMRESULT code) {
  wchar_t err_text[MAXERRORLENGTH] = {};
  if (::midiInGetErrorTextW(code, err_text, MAXERRORLENGTH) ==
      MMSYSERR_NOERROR) {
    const std::string utf8 = WideToUtf8(err_text, MAXERRORLENGTH);
    if (!utf8.empty()) {
      return std::string(prefix) + ": " + utf8;
    }
  }
  return std::string(prefix) + " (MMRESULT " + std::to_string(code) + ")";
}

const flutter::EncodableValue* LookupMapValue(
    const flutter::EncodableMap& map,
    const char* key) {
  auto it = map.find(flutter::EncodableValue(std::string(key)));
  if (it == map.end()) {
    return nullptr;
  }
  return &it->second;
}

}  // namespace

WindowsMidiBridge::WindowsMidiBridge(flutter::BinaryMessenger* messenger,
                                     HWND hwnd)
    : hwnd_(hwnd) {
  for (size_t i = 0; i < kRxBufferCount; ++i) {
    rx_storage_[i].assign(kRxBufferSize, 0);
    rx_prepared_[i] = false;
  }
  sysex_buffer_.reserve(1024);

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kMidiChannelName,
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

WindowsMidiBridge::~WindowsMidiBridge() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
  ClosePortInternal(false, "");
  channel_ = nullptr;
}

void CALLBACK WindowsMidiBridge::MidiInProc(HMIDIIN hMidiIn,
                                            UINT wMsg,
                                            DWORD_PTR dwInstance,
                                            DWORD_PTR dwParam1,
                                            DWORD_PTR dwParam2) {
  (void)hMidiIn;
  (void)dwParam2;
  auto* self = reinterpret_cast<WindowsMidiBridge*>(dwInstance);
  if (self == nullptr) {
    return;
  }
  self->OnMidiInMessage(wMsg, dwParam1);
}

void WindowsMidiBridge::OnMidiInMessage(UINT wMsg, DWORD_PTR dwParam1) {
  // Never call WinMM APIs directly inside MidiInProc. Queue raw bytes or
  // disconnect notices and wake the Flutter UI thread via PostMessageW.
  if (wMsg == MIM_LONGDATA) {
    auto* hdr = reinterpret_cast<LPMIDIHDR>(dwParam1);
    if (hdr == nullptr) {
      return;
    }
    const size_t buf_index = static_cast<size_t>(hdr->dwUser);
    PendingEvent ev;
    ev.is_disconnect = false;
    ev.buffer_index = buf_index;
    if (hdr->dwBytesRecorded > 0 && hdr->lpData != nullptr) {
      const auto* bytes = reinterpret_cast<const uint8_t*>(hdr->lpData);
      ev.data.assign(bytes, bytes + hdr->dwBytesRecorded);
    }
    {
      std::lock_guard<std::mutex> lock(event_mutex_);
      pending_events_.push_back(std::move(ev));
    }
    if (hwnd_ != nullptr) {
      ::PostMessageW(hwnd_, kWmBaffleMidiEvent, 0, 0);
    }
  } else if (wMsg == MIM_CLOSE) {
    if (!closing_.load() && is_open_.load()) {
      PendingEvent ev;
      ev.is_disconnect = true;
      ev.reason = "MIDI device disconnected.";
      {
        std::lock_guard<std::mutex> lock(event_mutex_);
        pending_events_.push_back(std::move(ev));
      }
      if (hwnd_ != nullptr) {
        ::PostMessageW(hwnd_, kWmBaffleMidiEvent, 0, 0);
      }
    }
  }
}

void WindowsMidiBridge::DrainEvents() {
  std::vector<PendingEvent> batch;
  {
    std::lock_guard<std::mutex> lock(event_mutex_);
    if (pending_events_.empty()) {
      return;
    }
    batch.swap(pending_events_);
  }

  for (const PendingEvent& ev : batch) {
    if (ev.is_disconnect) {
      ClosePortInternal(true, ev.reason);
      return;
    }

    if (!ev.data.empty()) {
      ProcessIncomingBytes(ev.data.data(), ev.data.size());
    }

    // Recycle buffer back to WinMM input queue if the port is still open.
    if (is_open_.load() && !closing_.load() &&
        ev.buffer_index < kRxBufferCount) {
      std::lock_guard<std::mutex> lock(handle_mutex_);
      if (midi_in_ != nullptr && rx_prepared_[ev.buffer_index]) {
        MIDIHDR* hdr = &rx_headers_[ev.buffer_index];
        hdr->dwBytesRecorded = 0;
        hdr->dwFlags &= ~static_cast<DWORD>(MHDR_DONE);
        ::midiInAddBuffer(midi_in_, hdr, sizeof(MIDIHDR));
      }
    }
  }
}

void WindowsMidiBridge::ProcessIncomingBytes(const uint8_t* data,
                                             size_t count) {
  for (size_t i = 0; i < count; ++i) {
    const uint8_t b = data[i];
    if (b >= 0xF8) {
      // Real-time MIDI bytes may legally interleave inside SysEx.
      continue;
    }
    if (b == 0xF0) {
      sysex_buffer_.clear();
      sysex_buffer_.push_back(b);
      in_sysex_ = true;
    } else if (b == 0xF7) {
      if (in_sysex_) {
        sysex_buffer_.push_back(b);
        if (channel_) {
          channel_->InvokeMethod(
              "onSysEx",
              std::make_unique<flutter::EncodableValue>(sysex_buffer_));
        }
        sysex_buffer_.clear();
        in_sysex_ = false;
      }
    } else if (b >= 0x80) {
      sysex_buffer_.clear();
      in_sysex_ = false;
    } else if (in_sysex_) {
      if (sysex_buffer_.size() >= kMaxSysExBytes) {
        sysex_buffer_.clear();
        in_sysex_ = false;
      } else {
        sysex_buffer_.push_back(b);
      }
    }
  }
}

void WindowsMidiBridge::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "isSupported") {
    result->Success(flutter::EncodableValue(true));
  } else if (method == "listPorts") {
    HandleListPorts(std::move(result));
  } else if (method == "openPort") {
    HandleOpenPort(call.arguments(), std::move(result));
  } else if (method == "closePort") {
    HandleClosePort(std::move(result));
  } else if (method == "sendSysEx") {
    HandleSendSysEx(call.arguments(), std::move(result));
  } else {
    result->NotImplemented();
  }
}

void WindowsMidiBridge::HandleListPorts(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  struct RawPort {
    UINT index = 0;
    std::string name;
    bool paired = false;
  };

  const UINT in_count = ::midiInGetNumDevs();
  std::vector<RawPort> in_ports;
  in_ports.reserve(in_count);
  for (UINT i = 0; i < in_count; ++i) {
    MIDIINCAPSW caps = {};
    if (::midiInGetDevCapsW(static_cast<UINT_PTR>(i), &caps, sizeof(caps)) ==
        MMSYSERR_NOERROR) {
      RawPort p;
      p.index = i;
      p.name = WideToUtf8(caps.szPname, MAXPNAMELEN);
      if (p.name.empty()) {
        p.name = "MIDI In " + std::to_string(i);
      }
      in_ports.push_back(std::move(p));
    }
  }

  const UINT out_count = ::midiOutGetNumDevs();
  std::vector<RawPort> out_ports;
  out_ports.reserve(out_count);
  for (UINT i = 0; i < out_count; ++i) {
    MIDIOUTCAPSW caps = {};
    if (::midiOutGetDevCapsW(static_cast<UINT_PTR>(i), &caps, sizeof(caps)) ==
        MMSYSERR_NOERROR) {
      RawPort p;
      p.index = i;
      p.name = WideToUtf8(caps.szPname, MAXPNAMELEN);
      if (p.name.empty()) {
        p.name = "MIDI Out " + std::to_string(i);
      }
      out_ports.push_back(std::move(p));
    }
  }

  flutter::EncodableList results;

  // Pair matching input/output device names 1-to-1 into bidirectional entries.
  for (RawPort& in_port : in_ports) {
    for (RawPort& out_port : out_ports) {
      if (!out_port.paired && out_port.name == in_port.name) {
        in_port.paired = true;
        out_port.paired = true;
        flutter::EncodableMap entry;
        entry[flutter::EncodableValue("id")] = flutter::EncodableValue(
            std::to_string(in_port.index) + ":" +
            std::to_string(out_port.index));
        entry[flutter::EncodableValue("name")] =
            flutter::EncodableValue(in_port.name);
        entry[flutter::EncodableValue("isInput")] =
            flutter::EncodableValue(true);
        entry[flutter::EncodableValue("isOutput")] =
            flutter::EncodableValue(true);
        results.emplace_back(std::move(entry));
        break;
      }
    }
  }

  // Expose unmatched ports gracefully without crashing.
  for (const RawPort& in_port : in_ports) {
    if (in_port.paired) continue;
    flutter::EncodableMap entry;
    entry[flutter::EncodableValue("id")] =
        flutter::EncodableValue("in:" + std::to_string(in_port.index));
    entry[flutter::EncodableValue("name")] =
        flutter::EncodableValue(in_port.name);
    entry[flutter::EncodableValue("isInput")] = flutter::EncodableValue(true);
    entry[flutter::EncodableValue("isOutput")] = flutter::EncodableValue(false);
    results.emplace_back(std::move(entry));
  }
  for (const RawPort& out_port : out_ports) {
    if (out_port.paired) continue;
    flutter::EncodableMap entry;
    entry[flutter::EncodableValue("id")] =
        flutter::EncodableValue("out:" + std::to_string(out_port.index));
    entry[flutter::EncodableValue("name")] =
        flutter::EncodableValue(out_port.name);
    entry[flutter::EncodableValue("isInput")] = flutter::EncodableValue(false);
    entry[flutter::EncodableValue("isOutput")] = flutter::EncodableValue(true);
    results.emplace_back(std::move(entry));
  }

  result->Success(flutter::EncodableValue(std::move(results)));
}

void WindowsMidiBridge::HandleOpenPort(
    const flutter::EncodableValue* args,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (args == nullptr) {
    result->Error("invalidArgs", "openPort requires map argument 'portId'.");
    return;
  }
  const auto* map = std::get_if<flutter::EncodableMap>(args);
  if (map == nullptr) {
    result->Error("invalidArgs", "openPort requires a map argument.");
    return;
  }
  const flutter::EncodableValue* id_val = LookupMapValue(*map, "portId");
  const auto* port_id =
      id_val != nullptr ? std::get_if<std::string>(id_val) : nullptr;
  if (port_id == nullptr || port_id->empty()) {
    result->Error("invalidArgs", "openPort requires string 'portId'.");
    return;
  }

  UINT in_idx = 0;
  UINT out_idx = 0;
  if (!ParseBidirectionalPortId(*port_id, &in_idx, &out_idx)) {
    result->Error("portNotFound",
                  "Port '" + *port_id +
                      "' is not a bidirectional WinMM MIDI port pair.");
    return;
  }

  if (in_idx >= ::midiInGetNumDevs() || out_idx >= ::midiOutGetNumDevs()) {
    result->Error("portNotFound",
                  "WinMM MIDI port '" + *port_id + "' is no longer present.");
    return;
  }

  ClosePortInternal(false, "");

  HMIDIIN new_in = nullptr;
  const MMRESULT in_res =
      ::midiInOpen(&new_in, in_idx, reinterpret_cast<DWORD_PTR>(MidiInProc),
                   reinterpret_cast<DWORD_PTR>(this), CALLBACK_FUNCTION);
  if (in_res != MMSYSERR_NOERROR || new_in == nullptr) {
    const std::string detail =
        FormatMmResultError("Failed to open WinMM MIDI input", in_res);
    if (in_res == MMSYSERR_ALLOCATED) {
      result->Error("portBusy", detail);
    } else if (in_res == MMSYSERR_BADDEVICEID ||
               in_res == MMSYSERR_NODRIVER) {
      result->Error("portNotFound", detail);
    } else {
      result->Error("openFailed", detail);
    }
    return;
  }

  HMIDIOUT new_out = nullptr;
  const MMRESULT out_res =
      ::midiOutOpen(&new_out, out_idx, 0, 0, CALLBACK_NULL);
  if (out_res != MMSYSERR_NOERROR || new_out == nullptr) {
    ::midiInClose(new_in);
    const std::string detail =
        FormatMmResultError("Failed to open WinMM MIDI output", out_res);
    if (out_res == MMSYSERR_ALLOCATED) {
      result->Error("portBusy", detail);
    } else if (out_res == MMSYSERR_BADDEVICEID ||
               out_res == MMSYSERR_NODRIVER) {
      result->Error("portNotFound", detail);
    } else {
      result->Error("openFailed", detail);
    }
    return;
  }

  {
    std::lock_guard<std::mutex> lock(handle_mutex_);
    midi_in_ = new_in;
    midi_out_ = new_out;
    closing_.store(false);
    is_open_.store(true);

    for (size_t i = 0; i < kRxBufferCount; ++i) {
      MIDIHDR* hdr = &rx_headers_[i];
      *hdr = {};
      hdr->lpData = reinterpret_cast<LPSTR>(rx_storage_[i].data());
      hdr->dwBufferLength = static_cast<DWORD>(rx_storage_[i].size());
      hdr->dwUser = static_cast<DWORD_PTR>(i);

      if (::midiInPrepareHeader(midi_in_, hdr, sizeof(MIDIHDR)) ==
          MMSYSERR_NOERROR) {
        rx_prepared_[i] = true;
        const MMRESULT add_res =
            ::midiInAddBuffer(midi_in_, hdr, sizeof(MIDIHDR));
        if (add_res != MMSYSERR_NOERROR) {
          ::midiInUnprepareHeader(midi_in_, hdr, sizeof(MIDIHDR));
          rx_prepared_[i] = false;
        }
      } else {
        rx_prepared_[i] = false;
      }
    }
  }

  const MMRESULT start_res = ::midiInStart(new_in);
  if (start_res != MMSYSERR_NOERROR) {
    ClosePortInternal(false, "");
    result->Error("openFailed", FormatMmResultError(
                                    "Failed to start WinMM MIDI input",
                                    start_res));
    return;
  }

  result->Success();
}

void WindowsMidiBridge::HandleClosePort(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  ClosePortInternal(false, "");
  result->Success();
}

void WindowsMidiBridge::HandleSendSysEx(
    const flutter::EncodableValue* args,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (args == nullptr) {
    result->Error("invalidArgs", "sendSysEx requires map argument 'bytes'.");
    return;
  }
  const auto* map = std::get_if<flutter::EncodableMap>(args);
  if (map == nullptr) {
    result->Error("invalidArgs", "sendSysEx requires a map argument.");
    return;
  }
  const flutter::EncodableValue* bytes_val = LookupMapValue(*map, "bytes");
  const auto* bytes = bytes_val != nullptr
                          ? std::get_if<std::vector<uint8_t>>(bytes_val)
                          : nullptr;
  if (bytes == nullptr || bytes->size() < 2 || bytes->front() != 0xF0 ||
      bytes->back() != 0xF7) {
    result->Error("invalidArgs",
                  "sendSysEx payload must be a complete F0...F7 message.");
    return;
  }

  std::lock_guard<std::mutex> write_lock(write_mutex_);
  HMIDIOUT out_handle = nullptr;
  {
    std::lock_guard<std::mutex> lock(handle_mutex_);
    out_handle = midi_out_;
  }
  if (out_handle == nullptr || !is_open_.load() || closing_.load()) {
    result->Error("portClosed", "MIDI output port is not open.");
    return;
  }

  std::vector<uint8_t> tx_copy(*bytes);
  MIDIHDR hdr = {};
  hdr.lpData = reinterpret_cast<LPSTR>(tx_copy.data());
  hdr.dwBufferLength = static_cast<DWORD>(tx_copy.size());
  hdr.dwBytesRecorded = hdr.dwBufferLength;

  const MMRESULT prep_res =
      ::midiOutPrepareHeader(out_handle, &hdr, sizeof(hdr));
  if (prep_res != MMSYSERR_NOERROR) {
    result->Error("sendFailed",
                  FormatMmResultError("midiOutPrepareHeader failed", prep_res));
    return;
  }

  const MMRESULT send_res = ::midiOutLongMsg(out_handle, &hdr, sizeof(hdr));
  if (send_res != MMSYSERR_NOERROR) {
    ::midiOutUnprepareHeader(out_handle, &hdr, sizeof(hdr));
    result->Error("sendFailed",
                  FormatMmResultError("midiOutLongMsg failed", send_res));
    return;
  }

  // Wait until the driver finishes transmitting before unpreparing/freeing.
  const ULONGLONG start_tick = ::GetTickCount64();
  bool timed_out = false;
  while ((hdr.dwFlags & MHDR_DONE) == 0) {
    if (::GetTickCount64() - start_tick >= kMaxSendWaitMs) {
      timed_out = true;
      break;
    }
    ::Sleep(1);
  }

  MMRESULT unprep_res =
      ::midiOutUnprepareHeader(out_handle, &hdr, sizeof(hdr));
  while (unprep_res == MIDIERR_STILLPLAYING) {
    if (::GetTickCount64() - start_tick >= kMaxSendWaitMs + 500) {
      ::midiOutReset(out_handle);
      unprep_res = ::midiOutUnprepareHeader(out_handle, &hdr, sizeof(hdr));
      break;
    }
    ::Sleep(1);
    unprep_res = ::midiOutUnprepareHeader(out_handle, &hdr, sizeof(hdr));
  }

  if (timed_out) {
    result->Error("sendFailed",
                  "Timed out waiting for WinMM SysEx transmission.");
    return;
  }
  result->Success();
}

void WindowsMidiBridge::ClosePort() {
  ClosePortInternal(false, "");
}

void WindowsMidiBridge::ClosePortInternal(bool emit_disconnect,
                                          const std::string& reason) {
  closing_.store(true);
  is_open_.store(false);

  {
    std::lock_guard<std::mutex> write_lock(write_mutex_);
    std::lock_guard<std::mutex> lock(handle_mutex_);

    if (midi_in_ != nullptr) {
      ::midiInStop(midi_in_);
      ::midiInReset(midi_in_);
      for (size_t i = 0; i < kRxBufferCount; ++i) {
        if (rx_prepared_[i]) {
          ::midiInUnprepareHeader(midi_in_, &rx_headers_[i], sizeof(MIDIHDR));
          rx_prepared_[i] = false;
        }
      }
      ::midiInClose(midi_in_);
      midi_in_ = nullptr;
    }

    if (midi_out_ != nullptr) {
      ::midiOutReset(midi_out_);
      ::midiOutClose(midi_out_);
      midi_out_ = nullptr;
    }

    {
      std::lock_guard<std::mutex> ev_lock(event_mutex_);
      pending_events_.clear();
    }
    sysex_buffer_.clear();
    in_sysex_ = false;
    closing_.store(false);
  }

  if (emit_disconnect && channel_) {
    channel_->InvokeMethod(
        "onDisconnected",
        std::make_unique<flutter::EncodableValue>(
            reason.empty() ? std::string("MIDI device disconnected.")
                           : reason));
  }
}
