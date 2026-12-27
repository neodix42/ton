#include "pgo.h"

#if defined(TON_VALIDATOR_PGO_GENERATE)
#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <unistd.h>

#include <profile/instr_prof_interface.h>

#include "td/utils/ScopeGuard.h"
#include "td/utils/logging.h"
#include "td/utils/port/Stat.h"
#include "td/utils/port/path.h"
#include "td/utils/port/signals.h"

// compiler-rt exposes these file APIs in addition to instr_prof_interface.h.
extern "C" int __llvm_profile_set_file_object(FILE *, int);
extern "C" int __llvm_profile_write_file();
extern "C" void __llvm_profile_set_dumped();

namespace ton::validator::pgo {
namespace {
std::atomic<bool> requested{false};
static_assert(decltype(requested)::is_always_lock_free);
std::mutex dump_mutex;
std::string output_dir;
std::string output_path;
bool written = false;

td::Status write_profile() {
  if (output_path.empty()) {
    // LLVM_PROFILE_FILE controls naming and online merging in this mode.
    if (__llvm_profile_write_file() != 0) {
      return td::Status::Error("LLVM failed to write LLVM_PROFILE_FILE");
    }
    return td::Status::OK();
  }

  // Expose the completed file to collectors only after compiler-rt finishes writing it.
  TRY_RESULT(tmp, td::mkstemp(output_dir));
  SCOPE_EXIT {
    td::unlink(tmp.second).ignore();
  };
  auto fd = tmp.first.move_as_native_fd();
  auto *stream = ::fdopen(fd.fd(), "ab");
  if (stream == nullptr) {
    return td::Status::PosixError(errno, "open temporary PGO profile");
  }
  fd.release();  // fclose now owns the descriptor.
  if (__llvm_profile_set_file_object(stream, 0) != 0) {
    std::fclose(stream);
    return td::Status::Error("LLVM failed to select temporary PGO profile");
  }
  int result = __llvm_profile_write_file();
  __llvm_profile_set_file_object(nullptr, 0);
  bool failed = std::ferror(stream) || result != 0;
  if (std::fclose(stream) != 0 || failed) {
    return td::Status::Error("LLVM failed to write temporary PGO profile");
  }
  return td::rename(tmp.second, output_path);
}
}  // namespace

void init(const std::string &db_root) {
  auto *override_path = std::getenv("LLVM_PROFILE_FILE");
  if (!override_path || !*override_path) {
    td::mkdir(db_root).ensure();
    output_dir = db_root + "/pgo";
    td::mkdir(output_dir).ensure();
    auto basename = "validator-engine-" + std::to_string(getpid()) + ".profraw";
    output_path = output_dir + "/" + basename;
    if (td::stat(output_path).is_ok()) {
      // PIDs may be reused across launches. Keep the earlier run for its owner.
      auto archive_dir = td::mkdtemp(output_dir, "previous-").move_as_ok();
      td::rename(output_path, archive_dir + "/" + basename).ensure();
    }
    // The file object supplied above owns the destination. Disable LLVM's implicit %m merging.
    __llvm_profile_set_filename("/dev/null");
  }
  td::set_runtime_signal_handler(3, [](int) { requested.store(true); }).ensure();
}

void poll() {
  if (requested.exchange(false)) {
    finish();
  }
}

bool finish() {
  // The scheduler loop and a scheduled shutdown may request the same dump concurrently.
  std::lock_guard<std::mutex> guard(dump_mutex);
  if (written) {
    return true;
  }
  auto status = write_profile();
  if (status.is_error()) {
    LOG(ERROR) << "PGO profile write failed: " << status;
    return false;
  }
  // Mark only a successful write; this suppresses compiler-rt's duplicate write at exit.
  __llvm_profile_set_dumped();
  written = true;
  LOG(WARNING) << "PGO profile written to " << (output_path.empty() ? "LLVM_PROFILE_FILE" : output_path);
  return true;
}
}  // namespace ton::validator::pgo
#endif
