#ifndef RUNNER_OFFICE_BRIDGE_H_
#define RUNNER_OFFICE_BRIDGE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

class OfficeAssets;
class OfficeSession;

// Serves the perimetr/office channel. Must be destroyed before the Flutter
// engine.
//   open   shows the ONLYOFFICE editor in a modal window owned by |owner|;
//   warm   {base, origin, leaf}: starts loading the static editor scripts and
//          returns true without waiting for them;
//   reset  forgets those scripts. To be called when the login ends.
class OfficeBridge {
 public:
  OfficeBridge(flutter::BinaryMessenger* messenger, HWND owner);
  ~OfficeBridge();

  OfficeBridge(const OfficeBridge&) = delete;
  OfficeBridge& operator=(const OfficeBridge&) = delete;

  // The application is to be closed. True if an editor is open: it saves first,
  // and |owner| gets WM_CLOSE again once it is closed.
  bool DeferClose();

  // WM_QUERYENDSESSION and WM_ENDSESSION of |owner|. The first is true if
  // Windows must wait for the editor.
  bool BlockSessionEnd();
  void OnSessionEnd(bool ending);

 private:
  using Result = flutter::MethodResult<flutter::EncodableValue>;

  void Open(const flutter::EncodableValue* arguments,
            std::shared_ptr<Result> result);
  void Warm(const flutter::EncodableValue* arguments, Result& result);

  HWND owner_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  // Outlives a single document; shared with the open session.
  std::shared_ptr<OfficeAssets> assets_;
  // Set while the editor window exists.
  std::shared_ptr<OfficeSession> session_;
};

#endif  // RUNNER_OFFICE_BRIDGE_H_
