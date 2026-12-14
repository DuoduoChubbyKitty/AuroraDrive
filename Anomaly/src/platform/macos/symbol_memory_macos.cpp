// macOS 版的进程内符号内存。
//
// 【它解决什么问题】NteUiButtons 需要遍历 GObjects 的每个槽位去读 UObject 头
//（vtable 指针 + 类指针）。这类读取有两个特点：
//   1. 目标是**本进程**内存，不需要跨进程权限；
//   2. 槽位可能指向半释放对象，直接解引用会崩掉游戏。
//
// Windows 版用 __try/__except 包住 memcpy 实现（见 src/game/nte/nte_ui_buttons.cpp
// 的 InProcessSymbolMemory）。macOS 没有 SEH，但也不需要：mach_vm_read_overwrite
// 对无效地址返回 KERN_INVALID_ADDRESS 错误码，而不是投递 SIGSEGV。因此这里用
// mach_vm_read_overwrite 读，语义更强也更安全——不会在信号上下文里做跳转。
//
// 【为什么需要独立文件】原实现依赖 <Windows.h> 的 SEH，无法在 macOS 编译；
// 而 CreateInProcessSymbolMemory() 是 NteUiButtons 的必要前置（返回空会让按钮
// 扫描整体不可用）。这里提供同语义的 macOS 实现。
//
// 【读取代价】mach_vm_read_overwrite 是一次内核往返，比同进程 memcpy 慢。
// 但按钮扫描是按 slice_microseconds 分片的（默认 3000us/tick），实测单次读取
// 在微秒量级，不构成瓶颈。若将来发现热点，可加"地址连续性"优化：同一页内的
// 连续读取合并成一次 mach_vm_read_overwrite。

#include <mach/mach.h>
#include <mach/mach_vm.h>

#include <cstring>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "anomaly/symbol_resolver.hpp"

namespace anomaly {

namespace {

class MacOSInProcessSymbolMemory final : public SymbolMemory {
public:
    // 模块与节表查询由 LiveSymbolMemory 提供（走 dyld），这里不重复实现。
    // 返回 nullopt 与 Windows 版 InProcessSymbolMemory 的行为一致——按钮扫描
    // 只用 Read，不依赖模块枚举。
    std::optional<ue5mem::ModuleInfo> FindModule(std::wstring_view) const override {
        return std::nullopt;
    }

    std::vector<ue5mem::SectionInfo> Sections(const ue5mem::ModuleInfo&) const override {
        return {};
    }

    std::vector<std::uintptr_t> Scan(const ue5mem::ModuleInfo&, std::string_view,
                                     std::string_view, std::size_t) const override {
        return {};
    }

    // 本进程读取：mach_vm_read_overwrite 失败时不触发信号，只返回错误码。
    // 这比 Windows 的 SEH 跳转更安全：不会在信号上下文里执行 longjmp
    //（跨带析构的栈帧是未定义行为）。
    bool Read(std::uintptr_t address, void* destination, std::size_t size) const override {
        if (address == 0 || destination == nullptr || size == 0) return false;
        mach_vm_size_t copied = 0;
        const kern_return_t status = mach_vm_read_overwrite(
            mach_task_self(), static_cast<mach_vm_address_t>(address),
            static_cast<mach_vm_size_t>(size), reinterpret_cast<mach_vm_address_t>(destination),
            &copied);
        return status == KERN_SUCCESS && copied == size;
    }

    // 写：与基类默认一致，按钮扫描不需要写内存。
    bool Write(std::uintptr_t, const void*, std::size_t) const override { return false; }

    // 查询区域：mach_vm_region 的语义是"从 address 起找下一个已映射区域"，
    // 地址本身未映射时会返回后面的区域而不是失败。这里显式校验地址落在
    // [base, base+size) 内，否则返回 nullopt——否则调用方会把 0x1 这类
    // 无效地址误判为可读，进而越界读。
    std::optional<SymbolMemoryRegion> Query(std::uintptr_t address) const override {
        if (address == 0) return std::nullopt;
        mach_vm_address_t base = static_cast<mach_vm_address_t>(address);
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info{};
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object_name = MACH_PORT_NULL;
        const kern_return_t status =
            mach_vm_region(mach_task_self(), &base, &size, VM_REGION_BASIC_INFO_64,
                           reinterpret_cast<vm_region_info_t>(&info), &count, &object_name);
        if (object_name != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), object_name);
        }
        if (status != KERN_SUCCESS || size == 0) return std::nullopt;
        if (address < base || address - base >= size) return std::nullopt;

        SymbolMemoryRegion region;
        region.base = static_cast<std::uintptr_t>(base);
        region.size = static_cast<std::size_t>(size);
        region.state = static_cast<DWORD>(MEM_COMMIT);
        region.protection = static_cast<DWORD>(info.protection);
        region.type = static_cast<DWORD>(MEM_PRIVATE);
        return region;
    }
};

}  // namespace

std::shared_ptr<const SymbolMemory> CreateInProcessSymbolMemory() {
    return std::make_shared<MacOSInProcessSymbolMemory>();
}

}  // namespace anomaly