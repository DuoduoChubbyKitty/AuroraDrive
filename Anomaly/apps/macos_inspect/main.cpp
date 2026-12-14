// macOS 版 anomaly-inspect：按 PID 读取目标进程内存的独立诊断工具。
//
// 【为什么不复用 apps/cli/inspect_main.cpp】Windows 版依赖 Windows.h 的
// OpenProcess / ReadProcessMemory；macOS 没有这两个 API，而且 macOS 的
// OpenProcess 只能用于自身进程，无法读取其他进程。两边的「进程句柄 + 读取
// 原语」完全不同，共用源文件只会引入条件编译；因此 macOS 单独实现，只保持
// 相同的命令行参数与 JSON 输出，让脚本在两端可以直接复用。
//
// 【权限】读取其他进程需要 root，或本工具带 com.apple.security.cs.debugger
// 权限。读取自身进程不需要额外权限。失败时打印 task_for_pid 的
// kern_return_t 和 mach_error_string，便于区分权限问题与无效 PID。
#include <mach/mach.h>
#include <mach/mach_error.h>
#include <mach/mach_vm.h>

#include <cerrno>
#include <cstdint>
#include <cstdlib>
#include <iomanip>
#include <iostream>
#include <limits>
#include <sstream>
#include <string_view>
#include <vector>

namespace {

// 与 Windows 版保持一致的上限：单次最多读 4 KiB 或 256 个 float。
constexpr std::uint64_t kMaxReadSize = 4096;
constexpr std::uint64_t kMaxFloatCount = 256;

std::uint64_t ParseInteger(const char* text, bool& valid) {
    valid = false;
    if (text == nullptr || *text == '\0' || *text == '-') return 0;
    errno = 0;
    char* end{};
    const unsigned long long value = std::strtoull(text, &end, 0);
    valid = errno != ERANGE && end != text && *end == '\0';
    return value;
}

std::string Hex(std::uint64_t value) {
    std::ostringstream output;
    output << "0x" << std::uppercase << std::hex << value;
    return output.str();
}

bool Read(mach_port_t task, std::uint64_t address, void* output, std::size_t size) {
    mach_vm_size_t read_size{};
    const kern_return_t status = mach_vm_read_overwrite(
        task, static_cast<mach_vm_address_t>(address),
        static_cast<mach_vm_size_t>(size),
        reinterpret_cast<mach_vm_address_t>(output), &read_size);
    if (status != KERN_SUCCESS) {
        std::cerr << "mach_vm_read_overwrite failed: " << status << " ("
                  << mach_error_string(status) << ")\n";
        return false;
    }
    if (read_size != static_cast<mach_vm_size_t>(size)) {
        std::cerr << "mach_vm_read_overwrite short read: " << read_size << " of "
                  << size << " bytes\n";
        return false;
    }
    return true;
}

void PrintUsage(std::ostream& output) {
    output << "usage:\n"
              "  anomaly-inspect --pid PID read ADDRESS SIZE\n"
              "  anomaly-inspect --pid PID ptr ADDRESS\n"
              "  anomaly-inspect --pid PID f32 ADDRESS COUNT\n"
              "  anomaly-inspect --help\n"
              "\n"
              "ADDRESS accepts decimal or 0x-prefixed hexadecimal. SIZE is 1..4096\n"
              "bytes and COUNT is 1..256 floats. 'rip' (x86 RIP-relative decoding)\n"
              "is Windows-only and is not implemented on macOS arm64.\n";
}

}  // namespace

int main(int argc, char** argv) {
    if (argc == 2 && (std::string_view(argv[1]) == "--help" ||
                      std::string_view(argv[1]) == "-h")) {
        PrintUsage(std::cout);
        return 0;
    }

    if (argc < 5 || std::string_view(argv[1]) != "--pid") {
        PrintUsage(std::cerr);
        return 2;
    }

    bool valid{};
    const auto pid_value = ParseInteger(argv[2], valid);
    if (!valid || pid_value == 0 ||
        pid_value > static_cast<std::uint64_t>(std::numeric_limits<int>::max())) {
        PrintUsage(std::cerr);
        return 2;
    }

    mach_port_t task{MACH_PORT_NULL};
    const kern_return_t task_status =
        task_for_pid(mach_task_self(), static_cast<int>(pid_value), &task);
    if (task_status != KERN_SUCCESS) {
        std::cerr << "task_for_pid failed for pid " << pid_value << ": "
                  << task_status << " (" << mach_error_string(task_status) << ")\n";
        return 3;
    }

    const std::string_view command = argv[3];
    const auto address = ParseInteger(argv[4], valid);

    int result = 0;
    if (!valid) {
        result = 2;
    } else if (command == "read" && argc == 6) {
        const auto size = ParseInteger(argv[5], valid);
        if (!valid || size == 0 || size > kMaxReadSize) {
            result = 2;
        } else {
            std::vector<std::uint8_t> bytes(static_cast<std::size_t>(size));
            if (!Read(task, address, bytes.data(), bytes.size())) {
                result = 4;
            } else {
                std::ostringstream hex;
                hex << std::hex << std::setfill('0');
                for (std::size_t index = 0; index < bytes.size(); ++index) {
                    if (index != 0) hex << ' ';
                    hex << std::setw(2) << static_cast<unsigned>(bytes[index]);
                }
                std::cout << "{\"ok\":true,\"address\":\"" << Hex(address)
                          << "\",\"bytes\":\"" << hex.str() << "\"}\n";
            }
        }
    } else if (command == "ptr" && argc == 5) {
        std::uint64_t pointer{};
        if (!Read(task, address, &pointer, sizeof(pointer))) {
            result = 4;
        } else {
            std::cout << "{\"ok\":true,\"address\":\"" << Hex(address)
                      << "\",\"pointer\":\"" << Hex(pointer) << "\"}\n";
        }
    } else if (command == "f32" && argc == 6) {
        const auto count = ParseInteger(argv[5], valid);
        if (!valid || count == 0 || count > kMaxFloatCount) {
            result = 2;
        } else {
            std::vector<float> values(static_cast<std::size_t>(count));
            if (!Read(task, address, values.data(), values.size() * sizeof(float))) {
                result = 4;
            } else {
                std::cout << "{\"ok\":true,\"address\":\"" << Hex(address)
                          << "\",\"values\":[";
                for (std::size_t index = 0; index < values.size(); ++index) {
                    if (index != 0) std::cout << ',';
                    std::cout << std::setprecision(9) << values[index];
                }
                std::cout << "]}\n";
            }
        }
    } else if (command == "rip") {
        std::cerr << "rip is not supported on macOS: arm64 has no x86 "
                     "RIP-relative addressing to decode\n";
        result = 2;
    } else {
        PrintUsage(std::cerr);
        result = 2;
    }

    mach_port_deallocate(mach_task_self(), task);
    return result;
}
