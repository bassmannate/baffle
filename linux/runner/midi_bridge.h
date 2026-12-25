#ifndef RUNNER_MIDI_BRIDGE_H_
#define RUNNER_MIDI_BRIDGE_H_

#include <flutter_linux/flutter_linux.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

typedef struct _snd_rawmidi snd_rawmidi_t;

// Zero-dependency Linux ALSA RawMIDI bridge exposed over
// MethodChannel("baffle/midi"). Handles bidirectional SysEx I/O, multi-packet
// reassembly, disconnect detection, and GLib main-loop callback marshaling.
class LinuxMidiBridge {
 public:
  explicit LinuxMidiBridge(FlBinaryMessenger* messenger);
  ~LinuxMidiBridge();

  LinuxMidiBridge(const LinuxMidiBridge&) = delete;
  LinuxMidiBridge& operator=(const LinuxMidiBridge&) = delete;

  // Idempotently closes any open ALSA RawMIDI port and joins the reader thread.
  void ClosePort();

 private:
  struct DispatchState {
    std::mutex mutex;
    bool alive = true;
    FlMethodChannel* channel = nullptr;
  };

  struct IdleEvent {
    std::shared_ptr<DispatchState> state;
    bool is_disconnect = false;
    std::vector<uint8_t> sysex_bytes;
    std::string reason;
  };

  static void MethodCallHandler(FlMethodChannel* channel,
                                FlMethodCall* method_call,
                                gpointer user_data);
  static gboolean DispatchIdleEvent(gpointer user_data);

  void HandleMethodCall(FlMethodCall* method_call);
  FlMethodResponse* HandleListPorts();
  FlMethodResponse* HandleOpenPort(FlValue* args);
  FlMethodResponse* HandleClosePort();
  FlMethodResponse* HandleSendSysEx(FlValue* args);

  void ReaderLoop(snd_rawmidi_t* input_handle, int wakeup_fd);
  void ProcessIncomingBytes(const uint8_t* data,
                            size_t count,
                            std::vector<uint8_t>* sysex_buffer,
                            bool* in_sysex);
  void PostSysEx(std::vector<uint8_t> bytes);
  void PostDisconnected(const std::string& reason);
  void CloseHandlesLocked();

  std::shared_ptr<DispatchState> dispatch_state_;

  std::mutex lifecycle_mutex_;
  std::mutex write_mutex_;
  snd_rawmidi_t* input_handle_ = nullptr;
  snd_rawmidi_t* output_handle_ = nullptr;
  int wakeup_fd_ = -1;
  std::atomic<bool> running_{false};
  std::atomic<bool> closing_{false};
  std::thread reader_thread_;
};

#endif  // RUNNER_MIDI_BRIDGE_H_

