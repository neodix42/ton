# The mesh build helper reconfigures this tree on every compile-copy. Read its
# environment each time so a training build does not become a cached default.
if(DEFINED ENV{TON_PGO_MODE})
  set(TON_PGO_MODE "$ENV{TON_PGO_MODE}")
endif()
if(NOT DEFINED TON_PGO_MODE OR TON_PGO_MODE STREQUAL "" OR TON_PGO_MODE STREQUAL "off")
  return()
endif()
if(NOT TON_PGO_MODE MATCHES "^(generate|use|sample-prepare|sample-use)$")
  message(FATAL_ERROR "TON_PGO_MODE must be off, generate, use, sample-prepare or sample-use (got '${TON_PGO_MODE}')")
endif()
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux" OR NOT CMAKE_C_COMPILER_ID STREQUAL "Clang"
   OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "Clang")
  message(FATAL_ERROR "TON_PGO_MODE=${TON_PGO_MODE} requires Linux and Clang for both C and C++")
endif()
if(NOT CMAKE_CONFIGURATION_TYPES AND NOT CMAKE_BUILD_TYPE STREQUAL "Release")
  message(FATAL_ERROR "TON_PGO_MODE=${TON_PGO_MODE} requires CMAKE_BUILD_TYPE=Release")
endif()

if(TON_PGO_MODE MATCHES "^sample-")
  # Use the same source locations and discriminators when recording and applying samples.
  set(ton_pgo_compile_flags -gline-tables-only -fdebug-info-for-profiling)
  add_link_options("$<$<CONFIG:Release>:-Wl,--build-id=sha1>")
  message(STATUS "TON PGO: ${TON_PGO_MODE} with Release line tables")
endif()

if(TON_PGO_MODE STREQUAL "generate")
  set(ton_pgo_flag "-fprofile-generate")
  # validator-engine selects its output when it starts. Other instrumented
  # programs, including code generators used by the build, discard their data.
  set(ton_pgo_compile_flags "${ton_pgo_flag}" "-fprofile-update=atomic"
    "SHELL:-Xclang -fprofile-instrument-path=/dev/null")
  message(STATUS "TON PGO: instrumenting Release builds for validator training")
elseif(TON_PGO_MODE MATCHES "^(sample-)?use$")
  if(DEFINED ENV{TON_PGO_PROFILE})
    set(TON_PGO_PROFILE "$ENV{TON_PGO_PROFILE}")
  endif()
  if(NOT IS_ABSOLUTE "${TON_PGO_PROFILE}" OR NOT EXISTS "${TON_PGO_PROFILE}" OR IS_DIRECTORY "${TON_PGO_PROFILE}")
    message(FATAL_ERROR "TON_PGO_MODE=${TON_PGO_MODE} needs TON_PGO_PROFILE set to an absolute profile file path")
  endif()
  # Put the profile's content in the compiler and linker command lines through
  # its filename. Ninja and ccache then invalidate even for an in-place update.
  file(SHA256 "${TON_PGO_PROFILE}" ton_pgo_hash)
  if(TON_PGO_MODE STREQUAL "sample-use")
    set(ton_pgo_index "${CMAKE_CURRENT_BINARY_DIR}/pgo/${ton_pgo_hash}.sampleprof")
    set(ton_pgo_flag "-fprofile-sample-use=${ton_pgo_index}")
    list(APPEND ton_pgo_compile_flags "${ton_pgo_flag}")
  else()
    set(ton_pgo_index "${CMAKE_CURRENT_BINARY_DIR}/pgo/${ton_pgo_hash}.profdata")
    set(ton_pgo_flag "-fprofile-use=${ton_pgo_index}")
    # Other executables' main functions have a different CFG than the training
    # validator's main. Keep Clang's IR profile warnings visible under -Werror.
    set(ton_pgo_compile_flags "${ton_pgo_flag}" "-Wno-error=backend-plugin")
  endif()
  configure_file("${TON_PGO_PROFILE}" "${ton_pgo_index}" COPYONLY)
  message(STATUS "TON PGO: optimizing Release builds with ${TON_PGO_PROFILE} (SHA256 ${ton_pgo_hash})")
endif()

add_compile_options("$<$<AND:$<CONFIG:Release>,$<COMPILE_LANGUAGE:C,CXX>>:${ton_pgo_compile_flags}>")
if(ton_pgo_flag)
  add_link_options("$<$<CONFIG:Release>:${ton_pgo_flag}>")
endif()
