#ifndef RUNNER_MIDI_BRIDGE_H_
#define RUNNER_MIDI_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>
#include <mmsystem.h>

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// Custom window message used by the WinMM callback thread to wake the Flutter
// platform/UI thread so channel invocations never run off-thread.
constexpr UINT kWmBaffleMidiEvent = WM_APP + 0x42;

// Zero-dependency Windows WinMM USB-MIDI bridge exposed over
// MethodChannel("baffle/midi"). Compiled cleanly with /W4 /WX and
// _HAS_EXCEPTIONS=0 (no C++ exceptions).
class WindowsMidiBridge {
 public:
  WindowsMidiBridge(flutter::BinaryMessenger* messenger, HWND hwnd);
  ~WindowsMidiBridge();

  WindowsMidiBridge(const WindowsMidiBridge&) = delete;
  WindowsMidiBridge& operator=(const WindowsMidiBridge&) = delete;

  // Drains queued WinMM receive/disconnect events on the Flutter UI thread.
  void DrainEvents();

  // Idempotently closes any open WinMM input/output handles.
  void ClosePort();

 private:
  struct PendingEvent {
    bool is_disconnect = false;
    size_t buffer_index = 0;
    std::vector<uint8_t> data;
    std::string reason;
  };

  static constexpr size_t kRxBufferCount = 4;
  static constexpr size_t kRxBufferSize = 4096;
  static constexpr size_t kMaxSysExBytes = 16384;

  static void CALLBACK MidiInProc(HMIDIIN hMidiIn,
                                  UINT wMsg,
                                  DWORD_PTR dwInstance,
                                  DWORD_PTR dwParam1,
                                  DWORD_PTR dwParam2);

  void OnMidiInMessage(UINT wMsg, DWORD_PTR dwParam1);
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void HandleListPorts(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleOpenPort(
      const flutter::EncodableValue* args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleClosePort(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  void HandleSendSysEx(
      const flutter::EncodableValue* args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void ProcessIncomingBytes(const uint8_t* data, size_t count);
  void ClosePortInternal(bool emit_disconnect, const std::string& reason);

  HWND hwnd_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  std::mutex handle_mutex_;
  std::mutex write_mutex_;
  HMIDIIN midi_in_ = nullptr;
  HMIDIOUT midi_out_ = nullptr;
  std::atomic<bool> is_open_{false};
  std::atomic<bool> closing_{false};

  std::array<std::vector<uint8_t>, kRxBufferCount> rx_storage_{};
  std::array<MIDIHDR, kRxBufferCount> rx_headers_{};
  std::array<bool, kRxBufferCount> rx_prepared_{};

  std::mutex event_mutex_;
  std::vector<PendingEvent> pending_events_;

  // Only accessed on the UI thread inside DrainEvents / ClosePortInternal.
  std::vector<uint8_t> sysex_buffer_;
  bool in_sysex_ = false;
};

#endif  // RUNNER_MIDI_BRIDGE_H_

