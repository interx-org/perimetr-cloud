#ifndef RUNNER_FILES_BRIDGE_H_
#define RUNNER_FILES_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

// Serves the perimetr/files channel: pick reads one file chosen in the system
// dialog, save writes a new file and never replaces an existing one. Must be
// destroyed before the Flutter engine.
class FilesBridge {
 public:
  FilesBridge(flutter::BinaryMessenger* messenger, HWND owner);
  ~FilesBridge();

  FilesBridge(const FilesBridge&) = delete;
  FilesBridge& operator=(const FilesBridge&) = delete;

  // The dialog runs its own message loop inside the channel handler, so the
  // owner window must not be closed meanwhile.
  bool showing() const { return showing_; }

 private:
  bool showing_ = false;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_FILES_BRIDGE_H_
