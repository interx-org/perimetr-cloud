#ifndef RUNNER_OFFICE_ASSETS_H_
#define RUNNER_OFFICE_ASSETS_H_

#include <memory>
#include <string>

#include "office_policy.h"

// Keeps the static editor scripts of one server in memory between documents.
// Nothing is written to disk, and only /office-assets and versioned scripts are
// requested: no capability, cookie or other credential is involved.
//
// Used on the UI thread; the download runs on a thread of its own.
class OfficeAssets {
 public:
  using Body = std::shared_ptr<const std::string>;

  OfficeAssets() = default;
  ~OfficeAssets();

  OfficeAssets(const OfficeAssets&) = delete;
  OfficeAssets& operator=(const OfficeAssets&) = delete;

  // Starts a bounded preload and returns at once. Scripts of
  // any other server are dropped. False if the leaf itself is unusable; later
  // failures only mean that the editor loads the script by itself.
  bool Warm(const office::AssetScope& scope);

  // Drops the scripts and stops the download.
  void Reset();

  // Null unless exactly this script of exactly this server has been loaded.
  Body Find(const office::Request& request,
            const std::string& method,
            const std::string& uri) const;

 private:
  struct Job;

  static void Load(std::shared_ptr<Job> job);

  std::shared_ptr<Job> job_;
};

#endif  // RUNNER_OFFICE_ASSETS_H_
