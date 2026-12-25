#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shellapi.h>

#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  file_drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "baffle/file_drop",
          &flutter::StandardMethodCodec::GetInstance());

  midi_bridge_ = std::make_unique<WindowsMidiBridge>(
      flutter_controller_->engine()->messenger(), GetHandle());

  // Enable Win32 shell file/folder drops (WM_DROPFILES) on the top-level
  // window. Because Flutter's child HWND does not register an OLE IDropTarget,
  // Windows routes shell drops over the client area up to this top-level HWND
  // without altering child focus, resize, DPI, or IME behavior.
  // Note: Windows UIPI blocks drops from elevated (Administrator) Explorer
  // windows into a non-elevated app process (standard Windows behavior).
  if (GetHandle() != nullptr) {
    ::DragAcceptFiles(GetHandle(), TRUE);
  }

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (GetHandle() != nullptr) {
    ::DragAcceptFiles(GetHandle(), FALSE);
  }
  if (midi_bridge_) {
    midi_bridge_ = nullptr;
  }
  if (file_drop_channel_) {
    file_drop_channel_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;

    case kWmBaffleMidiEvent:
      if (midi_bridge_) {
        midi_bridge_->DrainEvents();
      }
      return 0;

    case WM_DROPFILES: {
      HDROP hdrop = reinterpret_cast<HDROP>(wparam);
      if (hdrop == nullptr) {
        return 0;
      }

      const UINT file_count = ::DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      flutter::EncodableList dropped_paths;
      if (file_count > 0) {
        dropped_paths.reserve(static_cast<size_t>(file_count));
      }

      for (UINT i = 0; i < file_count; ++i) {
        const UINT char_len = ::DragQueryFileW(hdrop, i, nullptr, 0);
        if (char_len == 0) {
          continue;
        }

        std::vector<wchar_t> wide_path(static_cast<size_t>(char_len) + 1,
                                       L'\0');
        const UINT copied_len =
            ::DragQueryFileW(hdrop, i, wide_path.data(), char_len + 1);
        if (copied_len == 0) {
          continue;
        }

        const int utf8_size = ::WideCharToMultiByte(
            CP_UTF8, 0, wide_path.data(), static_cast<int>(copied_len),
            nullptr, 0, nullptr, nullptr);
        if (utf8_size <= 0) {
          continue;
        }

        std::string utf8_path(static_cast<size_t>(utf8_size), '\0');
        const int converted = ::WideCharToMultiByte(
            CP_UTF8, 0, wide_path.data(), static_cast<int>(copied_len),
            utf8_path.data(), utf8_size, nullptr, nullptr);
        if (converted > 0) {
          dropped_paths.emplace_back(
              flutter::EncodableValue(std::move(utf8_path)));
        }
      }

      ::DragFinish(hdrop);

      if (!dropped_paths.empty() && file_drop_channel_) {
        file_drop_channel_->InvokeMethod(
            "onFilesDropped",
            std::make_unique<flutter::EncodableValue>(
                std::move(dropped_paths)));
      }
      return 0;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
