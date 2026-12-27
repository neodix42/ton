# The mesh build helper reconfigures this tree on every compile-copy. Read its
# environment each time so a training build does not become a cached default.
if(DEFINED ENV{TON_PGO_MODE})
  set(TON_PGO_MODE "$ENV{TON_PGO_MODE}")
endif()
if(NOT DEFINED TON_PGO_MODE OR TON_PGO_MODE STREQUAL "" OR TON_PGO_MODE STREQUAL "off")
  return()
endif()
if(NOT TON_PGO_MODE MATCHES "^(generate|use)$")
  message(FATAL_ERROR "TON_PGO_MODE must be off, generate, or use (got '${TON_PGO_MODE}')")
endif()
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux" OR NOT CMAKE_C_COMPILER_ID STREQUAL "Clang"
   OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "Clang")
  message(FATAL_ERROR "TON_PGO_MODE=${TON_PGO_MODE} requires Linux and Clang for both C and C++")
endif()
if(NOT CMAKE_CONFIGURATION_TYPES AND NOT CMAKE_BUILD_TYPE STREQUAL "Release")
  message(FATAL_ERROR "TON_PGO_MODE=${TON_PGO_MODE} requires CMAKE_BUILD_TYPE=Release")
endif()

if(TON_PGO_MODE STREQUAL "generate")
  set(ton_pgo_flag "-fprofile-generate")
  # validator-engine selects its output when it starts. Other instrumented
  # programs, including code generators used by the build, discard their data.
  set(ton_pgo_compile_flags "${ton_pgo_flag}" "-fprofile-update=atomic"
    "SHELL:-Xclang -fprofile-instrument-path=/dev/null")
  message(STATUS "TON PGO: instrumenting Release builds for validator training")
else()
  if(DEFINED ENV{TON_PGO_PROFILE})
    set(TON_PGO_PROFILE "$ENV{TON_PGO_PROFILE}")
  endif()
  if(NOT IS_ABSOLUTE "${TON_PGO_PROFILE}" OR NOT EXISTS "${TON_PGO_PROFILE}" OR IS_DIRECTORY "${TON_PGO_PROFILE}")
    message(FATAL_ERROR "TON_PGO_MODE=use needs TON_PGO_PROFILE set to the absolute path of a merged .profdata file")
  endif()
  # Put the profile's content in the compiler and linker command lines through
  # its filename. Ninja and ccache then invalidate even for an in-place update.
  file(SHA256 "${TON_PGO_PROFILE}" ton_pgo_hash)
  set(ton_pgo_index "${CMAKE_CURRENT_BINARY_DIR}/pgo/${ton_pgo_hash}.profdata")
  configure_file("${TON_PGO_PROFILE}" "${ton_pgo_index}" COPYONLY)
  set(ton_pgo_flag "-fprofile-use=${ton_pgo_index}")
  # Other executables' main functions have a different CFG than the training
  # validator's main. Keep Clang's IR profile warnings visible under -Werror.
  set(ton_pgo_compile_flags "${ton_pgo_flag}" "-Wno-error=backend-plugin")
  message(STATUS "TON PGO: optimizing Release builds with ${TON_PGO_PROFILE} (SHA256 ${ton_pgo_hash})")
endif()

add_compile_options("$<$<AND:$<CONFIG:Release>,$<COMPILE_LANGUAGE:C,CXX>>:${ton_pgo_compile_flags}>")
add_link_options("$<$<CONFIG:Release>:${ton_pgo_flag}>")
