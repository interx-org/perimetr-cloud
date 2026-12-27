# Standalone regression check; not part of the Flutter build.
#   cmake -S windows/test -B <build dir>
#   cmake --build <build dir> --config Release
#   ctest --test-dir <build dir> -C Release --output-on-failure
cmake_minimum_required(VERSION 3.14)
project(perimetr_office_policy_test LANGUAGES CXX)

enable_testing()

add_executable(office_policy_test
  "office_policy_test.cpp"
  "../runner/office_policy.cpp"
)
add_executable(offline_policy_test
  "offline_policy_test.cpp"
  "../runner/offline_policy.cpp"
)
add_executable(files_policy_test
  "files_policy_test.cpp"
  "../runner/files_policy.cpp"
)
foreach(test office_policy_test offline_policy_test files_policy_test)
  target_compile_features(${test} PRIVATE cxx_std_17)
  if(MSVC)
    target_compile_options(${test} PRIVATE /W4 /WX /EHsc)
  endif()
endforeach()

add_test(NAME office_policy COMMAND office_policy_test)
add_test(NAME offline_policy COMMAND offline_policy_test)
add_test(NAME files_policy COMMAND files_policy_test)
