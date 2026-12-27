# Pinned WebView2 SDK. Never downloads anything: the .nupkg is supplied by the
# person building, see WINDOWS-QA.md. Defines the webview2_sdk target.
set(WEBVIEW2_VERSION "1.0.2903.40")
# SHA-256 of the .nupkg in lower case. Enforced as soon as it is filled in.
set(WEBVIEW2_NUPKG_SHA256 "ef128016dd1e51c59178c827ed5b8aa3322c57afa8675d930f8109505542ad74")

# `flutter build windows` cannot forward -D options, hence the variable.
if(NOT "$ENV{PERIMETR_WEBVIEW2_NUPKG}" STREQUAL "")
  file(TO_CMAKE_PATH "$ENV{PERIMETR_WEBVIEW2_NUPKG}" WEBVIEW2_NUPKG)
else()
  set(WEBVIEW2_NUPKG
    "${CMAKE_CURRENT_LIST_DIR}/third_party/microsoft.web.webview2.${WEBVIEW2_VERSION}.nupkg")
endif()
if(NOT EXISTS "${WEBVIEW2_NUPKG}")
  message(FATAL_ERROR
    "WebView2 SDK ${WEBVIEW2_VERSION} not found: ${WEBVIEW2_NUPKG}\n"
    "See windows/WINDOWS-QA.md.")
endif()

file(SHA256 "${WEBVIEW2_NUPKG}" WEBVIEW2_ACTUAL_SHA256)
if(WEBVIEW2_NUPKG_SHA256 STREQUAL "")
  message(WARNING
    "WebView2 SDK hash is not pinned. After verifying the package signature, "
    "set WEBVIEW2_NUPKG_SHA256 in windows/webview2.cmake to "
    "${WEBVIEW2_ACTUAL_SHA256}")
elseif(NOT WEBVIEW2_NUPKG_SHA256 STREQUAL WEBVIEW2_ACTUAL_SHA256)
  message(FATAL_ERROR "WebView2 SDK hash mismatch: ${WEBVIEW2_ACTUAL_SHA256}")
endif()

# The hash in the path keeps a replaced package from reusing old files.
set(WEBVIEW2_DIR "${CMAKE_BINARY_DIR}/webview2-${WEBVIEW2_ACTUAL_SHA256}")
if(NOT EXISTS "${WEBVIEW2_DIR}/extracted")
  file(REMOVE_RECURSE "${WEBVIEW2_DIR}")
  file(MAKE_DIRECTORY "${WEBVIEW2_DIR}")
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E tar xf "${WEBVIEW2_NUPKG}"
    WORKING_DIRECTORY "${WEBVIEW2_DIR}"
    RESULT_VARIABLE WEBVIEW2_EXTRACT_RESULT)
  if(NOT WEBVIEW2_EXTRACT_RESULT EQUAL 0)
    message(FATAL_ERROR "Cannot extract the WebView2 SDK package.")
  endif()
  file(WRITE "${WEBVIEW2_DIR}/extracted" "")
endif()

file(GLOB WEBVIEW2_NUSPEC "${WEBVIEW2_DIR}/*.nuspec")
if(NOT WEBVIEW2_NUSPEC)
  message(FATAL_ERROR "The WebView2 SDK package has no .nuspec file.")
endif()
file(READ "${WEBVIEW2_NUSPEC}" WEBVIEW2_NUSPEC_TEXT)
string(FIND "${WEBVIEW2_NUSPEC_TEXT}" "<version>${WEBVIEW2_VERSION}</version>"
  WEBVIEW2_VERSION_AT)
if(WEBVIEW2_VERSION_AT EQUAL -1)
  message(FATAL_ERROR "The WebView2 SDK package is not ${WEBVIEW2_VERSION}.")
endif()

if("${CMAKE_VS_PLATFORM_NAME}" STREQUAL "ARM64")
  set(WEBVIEW2_ARCH "arm64")
else()
  set(WEBVIEW2_ARCH "x64")
endif()

# The static loader adds no DLL to the bundle. SYSTEM keeps /W4 /WX away from
# Microsoft's headers.
add_library(webview2_sdk INTERFACE)
target_include_directories(webview2_sdk SYSTEM INTERFACE
  "${WEBVIEW2_DIR}/build/native/include")
target_link_libraries(webview2_sdk INTERFACE
  "${WEBVIEW2_DIR}/build/native/${WEBVIEW2_ARCH}/WebView2LoaderStatic.lib"
  "version.lib")