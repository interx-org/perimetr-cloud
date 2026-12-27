#include "office_leaf.h"

#include <cstring>

namespace office {

bool IsLeafUsable(const std::vector<std::uint8_t>& leaf,
                  const std::array<std::uint8_t, 4>& ip) {
  const CERT_CONTEXT* certificate = ::CertCreateCertificateContext(
      X509_ASN_ENCODING, leaf.data(), static_cast<DWORD>(leaf.size()));
  if (certificate == nullptr) {
    return false;
  }
  bool has_address = false;
  const bool current =
      certificate->cbCertEncoded == leaf.size() &&
      ::CertVerifyTimeValidity(nullptr, certificate->pCertInfo) == 0;
  const CERT_EXTENSION* extension = ::CertFindExtension(
      szOID_SUBJECT_ALT_NAME2, certificate->pCertInfo->cExtension,
      certificate->pCertInfo->rgExtension);
  if (current && extension != nullptr) {
    CERT_ALT_NAME_INFO* names = nullptr;
    DWORD size = 0;
    if (::CryptDecodeObjectEx(X509_ASN_ENCODING, X509_ALTERNATE_NAME,
                              extension->Value.pbData, extension->Value.cbData,
                              CRYPT_DECODE_ALLOC_FLAG, nullptr, &names,
                              &size)) {
      for (DWORD i = 0; i < names->cAltEntry; ++i) {
        const CERT_ALT_NAME_ENTRY& entry = names->rgAltEntry[i];
        if (entry.dwAltNameChoice == CERT_ALT_NAME_IP_ADDRESS &&
            entry.IPAddress.cbData == ip.size() &&
            std::memcmp(entry.IPAddress.pbData, ip.data(), ip.size()) == 0) {
          has_address = true;
        }
      }
      ::LocalFree(names);
    }
  }
  ::CertFreeCertificateContext(certificate);
  return current && has_address;
}

bool IsSameLeaf(const CERT_CONTEXT* certificate,
                const std::vector<std::uint8_t>& leaf) {
  return certificate != nullptr && !leaf.empty() &&
         certificate->cbCertEncoded == leaf.size() &&
         std::memcmp(certificate->pbCertEncoded, leaf.data(), leaf.size()) == 0;
}

}  // namespace office
