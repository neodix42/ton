#pragma once

#include <string>

namespace ton::validator::pgo {

#if defined(TON_VALIDATOR_PGO_GENERATE)
void init(const std::string &db_root);
void poll();
bool finish();
#else
inline void init(const std::string &) {
}
inline void poll() {
}
inline bool finish() {
  return true;
}
#endif

}  // namespace ton::validator::pgo
