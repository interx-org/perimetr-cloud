#ifndef RUNNER_OFFLINE_BRIDGE_H_
#define RUNNER_OFFLINE_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

// Serves the perimetr/offline channel, method reveal: opens a folder of the
// offline files in Explorer. The argument is the absolute path as a string.
// Creates and changes nothing. Must be destroyed before the Flutter engine.
class OfflineBridge {
 public:
  OfflineBridge(flutter::BinaryMessenger* messenger, HWND owner);
  ~OfflineBridge();

  OfflineBridge(const OfflineBridge&) = delete;
  OfflineBridge& operator=(const OfflineBridge&) = delete;

 private:
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_OFFLINE_BRIDGE_H_
