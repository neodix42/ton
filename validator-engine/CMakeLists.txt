set(VALIDATOR_ENGINE_SOURCE
  pgo.cpp
  validator-engine.hpp
  validator-engine.cpp
)

add_executable(validator-engine ${VALIDATOR_ENGINE_SOURCE})
if(TON_PGO_MODE STREQUAL "generate")
  target_compile_definitions(validator-engine PRIVATE "$<$<CONFIG:Release>:TON_VALIDATOR_PGO_GENERATE>")
elseif(TON_PGO_MODE STREQUAL "use")
  target_compile_definitions(validator-engine PRIVATE "$<$<CONFIG:Release>:TON_VALIDATOR_PGO_USE>")
elseif(TON_PGO_MODE MATCHES "^sample-")
  target_compile_definitions(validator-engine PRIVATE "$<$<CONFIG:Release>:TON_VALIDATOR_SAMPLE_MODE=\"${TON_PGO_MODE}\">")
endif()
target_link_libraries(validator-engine metrics overlay tdutils tdactor adnl tl_api dht
  quic full-node validator ton_validator validator
  fift-lib memprof git ${JEMALLOC_LIBRARIES})
if (JEMALLOC_FOUND)
  target_include_directories(validator-engine PRIVATE ${JEMALLOC_INCLUDE_DIR})
  target_compile_definitions(validator-engine PRIVATE -DTON_USE_JEMALLOC=1)
endif()

install(TARGETS validator-engine RUNTIME DESTINATION bin)
