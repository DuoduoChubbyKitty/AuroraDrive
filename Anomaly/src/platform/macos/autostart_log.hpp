#pragma once

#include <cerrno>
#include <cstdio>
#include <cstdint>
#include <ctime>
#include <filesystem>
#include <new>
#include <fcntl.h>
#include <os/log.h>
#include <unistd.h>

namespace anomaly::macos {

// Available before the runtime logger starts and after its shutdown.
inline void WriteAutostartLog(const std::filesystem::path& runtime_root,
                              const char* stage, std::uint32_t status,
                              const char* detail) noexcept {
    int sink_error = ENOENT;
    if (!runtime_root.empty()) {
        try {
            const auto directory = runtime_root / "logs";
            std::error_code error;
            std::filesystem::create_directory(directory, error);
            if (error) {
                sink_error = error.value();
            } else {
                const auto path = directory / "autostart.log";
                const int fd = ::open(path.c_str(), O_WRONLY | O_APPEND | O_CREAT |
                                      O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
                if (fd >= 0) {
                    const int written = ::dprintf(fd, "time=%lld pid=%d stage=%s status=%u %s\n",
                        static_cast<long long>(std::time(nullptr)), ::getpid(), stage,
                        static_cast<unsigned>(status), detail);
                    sink_error = written < 0 ? errno : 0;
                    if (::close(fd) != 0 && !sink_error) sink_error = errno;
                    if (!sink_error) return;
                } else {
                    sink_error = errno;
                }
            }
        } catch (const std::bad_alloc&) {
            sink_error = ENOMEM;
        } catch (...) {
            sink_error = EIO;
        }
    }
    os_log_error(OS_LOG_DEFAULT,
                 "Anomaly autostart pid=%d stage=%{public}s status=%u %{public}s file_error=%d",
                 ::getpid(), stage, static_cast<unsigned>(status), detail, sink_error);
}

}  // namespace anomaly::macos
