#ifndef RUNNER_OFFICE_LEAF_H_
#define RUNNER_OFFICE_LEAF_H_

#include <windows.h>

#include <wincrypt.h>

#include <array>
#include <cstdint>
#include <vector>

// Checks of the server certificate that Dart has authenticated with the CA of
// the profile. Nothing here reads or changes the Windows certificate stores.
namespace office {

// True if |leaf| is one whole DER certificate that is valid now and has |ip|
// among its subject alternative names.
bool IsLeafUsable(const std::vector<std::uint8_t>& leaf,
                  const std::array<std::uint8_t, 4>& ip);

// Byte for byte comparison.
bool IsSameLeaf(const CERT_CONTEXT* certificate,
                const std::vector<std::uint8_t>& leaf);

}  // namespace office

#endif  // RUNNER_OFFICE_LEAF_H_
