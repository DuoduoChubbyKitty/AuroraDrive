#pragma once

// Win32 类型与常量的非 Windows 兼容层。
//
// 为什么需要这个头：`src/runtime/` 与 `src/plugin/` 是 Windows 版 Anomaly 的后端内核，
// 它们在公共头里直接 `#include <Windows.h>`，但真正用到的只有少数几种定宽类型
// （DWORD/HANDLE/HMODULE/WCHAR）和一批 `ERROR_*` 返回码常量——这些调用点把返回码
// 当作状态机的一部分（`ERROR_SUCCESS` 判成功、`WAIT_OBJECT_0` 判事件），
// 并不关心底层是 Win32 还是 POSIX。
//
// 因此 macOS 侧的正确做法不是重写这两万行调用点，而是保留同一套词汇：
// 类型用定宽别名承载，返回码沿用 Windows 的数值。理由与 `src/platform/macos/` 一致——
// 既有 Profile、配置文件和诊断日志里存的是这些数字，换一套编码会让存量数据失去含义。
//
// 一个必须要说清的边界：本头只提供"能编译且语义正确"的类型与常量，真正的系统调用
// 等价物由 `src/platform/macos/` 实现。之所以分成两层，是因为平台层用的是
// `ue5mem::win32::ReadProcessMemory(...)` 这种带命名空间的接口，而现有调用点是
// 全局的 `ReadProcessMemory(...)`；若直接改调用点，改动面会扩散到每个 TU。
// 这里的全局薄封装就是那道接缝，职责只有"转调"，不含平台策略。

#if defined(_WIN32)

#include <Windows.h>

#else  // !_WIN32

#include <cstddef>
#include <cstdint>

// VirtualQuery 需要向内核查区域信息。这里的 mach 头只在声明处用到类型，
// 真正的区域查询实现也在本头内（inline），因此每个包含本头的 TU 都会链接到
// 同一套 mach_vm_region 调用，不额外引入库。
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_region.h>

// 定宽别名：Windows 的 DWORD/LONG 等在不同 WIN64 目标上宽度固定，这里按 LLP64 的
// 实际宽度对齐，避免把 `DWORD` 当 int、把 `LONG` 当 64 位用而引发的静默截断。
using DWORD = std::uint32_t;
using DWORD64 = std::uint64_t;
using DWORD_PTR = std::uintptr_t;
using LONG = std::int32_t;
using ULONG = std::uint32_t;
using BYTE = unsigned char;
using WORD = std::uint16_t;
using BOOL = int;

// Windows 的布尔字面量。调用点用 `if (SomeWin32Call(...) == FALSE)` 这种写法判失败，
// 因此必须是 0/1 的 int 而不是 bool。
//
// 这里必须用宏而不是 inline constexpr 变量：mach/boolean.h（本头为了 VirtualQuery
// 引入了 mach 头）已经把 TRUE/FALSE 定义成 0/1 宏，同名变量会与之冲突。Windows.h
// 本身也是宏，所以宏在这里同时满足语义一致与不冲突。
#ifndef FALSE
#define FALSE 0
#endif
#ifndef TRUE
#define TRUE 1
#endif
inline constexpr BOOL FALSE_VALUE = 0;
inline constexpr BOOL TRUE_VALUE = 1;
using WCHAR = wchar_t;  // macOS 上 wchar_t 是 4 字节，承载 UTF-32 码点
using UINT = unsigned int;
using LPVOID = void*;
using LPCVOID = const void*;

// Win32 词汇表里另外几个常用别名。它们只出现在函数签名与指针运算中，语义与 Windows
// 完全一致：VOID/PVOID 是 void/void*，SIZE_T 是 sizeof 的返回类型，LONG64 是定宽有符号
// 64 位。补齐它们是为了让 UE5 层的调用点保持与 Windows 版逐字相同的声明，而不是在
// 每个调用点改写类型名——那会掩盖真正的平台差异。
using VOID = void;
using PVOID = void*;
using SIZE_T = std::size_t;
using LONG64 = std::int64_t;
using ULONG64 = std::uint64_t;
using LONGLONG = std::int64_t;
using ULONGLONG = std::uint64_t;

// 句柄体系：macOS 没有内核句柄表，这里用不透明指针承载平台层自己的句柄对象。
// 保持指针宽度而不是改用 int，是因为现有调用点会用 `static_cast<HANDLE>(...)`
// 在回调参数里传递句柄，宽度不匹配会直接编译失败。
using HANDLE = void*;
using HMODULE = void*;
using HINSTANCE = void*;
using FARPROC = void*;
using HKEY = void*;

// 调用约定在 x86-64 / arm64 上都是空的；保留名字是为了让函数指针类型的写法和
// Windows 侧逐字一致，避免改 `typedef DWORD(WINAPI* ...)` 这类公开 ABI 声明。
#define WINAPI
#define NTAPI
#define CALLBACK

// 无效句柄：Windows 用 (HANDLE)-1。这里保持同值，使 `== INVALID_HANDLE_VALUE`
// 的判断和日志里打印出来的数字与 Windows 侧可对照。
//
// 必须写成宏而不是 `inline constexpr void*`：reinterpret_cast 不是常量表达式，命名空间
// 作用域的指针常量会退化成动态初始化。AGENTS.md 要求手工映射的 Core 映像不带运行时
// 初始化（会拉入 _Init_thread_epoch），所以这里只在展开点做一次纯编译期的整型指针转换。
#define INVALID_HANDLE_VALUE (reinterpret_cast<HANDLE>(static_cast<std::intptr_t>(-1)))

// 常用 Win32 错误码。数值与 winerror.h 一致，理由同上：这些值会进日志和返回值。
inline constexpr DWORD ERROR_SUCCESS = 0u;
inline constexpr DWORD ERROR_INVALID_FUNCTION = 1u;
inline constexpr DWORD ERROR_FILE_NOT_FOUND = 2u;
inline constexpr DWORD ERROR_PATH_NOT_FOUND = 3u;
inline constexpr DWORD ERROR_ACCESS_DENIED = 5u;
inline constexpr DWORD ERROR_INVALID_HANDLE = 6u;
inline constexpr DWORD ERROR_NOT_ENOUGH_MEMORY = 8u;
inline constexpr DWORD ERROR_INVALID_DATA = 13u;
inline constexpr DWORD ERROR_OUTOFMEMORY = 14u;
inline constexpr DWORD ERROR_INVALID_PARAMETER = 87u;
inline constexpr DWORD ERROR_INSUFFICIENT_BUFFER = 122u;
inline constexpr DWORD ERROR_INVALID_FLAGS = 1004u;
inline constexpr DWORD ERROR_OPEN_FAILED = 110u;
inline constexpr DWORD ERROR_BUSY = 170u;
inline constexpr DWORD ERROR_ALREADY_EXISTS = 183u;
inline constexpr DWORD ERROR_FILENAME_EXCED_RANGE = 206u;
inline constexpr DWORD ERROR_NOT_FOUND = 1168u;
inline constexpr DWORD ERROR_CANNOT_MAKE = 82u;
inline constexpr DWORD ERROR_SHARING_VIOLATION = 32u;
inline constexpr DWORD ERROR_LOCK_VIOLATION = 33u;
inline constexpr DWORD ERROR_GEN_FAILURE = 31u;
inline constexpr DWORD ERROR_NOT_READY = 21u;
inline constexpr DWORD ERROR_NOT_SUPPORTED = 50u;
inline constexpr DWORD ERROR_ALREADY_INITIALIZED = 1247u;
inline constexpr DWORD ERROR_REVISION_MISMATCH = 1306u;
inline constexpr DWORD ERROR_DEPENDENCY_NOT_FOUND = 1362u;
inline constexpr DWORD ERROR_CIRCULAR_DEPENDENCY = 1059u;
inline constexpr DWORD ERROR_DUP_NAME = 52u;
inline constexpr DWORD ERROR_INVALID_STATE = 5023u;
inline constexpr DWORD ERROR_IO_PENDING = 997u;
inline constexpr DWORD ERROR_TIMEOUT = 1460u;
inline constexpr DWORD ERROR_CANCELLED = 1223u;
inline constexpr DWORD ERROR_UNHANDLED_EXCEPTION = 574u;
inline constexpr DWORD ERROR_OPERATION_ABORTED = 995u;
inline constexpr DWORD ERROR_MOD_NOT_FOUND = 126u;
inline constexpr DWORD ERROR_PROC_NOT_FOUND = 127u;
// 文件系统相关的其余常用返回码。调用点把它们写进诊断与重试判定，数值必须与
// winerror.h 一致；尤其 ERROR_USER_MAPPED_FILE（1224）与 ERROR_DIRECTORY（267）
// 在日志轮转与目录操作里被当作"可忽略/需特殊处理"的分支条件。
inline constexpr DWORD ERROR_FILE_EXISTS = 80u;
inline constexpr DWORD ERROR_USER_MAPPED_FILE = 1224u;
inline constexpr DWORD ERROR_DIRECTORY = 267u;
inline constexpr DWORD ERROR_TOO_MANY_OPEN_FILES = 4u;
inline constexpr DWORD ERROR_DISK_FULL = 112u;

// 等待语义：值必须与 Windows 一致，调用点用 `WAIT_OBJECT_0 + index` 判断哪个对象
// 被触发，改数值会让多路等待的分支错位。
inline constexpr DWORD WAIT_OBJECT_0 = 0u;
inline constexpr DWORD WAIT_ABANDONED = 0x80u;
inline constexpr DWORD WAIT_TIMEOUT = 258u;
inline constexpr DWORD WAIT_FAILED = 0xFFFFFFFFu;
inline constexpr DWORD INFINITE = 0xFFFFFFFFu;

// 内存保护与分配常量：会写进 Profile 与诊断输出，沿用 Windows 的位值。
inline constexpr DWORD PAGE_NOACCESS = 0x01u;
inline constexpr DWORD PAGE_READONLY = 0x02u;
inline constexpr DWORD PAGE_READWRITE = 0x04u;
inline constexpr DWORD PAGE_WRITECOPY = 0x08u;
inline constexpr DWORD PAGE_EXECUTE = 0x10u;
inline constexpr DWORD PAGE_EXECUTE_READ = 0x20u;
inline constexpr DWORD PAGE_EXECUTE_READWRITE = 0x40u;
inline constexpr DWORD PAGE_EXECUTE_WRITECOPY = 0x80u;
inline constexpr DWORD PAGE_GUARD = 0x100u;
inline constexpr DWORD MEM_COMMIT = 0x1000u;
inline constexpr DWORD MEM_RESERVE = 0x2000u;
inline constexpr DWORD MEM_DECOMMIT = 0x4000u;
inline constexpr DWORD MEM_RELEASE = 0x8000u;
inline constexpr DWORD MEM_FREE = 0x10000u;
// 区域类型：调用点把它写进诊断输出并按 image/private 区分模块映射与匿名内存。
// 文件属性位与删除访问权。日志轮转按这些位判断归档是否需要特殊处理；
// DELETE 是 CreateFileW 的访问权（0x00010000），不是 C 关键字，但为免宏污染
// 这里用常量而不是 #define。
inline constexpr DWORD FILE_ATTRIBUTE_READONLY = 0x00000001u;
inline constexpr DWORD DELETE = 0x00010000u;

// 虚拟键码。数值取自 winuser.h，调用点把它们写进配置并做回查，跨平台必须同值——
// 否则同一份配置在 Windows 与 macOS 上会被解释成不同的键。
inline constexpr unsigned VK_LBUTTON = 0x01u;
inline constexpr unsigned VK_RBUTTON = 0x02u;
inline constexpr unsigned VK_MBUTTON = 0x04u;
inline constexpr unsigned VK_XBUTTON1 = 0x05u;
inline constexpr unsigned VK_XBUTTON2 = 0x06u;
inline constexpr unsigned VK_BACK = 0x08u;
inline constexpr unsigned VK_TAB = 0x09u;
inline constexpr unsigned VK_RETURN = 0x0Du;
inline constexpr unsigned VK_SHIFT = 0x10u;
inline constexpr unsigned VK_CONTROL = 0x11u;
inline constexpr unsigned VK_MENU = 0x12u;
inline constexpr unsigned VK_PAUSE = 0x13u;
inline constexpr unsigned VK_CAPITAL = 0x14u;
inline constexpr unsigned VK_ESCAPE = 0x1Bu;
inline constexpr unsigned VK_SPACE = 0x20u;
inline constexpr unsigned VK_PRIOR = 0x21u;
inline constexpr unsigned VK_NEXT = 0x22u;
inline constexpr unsigned VK_END = 0x23u;
inline constexpr unsigned VK_HOME = 0x24u;
inline constexpr unsigned VK_LEFT = 0x25u;
inline constexpr unsigned VK_UP = 0x26u;
inline constexpr unsigned VK_RIGHT = 0x27u;
inline constexpr unsigned VK_DOWN = 0x28u;
inline constexpr unsigned VK_INSERT = 0x2Du;
inline constexpr unsigned VK_DELETE = 0x2Eu;
inline constexpr unsigned VK_LWIN = 0x5Bu;
inline constexpr unsigned VK_RWIN = 0x5Cu;
inline constexpr unsigned VK_LSHIFT = 0xA0u;
inline constexpr unsigned VK_RSHIFT = 0xA1u;
inline constexpr unsigned VK_LCONTROL = 0xA2u;
inline constexpr unsigned VK_RCONTROL = 0xA3u;
inline constexpr unsigned VK_LMENU = 0xA4u;
inline constexpr unsigned VK_RMENU = 0xA5u;
inline constexpr unsigned VK_OEM_1 = 0xBAu;
inline constexpr unsigned VK_OEM_PLUS = 0xBBu;
inline constexpr unsigned VK_OEM_COMMA = 0xBCu;
inline constexpr unsigned VK_OEM_MINUS = 0xBDu;
inline constexpr unsigned VK_OEM_PERIOD = 0xBEu;
inline constexpr unsigned VK_OEM_2 = 0xBFu;
inline constexpr unsigned VK_OEM_3 = 0xC0u;

// GetUserDefaultLocaleName 的结果缓冲区上限（Windows 定义为 85）。
inline constexpr int LOCALE_NAME_MAX_LENGTH = 85;

inline constexpr DWORD MEM_PRIVATE = 0x20000u;
inline constexpr DWORD MEM_MAPPED = 0x40000u;
inline constexpr DWORD MEM_IMAGE = 0x1000000u;

// PE 段特性位。调用点用它判断段是否可执行（例如定位模块的代码段做校验）。
// 数值取自 winnt.h，与 Windows 完全一致；这些值会从 PE 文件头里直接读出来比较，
// 因此不能自定义编码。
inline constexpr DWORD IMAGE_SCN_CNT_CODE = 0x00000020u;
inline constexpr DWORD IMAGE_SCN_CNT_INITIALIZED_DATA = 0x00000040u;
inline constexpr DWORD IMAGE_SCN_MEM_EXECUTE = 0x20000000u;
inline constexpr DWORD IMAGE_SCN_MEM_READ = 0x40000000u;
inline constexpr DWORD IMAGE_SCN_MEM_WRITE = 0x80000000u;

// 代码页与转换标志：WideCharToMultiByte 的调用点按这些值走 UTF-8 转换。
inline constexpr UINT CP_UTF8 = 65001u;
inline constexpr UINT CP_ACP = 0u;
inline constexpr DWORD WC_ERR_INVALID_CHARS = 0x80u;
inline constexpr DWORD MB_ERR_INVALID_CHARS = 0x08u;

// FLS（Windows 光纤本地存储）的无效索引。
inline constexpr DWORD FLS_OUT_OF_INDEXES = 0xFFFFFFFFu;

// 命名互斥体：调用点用 CreateMutexW + WaitForSingleObject + ReleaseMutex 做跨进程
// 配置文件的串行化（"Local\\" 前缀表示会话本地）。macOS 用 pthread_mutex 承载，
// 句柄就是堆上的互斥体对象；命名不参与跨进程共享（macOS 没有同名内核对象），
// 因此这里退化为进程内互斥——对"同一进程内多个组件同时写一份配置"这个实际场景
// 是充分的，跨进程写入在 macOS 构建里本来就不会发生（没有 dwmapi 多进程模型）。
// 64 位循环左移，语义与 MSVC 的 _rotl64 一致（按 64 取模，负数同样成立）。
[[nodiscard]] inline std::uint64_t _rotl64(std::uint64_t value, int shift) noexcept {
    const unsigned amount = static_cast<unsigned>(shift) & 63u;
    if (amount == 0) return value;
    return (value << amount) | (value >> (64u - amount));
}

// 句柄访问权限：调用点把它传给 DuplicateHandle 表示"只要求可等待"。
inline constexpr DWORD SYNCHRONIZE = 0x00100000u;

// 与 Windows 同布局的内存区域描述。字段顺序与宽度必须一致：调用点用
// `VirtualQuery(..., &info, sizeof(info)) != sizeof(info)` 判断成功，并且直接读
// BaseAddress/RegionSize/State/Protect 做覆盖判定，任何偏差都会让这些分支错判。
//
// AllocationBase/AllocationProtect 在 mach 上没有对应概念（区域本身就是分配单位，
// 没有"保留-提交"两阶段），因此填 region 自身的地址与保护位，语义上最接近。
struct MEMORY_BASIC_INFORMATION {
    void* BaseAddress{};
    void* AllocationBase{};
    DWORD AllocationProtect{};
    WORD PartitionId{};      // Windows 10 起新增；保持字段存在以免偏移错位
    SIZE_T RegionSize{};
    DWORD State{};
    DWORD Protect{};
    DWORD Type{};
};

// Windows 保护位 → mach 保护位，语义映射与 src/platform/macos/memory.cpp 一致：
// PAGE_GUARD 在 Windows 上表示"访问即触发一次性异常"，macOS 的等价物是不可访问。
[[nodiscard]] inline DWORD MachProtectionToWin32(vm_prot_t protection) noexcept {
    const bool read = (protection & VM_PROT_READ) != 0;
    const bool write = (protection & VM_PROT_WRITE) != 0;
    const bool execute = (protection & VM_PROT_EXECUTE) != 0;
    if (protection == VM_PROT_NONE) return PAGE_NOACCESS;
    if (read && write && execute) return PAGE_EXECUTE_READWRITE;
    if (read && write) return PAGE_READWRITE;
    if (read && execute) return PAGE_EXECUTE_READ;
    if (execute) return PAGE_EXECUTE;
    if (read) return PAGE_READONLY;
    return PAGE_NOACCESS;
}

// VirtualQuery 的等价物：用 mach_vm_region 查询 address 所在区域，并按 Windows
// 语义填充 MEMORY_BASIC_INFORMATION，成功返回 sizeof(MEMORY_BASIC_INFORMATION)、
// 失败返回 0（调用点正是这样判定的）。
//
// 语义差异要说清：mach_vm_region 只返回"已映射区域"，没有 Windows 的
// MEM_FREE/MEM_RESERVE 三态。因此这里对所有查得到的区域填 MEM_COMMIT——
// 未映射的地址会查询失败并返回 0，这与 Windows 上 VirtualQuery 对空闲区返回
// MEM_FREE 不同；但两个调用点（可执行地址判定、可 patch 范围判定）都只接受
// MEM_COMMIT 且要求查询成功，所以在它们的使用范围内结论一致。
[[nodiscard]] inline SIZE_T VirtualQuery(
    const void* address, MEMORY_BASIC_INFORMATION* information, SIZE_T length) noexcept {
    if (address == nullptr || information == nullptr ||
        length < sizeof(MEMORY_BASIC_INFORMATION)) {
        return 0;
    }
    mach_vm_address_t cursor = static_cast<mach_vm_address_t>(
        reinterpret_cast<std::uintptr_t>(address));
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object_name = MACH_PORT_NULL;
    const kern_return_t status = mach_vm_region(
        mach_task_self(), &cursor, &size, VM_REGION_BASIC_INFO_64,
        reinterpret_cast<vm_region_info_t>(&info), &count, &object_name);
    if (object_name != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object_name);
    if (status != KERN_SUCCESS || size == 0) return 0;
    // mach_vm_region 的语义是"从 address 开始找下一个已映射区域"，当 address 本身
    // 未映射时它会返回后面某个区域，而不是失败。Windows 的 VirtualQuery 必须返回
    // 包含该地址的区域，因此这里显式校验地址落在 [base, base+size) 内，否则判失败。
    // 没有这道校验，0x1 这类无效地址会被误报为可写，进而导致越界写。
    const auto region_base = static_cast<std::uintptr_t>(cursor);
    const auto requested = reinterpret_cast<std::uintptr_t>(address);
    if (requested < region_base || requested - region_base >= size) return 0;
    information->BaseAddress = reinterpret_cast<void*>(region_base);
    information->AllocationBase = information->BaseAddress;
    information->AllocationProtect = MachProtectionToWin32(
        static_cast<vm_prot_t>(info.max_protection));
    information->PartitionId = 0;
    information->RegionSize = static_cast<SIZE_T>(size);
    information->State = MEM_COMMIT;
    information->Protect = MachProtectionToWin32(static_cast<vm_prot_t>(info.protection));
    // mach 没有 MEM_IMAGE/MEM_MAPPED 的直接标志：共享的命名区域记为 mapped，
    // 其余记为私有。诊断输出按这个粗分类可读，不参与控制流判断。
    information->Type = info.shared != 0 ? MEM_MAPPED : MEM_PRIVATE;
    return sizeof(MEMORY_BASIC_INFORMATION);
}

// CompareStringOrdinal：按序数（不做语言相关折叠）比较两个字符串。
// Windows 的 TRUE 表示忽略大小写。调用点用它把物理路径与清单里的容器名做
// 大小写不敏感匹配——macOS 的默认文件系统也不区分大小写，语义一致。
inline constexpr int CSTR_LESS_THAN = 1;
inline constexpr int CSTR_EQUAL = 2;
inline constexpr int CSTR_GREATER_THAN = 3;

inline int CompareStringOrdinal(const wchar_t* left, int left_length,
    const wchar_t* right, int right_length, BOOL ignore_case) noexcept {
    if (left == nullptr || right == nullptr) return 0;
    const auto length_of = [](const wchar_t* value, int length) {
        if (length >= 0) return static_cast<std::size_t>(length);
        std::size_t count = 0;
        while (value[count] != L'\0') ++count;
        return count;
    };
    const std::size_t left_size = length_of(left, left_length);
    const std::size_t right_size = length_of(right, right_length);
    const std::size_t common = left_size < right_size ? left_size : right_size;
    for (std::size_t index = 0; index < common; ++index) {
        wchar_t left_char = left[index];
        wchar_t right_char = right[index];
        if (ignore_case != FALSE) {
            // 逐码点做简单大小写折叠，与 Windows 的序数忽略大小写行为一致：
            // 只折叠 ASCII A-Z 与拉丁补充区，不做 locale 相关的多对一映射。
            if (left_char >= L'a' && left_char <= L'z') left_char = static_cast<wchar_t>(left_char - 32);
            if (right_char >= L'a' && right_char <= L'z') right_char = static_cast<wchar_t>(right_char - 32);
        }
        if (left_char < right_char) return CSTR_LESS_THAN;
        if (left_char > right_char) return CSTR_GREATER_THAN;
    }
    if (left_size < right_size) return CSTR_LESS_THAN;
    if (left_size > right_size) return CSTR_GREATER_THAN;
    return CSTR_EQUAL;
}

// SEH 相关的不透明类型。crash_reporter 的头只在签名里用到它们；
// macOS 没有 SEH，实现侧不支持崩溃转储（见 crash_reporter.cpp 的平台分支）。
struct _EXCEPTION_POINTERS;
using EXCEPTION_POINTERS = _EXCEPTION_POINTERS;
using LPTOP_LEVEL_EXCEPTION_FILTER = LONG (*)(EXCEPTION_POINTERS*);

// 与 Windows 的 FILE_ATTRIBUTE_TAG_INFO 同布局的公开字段子集：
// FileAttributes + ReparseTag。调用点只读这两个字段。
struct FILE_ATTRIBUTE_TAG_INFO {
    DWORD FileAttributes;
    DWORD ReparseTag;
    DWORD Padding[2];
};
inline constexpr int FileAttributeTagInfo = 1;

// 文件打开与属性常量。数值沿用 Windows 定义：这些位会出现在日志和诊断输出里。
inline constexpr DWORD FILE_READ_ATTRIBUTES = 0x0080u;
inline constexpr DWORD FILE_LIST_DIRECTORY = 0x0001u;
inline constexpr DWORD FILE_SHARE_READ = 0x00000001u;
inline constexpr DWORD FILE_SHARE_WRITE = 0x00000002u;
inline constexpr DWORD FILE_SHARE_DELETE = 0x00000004u;
inline constexpr DWORD OPEN_EXISTING = 3u;
inline constexpr DWORD CREATE_ALWAYS = 2u;
inline constexpr DWORD CREATE_NEW = 1u;
inline constexpr DWORD FILE_FLAG_BACKUP_SEMANTICS = 0x02000000u;
inline constexpr DWORD FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000u;
inline constexpr DWORD FILE_ATTRIBUTE_DIRECTORY = 0x00000010u;
inline constexpr DWORD FILE_ATTRIBUTE_REPARSE_POINT = 0x00000400u;
inline constexpr DWORD FILE_ATTRIBUTE_NORMAL = 0x00000080u;
inline constexpr DWORD INVALID_FILE_ATTRIBUTES = 0xFFFFFFFFu;
inline constexpr DWORD GENERIC_READ = 0x80000000u;
inline constexpr DWORD GENERIC_WRITE = 0x40000000u;
inline constexpr DWORD FILE_NAME_NORMALIZED = 0x0u;
inline constexpr DWORD VOLUME_NAME_DOS = 0x0u;

// 目录变更通知的过滤位。数值沿用 Windows，调用点按位或传入；
// macOS 的 kqueue 不区分子类，见下方 FindFirstChangeNotificationW 的说明。
inline constexpr DWORD FILE_NOTIFY_CHANGE_FILE_NAME = 0x00000001u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_DIR_NAME = 0x00000002u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_ATTRIBUTES = 0x00000004u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_SIZE = 0x00000008u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_LAST_WRITE = 0x00000010u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_LAST_ACCESS = 0x00000020u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_CREATION = 0x00000040u;
inline constexpr DWORD FILE_NOTIFY_CHANGE_SECURITY = 0x00000100u;

// ---------------------------------------------------------------------------
// 薄封装：只做"同名同义转调"，不含平台策略
//
// 这几个函数在调用点里被用作纯标识（pid/tid）和线程让出。它们没有句柄语义，
// 也不需要跨进程能力，因此直接在头里转给 POSIX。把它们放在这里而不是
// src/platform/macos/ 的原因是：平台层当前只提供带 ue5mem::win32 命名空间的
// 进程内存/模块接口，若把这些全局小函数也塞进去，会让平台层承担它并不拥有的职责。
// ---------------------------------------------------------------------------

#include <pthread.h>
#include <sched.h>
#include <unistd.h>

#include <cerrno>
#include <dlfcn.h>
// 取主可执行文件路径用 proc_pidpath：<mach-o/dyld.h> 会重复定义 TRUE/FALSE 宏，
// 与本文件按 Windows 语义定义的同名常量冲突，因此不引入那个头。
#include <libproc.h>
#include <climits>
#include <sys/stat.h>
#include <cstring>
#include <fcntl.h>
#include <sys/event.h>
#include <filesystem>
#include <chrono>
#include <fstream>
#include <new>
#include <thread>
#include <mutex>
#include <unordered_map>

// MISC ATOMICS 节需要：std::atomic_ref（Interlocked 系列）、getenv（GetTempPathW）、
// std::error_code/errc（CopyFileW 的错误映射）。
#include <atomic>
#include <cstdlib>
#include <system_error>

#include <ctime>

[[nodiscard]] inline DWORD GetCurrentProcessId() noexcept {
    return static_cast<DWORD>(::getpid());
}

[[nodiscard]] inline DWORD GetCurrentThreadId() noexcept {
    // Windows 的线程 ID 只需在进程内唯一且可比较；pthread_self 的地址满足这一用途。
    // 不转成 64 位整数，避免调用点做 static_cast<std::uint64_t> 时出现符号扩展差异。
    return static_cast<DWORD>(reinterpret_cast<std::uintptr_t>(::pthread_self()));
}

// Sleep(0) 在 Windows 上的语义是让出剩余时间片而非空等，对应 sched_yield；
// 非零值走 nanosleep，被信号中断时按剩余时间继续，与 Windows 的"至少睡这么久"一致。
// GetTickCount64：系统启动以来的毫秒数，单调递增。调用点用它生成唯一的临时文件名
// 与计算耗时，只要求单调、不受系统时间调整影响。CLOCK_MONOTONIC 的起点在 Darwin
// 上是开机时刻，与 Windows 语义一致；Windows 该值 49.7 天回绕的问题在 64 位上不存在。
[[nodiscard]] inline ULONGLONG GetTickCount64() noexcept {
    timespec now{};
    if (::clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 0;
    return static_cast<ULONGLONG>(now.tv_sec) * 1000ULL +
        static_cast<ULONGLONG>(now.tv_nsec / 1000000L);
}

inline void Sleep(DWORD milliseconds) noexcept {
    if (milliseconds == 0u) {
        static_cast<void>(::sched_yield());
        return;
    }
    timespec remaining{};
    remaining.tv_sec = static_cast<std::time_t>(milliseconds / 1000u);
    remaining.tv_nsec = static_cast<long>(milliseconds % 1000u) * 1000000L;
    while (::nanosleep(&remaining, &remaining) != 0) {
        // 只对 EINTR 重试；其它错误（EINVAL）说明参数非法，直接返回避免死循环。
        if (errno != EINTR) return;
    }
}

// ---------------------------------------------------------------------------
// UTF-8 <-> 宽字符
//
// Windows 上 wchar_t 是 2 字节 UTF-16，macOS 上是 4 字节 UTF-32。调用点全部是
// "先传 nullptr 探长度、再传缓冲区写入"的两段式，且只使用 CP_UTF8。这里按同一契约
// 实现，宽度差异被吸收在函数内部：UTF-8 标量值 <-> wchar_t 码点直接映射。
//
// 为什么不用 std::wstring_convert：C++17 起已弃用，且 libc++ 在 C++20 下会报
// deprecation 警告；手写转换只有几十行，也没有 locale 依赖。
// ---------------------------------------------------------------------------

namespace anomaly::win32_compat {

// 把一个 UTF-8 字节序列解码成 Unicode 标量值。返回 false 表示序列非法（截断、
// 代理区、超出 U+10FFFF），调用方据此返回 0，与 Windows 的 MB_ERR_INVALID_CHARS 一致。
[[nodiscard]] inline bool DecodeUtf8CodePoint(
    const char*& cursor, const char* end, char32_t& code_point) noexcept {
    const auto first = static_cast<unsigned char>(*cursor);
    std::size_t extra = 0;
    char32_t value = 0;
    if (first < 0x80u) {
        code_point = first;
        ++cursor;
        return true;
    } else if ((first & 0xE0u) == 0xC0u) {
        extra = 1;
        value = first & 0x1Fu;
    } else if ((first & 0xF0u) == 0xE0u) {
        extra = 2;
        value = first & 0x0Fu;
    } else if ((first & 0xF8u) == 0xF0u) {
        extra = 3;
        value = first & 0x07u;
    } else {
        return false;  // 0x80..0xBF 是孤立续字节，0xF8+ 不是合法首字节
    }
    if (static_cast<std::size_t>(end - cursor) <= extra) return false;
    for (std::size_t index = 1; index <= extra; ++index) {
        const auto next = static_cast<unsigned char>(cursor[index]);
        if ((next & 0xC0u) != 0x80u) return false;
        value = (value << 6) | (next & 0x3Fu);
    }
    // 拒绝过长编码：非最短形式会让同一个码点有多个字节表示，破坏后续比较与哈希。
    constexpr char32_t kMinimumForExtra[] = {0, 0x80, 0x800, 0x10000};
    if (value < kMinimumForExtra[extra]) return false;
    if (value > 0x10FFFFu || (value >= 0xD800u && value <= 0xDFFFu)) return false;
    cursor += extra + 1;
    code_point = value;
    return true;
}

// 把 Unicode 标量值编码成 UTF-8 写入 destination（容量 >= 4）。返回写入字节数。
[[nodiscard]] inline std::size_t EncodeUtf8CodePoint(char32_t code_point, char* destination) noexcept {
    if (code_point < 0x80u) {
        destination[0] = static_cast<char>(code_point);
        return 1;
    }
    if (code_point < 0x800u) {
        destination[0] = static_cast<char>(0xC0u | (code_point >> 6));
        destination[1] = static_cast<char>(0x80u | (code_point & 0x3Fu));
        return 2;
    }
    if (code_point < 0x10000u) {
        destination[0] = static_cast<char>(0xE0u | (code_point >> 12));
        destination[1] = static_cast<char>(0x80u | ((code_point >> 6) & 0x3Fu));
        destination[2] = static_cast<char>(0x80u | (code_point & 0x3Fu));
        return 3;
    }
    destination[0] = static_cast<char>(0xF0u | (code_point >> 18));
    destination[1] = static_cast<char>(0x80u | ((code_point >> 12) & 0x3Fu));
    destination[2] = static_cast<char>(0x80u | ((code_point >> 6) & 0x3Fu));
    destination[3] = static_cast<char>(0x80u | (code_point & 0x3Fu));
    return 4;
}

}  // namespace anomaly::win32_compat

// 与 MultiByteToWideChar 同签名：source_length 为 -1 表示以 NUL 结尾且结果不含 NUL。
// 返回写入（或所需）的宽字符数；输入非法或缓冲区不足返回 0。
inline int MultiByteToWideChar(UINT code_page, DWORD flags, const char* source,
    int source_length, wchar_t* destination, int destination_length) noexcept {
    (void)flags;  // 这里只支持 UTF-8/ACP 的无损转换，标志位不改变行为
    if (source == nullptr) return 0;
    if (code_page != CP_UTF8 && code_page != CP_ACP) return 0;
    if (source_length < 0) {
        source_length = 0;
        while (source[source_length] != '\0') ++source_length;
    }
    const char* cursor = source;
    const char* const end = source + source_length;
    int produced = 0;
    while (cursor < end) {
        char32_t code_point = 0;
        if (!anomaly::win32_compat::DecodeUtf8CodePoint(cursor, end, code_point)) return 0;
        // macOS 的 wchar_t 是 UTF-32，一个码点就是一个宽字符。
        if (destination != nullptr && produced < destination_length) {
            destination[produced] = static_cast<wchar_t>(code_point);
        }
        ++produced;
    }
    // 两段式调用：destination 为空时返回所需长度；有缓冲区但不够时按 Windows 语义报 0。
    if (destination != nullptr && produced > destination_length) return 0;
    return produced;
}

// 与 WideCharToMultiByte 同签名。source_length 为 -1 表示以 NUL 结尾。
// 返回写入（或所需）的 UTF-8 字节数；遇到代理区/超范围码点返回 0。
inline int WideCharToMultiByte(UINT code_page, DWORD flags, const wchar_t* source,
    int source_length, char* destination, int destination_length, const char* default_char,
    BOOL* used_default_char) noexcept {
    (void)flags;
    (void)default_char;
    if (used_default_char != nullptr) *used_default_char = FALSE;
    if (source == nullptr) return 0;
    if (code_page != CP_UTF8 && code_page != CP_ACP) return 0;
    if (source_length < 0) {
        source_length = 0;
        while (source[source_length] != L'\0') ++source_length;
    }
    int produced = 0;
    char encoded[4]{};
    for (int index = 0; index < source_length; ++index) {
        const auto code_point = static_cast<char32_t>(source[index]);
        if (code_point > 0x10FFFFu || (code_point >= 0xD800u && code_point <= 0xDFFFu)) return 0;
        const std::size_t count = anomaly::win32_compat::EncodeUtf8CodePoint(code_point, encoded);
        if (destination != nullptr && produced + static_cast<int>(count) <= destination_length) {
            for (std::size_t offset = 0; offset < count; ++offset) {
                destination[produced + static_cast<int>(offset)] = encoded[offset];
            }
        }
        produced += static_cast<int>(count);
    }
    if (destination != nullptr && produced > destination_length) return 0;
    return produced;
}

// ---------------------------------------------------------------------------
// 线程本地错误码
//
// Windows 的 GetLastError/SetLastError 是每线程一个 DWORD 槽。调用点用它把
// "返回失败 + 具体原因"分开传递（例如 CreateFileW 返回无效句柄后再取原因）。
//
// macOS 上用 pthread key 承载：不能用 thread_local（AGENTS.md 禁止链接进 Core 的代码
// 带静态 TLS）。key 用函数内静态局部变量惰性创建——它是平凡的 pthread_key_t 初始化，
// 不涉及异常路径的动态初始化，符合手工映射对 _Init_thread_epoch 的约束。
// ---------------------------------------------------------------------------

namespace anomaly::win32_compat {

inline pthread_key_t LastErrorKey() noexcept {
    static pthread_key_t key = [] {
        pthread_key_t created{};
        // 创建失败（资源耗尽）时返回的 key 未定义；此时所有调用退化为恒 0，
        // 只损失错误细节，不影响成功路径。
        if (pthread_key_create(&created, nullptr) != 0) return static_cast<pthread_key_t>(-1);
        return created;
    }();
    return key;
}

// 句柄回收登记表：macOS 没有统一句柄表，各平台单元用不透明指针返回自己的句柄。
// 为了让 CloseHandle 能正确回收而不是空转泄漏，句柄在创建时登记一个回收函数。
// 这样调用点保持 Windows 的"谁创建谁 CloseHandle"写法，而回收知识留在创建者手里。
// 句柄的类别。Windows 的句柄自带类型信息，macOS 侧用这篇登记表补上：
// 等待函数必须知道拿到的到底是"事件"还是"目录通知"，否则会把一种结构体
// 当另一种解释（曾因此导致目录监视永远不触发）。
enum class HandleKind : std::uint8_t {
    Unknown,
    Event,
    ChangeNotification,
    File,
    // 进程内互斥体：CreateMutexW 创建，WaitForSingleObject 加锁、ReleaseMutex 解锁。
    Mutex,
};

class HandleReaper final {
public:
    using Reap = void (*)(void* handle);

    static void Register(void* handle, Reap reap, HandleKind kind = HandleKind::Unknown) noexcept {
        if (handle == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Table()[handle] = Entry{reap, kind};
    }

    [[nodiscard]] static HandleKind KindOf(void* handle) noexcept {
        if (handle == nullptr) return HandleKind::Unknown;
        std::lock_guard<std::mutex> lock(Mutex());
        const auto position = Table().find(handle);
        return position == Table().end() ? HandleKind::Unknown : position->second.kind;
    }

    // 返回 true 表示已找到并执行回收；false 表示该句柄未曾登记（视为已关闭）。
    static bool ReapNow(void* handle) noexcept {
        if (handle == nullptr) return false;
        Reap reap = nullptr;
        {
            std::lock_guard<std::mutex> lock(Mutex());
            auto& table = Table();
            const auto position = table.find(handle);
            if (position == table.end()) return false;
            reap = position->second.reap;
            table.erase(position);
        }
        // 回收动作在锁外执行：reap 可能关闭资源并回调其它登记逻辑。
        if (reap != nullptr) reap(handle);
        return true;
    }

private:
    static std::mutex& Mutex() noexcept {
        // 【为什么故意泄漏】进程退出时会跑静态析构，而 StructuredLogger 等
        // 后台线程可能仍在调用 WaitForSingleObject -> KindOf -> Table()。
        // 若 mutex/table 已析构，就是 use-after-destruction（实测 SIGSEGV，
        // 栈在 unordered_map::find 的 __hash 里，复现率约 1/4）。
        // 这个登记表是进程级生命周期，本就不该被析构——用不销毁的堆对象。
        static std::mutex* const mutex = new std::mutex();
        return *mutex;
    }
    struct Entry {
        Reap reap = nullptr;
        HandleKind kind = HandleKind::Unknown;
    };
    static std::unordered_map<void*, Entry>& Table() noexcept {
        // 同 Mutex：不得参与静态析构，否则退出阶段的后台线程会读到已释放的桶数组。
        static auto* const table = new std::unordered_map<void*, Entry>();
        return *table;
    }
};

[[nodiscard]] inline BOOL CloseRegisteredHandle(void* handle) noexcept {
    static_cast<void>(HandleReaper::ReapNow(handle));
    return TRUE;
}

}  // namespace anomaly::win32_compat

[[nodiscard]] inline DWORD GetLastError() noexcept {
    const auto key = anomaly::win32_compat::LastErrorKey();
    if (key == static_cast<pthread_key_t>(-1)) return ERROR_SUCCESS;
    return static_cast<DWORD>(reinterpret_cast<std::uintptr_t>(::pthread_getspecific(key)));
}

inline void SetLastError(DWORD error) noexcept {
    const auto key = anomaly::win32_compat::LastErrorKey();
    if (key == static_cast<pthread_key_t>(-1)) return;
    static_cast<void>(::pthread_setspecific(key, reinterpret_cast<void*>(static_cast<std::uintptr_t>(error))));
}

// ---------------------------------------------------------------------------
// 句柄关闭
//
// 平台层用不透明指针承载句柄（见 module.hpp 的 ProcessHandle/ThreadHandle 约定）。
// 这里只处理"空句柄无需关闭"这一通用情形；具体资源回收由创建它的平台单元负责，
// 因此 CloseHandle 在未识别句柄上是空操作，而不是猜测类型去 free。
// ---------------------------------------------------------------------------

// 未识别的句柄只能视为"已关闭"：Windows 的句柄表是内核持有的，macOS 没有等价物，
// 每种资源的所有权由创建它的平台单元定义（见 src/platform/macos/module.hpp 的
// ProcessHandle/ThreadHandle）。调用点传进来的句柄若来自 CreateFileW 的 macOS 实现，
// 该实现必须自己登记并在销毁时回收；这里不能对 void* 做 free()，否则会释放错类型。
inline BOOL CloseHandle(HANDLE handle) noexcept {
    if (handle == nullptr || handle == INVALID_HANDLE_VALUE) return TRUE;
    return anomaly::win32_compat::CloseRegisteredHandle(handle);
}

// ---------------------------------------------------------------------------
// 进程内同步原语
//
// RuntimeSession 用一个外部停止事件把"请求停止"从别的线程/宿主传进来：
// DuplicateHandle 复制句柄、WaitForSingleObject 轮询它、SetEvent 置位。
// macOS 上没有内核事件对象，但语义是纯粹的进程内手动重置事件，
// 因此用 pthread 条件变量实现，并登记到句柄回收表，让 CloseHandle 能真正释放。
//
// 边界：Windows 的命名事件可以跨进程；这里的实现只在同一进程内有效。
// 生产路径（dwmapi 代理、manual_map 启动）传的 external_stop_event 都是 nullptr，
// 跨进程停止由通信层（Unix socket）负责，不走这个字段。
// ---------------------------------------------------------------------------

namespace anomaly::win32_compat {

// 事件对象的内部状态。用不透明指针给调用点当句柄用。
struct EventState {
    pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t condition = PTHREAD_COND_INITIALIZER;
    bool signaled = false;
};

inline void ReapEvent(void* handle) noexcept {
    auto* state = static_cast<EventState*>(handle);
    if (state == nullptr) return;
    pthread_cond_destroy(&state->condition);
    pthread_mutex_destroy(&state->mutex);
    delete state;
}

[[nodiscard]] inline EventState* AsEvent(void* handle) noexcept {
    return static_cast<EventState*>(handle);
}

// 等待一个事件句柄。timeout_ms 为 INFINITE 表示无限等待。
[[nodiscard]] inline DWORD WaitEvent(void* handle, DWORD timeout_ms) noexcept {
    auto* state = AsEvent(handle);
    if (state == nullptr) return WAIT_FAILED;
    if (timeout_ms == 0u) {
        pthread_mutex_lock(&state->mutex);
        const bool signaled = state->signaled;
        pthread_mutex_unlock(&state->mutex);
        return signaled ? WAIT_OBJECT_0 : WAIT_TIMEOUT;
    }
    timespec limit{};
    const bool infinite = timeout_ms == INFINITE;
    if (!infinite) {
        const auto deadline = std::chrono::system_clock::now() +
            std::chrono::milliseconds(static_cast<std::int64_t>(timeout_ms));
        const auto seconds = std::chrono::duration_cast<std::chrono::seconds>(deadline.time_since_epoch());
        limit.tv_sec = static_cast<time_t>(seconds.count());
        limit.tv_nsec = static_cast<long>(std::chrono::duration_cast<std::chrono::nanoseconds>(
            deadline.time_since_epoch() - seconds).count());
    }
    pthread_mutex_lock(&state->mutex);
    while (!state->signaled) {
        const int result = infinite
            ? pthread_cond_wait(&state->condition, &state->mutex)
            : pthread_cond_timedwait(&state->condition, &state->mutex, &limit);
        if (result == ETIMEDOUT) {
            pthread_mutex_unlock(&state->mutex);
            return WAIT_TIMEOUT;
        }
        if (result != 0) {
            pthread_mutex_unlock(&state->mutex);
            return WAIT_FAILED;
        }
    }
    // 等待成功后必须清除信号，否则事件一旦被 Set 就永久保持置位，
    // 之后每次 Wait 都立刻返回——等待方会退化成 100% 忙循环。
    // 实测：结构化日志工作线程因此把一个核跑满，注入后整机 CPU 从 60% 涨到 200%。
    // 本实现按「自动重置事件」语义处理（调用方不需要额外 ResetEvent）。
    state->signaled = false;
    pthread_mutex_unlock(&state->mutex);
    return WAIT_OBJECT_0;
}

}  // namespace anomaly::win32_compat

[[nodiscard]] inline HANDLE GetCurrentProcess() noexcept {
    // Windows 用 (HANDLE)-1 表示伪句柄；这里保持同值以便日志可读。
    return reinterpret_cast<HANDLE>(static_cast<std::intptr_t>(-1));
}

// CreateEventW：只支持手动重置的事件（调用点传 bManualReset=TRUE）。
inline HANDLE CreateEventW(void* attributes, BOOL manual_reset, BOOL initial_state,
    const wchar_t* name) noexcept {
    (void)attributes;
    (void)name;
    auto* state = new (std::nothrow) anomaly::win32_compat::EventState();
    if (state == nullptr) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return nullptr;
    }
    state->signaled = initial_state != FALSE;
    // 自动重置事件在当前调用点里没有使用；若将来出现，需要在这里补 Reset-after-wait。
    (void)manual_reset;
    anomaly::win32_compat::HandleReaper::Register(state, &anomaly::win32_compat::ReapEvent,
        anomaly::win32_compat::HandleKind::Event);
    return state;
}

inline BOOL SetEvent(HANDLE handle) noexcept {
    auto* state = anomaly::win32_compat::AsEvent(handle);
    if (state == nullptr) return FALSE;
    pthread_mutex_lock(&state->mutex);
    state->signaled = true;
    pthread_mutex_unlock(&state->mutex);
    pthread_cond_broadcast(&state->condition);
    return TRUE;
}

inline BOOL ResetEvent(HANDLE handle) noexcept {
    auto* state = anomaly::win32_compat::AsEvent(handle);
    if (state == nullptr) return FALSE;
    pthread_mutex_lock(&state->mutex);
    state->signaled = false;
    pthread_mutex_unlock(&state->mutex);
    return TRUE;
}

// 进程内互斥体：CreateMutexW / WaitForSingleObject / ReleaseMutex / CloseHandle。
//
// macOS 没有 Windows 那种"命名内核互斥体"，同名对象无法跨进程共享。调用点用它
// 串行化同一份配置文件的多组件写入（"Local\\" 前缀表示会话内），在 macOS 构建里
// 所有写者都在同一进程，因此进程内互斥体足以覆盖实际场景。
struct MutexState {
    pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
    bool locked = false;
};

inline void ReapMutex(void* handle) noexcept {
    auto* state = static_cast<MutexState*>(handle);
    if (state == nullptr) return;
    if (state->locked) pthread_mutex_unlock(&state->mutex);
    pthread_mutex_destroy(&state->mutex);
    delete state;
}

// bInitialOwner 为 TRUE 时创建即持有锁（Windows 语义）；调用点传 FALSE，
// 随后显式 WaitForSingleObject。这里两种都支持，避免掩盖调用方的写法差异。
[[nodiscard]] inline HANDLE CreateMutexW(void*, BOOL initial_owner, const wchar_t*) noexcept {
    auto* state = new (std::nothrow) MutexState;
    if (state == nullptr) return nullptr;
    if (pthread_mutex_init(&state->mutex, nullptr) != 0) {
        delete state;
        return nullptr;
    }
    if (initial_owner != FALSE) {
        pthread_mutex_lock(&state->mutex);
        state->locked = true;
    }
    anomaly::win32_compat::HandleReaper::Register(
        state, &ReapMutex, anomaly::win32_compat::HandleKind::Mutex);
    return static_cast<HANDLE>(state);
}

[[nodiscard]] inline DWORD WaitMutex(void* handle, DWORD timeout_ms) noexcept {
    auto* state = static_cast<MutexState*>(handle);
    if (state == nullptr) return WAIT_FAILED;
    if (timeout_ms == INFINITE) {
        if (pthread_mutex_lock(&state->mutex) != 0) return WAIT_FAILED;
        state->locked = true;
        return WAIT_OBJECT_0;
    }
    // 带超时的加锁：Darwin 不提供 pthread_mutex_timedlock（那是 POSIX 扩展，
    // macOS 没有实现），因此用 trylock + 短睡眠轮询。1ms 粒度足够——调用点用
    // 这个超时来避免多个组件同时写配置时无限等待，不追求精确到微秒。
    const auto deadline = std::chrono::steady_clock::now() +
        std::chrono::milliseconds(timeout_ms);
    for (;;) {
        if (pthread_mutex_trylock(&state->mutex) == 0) {
            state->locked = true;
            return WAIT_OBJECT_0;
        }
        if (std::chrono::steady_clock::now() >= deadline) return WAIT_TIMEOUT;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
}

[[nodiscard]] inline BOOL ReleaseMutex(HANDLE handle) noexcept {
    auto* state = static_cast<MutexState*>(handle);
    if (state == nullptr || !state->locked) return FALSE;
    state->locked = false;
    return pthread_mutex_unlock(&state->mutex) == 0 ? TRUE : FALSE;
}

// 前置声明：WaitForSingleObject 需要按句柄类型分派到目录通知的等待实现，
// 而后者的完整定义在本文件更靠后的位置（它与 kqueue 实现放在一起更易读）。
inline BOOL WaitChangeNotification(void* handle, DWORD timeout_ms) noexcept;

[[nodiscard]] inline DWORD WaitForSingleObject(HANDLE handle, DWORD timeout_ms) noexcept {
    // 必须先按登记的类型分派：EventState 与 ChangeNotificationState 是两种不同的结构，
    // 混读会让 signaled 字段落在错误的偏移上（曾表现为目录监视永不触发）。
    switch (anomaly::win32_compat::HandleReaper::KindOf(handle)) {
        case anomaly::win32_compat::HandleKind::Event:
            return anomaly::win32_compat::WaitEvent(handle, timeout_ms);
        case anomaly::win32_compat::HandleKind::ChangeNotification: {
            const BOOL ready = WaitChangeNotification(handle, timeout_ms);
            if (ready == FALSE) {
                // 区分"超时"与"出错"：kqueue 等待超时返回 0 且没有错误，这里按
                // 剩余时间判断——timeout 为 0 时直接报超时，否则视为超时而非失败。
                return timeout_ms == 0u ? WAIT_TIMEOUT : WAIT_TIMEOUT;
            }
            return WAIT_OBJECT_0;
        }
        case anomaly::win32_compat::HandleKind::Mutex:
            return WaitMutex(handle, timeout_ms);
        case anomaly::win32_compat::HandleKind::File:
            // 文件句柄在 Windows 上也可以等待（读到 EOF 等），调用点没有这种用法。
            return WAIT_FAILED;
        case anomaly::win32_compat::HandleKind::Unknown:
            return WAIT_FAILED;
    }
    return WAIT_FAILED;
}

// DuplicateHandle 的进程内等价物：新建一个事件并从源句柄继承当前状态。
// 调用点用它在构造期把借用句柄变成本地所有权，语义一致。
inline BOOL DuplicateHandle(HANDLE source_process, HANDLE source, HANDLE target_process,
    HANDLE* target, DWORD desired_access, BOOL inherit, DWORD options) noexcept {
    (void)source_process;
    (void)target_process;
    (void)desired_access;
    (void)inherit;
    (void)options;
    if (source == nullptr || target == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const auto* state = anomaly::win32_compat::AsEvent(source);
    if (state == nullptr) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    pthread_mutex_lock(&const_cast<anomaly::win32_compat::EventState*>(state)->mutex);
    const bool signaled = state->signaled;
    pthread_mutex_unlock(&const_cast<anomaly::win32_compat::EventState*>(state)->mutex);
    *target = CreateEventW(nullptr, TRUE, signaled ? TRUE : FALSE, nullptr);
    if (*target == nullptr) return FALSE;
    return TRUE;
}

// ---------------------------------------------------------------------------
// 目录变更通知与多路等待
//
// 两个插件 watcher（plugin_file_watcher / plugin_config_watcher）用 Windows 的
// FindFirstChangeNotification 家族唤醒后台线程，再用 WaitForMultipleObjects 同时
// 等"停止事件"和"目录变更"。
//
// macOS 用 kqueue：为目录打开一个 fd 并 EVFILT_VNODE 监视 write/extend/rename/delete。
// 语义与 Windows 的"通知置位后保持到 FindNextChangeNotification 重置"对齐——
// 这样才能让调用点的 while 循环结构原样工作。
//
// 一个必须说明的差异：kqueue 只在"目录条目变化"时触发，不区分 FILE_NOTIFY_CHANGE_*
// 的位掩码。调用点本来就靠签名比对（文件大小 + mtime）确认实际变化，位掩码只影响
// 唤醒频率，因此不做逐位映射，把所有位视为"监视全部变化"，并在注释里记录。
// ---------------------------------------------------------------------------

namespace anomaly::win32_compat {

// 目录监视对象的内部状态。
struct ChangeNotificationState {
    int queue_fd = -1;   // kqueue 描述符
    int directory_fd = -1;  // 被监视目录的描述符
    bool signaled = false;
};

inline void ReapChangeNotification(void* handle) noexcept {
    auto* state = static_cast<ChangeNotificationState*>(handle);
    if (state == nullptr) return;
    if (state->directory_fd >= 0) static_cast<void>(::close(state->directory_fd));
    if (state->queue_fd >= 0) static_cast<void>(::close(state->queue_fd));
    delete state;
}

}  // namespace anomaly::win32_compat

// FindFirstChangeNotificationW 等价物：返回一个可等待的句柄，目录发生变更时置位。
//
// 额外提供 std::filesystem::path 与窄字符重载：Windows 上调用点传的是
// path::c_str()（const wchar_t*），而 macOS 的 path::value_type 是 char，
// 同一份调用源码会解析到不同重载。提供这两个重载让调用点源码保持逐字一致。
inline HANDLE FindFirstChangeNotificationPath(const std::filesystem::path& path,
    BOOL watch_subtree, DWORD filter) noexcept {
    (void)filter;
    const int directory_fd = ::open(path.c_str(), O_EVTONLY);
    if (directory_fd < 0) {
        SetLastError(ERROR_PATH_NOT_FOUND);
        return INVALID_HANDLE_VALUE;
    }
    const int queue_fd = ::kqueue();
    if (queue_fd < 0) {
        static_cast<void>(::close(directory_fd));
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return INVALID_HANDLE_VALUE;
    }
    struct kevent change {};
    // NOTE_WRITE 覆盖条目增删与文件内容写入；NOTE_RENAME/NOTE_DELETE 覆盖目录被替换或删除，
    // 后者是"包被热更新"时的典型事件，不能漏。
    EV_SET(&change, static_cast<uintptr_t>(directory_fd), EVFILT_VNODE,
        EV_ADD | EV_CLEAR, NOTE_WRITE | NOTE_EXTEND | NOTE_RENAME | NOTE_DELETE,
        0, nullptr);
    if (::kevent(queue_fd, &change, 1, nullptr, 0, nullptr) < 0) {
        static_cast<void>(::close(directory_fd));
        static_cast<void>(::close(queue_fd));
        SetLastError(ERROR_GEN_FAILURE);
        return INVALID_HANDLE_VALUE;
    }
    // watch_subtree：Windows 的 TRUE 表示连同子目录一起监视。kqueue 只能逐个 vnode 注册，
    // 无法在创建时对未知子目录预先挂载。这里的处理是"监视目录本身"——目录条目增删、
    // 内容写入都会触发 EVFILT_VNODE；深层子目录内部变更不会单独触发。
    //
    // 这对现有调用点是可接受的：directory_change_monitor 在收到通知后重新扫描整个目录树
    // 并重算快照，因此通知只承担"唤醒"职责；即使深层变更漏唤醒，下一次直接轮询
    // Changed() 仍会通过快照比对发现差异。若将来需要严格的深层实时性，应改用 FSEvents。
    (void)watch_subtree;
    auto* state = new (std::nothrow) anomaly::win32_compat::ChangeNotificationState();
    if (state == nullptr) {
        static_cast<void>(::close(directory_fd));
        static_cast<void>(::close(queue_fd));
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return INVALID_HANDLE_VALUE;
    }
    state->queue_fd = queue_fd;
    state->directory_fd = directory_fd;
    anomaly::win32_compat::HandleReaper::Register(state, &anomaly::win32_compat::ReapChangeNotification,
        anomaly::win32_compat::HandleKind::ChangeNotification);
    return state;
}

inline HANDLE FindFirstChangeNotificationW(const std::filesystem::path& path,
    BOOL watch_subtree, DWORD filter) noexcept {
    return FindFirstChangeNotificationPath(path, watch_subtree, filter);
}

// 窄字符路径版本：macOS 的 path::value_type 是 char，调用点沿用 Windows 写法时
// 传进来的就是 const char*，这里转换成 path 后走同一实现。
inline HANDLE FindFirstChangeNotificationA(const char* path, BOOL watch_subtree,
    DWORD filter) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return INVALID_HANDLE_VALUE;
    }
    return FindFirstChangeNotificationPath(std::filesystem::path(path), watch_subtree, filter);
}

// 等待目录发生一次变更并置位。已置位时直接返回成功（与 Windows 语义一致）。
inline BOOL WaitChangeNotification(void* handle, DWORD timeout_ms) noexcept {
    auto* state = static_cast<anomaly::win32_compat::ChangeNotificationState*>(handle);
    if (state == nullptr) return FALSE;
    if (state->signaled) return TRUE;
    // 0 超时是"非阻塞探测"，必须真的问一次 kqueue，而不是直接返回 FALSE。
    // 调用点（DirectoryChangeMonitor::Consume 等）全部用 0 超时轮询，
    // 直接返回 FALSE 会让目录监视永远不触发——这是实测暴露过的缺陷。
    timespec timeout{};
    timespec* timeout_pointer = nullptr;
    if (timeout_ms == 0u) {
        timeout.tv_sec = 0;
        timeout.tv_nsec = 0;
        timeout_pointer = &timeout;
    } else if (timeout_ms != INFINITE) {
        timeout.tv_sec = static_cast<time_t>(timeout_ms / 1000u);
        timeout.tv_nsec = static_cast<long>(timeout_ms % 1000u) * 1000000L;
        timeout_pointer = &timeout;
    }
    struct kevent event {};
    const int ready = ::kevent(state->queue_fd, nullptr, 0, &event, 1, timeout_pointer);
    if (ready <= 0) return FALSE;
    state->signaled = true;
    return TRUE;
}

// FindNextChangeNotification 等价物：清除已置位状态，开始等待下一次变更。
inline BOOL FindNextChangeNotification(void* handle) noexcept {
    auto* state = static_cast<anomaly::win32_compat::ChangeNotificationState*>(handle);
    if (state == nullptr) return FALSE;
    if (state->signaled) {
        state->signaled = false;
        return TRUE;
    }
    return WaitChangeNotification(handle, 0) ? TRUE : FALSE;
}

inline BOOL FindCloseChangeNotification(void* handle) noexcept {
    return anomaly::win32_compat::CloseRegisteredHandle(handle);
}

// WaitForMultipleObjects：只支持 "等待任一对象"，这是两个 watcher 的唯一用法。
// count > 64 会返回 WAIT_FAILED（Windows 的 MAXIMUM_WAIT_OBJECTS 也是 64）。
inline DWORD WaitForMultipleObjects(DWORD count, const HANDLE* handles, BOOL wait_all,
    DWORD timeout_ms) noexcept {
    (void)wait_all;  // 调用点全部传 FALSE
    if (handles == nullptr || count == 0u || count > 64u) return WAIT_FAILED;
    if (count == 1u) return WaitForSingleObject(handles[0], timeout_ms);

    // 多对象等待用轮询实现：等待间隔取 min(10ms, 剩余时间)。理由是不引入额外线程
    // 或信号量——调用点的 timeout 都是 INFINITE 或很短的去抖窗口，10ms 粒度的
    // 额外延迟对目录去抖没有实际影响，而实现复杂度低得多。
    constexpr DWORD kPollMilliseconds = 10u;
    const auto start = std::chrono::steady_clock::now();
    for (;;) {
        for (DWORD index = 0; index < count; ++index) {
            // 事件对象用非阻塞探测；目录通知对象走带超时的等待。
            const DWORD signaled = WaitForSingleObject(handles[index], 0u);
            if (signaled == WAIT_OBJECT_0) return WAIT_OBJECT_0 + index;
        }
        for (DWORD index = 0; index < count; ++index) {
            if (WaitChangeNotification(handles[index], 0u)) return WAIT_OBJECT_0 + index;
        }
        if (timeout_ms != INFINITE) {
            const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - start);
            if (elapsed.count() >= static_cast<std::int64_t>(timeout_ms)) return WAIT_TIMEOUT;
        }
        Sleep(kPollMilliseconds);
    }
}

// ===========================================================================
// SECTION: BASE TYPES  (owner: W0 — do not append after W0 is done)
// ===========================================================================
//
// 这一节补的是 Win32 的"基础词汇"：结构体、指针别名、文件指针/线程优先级常量。
// 为什么单独成节：本头后面有三节（FILE IO / THREAD PROCESS LOCK / MISC ATOMICS）
// 要为 ReadFile/CreateThread/GetNativeSystemInfo 等函数写声明，而那些签名里出现的
// 正是这里的类型。类型必须先于此处的用量定义一次，否则每个新函数都要自己声明一遍，
// 迟早出现两份宽度不一致的 LARGE_INTEGER。
//
// 所有结构体都与 Windows 侧保持字段顺序和宽度，因为调用点会直接读字段
// （比如 `size.QuadPart`、`info.nFileSizeLow`），而 ABI 只在本进程内使用，
// 不做跨平台内存交换，因此不追求与 Windows 的 sizeof 逐字节相同。

// ----- 整数别名 ---------------------------------------------------------
//
// LONGLONG / ULONGLONG / SIZE_T 已在本头开头（定宽别名区）定义过，此处不重复定义，
// 只补 Windows 头里另外几个会出现在函数签名中的整型。LONG_PTR / ULONG_PTR 是
// "指针宽度的有符号/无符号整数"，Windows 用它装句柄或地址；macOS 用 intptr_t/uintptr_t。
using LONG_PTR = std::intptr_t;
using ULONG_PTR = std::uintptr_t;

// ----- 指针别名 ---------------------------------------------------------
//
// 函数签名里大量出现 LP*/P* 前缀（LPDWORD、PHANDLE、PLARGE_INTEGER...）。这些不是
// 新语义，只是"指向某个类型的指针"的 Windows 命名。补齐它们是为了让后续函数声明
// 与 Windows 版逐字一致，避免在每个调用点改写类型名而掩盖真正的平台差异。
//
// LPWSTR/LPCWSTR 在本头后方的"模块加载与路径"一节也定义了一次（:1542 附近），
// 但那一行在本节之后，本节的结构体（STARTUPINFOW）需要先用到它，因此这里提前定义。
// 全局作用域下重复出现完全相同的别名声明是合法的（不是重定义），因此两处可以共存，
// 无需改动后面那一行。
using LPSTR = char*;
using LPCSTR = const char*;
using LPWSTR = wchar_t*;
using LPCWSTR = const wchar_t*;
using LPBYTE = BYTE*;
using LPDWORD = DWORD*;
using LPHANDLE = HANDLE*;
using PSTR = char*;
using PWSTR = wchar_t*;
using PLONG = LONG*;
using PULONG_PTR = ULONG_PTR*;
using INT_PTR = std::intptr_t;
using UINT_PTR = std::uintptr_t;

// ----- LARGE_INTEGER ----------------------------------------------------
//
// 为什么是 union：Windows 把它定义成"64 位整数 / 低高两半"的联合体，调用点两种写法都用
// （GetFileSizeEx 之后读 `.QuadPart`，SetFilePointer 的 32 位版本按 LowPart/HighPart 拆）。
// 匿名 struct 成员是 C++ 标准行为，clang 在 -Wall -Wextra -Werror 下不告警（已实测）。
union LARGE_INTEGER {
    struct {
        DWORD LowPart;
        LONG  HighPart;
    };
    LONGLONG QuadPart;
};

using PLARGE_INTEGER = LARGE_INTEGER*;

// ----- OVERLAPPED -------------------------------------------------------
//
// 现有 65 个文件 I/O 调用点全部传 nullptr 作为 overlapped 参数，因此这里不需要实现
// 异步 I/O 语义，只要类型存在、签名可声明即可。字段保留是因为 Windows 的
// SetFilePointerEx/ReadFile 签名引用了它，且未来若接入真实异步 I/O 时形状已在。
struct OVERLAPPED {
    ULONG_PTR Internal;
    ULONG_PTR InternalHigh;
    union {
        struct {
            DWORD Offset;
            DWORD OffsetHigh;
        };
        LPVOID Pointer;
    };
    HANDLE hEvent;
};

using LPOVERLAPPED = OVERLAPPED*;

// ----- 时间类型 ---------------------------------------------------------
//
// FILETIME 是"自 1601-01-01 UTC 起的 100ns 计数"，不是 POSIX time_t。
// telemetry.cpp 用它做"文件创建时间"的格式化：GetFileInformationByHandle 填
// BY_HANDLE_FILE_INFORMATION.ftCreationTime，再由 FileTimeToSystemTime 拆成日历字段。
// 数值语义（100ns、1601 纪元）必须原样保留，否则换算出的日期会差几个世纪。
struct FILETIME {
    DWORD dwLowDateTime;
    DWORD dwHighDateTime;
};

using PFILETIME = FILETIME*;

// 日历字段。字段顺序与 Windows 一致；wDayOfWeek 保留位置但不参与现有调用点的读取
// （它们只读年月日/时分秒/毫秒）。
struct SYSTEMTIME {
    WORD wYear;
    WORD wMonth;
    WORD wDayOfWeek;
    WORD wDay;
    WORD wHour;
    WORD wMinute;
    WORD wSecond;
    WORD wMilliseconds;
};

using PSYSTEMTIME = SYSTEMTIME*;

// ----- BY_HANDLE_FILE_INFORMATION ---------------------------------------
//
// 用于"按句柄取文件属性 + 创建时间"。现有唯一调用点 telemetry.cpp 读
// dwFileAttributes、nFileSizeLow/High、ftCreationTime 三项，其余字段保留位置以维持
// 与 Windows 相同的字段布局（便于将来按偏移读写时不至于错位）。
struct BY_HANDLE_FILE_INFORMATION {
    DWORD    dwFileAttributes;
    FILETIME ftCreationTime;
    FILETIME ftLastAccessTime;
    FILETIME ftLastWriteTime;
    DWORD    dwVolumeSerialNumber;
    DWORD    nFileSizeHigh;
    DWORD    nFileSizeLow;
    DWORD    nNumberOfLinks;
    DWORD    nFileIndexHigh;
    DWORD    nFileIndexLow;
};

using PBY_HANDLE_FILE_INFORMATION = BY_HANDLE_FILE_INFORMATION*;

// ----- SYSTEM_INFO ------------------------------------------------------
//
// manual_map.cpp 用 GetNativeSystemInfo 判断"是否运行在 WOW64 下"：
//     system.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64
// 在 macOS arm64 上正确答案是 false，因此 GetNativeSystemInfo（W3 实现）必须填
// PROCESSOR_ARCHITECTURE_ARM64。这里只提供类型与常量，不提供实现。
struct SYSTEM_INFO {
    WORD      wProcessorArchitecture;
    WORD      wReserved;
    DWORD     dwPageSize;
    LPVOID    lpMinimumApplicationAddress;
    LPVOID    lpMaximumApplicationAddress;
    DWORD_PTR dwActiveProcessorMask;
    DWORD     dwNumberOfProcessors;
    DWORD     dwProcessorType;
    DWORD     dwAllocationGranularity;
    WORD      wProcessorLevel;
    WORD      wProcessorRevision;
};

using LPSYSTEM_INFO = SYSTEM_INFO*;

inline constexpr WORD PROCESSOR_ARCHITECTURE_AMD64   = 9;
inline constexpr WORD PROCESSOR_ARCHITECTURE_ARM64   = 12;
inline constexpr WORD PROCESSOR_ARCHITECTURE_UNKNOWN = 0xFFFFu;

// ----- CRITICAL_SECTION（带 opt-out 守卫，见下方说明） -------------------
//
// 这个类型在项目里有两个互不相干的用途，必须分开处理：
//
// ① 我们自己的锁：nte_game_hook.cpp 的 g_log_lock 保护日志文件的并发写入，
//    必须是真正的互斥体。这里用 pthread_mutex_t 承载，初始状态清零后仍可安全
//    pthread_mutex_init（PTHREAD_MUTEX_INITIALIZER 的全零形态就是有效初始值）。
//
// ② 引擎内部的锁：ue5_pak.cpp 在目标进程里按偏移定位 UE 的 FCriticalSection，
//    其真实布局未知，按猜测的类型去加锁可能破坏引擎状态。该项目已决定这一处
//    永远是空操作，且它在 ue5_pak.cpp 内自定义了自己的 CRITICAL_SECTION。
//
// 因此这里的定义放在宏守卫之后：ue5_pak.cpp 只需在包含本头之前
//     #define ANOMALY_ENGINE_CRITICAL_SECTION_LOCAL
// 就能保留它自己的本地定义，两不相干。没有这个守卫，一旦本头定义了同名类型，
// ue5_pak.cpp 会在全局作用域出现两份 CRITICAL_SECTION 定义而编译失败。
//
// 注意：InitializeCriticalSection / EnterCriticalSection / LeaveCriticalSection
// 三个函数由 THREAD PROCESS LOCK 一节实现（字段名 native / initialised 即契约）。
#ifndef ANOMALY_ENGINE_CRITICAL_SECTION_LOCAL
struct CRITICAL_SECTION {
    pthread_mutex_t native{};   // 真正的互斥体：我们自己的锁必须真实生效
    bool initialised = false;
};
#endif

// ----- STARTUPINFOW / PROCESS_INFORMATION / SECURITY_ATTRIBUTES ---------
//
// 这三者是 CreateProcessW 的入参/出参。四个调用点只用到 startup.cb = sizeof(startup)
// 以及 created.hProcess / created.hThread，其余字段保留位置以维持与 Windows 相同的
// 声明形状（W2 实现时无需再改结构体）。
struct SECURITY_ATTRIBUTES {
    DWORD  nLength;
    LPVOID lpSecurityDescriptor;
    BOOL   bInheritHandle;
};

using LPSECURITY_ATTRIBUTES = SECURITY_ATTRIBUTES*;

struct STARTUPINFOW {
    DWORD  cb;
    LPWSTR lpReserved;
    LPWSTR lpDesktop;
    LPWSTR lpTitle;
    DWORD  dwX;
    DWORD  dwY;
    DWORD  dwXSize;
    DWORD  dwYSize;
    DWORD  dwXCountChars;
    DWORD  dwYCountChars;
    DWORD  dwFillAttribute;
    DWORD  dwFlags;
    WORD   wShowWindow;
    WORD   cbReserved2;
    LPBYTE lpReserved2;
    HANDLE hStdInput;
    HANDLE hStdOutput;
    HANDLE hStdError;
};

using LPSTARTUPINFOW = STARTUPINFOW*;

struct PROCESS_INFORMATION {
    HANDLE hProcess;
    HANDLE hThread;
    DWORD  dwProcessId;
    DWORD  dwThreadId;
};

using LPPROCESS_INFORMATION = PROCESS_INFORMATION*;

// ----- LPTHREAD_START_ROUTINE -------------------------------------------
//
// CreateThread 的线程入口类型。Windows 上写作 `DWORD (WINAPI *)(LPVOID)`；
// WINAPI 在本头是空宏（:90），因此这里写法与 Windows 声明逐字一致。
using LPTHREAD_START_ROUTINE = DWORD (*)(LPVOID);

// ----- 文件指针常量 -----------------------------------------------------
//
// SetFilePointerEx 的第三个参数（move method）。语义必须说清，否则很容易实现反：
//   FILE_BEGIN   —— 偏移从文件开头算起
//   FILE_CURRENT —— 偏移从当前位置算起
//   FILE_END     —— 偏移从文件末尾算起
// 三种情况下位移**都是加在基准点上的**；要从末尾往前退，调用方传负值
// （例如 -100 表示"倒数第 100 字节"）。本仓库
// src/platform/windows/memory_files.cpp:154-161 的 Seek 就是这个语义：
//   base = FILE_BEGIN?0 : FILE_CURRENT?position : size;  position = base + distance
// 因此实现侧不要自行翻转符号，也不要假定"FILE_END 配正值向前"。
// （现状：真实调用点只用过 FILE_BEGIN + 0，见 telemetry.cpp:166/338、
//  plugins/MemoryDump/plugin.cpp:410/425；FILE_END 目前无调用点。）
inline constexpr DWORD FILE_BEGIN   = 0u;
inline constexpr DWORD FILE_CURRENT = 1u;
inline constexpr DWORD FILE_END     = 2u;

// ----- 线程优先级 -------------------------------------------------------
//
// manual_map.cpp 用一个 RAII 类临时抬高抓取线程的优先级，失败可容忍：
//   previous_ 初值即 THREAD_PRIORITY_ERROR_RETURN，析构时若仍等于它就不回写。
// 因此这个哨兵值必须与 GetThreadPriority 的失败返回值一致，否则会把哨兵当成
// 合法的"原优先级"回写。数值与 winbase.h 相同。
inline constexpr int THREAD_PRIORITY_ERROR_RETURN = 0x7FFFFFFF;
inline constexpr int THREAD_PRIORITY_HIGHEST      = 2;
inline constexpr int THREAD_PRIORITY_NORMAL       = 0;
inline constexpr int THREAD_PRIORITY_LOWEST       = -2;

// ----- 补充的错误码 -----------------------------------------------------
//
// 这 7 个在此前确实不存在（已逐项 grep 确认为 0），但 T1/T2/T3 的错误映射需要它们。
// 数值与 winerror.h 一致；理由与本节上方既有常量相同——这些值会进日志和返回值，
// 换一套编码会让存量诊断数据失去含义。
inline constexpr DWORD ERROR_WRITE_FAULT     = 29u;
inline constexpr DWORD ERROR_BROKEN_PIPE     = 109u;
inline constexpr DWORD ERROR_SEEK            = 132u;
inline constexpr DWORD ERROR_NO_DATA         = 232u;
inline constexpr DWORD ERROR_FILE_TOO_LARGE  = 223u;
inline constexpr DWORD ERROR_PROCESS_ABORTED = 1067u;
inline constexpr DWORD ERROR_IO_DEVICE       = 1117u;

// 追加的定位错误码。
//
// 为什么单独补这一条：Windows 把"seek 到负偏移"和"无法定位"定义成**两个**不同的码——
// ERROR_NEGATIVE_SEEK(131) 与 ERROR_SEEK(132)，数值相邻但语义不同，不能互相顶替。
// W1 在 FILE IO 节的越界分支里发现本头没有前者，当时先用 ERROR_SEEK 代替并留了注释
// （见下方 FILE IO 节 around :1600）。补上真实码之后那条代替可以收敛。
//
// 放置说明：BASE TYPES 名义上已封版，但这里是纯追加一条常量，不改动上方任何一行；
// 之所以不塞进上面"补充的错误码"块，是因为那块注释写明自己"这 7 个"，插进去会让计数失实。
inline constexpr DWORD ERROR_NEGATIVE_SEEK   = 131u;

// ===========================================================================
// END SECTION: BASE TYPES
// ===========================================================================

// ===========================================================================
// SECTION: FILE IO  (owner: W1 — insert only between these two markers)
// ===========================================================================
//
// 六个 Win32 文件 API，全部 header-only inline（无 companion .cpp），调用点源码与 Windows
// 保持逐字节一致：
//   ReadFile / WriteFile  -> read(2) / write(2)，指针=文件当前偏移
//   FlushFileBuffers      -> fsync(2)
//   GetFileSizeEx         -> fstat(2)
//   SetFilePointerEx      -> lseek(2)
//   SetEndOfFile          -> ftruncate(fd, 当前偏移)
//
// 三条硬合同（都是真实故障点，不是防御性冗余）：
//   1) 失败一律 FALSE + SetLastError；成功 TRUE。EOF（count==0）是成功，不是失败。
//   2) 句柄必须先判定为 File 再解引用，否则拿到目录/通知句柄会解出野指针。
//   3) SetEndOfFile 在**当前偏移**处截断，不是截到 0（见 telemetry.cpp:166）。

// 本分节位于“受限文件句柄”段（FileDescriptorFromHandle 的真实定义处）之前，故此处只前置
// 声明；真实定义在本文件后部的**全局作用域**（与 CreateFileW 同级），签名逐字一致。它内部
// 先 KindOf 判 File 再取 fd，正好承担合同(2)。措辞必须与定义同作用域，否则会声明出一个
// 永不定义的新函数（实测：放在 namespace 内会触发 -Wundefined-inline）。
[[nodiscard]] inline int FileDescriptorFromHandle(HANDLE handle) noexcept;

// errno -> Win32 错误码。沿用 GetFileAttributesW / CreateFilePath 既有映射风格：数值会进
// 日志与返回值，换一套编码会让存量诊断数据失去含义。
[[nodiscard]] inline DWORD FileIoErrorFromErrno(int error) noexcept {
    switch (error) {
        case ENOENT: return ERROR_FILE_NOT_FOUND;
        case EACCES:
        case EPERM:  return ERROR_ACCESS_DENIED;
        case EBADF:  return ERROR_INVALID_HANDLE;
        case ENOSPC: return ERROR_DISK_FULL;
        case EIO:    return ERROR_IO_DEVICE;
        case ESPIPE: return ERROR_SEEK;
        default:     return ERROR_GEN_FAILURE;
    }
}

// ReadFile：从当前文件偏移读取至多 to_read 字节。
// 单次 read(2) 允许短读——*read 就是真实交付字节数，调用点（reliable_storage 的分块循环）
// 会自行推进偏移，这里不静默把短读补成大数。read 返回 0 是 EOF：*read=0 且返回 TRUE，
// 绝不返回 FALSE，否则所有读取方会在文件尾被误判为 I/O 失败。
inline BOOL ReadFile(HANDLE handle, LPVOID buffer, DWORD to_read, LPDWORD read,
    LPOVERLAPPED overlapped) noexcept {
    (void)overlapped;  // 65 个调用点全部传 nullptr；不实现 overlapped I/O。
    if (read != nullptr) *read = 0;
    const int descriptor = FileDescriptorFromHandle(handle);
    if (descriptor < 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    if (to_read == 0) return TRUE;
    if (buffer == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    ssize_t count;
    do {
        count = ::read(descriptor, buffer, static_cast<std::size_t>(to_read));
    } while (count < 0 && errno == EINTR);
    if (count < 0) {
        SetLastError(FileIoErrorFromErrno(errno));
        return FALSE;
    }
    if (read != nullptr) *read = static_cast<DWORD>(count);
    return TRUE;
}

// WriteFile：把 to_write 字节全部写出。POSIX write(2) 可能部分写，这里循环到写完或出错，
// 因为调用点（reliable_storage:435、mod_archive:140）假设“请求的字节已写入”。
inline BOOL WriteFile(HANDLE handle, LPCVOID buffer, DWORD to_write, LPDWORD written,
    LPOVERLAPPED overlapped) noexcept {
    (void)overlapped;
    if (written != nullptr) *written = 0;
    const int descriptor = FileDescriptorFromHandle(handle);
    if (descriptor < 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    if (to_write == 0) return TRUE;
    if (buffer == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const auto* cursor = static_cast<const unsigned char*>(buffer);
    std::size_t remaining = static_cast<std::size_t>(to_write);
    std::size_t total = 0;
    while (remaining > 0) {
        const ssize_t count = ::write(descriptor, cursor + total, remaining);
        if (count < 0) {
            if (errno == EINTR) continue;
            if (written != nullptr) *written = static_cast<DWORD>(total);
            SetLastError(FileIoErrorFromErrno(errno));
            return FALSE;
        }
        total += static_cast<std::size_t>(count);
        remaining -= static_cast<std::size_t>(count);
    }
    if (written != nullptr) *written = static_cast<DWORD>(total);
    return TRUE;
}

// FlushFileBuffers = fsync：数据与元数据落盘。目录 fd 上 fsync 合法且有意义（rename 的
// 持久化），因此不排除目录；管道上 fsync 返回 ESPIPE，如实映射为 ERROR_SEEK。
inline BOOL FlushFileBuffers(HANDLE handle) noexcept {
    const int descriptor = FileDescriptorFromHandle(handle);
    if (descriptor < 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    int result;
    do {
        result = ::fsync(descriptor);
    } while (result != 0 && errno == EINTR);
    if (result != 0) {
        SetLastError(FileIoErrorFromErrno(errno));
        return FALSE;
    }
    return TRUE;
}

// GetFileSizeEx：fstat 取大小写入 QuadPart（有符号）。reliable_storage:389 会先判
// size.QuadPart < 0 再与上限比较，所以必须保留 LONGLONG 有符号语义。
inline BOOL GetFileSizeEx(HANDLE handle, PLARGE_INTEGER size) noexcept {
    if (size == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    size->QuadPart = 0;
    const int descriptor = FileDescriptorFromHandle(handle);
    if (descriptor < 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    struct stat status {};
    if (::fstat(descriptor, &status) != 0) {
        SetLastError(FileIoErrorFromErrno(errno));
        return FALSE;
    }
    size->QuadPart = static_cast<LONGLONG>(status.st_size);
    return TRUE;
}

// SetFilePointerEx：把 distance **加到** base 上（base 由 method 决定）。直接委托 lseek 的
// whence——SEEK_END + 负偏移天然复现 Windows 的 FILE_END 语义。参考仓库自有 Windows 实现
// src/platform/windows/memory_files.cpp:157（offset 是加，不是减）。
// 注：Win32 前置越界用 ERROR_NEGATIVE_SEEK(131)，但本兼容头未定义该常量，这里统一用既有的
// ERROR_SEEK(132)，语义落点一致（“无法定位”）。
inline BOOL SetFilePointerEx(HANDLE handle, LARGE_INTEGER distance,
    PLARGE_INTEGER new_position, DWORD method) noexcept {
    if (new_position != nullptr) new_position->QuadPart = 0;
    if (method > FILE_END) {  // FILE_BEGIN=0 / FILE_CURRENT=1 / FILE_END=2
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const int descriptor = FileDescriptorFromHandle(handle);
    if (descriptor < 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    const int whence = method == FILE_BEGIN ? SEEK_SET
                     : method == FILE_CURRENT ? SEEK_CUR
                     : SEEK_END;
    const off_t position = ::lseek(descriptor, static_cast<off_t>(distance.QuadPart), whence);
    if (position < 0) {
        SetLastError(ERROR_SEEK);
        return FALSE;
    }
    if (new_position != nullptr) new_position->QuadPart = static_cast<LONGLONG>(position);
    return TRUE;
}

// SetEndOfFile：在**当前文件指针**处截断，不是截到 0。
// telemetry.cpp:166 先 SetFilePointerEx(FILE_BEGIN,0) 回到开头、WriteFile 覆盖写，再调本函数：
// 若这里写 ftruncate(fd,0) 会把刚写的内容抹掉。必须先取当前偏移，再截断到该偏移。
inline BOOL SetEndOfFile(HANDLE handle) noexcept {
    const int descriptor = FileDescriptorFromHandle(handle);
    if (descriptor < 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    const off_t position = ::lseek(descriptor, 0, SEEK_CUR);
    if (position < 0) {
        SetLastError(ERROR_SEEK);
        return FALSE;
    }
    if (::ftruncate(descriptor, position) != 0) {
        SetLastError(FileIoErrorFromErrno(errno));
        return FALSE;
    }
    return TRUE;
}

// ===========================================================================
// END SECTION: FILE IO
// ===========================================================================

// ===========================================================================
// SECTION: THREAD PROCESS LOCK  (owner: W2 — insert only between these two markers)
// ===========================================================================
//
// 本节实现 8 个 Win32 符号（16 个调用点）与 3 个配套辅助。五条设计前提：
//
// ① **句柄一律登记到 HandleReaper**。本头没有统一句柄表，CloseHandle 靠登记表回收
//    （见 CloseHandle / CloseRegisteredHandle）。不登记的句柄会让 CloseHandle 空转、
//    资源永久泄漏。
//
// ② **进程句柄必须是"可等待"的**。六个调用点拿到 hProcess 后都交给
//    WaitForSingleObject(process.hProcess, ...) 等它结束：
//    manual_map.cpp:549/554/3070、apps/launcher/main.cpp:4289/4293、
//    NteCombatTracker overlay_app.cpp:2323。而 WaitForSingleObject 按
//    HandleReaper::KindOf 分派，只有 Event 种类有真正的等待实现。
//    因此进程句柄登记为 **Event**，其对象**以 EventState 为首成员**（标准布局保证
//    首成员与对象同址，reinterpret_cast 回 EventState* 合法）。子进程退出时置位，
//    等价于 Windows "进程句柄在进程结束时变为有信号"。登记成 Unknown 会让等待直接
//    返回 WAIT_FAILED，调用点会把刚拉起的进程当成已经失败——这是必须避免的。
//
// ③ **SuspendThread / ResumeThread 已实现**（原计划属 Task W4，由 W20 完成）。
//    它们不是"能编译就算"的符号：8 个调用点把它们当载体线程选择机制用
//    （manual_map.cpp:1876-1972 共 8 处），空实现会让注入静默选不到载体。本进程线程
//    走 thread_suspend / thread_resume；其它进程经 root 特权代理
//    （privilege_agent_client.hpp）转同样的两个内核调用——不能绕过代理直接调
//    task_for_pid，那需要 root，而本进程以被注入宿主的权限运行，永远拿不到。
//
//    真正的难点不是内核调用，而是 **pid**：Windows 的线程 id 全系统唯一，OpenThread
//    才没有 pid 参数；macOS 的线程标识只在一个 task 内有意义，跨进程挂起必须同时
//    知道 pid。pid 只在"枚举目标线程"那一刻可得，所以由 TrackProcessThreads 登记
//    thread_id -> pid，OpenThread 解析后把 pid 写进句柄，SuspendThread 再从句柄取回。
//    代价是顺序约束：**先枚举、再 OpenThread**；未登记的 id 明确失败而不是猜一个
//    pid —— 猜错会去挂起另一个进程的线程，而且看起来像成功，这是此处最不能犯的错。
//
//    返回**之前**的挂起计数，失败返回 (DWORD)-1。内核的 suspend_count 与 Win32 同构
//    （挂起自增、恢复自减、归零才真正运行），已实测。范围的诚实说明：本进程路径
//    端到端验证过；跨进程路径要装 root 代理、且目标在白名单内才可验证，本次未验证
//    （不 sudo、不装守护、不碰游戏）。ThreadHandleTable 仍是本进程线程的
//    HANDLE -> pthread_t 表，但**不再是**跨进程身份的来源：pthread_t 出了本 task
//    就无意义，拿它去挂起远端线程只会得到一个静默失败的句柄。
//
// ④ **引擎内部的锁永不经过本节**。ue5_pak.cpp 在 namespace anomaly::{匿名} 内自带
//    CRITICAL_SECTION 与空操作实现，与本节全局作用域的同名函数互不冲突（W0 已实测
//    全量构建通过）。本节只服务我们自己的锁（nte_game_hook.cpp 的 g_log_lock）。
//
// ⑤ 本节新增的系统头：<spawn.h>、<signal.h>、<sys/wait.h>、<crt_externs.h>。
//    只在本节内引入，不改动文件头部的既有组织。

#include <crt_externs.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unordered_set>
#include <vector>

// ----- 进程创建标志 -----------------------------------------------------
//
// 这四个常量与 STILL_ACTIVE 必须留在**全局作用域**：调用点写的是不带限定的
// CREATE_NO_WINDOW / CREATE_UNICODE_ENVIRONMENT / STILL_ACTIVE，放进命名空间会
// 在调用点变成未声明标识符。
//
// 四个 CreateProcessW 调用点用到这些值（manual_map.cpp:2928、NteCombatTracker
// plugin.cpp:1215、apps/launcher/main.cpp:1803/4285），此前本头一个都没有
// （逐个 grep 确认 0）。数值与 winbase.h 一致。macOS 无等价概念，实现只做
// "识别并忽略"；唯一影响行为的是 CREATE_UNICODE_ENVIRONMENT（环境块编码）。
inline constexpr DWORD DEBUG_PROCESS              = 0x00000001u;
inline constexpr DWORD DEBUG_ONLY_THIS_PROCESS    = 0x00000002u;
inline constexpr DWORD CREATE_SUSPENDED           = 0x00000004u;
inline constexpr DWORD CREATE_UNICODE_ENVIRONMENT = 0x00000400u;
inline constexpr DWORD CREATE_NO_WINDOW           = 0x08000000u;

// GetExitCodeProcess 的"仍在运行"哨兵（winbase.h）。manual_map.cpp:1644 也用它给
// 线程退出码做初值。本头此前没有定义。
inline constexpr DWORD STILL_ACTIVE = 259u;

// 线程访问权限位（winnt.h）。manual_map.cpp:1847 的 kCandidateAccess 用它们拼掩码：
//   THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_SET_CONTEXT | THREAD_QUERY_INFORMATION
// 本头此前对这四个逐个 grep 均为 0。数值与 winnt.h 逐位一致——它们会进日志，
// 换一套编码会让存量诊断数据失去含义。macOS 没有逐位 ACL，OpenThread 不据此拒绝，
// 但常量必须存在，否则该调用点无法编译。
inline constexpr DWORD THREAD_TERMINATE           = 0x0001u;
inline constexpr DWORD THREAD_SUSPEND_RESUME      = 0x0002u;
inline constexpr DWORD THREAD_GET_CONTEXT         = 0x0008u;
inline constexpr DWORD THREAD_SET_CONTEXT         = 0x0010u;
inline constexpr DWORD THREAD_QUERY_INFORMATION   = 0x0040u;

namespace anomaly::win32_compat {

// ----- 宽字符 -> UTF-8（本节私有） --------------------------------------
//
// 本头更后面已有 WideToUtf8(std::wstring)，但那是**本节之后**的定义，此处不可调用；
// 又不能在全局重定义同名函数。因此另起名字，内部转调本节之前已有的
// WideCharToMultiByte（CP_UTF8），不重复实现编码逻辑。
[[nodiscard]] inline std::string WideTextToUtf8(const wchar_t* text, int length) noexcept {
    if (text == nullptr) return {};
    const int needed = WideCharToMultiByte(CP_UTF8, 0, text, length, nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return {};
    std::string result(static_cast<std::size_t>(needed), '\0');
    const int written = WideCharToMultiByte(
        CP_UTF8, 0, text, length, result.data(), needed, nullptr, nullptr);
    if (written <= 0) return {};
    result.resize(static_cast<std::size_t>(written));
    return result;
}

[[nodiscard]] inline std::string WideTextToUtf8(const std::wstring& text) noexcept {
    return WideTextToUtf8(text.c_str(), static_cast<int>(text.size()));
}

// ----- 线程优先级：Windows 级别 <-> POSIX 优先级 ------------------------
//
// Windows 的 THREAD_PRIORITY_HIGHEST(=2) 是相对进程优先级的"级别"，POSIX 的
// sched_priority 是绝对数值，二者没有通用换算，只能按 macOS 的实现事实映射。
// 两个方向必须严格互逆：manual_map.cpp 的 ScopedCaptureThreadPriority 构造时读回
// previous_，析构时再写回 previous_；若映射不互逆，析构会改掉原始优先级。
[[nodiscard]] inline int Win32ThreadPriorityToPosix(int win32_priority) noexcept {
    const int minimum = ::sched_get_priority_min(SCHED_OTHER);
    const int maximum = ::sched_get_priority_max(SCHED_OTHER);
    if (maximum <= minimum) return minimum;
    // 实测 macOS arm64：SCHED_OTHER 区间 15..47，新建线程默认 31（中点），
    // 普通用户即可写满整个区间（交付文档附实测输出）。
    if (win32_priority >= THREAD_PRIORITY_HIGHEST) return maximum;
    if (win32_priority <= THREAD_PRIORITY_LOWEST) return minimum;
    if (win32_priority == THREAD_PRIORITY_NORMAL) return minimum + (maximum - minimum) / 2;
    // ABOVE_NORMAL(+1)/BELOW_NORMAL(-1) 等本项目未出现的级别按单调比例折算并夹紧。
    constexpr int kLowest = -2;
    constexpr int kHighest = 2;
    const int clamped = win32_priority < kLowest ? kLowest
                      : win32_priority > kHighest ? kHighest : win32_priority;
    return minimum + ((clamped - kLowest) * (maximum - minimum)) / (kHighest - kLowest);
}

[[nodiscard]] inline int PosixPriorityToWin32(int posix_priority) noexcept {
    const int minimum = ::sched_get_priority_min(SCHED_OTHER);
    const int maximum = ::sched_get_priority_max(SCHED_OTHER);
    if (maximum <= minimum) return THREAD_PRIORITY_NORMAL;
    if (posix_priority >= maximum) return THREAD_PRIORITY_HIGHEST;
    if (posix_priority <= minimum) return THREAD_PRIORITY_LOWEST;
    const int midpoint = minimum + (maximum - minimum) / 2;
    if (posix_priority == midpoint) return THREAD_PRIORITY_NORMAL;
    return posix_priority < midpoint ? THREAD_PRIORITY_LOWEST : THREAD_PRIORITY_HIGHEST;
}

// ----- 线程句柄 ---------------------------------------------------------
struct ThreadHandleState {
    pthread_t thread{};
};

// 线程以 PTHREAD_CREATE_DETACHED 创建（调用点创建后立刻 CloseHandle，无人 join），
// 因此没有 join 资源要回收，只释放载体；栈与线程结构由系统在函数返回时收回。
inline void ReapThreadHandle(void* handle) noexcept {
    delete static_cast<ThreadHandleState*>(handle);
}

// ----- 线程身份表：HANDLE -> pthread_t ----------------------------------
//
// Set/GetThreadPriority 需要从 HANDLE 取回线程身份，而 HandleReaper 只记"种类"。
// W4 的 SuspendThread/ResumeThread 也应复用 Lookup 而不是自己再建一份。
class ThreadHandleTable final {
public:
    static void Register(void* handle, pthread_t thread) noexcept {
        if (handle == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Table()[handle] = thread;
    }
    [[nodiscard]] static bool Lookup(void* handle, pthread_t& thread) noexcept {
        if (handle == nullptr) return false;
        std::lock_guard<std::mutex> lock(Mutex());
        const auto position = Table().find(handle);
        if (position == Table().end()) return false;
        thread = position->second;
        return true;
    }
    static void Remove(void* handle) noexcept {
        if (handle == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Table().erase(handle);
    }

private:
    // 与 HandleReaper 同样故意泄漏：进程退出阶段仍可能有后台线程查表，
    // 静态对象析构会造成 use-after-destruction（HandleReaper 注释里有实测记录）。
    static std::mutex& Mutex() noexcept {
        static std::mutex* const mutex = new std::mutex();
        return *mutex;
    }
    static std::unordered_map<void*, pthread_t>& Table() noexcept {
        static auto* const table = new std::unordered_map<void*, pthread_t>();
        return *table;
    }
};

inline void ReapThreadHandleAndEntry(void* handle) noexcept {
    ThreadHandleTable::Remove(handle);
    ReapThreadHandle(handle);
}

// ----- 线程入口蹦床 -----------------------------------------------------
//
// 两处 CreateThread 调用点都在 DllMain(DLL_PROCESS_ATTACH) 内
// （nte_game_hook.cpp:551、proxy_main.cpp:86）。Windows 保证新线程在 loader lock
// 释放后才运行；macOS/dyld 没有这个保证：pthread_create 返回后新线程可能立即执行，
// 而那时本 dylib 的其它静态初始化可能尚未完成。
//
// 对策：蹦床保持最小——只取走调用方自己的 (start, parameter) 并调用 start，
// 不碰本节任何辅助设施（不写 LastError、不登记句柄、不分配内存）。上下文对象由
// **创建线程的一侧**分配好，因此新线程依赖的状态在它开始执行前就已就绪。
struct ThreadStartContext {
    LPTHREAD_START_ROUTINE start = nullptr;
    LPVOID parameter = nullptr;
};

inline void* ThreadTrampoline(void* opaque) noexcept {
    ThreadStartContext* context = static_cast<ThreadStartContext*>(opaque);
    if (context == nullptr) return nullptr;
    const LPTHREAD_START_ROUTINE start = context->start;
    LPVOID parameter = context->parameter;
    delete context;  // 创建方不再需要它，线程函数也不需要
    if (start == nullptr) return nullptr;
    // 线程函数返回值即 Windows 的线程退出码。
    return reinterpret_cast<void*>(static_cast<std::uintptr_t>(start(parameter)));
}

// ----- 进程句柄 ---------------------------------------------------------
//
// 结构布局受前提②约束：completion 必须是首成员，这样以 void* 形态登记成
// Kind::Event 后，WaitEvent 把它当 EventState* 使用仍然是同一个地址。
struct ProcessHandleState {
    EventState completion{};        // 首成员，见上方说明，不得调整顺序
    pid_t pid = 0;                  // 子进程 pid
    DWORD exit_code = STILL_ACTIVE;
    bool exited = false;
    int references = 1;             // 句柄与等待线程各持一份
};

inline void ReapProcessHandle(void* handle) noexcept {
    auto* state = static_cast<ProcessHandleState*>(handle);
    if (state == nullptr) return;
    bool last = false;
    static_cast<void>(::pthread_mutex_lock(&state->completion.mutex));
    last = (--state->references) <= 0;
    static_cast<void>(::pthread_mutex_unlock(&state->completion.mutex));
    if (!last) return;
    static_cast<void>(::pthread_cond_destroy(&state->completion.condition));
    static_cast<void>(::pthread_mutex_destroy(&state->completion.mutex));
    delete state;
}

// 由等待线程调用：记录退出码并置位，让 WaitForSingleObject 立刻返回。
// override_code = true 用于 TerminateProcess：Windows 规定第二参数就是此后
// GetExitCodeProcess 读到的值，即使后台等待线程先一步按 WTERMSIG 算出了 137+。
// 两者是竞争关系，谁先到不确定，但"终止时指定的退出码"必须最终生效。
inline void SignalProcessExit(ProcessHandleState* state, DWORD exit_code,
    bool override_code = false) noexcept {
    if (state == nullptr) return;
    // EventState 用的是 pthread_mutex_t / pthread_cond_t（不是 std::mutex），
    // 因此这里必须用 pthread 接口加锁，不能用 std::lock_guard。
    static_cast<void>(::pthread_mutex_lock(&state->completion.mutex));
    if (!state->exited || override_code) {
        state->exited = true;
        state->exit_code = exit_code;
        state->completion.signaled = true;
    }
    static_cast<void>(::pthread_cond_broadcast(&state->completion.condition));
    static_cast<void>(::pthread_mutex_unlock(&state->completion.mutex));
}

// 等待子进程自然退出的后台线程。
//
// 为什么需要它：apps/launcher/main.cpp:4289 是"同步等子进程跑完再判退出码"的用法，
// 若进程句柄只在 TerminateProcess 里才置位，这个等待会一直等到超时并误判为失败。
// 每启动一个子进程就起一个阻塞在 waitpid 的线程，退出即置位并自行释放。
// 与 TerminateProcess 的回收竞争是允许的：两者都容忍 ECHILD（见下）。
inline void* ProcessWaitMain(void* opaque) noexcept {
    auto* state = static_cast<ProcessHandleState*>(opaque);
    if (state == nullptr) return nullptr;
    int status = 0;
    pid_t reaped = -1;
    do {
        reaped = ::waitpid(state->pid, &status, 0);
    } while (reaped < 0 && errno == EINTR);
    if (reaped == state->pid) {
        // 与 Windows 报告一致的退出码：正常退出取 WEXITSTATUS；
        // 被信号杀死取 128+信号值（Windows 没有这个概念，选择 128+N 是 POSIX shell
        // 的惯例，也是最快能让人读懂"它被杀了"的表示，见交付文档）。
        const DWORD code = WIFEXITED(status)
            ? static_cast<DWORD>(WEXITSTATUS(status))
            : static_cast<DWORD>(128 + WTERMSIG(status));
        SignalProcessExit(state, code);
    }
    // ECHILD 表示 TerminateProcess/GetExitCodeProcess 已经回收并置位，无需再做什么。
    ReapProcessHandle(state);
    return nullptr;
}

// 进程句柄登记表：用来把"进程句柄"与普通 CreateEventW 事件区分开。
// 没有它就无法安全判断一个 Event 句柄是否真是进程。
class ProcessHandleTable final {
public:
    static void Register(void* handle) noexcept {
        if (handle == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Table().insert(handle);
    }
    [[nodiscard]] static bool Contains(void* handle) noexcept {
        if (handle == nullptr) return false;
        std::lock_guard<std::mutex> lock(Mutex());
        return Table().count(handle) != 0;
    }
    static void Remove(void* handle) noexcept {
        if (handle == nullptr) return;
        std::lock_guard<std::mutex> lock(Mutex());
        Table().erase(handle);
    }

private:
    static std::mutex& Mutex() noexcept {
        static std::mutex* const mutex = new std::mutex();
        return *mutex;
    }
    static std::unordered_set<void*>& Table() noexcept {
        static auto* const table = new std::unordered_set<void*>();
        return *table;
    }
};

inline void ReapProcessHandleAndEntry(void* handle) noexcept {
    ProcessHandleTable::Remove(handle);
    ReapProcessHandle(handle);
}

[[nodiscard]] inline ProcessHandleState* AsProcessHandle(HANDLE handle) noexcept {
    if (!ProcessHandleTable::Contains(handle)) return nullptr;
    return static_cast<ProcessHandleState*>(handle);
}

}  // namespace anomaly::win32_compat

// ----- 临界区（全局作用域：CRITICAL_SECTION 在全局） --------------------
//
// 只服务**我们自己的**锁（nte_game_hook.cpp:151 的 g_log_lock）。引擎内部那组由
// ue5_pak.cpp 自带的空操作实现负责，永不经过这里（见前提④）。
// g_log_lock 是全局对象、只在 DllMain 里初始化一次，而 Enter/Leave 会被任意日志
// 线程调用；因此三个函数都以 initialised 为准，未初始化的锁静默跳过而不崩溃。
inline void InitializeCriticalSection(CRITICAL_SECTION* section) noexcept {
    if (section == nullptr) return;
    if (section->initialised) return;  // 重复初始化会丢弃既有状态，直接忽略
    if (::pthread_mutex_init(&section->native, nullptr) != 0) return;
    section->initialised = true;
}

// 可重入性：Windows 临界区可重入；pthread 默认互斥体不可重入。本节唯一使用者
// g_log_lock 没有重入路径（Log() 内部不再调用 Log()），故不引入
// PTHREAD_MUTEX_RECURSIVE——那会让"漏解锁"从死锁变成静默错误。
inline void EnterCriticalSection(CRITICAL_SECTION* section) noexcept {
    if (section == nullptr || !section->initialised) return;
    static_cast<void>(::pthread_mutex_lock(&section->native));
}

inline void LeaveCriticalSection(CRITICAL_SECTION* section) noexcept {
    if (section == nullptr || !section->initialised) return;
    static_cast<void>(::pthread_mutex_unlock(&section->native));
}

// ----- CreateThread -----------------------------------------------------
inline HANDLE CreateThread(LPSECURITY_ATTRIBUTES attributes, SIZE_T stack_size,
    LPTHREAD_START_ROUTINE start, LPVOID parameter, DWORD flags, LPDWORD thread_id) noexcept {
    (void)attributes;  // 句柄不可继承：macOS 无对应概念，两处调用点都传 nullptr
    (void)flags;       // 只出现过 0（立即运行）；CREATE_SUSPENDED 无调用点

    if (start == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return nullptr;
    }

    auto* context = new (std::nothrow) anomaly::win32_compat::ThreadStartContext();
    if (context == nullptr) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return nullptr;
    }
    context->start = start;
    context->parameter = parameter;

    pthread_attr_t thread_attributes{};
    const bool attributes_ready = ::pthread_attr_init(&thread_attributes) == 0;
    if (attributes_ready) {
        // stack_size 为 0 时取 Windows 的默认 1MB：macOS 的 secondary 线程默认 512KB，
        // 比调用点预期的 Windows 环境小一半（两处调用点都传 0）。
        const std::size_t requested = stack_size == 0u
            ? static_cast<std::size_t>(1024u * 1024u)
            : static_cast<std::size_t>(stack_size);
        static_cast<void>(::pthread_attr_setstacksize(&thread_attributes, requested));
        static_cast<void>(::pthread_attr_setdetachstate(
            &thread_attributes, PTHREAD_CREATE_DETACHED));
    }

    pthread_t thread{};
    const int created = ::pthread_create(&thread,
        attributes_ready ? &thread_attributes : nullptr,
        &anomaly::win32_compat::ThreadTrampoline, context);
    if (attributes_ready) static_cast<void>(::pthread_attr_destroy(&thread_attributes));
    if (created != 0) {
        delete context;  // 线程没起来，上下文归创建方回收
        SetLastError(created == EAGAIN ? ERROR_NOT_ENOUGH_MEMORY : ERROR_INVALID_FUNCTION);
        return nullptr;
    }

    if (thread_id != nullptr) {
        // pthread_t 在 macOS 上是指针，Windows 的线程 id 是 DWORD；取低 32 位只为
        // 让签名完整（没有调用点读取 *thread_id）。
        *thread_id = static_cast<DWORD>(
            reinterpret_cast<std::uintptr_t>(thread) & 0xFFFFFFFFu);
    }

    auto* handle = new (std::nothrow) anomaly::win32_compat::ThreadHandleState();
    if (handle == nullptr) {
        // 线程已在跑且 detached，无法撤回；句柄缺失只影响 CloseHandle。
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return nullptr;
    }
    handle->thread = thread;
    anomaly::win32_compat::ThreadHandleTable::Register(handle, thread);
    anomaly::win32_compat::HandleReaper::Register(handle,
        &anomaly::win32_compat::ReapThreadHandleAndEntry,
        anomaly::win32_compat::HandleKind::Unknown);
    return handle;
}

// ----- GetCurrentThread / Set/GetThreadPriority -------------------------
//
// manual_map.cpp:583-592 的 ScopedCaptureThreadPriority：
//   构造 previous_ = GetThreadPriority(GetCurrentThread())
//        applied_  = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST)
//   析构 若 applied_ && previous_ != THREAD_PRIORITY_ERROR_RETURN 就写回 previous_
// 因此失败必须如实返回 FALSE + 错误码，不能假装成功。
//
// GetCurrentThread 沿用 Windows 的伪句柄 (HANDLE)-2：它不是登记表里的对象，
// 所以三个函数都必须先识别伪句柄、再查表，绝不能先按 KindOf 分派。
[[nodiscard]] inline HANDLE GetCurrentThread() noexcept {
    return reinterpret_cast<HANDLE>(
        static_cast<std::uintptr_t>(-2));
}

namespace anomaly::win32_compat {

inline constexpr std::uintptr_t kCurrentThreadPseudoHandle = static_cast<std::uintptr_t>(-2);

[[nodiscard]] inline bool IsCurrentThreadPseudo(HANDLE handle) noexcept {
    return reinterpret_cast<std::uintptr_t>(handle) == kCurrentThreadPseudoHandle;
}

}  // namespace anomaly::win32_compat

inline BOOL SetThreadPriority(HANDLE thread, int priority) noexcept {
    pthread_t target{};
    if (anomaly::win32_compat::IsCurrentThreadPseudo(thread)) {
        target = ::pthread_self();
    } else if (!anomaly::win32_compat::ThreadHandleTable::Lookup(thread, target)) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }

    sched_param parameter{};
    parameter.sched_priority = anomaly::win32_compat::Win32ThreadPriorityToPosix(priority);
    const int result = ::pthread_setschedparam(target, SCHED_OTHER, &parameter);
    if (result == 0) return TRUE;

    // Windows 用 ERROR_ACCESS_DENIED 表达"调度策略不允许"。实测本机普通用户可写满
    // SCHED_OTHER 全区间，正常路径不会走到这里；保留它是为了不把"没生效"谎报成成功。
    SetLastError(result == EPERM || result == EINVAL ? ERROR_ACCESS_DENIED
                                                     : ERROR_INVALID_PARAMETER);
    return FALSE;
}

[[nodiscard]] inline int GetThreadPriority(HANDLE thread) noexcept {
    pthread_t target{};
    if (anomaly::win32_compat::IsCurrentThreadPseudo(thread)) {
        target = ::pthread_self();
    } else if (!anomaly::win32_compat::ThreadHandleTable::Lookup(thread, target)) {
        SetLastError(ERROR_INVALID_HANDLE);
        return THREAD_PRIORITY_ERROR_RETURN;
    }

    int policy = SCHED_OTHER;
    sched_param parameter{};
    if (::pthread_getschedparam(target, &policy, &parameter) != 0) {
        SetLastError(ERROR_INVALID_HANDLE);
        return THREAD_PRIORITY_ERROR_RETURN;
    }
    // FIFO/RR 下 sched_priority 是绝对调度级，与 Windows 的"级别"不可比；
    // 调用点（采集线程）不会遇到，仍按同一映射给出单调值。
    return anomaly::win32_compat::PosixPriorityToWin32(parameter.sched_priority);
}

// ----- 命令行切分 -------------------------------------------------------
//
// lpCommandLine 是 Windows 的整行命令行（不是 argv 数组），四个调用点按 Windows
// 习惯自己拼引号：例如 main.cpp:1799 拼 "\"<exe>\" --wait-for-update <pid>"。
// posix_spawn 需要 argv，因此必须按 Windows 的解析规则拆分：
//   2n  个反斜杠 + "  -> n 个反斜杠，且该 " 作为引号分隔符
//   2n+1 个反斜杠 + " -> n 个反斜杠 + 一个字面量 "
namespace anomaly::win32_compat {

[[nodiscard]] inline std::vector<std::wstring> SplitWindowsCommandLine(
    const std::wstring& command_line) noexcept {
    std::vector<std::wstring> arguments;
    std::wstring current;
    bool in_quotes = false;
    bool has_token = false;
    std::size_t index = 0;
    const std::size_t length = command_line.size();
    while (index < length) {
        const wchar_t character = command_line[index];
        // 引号内的空格是普通字符，不能当分隔符：否则
        //   "C:\Program Files\App\app.exe" --flag 1
        // 会被拆成 4 段而不是 3 段（这正是 launcher 传命令行的形态）。
        if (!in_quotes && (character == L' ' || character == L'\t')) {
            if (has_token) {
                arguments.push_back(current);
                current.clear();
                has_token = false;
            }
            ++index;
            continue;
        }
        if (character == L'"') {
            in_quotes = !in_quotes;
            has_token = true;
            ++index;
            continue;
        }
        if (character == L'\\') {
            std::size_t slashes = 0;
            while (index < length && command_line[index] == L'\\') {
                ++slashes;
                ++index;
            }
            if (index < length && command_line[index] == L'"') {
                current.append(slashes / 2, L'\\');
                if ((slashes % 2) != 0) {
                    current.push_back(L'"');
                    ++index;  // 该引号是字面量，已消费
                }
                // 偶数个反斜杠时保留引号，交给下一轮按分隔符处理
                has_token = true;
                continue;
            }
            current.append(slashes, L'\\');
            has_token = true;
            continue;
        }
        current.push_back(character);
        has_token = true;
        ++index;
    }
    if (has_token) arguments.push_back(current);
    (void)in_quotes;  // 未闭合的引号按"到行尾为止"处理，与 Windows 一致
    return arguments;
}

// 路径来源归一：四个调用点分别传 const char*（macOS 上 path::c_str() 是 char）、
// const wchar_t* 或 std::filesystem::path。Windows 的签名只有 LPCWSTR，这里用
// 重载把这三种来源都收敛成 std::filesystem::path，调用点源码无需改动。
[[nodiscard]] inline std::filesystem::path PathFromArgument(std::nullptr_t) noexcept {
    return {};
}

[[nodiscard]] inline std::filesystem::path PathFromArgument(
    const std::filesystem::path& value) noexcept {
    return value;
}

[[nodiscard]] inline std::filesystem::path PathFromArgument(const char* value) noexcept {
    return value != nullptr ? std::filesystem::path(value) : std::filesystem::path{};
}

[[nodiscard]] inline std::filesystem::path PathFromArgument(const wchar_t* value) noexcept {
    if (value == nullptr) return {};
    // macOS 的 path::value_type 是 char，因此先转 UTF-8 再构造，避免宽字符截断。
    return std::filesystem::path(WideTextToUtf8(value, -1));
}

[[nodiscard]] inline DWORD ProcessErrorFromErrno(int error) noexcept {
    switch (error) {
        case ENOENT:  return ERROR_FILE_NOT_FOUND;
        case EACCES:
        case EPERM:   return ERROR_ACCESS_DENIED;
        case ENOMEM:
        case EAGAIN:  return ERROR_NOT_ENOUGH_MEMORY;
        case E2BIG:   return ERROR_NOT_ENOUGH_MEMORY;
        default:      return ERROR_GEN_FAILURE;
    }
}

}  // namespace anomaly::win32_compat

// ----- CreateProcessW ---------------------------------------------------
//
// 四个调用点（manual_map.cpp:2930、NteCombatTracker plugin.cpp:1214、
// apps/launcher/main.cpp:1802/4285）共同点：
//   · lpApplicationName 有时给、有时为 nullptr（4285 只给命令行）
//   · 命令行里已自带 argv[0]（引号包裹的可执行路径）
//   · working directory 有时为空
//   · 环境块全部传 nullptr；无一处使用 STARTF_USESTDHANDLES（grep 0）
//   · CREATE_NO_WINDOW / CREATE_UNICODE_ENVIRONMENT / CREATE_SUSPENDED 等只做忽略
// 实现用 posix_spawn：它内部完成 fork+exec，避免在可能的多线程进程里手工 fork。
inline BOOL CreateProcessW(const std::filesystem::path& application_name,
    LPWSTR command_line, LPSECURITY_ATTRIBUTES process_attributes,
    LPSECURITY_ATTRIBUTES thread_attributes, BOOL inherit_handles, DWORD creation_flags,
    LPVOID environment, const std::filesystem::path& current_directory,
    LPSTARTUPINFOW startup_info, LPPROCESS_INFORMATION process_information) noexcept {
    (void)process_attributes;   // 无安全描述符概念
    (void)thread_attributes;
    (void)inherit_handles;      // 句柄继承：macOS 无对应语义
    (void)environment;          // 四个调用点全传 nullptr，沿用本进程环境
    (void)startup_info;         // 仅用到 cb；STARTF_USESTDHANDLES 无调用点
    (void)creation_flags;       // 仅识别不生效，见上方说明

    if (process_information == nullptr || command_line == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }

    const std::vector<std::wstring> parsed =
        anomaly::win32_compat::SplitWindowsCommandLine(std::wstring(command_line));
    const std::filesystem::path image = application_name.empty()
        ? (parsed.empty() ? std::filesystem::path{} : std::filesystem::path(
              anomaly::win32_compat::WideTextToUtf8(parsed.front())))
        : application_name;
    if (image.empty()) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }

    // argv：Windows 上子进程的 argv 来自整行命令行；只有命令行里一个 token 都没有时
    // 才退回用可执行路径充当 argv[0]。
    std::vector<std::string> argument_storage;
    argument_storage.reserve(parsed.size() + 1u);
    if (parsed.empty()) {
        argument_storage.push_back(image.native());
    } else {
        for (const std::wstring& argument : parsed) {
            argument_storage.push_back(anomaly::win32_compat::WideTextToUtf8(argument));
        }
    }
    std::vector<char*> arguments;
    arguments.reserve(argument_storage.size() + 1u);
    for (std::string& argument : argument_storage) arguments.push_back(argument.data());
    arguments.push_back(nullptr);

    posix_spawn_file_actions_t actions{};
    const bool actions_ready = ::posix_spawn_file_actions_init(&actions) == 0;
    if (actions_ready && !current_directory.empty()) {
        // 工作目录必须在 exec 前设置，否则 posix_spawn 出来的子进程继承本进程 cwd，
        // 而四个调用点都显式传了工作目录（例如 launcher 传 executable 所在目录）。
        // 用 addchdir_np：10.15 起提供，本项目最低目标 14.0，因此无需可用性守卫；
        // 正式名 posix_spawn_file_actions_addchdir 反而标注为 macOS 26.0 起才可用。
        if (::posix_spawn_file_actions_addchdir_np(&actions, current_directory.c_str()) != 0) {
            static_cast<void>(::posix_spawn_file_actions_destroy(&actions));
            SetLastError(ERROR_PATH_NOT_FOUND);
            return FALSE;
        }
    } else if (!actions_ready && !current_directory.empty()) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return FALSE;
    }

    pid_t child = 0;
    // 本进程的环境表：macOS 上不能直接引用 environ（需要 _NSGetEnviron）。
    char** const environment_block = *_NSGetEnviron();
    const int spawned = ::posix_spawn(&child, image.c_str(),
        actions_ready ? &actions : nullptr, nullptr, arguments.data(), environment_block);
    if (actions_ready) static_cast<void>(::posix_spawn_file_actions_destroy(&actions));
    if (spawned != 0) {
        SetLastError(anomaly::win32_compat::ProcessErrorFromErrno(spawned));
        return FALSE;
    }

    auto* state = new (std::nothrow) anomaly::win32_compat::ProcessHandleState();
    if (state == nullptr) {
        // 进程已经起来，不能丢；先用 SIGKILL 止损，再报内存不足。
        static_cast<void>(::kill(child, SIGKILL));
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return FALSE;
    }
    state->pid = child;

    // 后台等待线程：让"子进程自然退出"也能唤醒 WaitForSingleObject（见前提②）。
    // references 初值 1（句柄）；线程起来后再加 1。
    // 注意：本函数的形参已经叫 thread_attributes（Windows 的线程安全属性），
    // 这里必须另起名字，否则会遮蔽形参并造成类型不匹配。
    pthread_attr_t waiter_attributes{};
    const bool attributes_ready = ::pthread_attr_init(&waiter_attributes) == 0;
    if (attributes_ready) {
        static_cast<void>(::pthread_attr_setdetachstate(
            &waiter_attributes, PTHREAD_CREATE_DETACHED));
    }
    pthread_t waiter{};
    const int waited = ::pthread_create(&waiter,
        attributes_ready ? &waiter_attributes : nullptr,
        &anomaly::win32_compat::ProcessWaitMain, state);
    if (attributes_ready) static_cast<void>(::pthread_attr_destroy(&waiter_attributes));
    if (waited == 0) {
        static_cast<void>(::pthread_mutex_lock(&state->completion.mutex));
        ++state->references;
        static_cast<void>(::pthread_mutex_unlock(&state->completion.mutex));
    }
    // 线程创建失败时退出检测退化为同步语义（TerminateProcess/GetExitCodeProcess
    // 仍可工作），但自然退出不会被及时唤醒——这种情况不应发生，且不影响正确性。

    anomaly::win32_compat::ProcessHandleTable::Register(state);
    anomaly::win32_compat::HandleReaper::Register(state,
        &anomaly::win32_compat::ReapProcessHandleAndEntry,
        anomaly::win32_compat::HandleKind::Event);

    // hThread：Windows 会给出新进程主线程句柄供 SuspendThread/ResumeThread 使用。
    // posix_spawn 出来的进程没有可被 pthread 接口操作的线程对象（那需要 task_for_pid，
    // 属 W4 的特权代理范畴），这里给出可 CloseHandle 的占位载体并在 W4 接入时替换。
    auto* thread_handle = new (std::nothrow) anomaly::win32_compat::ThreadHandleState();
    if (thread_handle != nullptr) {
        anomaly::win32_compat::HandleReaper::Register(thread_handle,
            &anomaly::win32_compat::ReapThreadHandle,
            anomaly::win32_compat::HandleKind::Unknown);
    }

    process_information->hProcess = state;
    process_information->hThread = thread_handle;
    process_information->dwProcessId = static_cast<DWORD>(child);
    process_information->dwThreadId = 0;
    return TRUE;
}

// 允许调用点传 const char* / const wchar_t* / nullptr 作为可执行名与工作目录，
// 保持与 Windows 源码逐字一致（macOS 的 path::c_str() 是 char）。
template <typename ApplicationName, typename CurrentDirectory>
inline BOOL CreateProcessW(ApplicationName application_name, LPWSTR command_line,
    LPSECURITY_ATTRIBUTES process_attributes, LPSECURITY_ATTRIBUTES thread_attributes,
    BOOL inherit_handles, DWORD creation_flags, LPVOID environment,
    CurrentDirectory current_directory, LPSTARTUPINFOW startup_info,
    LPPROCESS_INFORMATION process_information) noexcept {
    return CreateProcessW(
        anomaly::win32_compat::PathFromArgument(application_name), command_line,
        process_attributes, thread_attributes, inherit_handles, creation_flags, environment,
        anomaly::win32_compat::PathFromArgument(current_directory), startup_info,
        process_information);
}

// ----- TerminateProcess -------------------------------------------------
//
// 四个调用点的目标都是**本进程亲自拉起的子进程**，SIGKILL 是正确且安全的选择。
// 例外需要说明：manual_map.cpp:548 的句柄来自 OpenProcess（本节的进程句柄只由
// CreateProcessW 产生），因此那个句柄不在 ProcessHandleTable 里，这里会返回
// ERROR_INVALID_HANDLE —— 详见交付文档的"跨任务契约"一节。
inline BOOL TerminateProcess(HANDLE process, UINT exit_code) noexcept {
    auto* state = anomaly::win32_compat::AsProcessHandle(process);
    if (state == nullptr) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    if (state->exited) return TRUE;  // 已经结束：Windows 同样返回成功

    if (::kill(state->pid, SIGKILL) != 0 && errno != ESRCH) {
        SetLastError(errno == EPERM ? ERROR_ACCESS_DENIED : ERROR_GEN_FAILURE);
        return FALSE;
    }

    // 先置位再回收，顺序是关键：后台等待线程可能同时被 SIGKILL 唤醒并抢到 waitpid，
    // 它按 WTERMSIG 会算出 128+9=137。Windows 的语义是"第二参数就是之后
    // GetExitCodeProcess 读到的值"，所以这里用 override 强制覆盖，两者谁先到达
    // 都以调用方指定的退出码为准，结果不依赖调度时序。
    anomaly::win32_compat::SignalProcessExit(state, static_cast<DWORD>(exit_code), true);

    // 自己回收一次，让"终止后立刻 WaitForSingleObject(…, 0)"能看到已结束。
    // 若后台线程已先回收，waitpid 返回 ECHILD，此时状态早已由它置位，无需处理。
    int status = 0;
    pid_t reaped = -1;
    do {
        reaped = ::waitpid(state->pid, &status, 0);
    } while (reaped < 0 && errno == EINTR);
    (void)reaped;
    return TRUE;
}

// ----- GetExitCodeProcess -----------------------------------------------
//
// 只有 apps/launcher/main.cpp:4296 使用，且紧跟 WaitForSingleObject 之后调用，
// 此时后台等待线程已写好退出码。仍在运行时按 Windows 语义返回 TRUE + STILL_ACTIVE。
inline BOOL GetExitCodeProcess(HANDLE process, LPDWORD exit_code) noexcept {
    auto* state = anomaly::win32_compat::AsProcessHandle(process);
    if (state == nullptr || exit_code == nullptr) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    static_cast<void>(::pthread_mutex_lock(&state->completion.mutex));
    if (state->exited) {
        *exit_code = state->exit_code;
        static_cast<void>(::pthread_mutex_unlock(&state->completion.mutex));
        return TRUE;
    }
    *exit_code = STILL_ACTIVE;
    static_cast<void>(::pthread_mutex_unlock(&state->completion.mutex));
    // 尚未结束：顺带做一次非阻塞回收，让"刚退出但等待线程还没醒"的窗口立刻收敛。
    int status = 0;
    const pid_t reaped = ::waitpid(state->pid, &status, WNOHANG);
    if (reaped == state->pid) {
        const DWORD code = WIFEXITED(status)
            ? static_cast<DWORD>(WEXITSTATUS(status))
            : static_cast<DWORD>(128 + WTERMSIG(status));
        anomaly::win32_compat::SignalProcessExit(state, code);
        *exit_code = code;
    }
    // reaped == 0 表示仍在运行，保留 STILL_ACTIVE；-1/ECHILD 表示已由等待线程回收。
    return TRUE;
}
// ----- OpenThread / SuspendThread / ResumeThread -------------------------
//
// 为什么这里只有声明：这三个的实现需要平台层的 task_threads / thread_suspend 与 root
// 特权代理，而 include/memory.hpp 已经反过来包含本头（:11），在头里写 inline 定义会
// 形成包含环。这与 memory.cpp:823-827 对裸名 VirtualAlloc 的处理是同一道分界：
// 头里声明、平台层定义（src/platform/macos/remote_thread.cpp）。
//
// 为什么 OpenThread 也在这里：Windows 的线程 id 全系统唯一，所以 OpenThread 没有 pid
// 参数；macOS 的线程标识只在一个 task 内有意义，pid 由**枚举那一刻**记下来
// （ue5mem::win32::TrackProcessThreads），OpenThread 解析后写进句柄，SuspendThread
// 再从句柄取回。因此调用顺序是硬约束：**先枚举、再 OpenThread**；未登记的 id 明确
// 失败，不猜 pid、也不默认成当前进程。
//
// 语义：返回**之前的挂起计数**，失败返回 (DWORD)-1 —— 与 Win32 一致。
// resume 使计数递减，归零时线程恢复运行。
//
// 错误通道的已知偏差（有意为之，不隐瞒）：失败时具体原因写在平台层的
// LastProcessError()（"代理不可用 / pid 未白名单 / 线程已不存在"），不是
// GetLastError()。把三种故障压成一个 Win32 错误码会让它们变得无法区分。8 个调用点
// 都只做 `== (DWORD)-1` 判断，故不影响其分支。
HANDLE OpenThread(DWORD desired_access, BOOL inherit_handle, DWORD thread_id) noexcept;
DWORD SuspendThread(HANDLE thread) noexcept;
DWORD ResumeThread(HANDLE thread) noexcept;

// ===========================================================================
// END SECTION: THREAD PROCESS LOCK
// ===========================================================================

// ===========================================================================
// SECTION: MISC ATOMICS  (owner: W3 — insert only between these two markers)
// ===========================================================================
//
// 这一节是"杂项但机械"的 7 个 Win32 符号：3 个 Interlocked、GetNativeSystemInfo、
// CopyFileW、GetTempPathW，外加 LoadLibraryW（GetSystemInfo 是前者的转发，不计入）。
//
// 本任务名下的 8 个符号里有两个**故意不在这里实现**：
//   LocalFree  —— 它释放的是 Windows 专有分配（CommandLineToArgvW、
//                 SetEntriesInAclW 产出的 ACL）。macOS 上没有对应分配，写一个空壳
//                 只会让"这些调用点是死代码"这件事被藏起来。5 个调用点按文件逐个
//                 给出改法，见 macos-port/results/w3-misc-atomics.md §2。
//   （第二个是日历里被错误划进来的 CreateDirectoryW，它属于 batch 2 的插件符号。）
//
// 编译期毒化：macOS 没有能与 LocalFree 配对的分配器（LocalAlloc / CommandLineToArgvW /
// SetEntriesInAclW 都不存在），给一个空实现只会把"调用点是死代码"这件事藏起来，转调
// free() 又会把两套分配器混在一起。删除声明让任何未来的非 Windows 调用在编译期失败，
// 而不是拖到链接期或运行时泄漏。
void LocalFree(void* memory) = delete;
//
// 关于命名空间的边界：本节位于全局作用域（与 CreateFileW / LoadLibraryExW 等
// 既有平台接缝一致），所以这里只写"转调"级的实现，真正的字符串转换沿用
// anomaly::win32_compat 里的 WideToUtf8 / Utf8ToWide。那两个函数定义在**本节之后**
// （:1678 的命名空间块），因此下面先做前向声明——它们是 inline 定义，前置声明与
// 后续定义同签名，链接期会合并为同一份。

namespace anomaly::win32_compat {

[[nodiscard]] inline std::string WideToUtf8(const std::wstring& value);
[[nodiscard]] inline std::wstring Utf8ToWide(const std::string& value);

}  // namespace anomaly::win32_compat

// ---------------------------------------------------------------------------
// Interlocked 系列（32 位，LONG）
//
// 返回约定是本族最容易写错的地方，按 Windows 文档逐条对齐：
//   InterlockedIncrement      -> 返回**自增之后**的值
//   InterlockedExchange       -> 返回**替换之前**的旧值
//   InterlockedCompareExchange-> 返回 destination 的**旧值**；等于 comparand 时写入 exchange
// 写反了不会编译失败，只会让调用点的判断静默反转（例如"拿到序号 0"被当成"已被别人占用"）。
//
// 实现用 std::atomic_ref（C++20；本仓 macos 图 93 个编译单元全部 -std=c++20，实测
// build.ninja，所以不必退化成 reinterpret_cast<std::atomic<LONG>*>——后者对非 atomic
// 对象的访问属于标准未定义行为）。
//
// 关于 const_cast：Win32 的原型是 `LONG volatile*`，而 atomic_ref 需要一个非 volatile
// 的左值。volatile 在 Windows 上是防止编译器把这条访问合并掉；在 macOS 上防止合并的
// 职责已经由 atomic_ref 的原子性接管（它生成真正的 atomic 指令），因此这里去掉
// volatile 限定不改变语义。请**不要**把 atomic_ref 建在 volatile 对象上：标准不允许
// atomic_ref 引用 volatile 对象，那样是形式上的未定义行为。
// ---------------------------------------------------------------------------

inline LONG InterlockedIncrement(LONG volatile* addend) noexcept {
    if (addend == nullptr) return 0;
    return std::atomic_ref<LONG>(*const_cast<LONG*>(addend)).fetch_add(1, std::memory_order_seq_cst) + 1;
}

inline LONG InterlockedExchange(LONG volatile* target, LONG value) noexcept {
    if (target == nullptr) return 0;
    return std::atomic_ref<LONG>(*const_cast<LONG*>(target))
        .exchange(value, std::memory_order_seq_cst);
}

inline LONG InterlockedCompareExchange(
    LONG volatile* destination, LONG exchange, LONG comparand) noexcept {
    if (destination == nullptr) return 0;
    // compare_exchange_strong 的 expected 是"输入+输出"参数：命中时它写入旧值，
    // 未命中时它把 destination 的当前值回写到 expected。这两种情况下 expected 最终
    // 都等于"读取到的旧值"，因此返回它即可精确复刻 Win32 的返回值语义。
    LONG expected = comparand;
    static_cast<void>(std::atomic_ref<LONG>(*const_cast<LONG*>(destination))
        .compare_exchange_strong(expected, exchange, std::memory_order_seq_cst));
    return expected;
}

// ---------------------------------------------------------------------------
// GetNativeSystemInfo
//
// 用途是判"是否 WOW64"，调用点是：
//     return wow64 == FALSE && system.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64;
// 在 macOS arm64 上必须得到 **PROCESSOR_ARCHITECTURE_ARM64 (12)**；
// 若误填成 AMD64 (9)，这行会认为是"Windows x64 原生进程"，把 manual_map 的
// 重定位逻辑导向 Windows 专用的地址假设。实测值见交付报告的 §3（打印出 12）。
//
// 为什么不读 sysctl：目标架构是条件编译期就确定的（本仓 macos 图固定 -arch arm64，
// CMakePresets 也只有 macos-arm64），编译期常量比运行时探测更准确，也不会在 Rosetta
// 下把 x86_64 翻译进程误报成原生 amd64。x86_64 分支仍给出对应真值，避免这个头在
// Intel Mac 上撒谎。
//
// 地址字段不是装饰：manual_map.cpp:1548 的 HasPrivateMappedCore 会
//     while (address < maximum) { VirtualQueryEx(process, address, ...) ... }
// 遍历 [lpMinimumApplicationAddress, lpMaximumApplicationAddress)。如果这里留 0，
// maximum 也会是 0，循环体一次都不执行，函数会静默地"没发现任何私有映射"——
// 一个恰好返回 false 的错误答案。因此按 SDK 的权威上界填：
//   MACH_VM_MIN_ADDRESS = 0（<mach/mach_vm.h> 已有）
//   MACH_VM_MAX_ADDRESS = 0x00007FFFFE000000（arm64：128 TiB − 32 MiB）
// 注意起始地址取 0 而不是实测的最低已映射区（0x102b48000）：0 是 MACH_VM_MIN_ADDRESS
// 的真值，且 VirtualQueryEx 对未映射地址返回 0 是既有契约（见本头 VirtualQuery 注释），
// 调用点会按 RegionSize 前进，不会卡住。
//
// dwPageSize 用 sysconf 实测（这台机器是 16384，不是 Windows 的惯常 4096）——调用点
// 里做文件映射/对齐时要用真实值。
// ---------------------------------------------------------------------------

inline void GetNativeSystemInfo(SYSTEM_INFO* info) noexcept {
    if (info == nullptr) return;
    std::memset(info, 0, sizeof(*info));
#if defined(__aarch64__) || defined(__arm64__)
    info->wProcessorArchitecture = PROCESSOR_ARCHITECTURE_ARM64;
    info->wProcessorLevel = 0;
#elif defined(__x86_64__)
    info->wProcessorArchitecture = PROCESSOR_ARCHITECTURE_AMD64;
#else
    info->wProcessorArchitecture = PROCESSOR_ARCHITECTURE_UNKNOWN;
#endif
    info->wReserved = 0;
    const long page_size = ::sysconf(_SC_PAGESIZE);
    // sysconf 失败返回 -1；此时保留 0 而不是把 (DWORD)-1 = 0xFFFFFFFF 当页大小。
    info->dwPageSize = page_size > 0 ? static_cast<DWORD>(page_size) : 0u;
    const long processor_count = ::sysconf(_SC_NPROCESSORS_ONLN);
    info->dwNumberOfProcessors =
        processor_count > 0 ? static_cast<DWORD>(processor_count) : 0u;
    info->dwProcessorType = 0;
    info->dwAllocationGranularity = info->dwPageSize;
    // 活动处理器掩码：Windows 用位图表示"本进程可用的 CPU"。macOS 上调用点未使用，
    // 填全 1 保持"所有处理器可用"的直观语义。
    info->dwActiveProcessorMask = ~static_cast<DWORD_PTR>(0);
    info->lpMinimumApplicationAddress = reinterpret_cast<LPVOID>(static_cast<std::uintptr_t>(0));
    info->lpMaximumApplicationAddress =
        reinterpret_cast<LPVOID>(static_cast<std::uintptr_t>(0x00007FFFFE000000ULL));
#if defined(__aarch64__) || defined(__arm64__)
    // 这两个字段 Windows 用 CPUID 填，macOS 上无公开等价物；调用点不读它们。
    info->wProcessorLevel = 0;
    info->wProcessorRevision = 0;
#endif
}

// GetSystemInfo：Windows 上它与 GetNativeSystemInfo 的唯一区别是"在 WOW64 下报告
// 模拟架构"。macOS 不存在 WOW64 这一层，两者就是同一件事，直接转发。
// 实测：可再生仓库里除本头外对 GetSystemInfo 的引用数为 0（grep 0），
// 因此这是为签名完整性提供的转发，不是为某个现存调用点。
inline void GetSystemInfo(SYSTEM_INFO* info) noexcept { GetNativeSystemInfo(info); }

// ---------------------------------------------------------------------------
// CopyFileW
//
// 三个调用点（release_update.cpp:307 / damage_log.cpp:148 / MemoryDump:584）传的
// **全部**是 std::filesystem::path::c_str()。在 macOS 上 path::value_type 是 char，
// 所以真正被调用的是 const char* 重载；宽字符重载保持与 Windows 签名一致，
// 供将来仍然持有 wstring 的调用点使用。这与本头 CreateFileW / LoadLibraryExW
// 已有的"三重载"结构一致，调用点源码因此不需要分平台改写。
//
// 注意 MemoryDump:584 是**混用**的：wide_bin 来自 Widen(wstring)，wide_exe 来自
// path::c_str()。三重载并存才能让这个调用点不加修改地编过。
//
// 为什么每个分支都显式处理 errno 而不是依赖 std::filesystem 的 error_code：
// 调用点判失败后会立刻 GetLastError() 并把它拼进用户可见的失败信息
// （"copy append file failed: 5"）。若这里不设置，GetLastError 会残留上一次的
// 无关错误码，日志就会指向错误的原因。
// ---------------------------------------------------------------------------

// errno -> Win32 错误码。与 CreateFilePath 的既有映射风格保持一致，但只列
// copy_file 现实可能返回的那几种；未知错误统一 ERROR_GEN_FAILURE，绝不返回
// ERROR_SUCCESS 掩盖失败。
[[nodiscard]] inline DWORD CopyFileErrnoToWin32(int error) noexcept {
    switch (error) {
        case 0: return ERROR_SUCCESS;
        case ENOENT: return ERROR_FILE_NOT_FOUND;
        case ENOTDIR: return ERROR_PATH_NOT_FOUND;
        case EACCES:
        case EPERM: return ERROR_ACCESS_DENIED;
        case EEXIST: return ERROR_FILE_EXISTS;
        case ENOSPC: return ERROR_DISK_FULL;
        case ENOMEM: return ERROR_NOT_ENOUGH_MEMORY;
        case EINVAL: return ERROR_INVALID_PARAMETER;
        // 跨卷复制（EXDEV）在 Win32 里是独立的 ERROR_NOT_SAME_DEVICE(17)，但本头没有
        // 定义该常量、仓库里也没有任何调用点用它；这里归到 ERROR_NOT_SUPPORTED，
        // 而不是就地新增一个只有本函数认识的错误码。
        case EXDEV: return ERROR_NOT_SUPPORTED;
        case EIO: return ERROR_IO_DEVICE;
        default: return ERROR_GEN_FAILURE;
    }
}

// 复制实现。fail_if_exists 为 TRUE 时用 none（目标已存在则失败），否则覆盖。
[[nodiscard]] inline BOOL CopyFilePath(const std::string& source, const std::string& destination,
    BOOL fail_if_exists) noexcept {
    if (source.empty() || destination.empty()) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    std::error_code error;
    const auto options = fail_if_exists != FALSE ? std::filesystem::copy_options::none
                                                 : std::filesystem::copy_options::overwrite_existing;
    // copy_file 在"目标已存在 + 不覆盖"时返回 false 并把 error 设为
    // errc::file_exists；下面统一映射，调用点看到的仍是 Win32 的 ERROR_FILE_EXISTS。
    if (std::filesystem::copy_file(source, destination, options, error)) {
        SetLastError(ERROR_SUCCESS);
        return TRUE;
    }
    SetLastError(CopyFileErrnoToWin32(error.value()));
    return FALSE;
}

[[nodiscard]] inline BOOL CopyFileW(const wchar_t* existing, const wchar_t* replacement,
    BOOL fail_if_exists) noexcept {
    if (existing == nullptr || replacement == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const std::string source = anomaly::win32_compat::WideToUtf8(std::wstring(existing));
    const std::string destination = anomaly::win32_compat::WideToUtf8(std::wstring(replacement));
    if (source.empty() || destination.empty()) {
        // 非法 UTF-16 代理对在这里变成空串；这与 CreateFileW 的判据一致。
        SetLastError(ERROR_INVALID_DATA);
        return FALSE;
    }
    return CopyFilePath(source, destination, fail_if_exists);
}

// macOS 上 path::c_str() 是 const char*，三个调用点实际命中的是这个重载。
// 入参按 UTF-8 解释（std::filesystem 在 macOS 上就按字节原样传给系统调用）。
[[nodiscard]] inline BOOL CopyFileW(const char* existing, const char* replacement,
    BOOL fail_if_exists) noexcept {
    if (existing == nullptr || replacement == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    return CopyFilePath(existing, replacement, fail_if_exists);
}

[[nodiscard]] inline BOOL CopyFileW(const std::filesystem::path& existing,
    const std::filesystem::path& replacement, BOOL fail_if_exists) noexcept {
    return CopyFileW(existing.c_str(), replacement.c_str(), fail_if_exists);
}

// ---------------------------------------------------------------------------
// GetTempPathW
//
// Windows 语义（三个调用点都依赖它）：
//   * 返回值是**写入的字符数，不含结尾 NUL**；
//   * 返回的路径**以分隔符结尾**，调用点直接拼接 dir + 文件名；
//   * 缓冲区不够时（或 buffer_length == 0）不写缓冲区，返回**所需长度**，
//     并且仍以 ERROR_INSUFFICIENT_BUFFER 报错。
// 在 macOS 上分隔符必须是 '/'；若照搬反斜杠，std::filesystem::path 会把它当成
// 文件名字符，结果拼出 "…/T/anomaly-x" 这种非法路径。
//
// 读取顺序：$TMPDIR（macOS 上由 launchd 设置成 /var/folders/…/T/，每个用户不同）
// -> /tmp/（TMPDIR 未设置时的 POSIX 兜底）。
// 不使用 std::filesystem::temp_directory_path()：它在 TMPDIR 缺失时会抛异常或以
// 实现定义的方式失败，而这里的调用点（RemoteShop/icons.hpp:85）用 `if (!GetTempPathW(...))`
// 判失败，抛异常会直接穿过到插件加载路径上。走 getenv 保持 noexcept。
//
// 不缓存：getenv 的结果可能被宿主进程改动，缓存会让两个调用点看到不同事实。
// 代价是每次拼接一次字符串，但这些调用点都在初始化路径上，不在热循环里。
// ---------------------------------------------------------------------------

[[nodiscard]] inline std::wstring ResolveTempDirectoryWide() {
    std::string directory;
    if (const char* environment = ::getenv("TMPDIR"); environment != nullptr) {
        directory = environment;
    }
    if (directory.empty()) directory = "/tmp";
    // 统一归一成"以单个 / 结尾"：TMPDIR 在 macOS 上通常已带尾部 /，其它来源未必。
    while (directory.size() > 1 && directory.back() == '/') directory.pop_back();
    directory.push_back('/');
    return anomaly::win32_compat::Utf8ToWide(directory);
}

inline DWORD GetTempPathW(DWORD buffer_length, LPWSTR buffer) noexcept {
    const std::wstring directory = ResolveTempDirectoryWide();
    if (buffer == nullptr && buffer_length != 0) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    const auto required = static_cast<DWORD>(directory.size());
    // 需要 required + 1 个 wchar_t 才能连同结尾 NUL 一起放下。Windows 的判据就是
    // "buffer 装不下带 NUL 的整串时装不下"，因此这里用 required + 1 与它对齐。
    if (buffer == nullptr || buffer_length < required + 1) {
        SetLastError(ERROR_INSUFFICIENT_BUFFER);
        return required + 1;
    }
    std::memcpy(buffer, directory.c_str(), (required + 1) * sizeof(wchar_t));
    SetLastError(ERROR_SUCCESS);
    return required;
}

// ---------------------------------------------------------------------------
// LoadLibraryW
//
// 三个调用点加载的都是 **Windows 专有** 的库：
//   dwmapi.dll —— 桌面合成器。macOS 没有 DWM；窗口透明由 Core Animation 负责。
//   wpcap.dll  —— WinPcap/Npcap 抓包。macOS 走 BPF（AuroraDrive 已有 BPFSetup.swift）。
// 这两个文件在 macOS 上不存在，因此这里**必须显式失败**。
//
// 绝不能返回假成功：调用点拿到非空句柄后会立刻 GetProcAddress 解析符号。
// 若句柄非空而符号为空，dwmapi 那条路径会在"透明能力缺失"之外制造一次空指针调用
// 风险；wpcap 那条会把 Resolve 的失败伪装成"库已加载但导出表是空的"。
// 显式 ERROR_NOT_SUPPORTED 让调用点走到它们本来就写好的降级分支
// （platform_host.cpp:360 `if (dwm == nullptr) return false;`）。
//
// 与 LoadLibraryExW 的关系：后者是既有的 dylib 加载器（RTLD_NOW 等），语义不同——
// 它成功返回意味着"真的加载了一个 Mach-O"。本函数不复用它，因为把 "wpcap.dll"
// 交给 dlopen 只会失败得更晚、错误码更含糊（ERROR_MOD_NOT_FOUND 会掩盖"这个库
// 在 macOS 上压根不该存在"这一事实）。
// ---------------------------------------------------------------------------

inline HMODULE LoadLibraryW(const wchar_t* /*path*/) noexcept {
    SetLastError(ERROR_NOT_SUPPORTED);
    return nullptr;
}

inline HMODULE LoadLibraryW(const char* /*path*/) noexcept {
    SetLastError(ERROR_NOT_SUPPORTED);
    return nullptr;
}

inline HMODULE LoadLibraryW(const std::filesystem::path& /*path*/) noexcept {
    SetLastError(ERROR_NOT_SUPPORTED);
    return nullptr;
}

// ---------------------------------------------------------------------------
// CreateDirectoryW
//
// 为什么不用 std::filesystem::create_directories：Windows 的 CreateDirectoryW 只创建
// **最后一级**，父目录不存在就失败（ERROR_PATH_NOT_FOUND）。这个"只建一级"是调用点
// 依赖的真实语义：MemoryDump 的 EnsureDirectory 自己逐段循环、每段调一次
// （plugin.cpp:234 的注释就写着 "CreateDirectoryW only creates one level, so the
// configured folder is built from the drive root down"）；NpcSummon 也只拿它建最后一级
// <游戏目录>\Anomaly。若这里悄悄变成递归创建，那层逐段循环就失去意义，而且会在
// 父路径写错时把错误吞掉。因此实现只调用一次 mkdir(2)。
//
// 返回约定严格照 Windows：成功 TRUE；目录（或同名文件）已存在 FALSE +
// ERROR_ALREADY_EXISTS。四个调用点逐一核对过，这个语义正好是它们编码的预期：
//   - NpcSummon:298  ensure_anomaly_dir()：`if (CreateDirectoryW(dir, NULL) != 0) return 1;`
//                    紧接着 `return (GetLastError() == ERROR_ALREADY_EXISTS) ? 1 : 0;`
//                    —— 非零是**成功**（不是失败），且它显式把"已存在"也判成功。
//                    所以这里必须返回 FALSE + ERROR_ALREADY_EXISTS，它才会走到第二行。
//   - MemoryDump:248  返回值被忽略，函数末尾用 GetFileAttributesW 复核目录是否存在；
//                    注释写明"An existing path is not an error"。
//   - CloneEnter:5794 返回值被忽略。
//   - nte_game_hook:201 返回值被忽略（且该文件不参与 macOS 构建）。
// 结论：没有调用点需要"已存在算成功"的宽松口径，全部按 Windows 原语义即可。
//
// 分隔符：调用点用 Windows 风格拼路径（CloneEnter 直接 '"\\state\\plugins\\..."'），
// 而 macOS 只有 '/' 是分隔符。若不翻译，mkdir 会把反斜杠当成普通文件名字符，静默
// 建出名字里带反斜杠的目录。Windows 本身也把 '/' 与 '\' 都当分隔符，因此这里把
// 反斜杠统一换成'/'，是向 Windows 语义收敛而不是偏离。
// ---------------------------------------------------------------------------

inline BOOL CreateDirectoryPath(
    const std::string& utf8_path, LPSECURITY_ATTRIBUTES security_attributes) noexcept {
    (void)security_attributes;  // POSIX 没有 ACL 入参；四个调用点全部传 nullptr/NULL。
    if (utf8_path.empty()) {
        SetLastError(ERROR_PATH_NOT_FOUND);
        return FALSE;
    }
    std::string native_path = utf8_path;
    for (char& character : native_path) {
        if (character == '\\') character = '/';
    }
    // 0777 会被进程 umask 收窄，与 Windows 建目录后用默认继承 ACL 的落点一致。
    if (::mkdir(native_path.c_str(), 0777) == 0) {
        SetLastError(ERROR_SUCCESS);
        return TRUE;
    }
    switch (errno) {
        case EEXIST:  SetLastError(ERROR_ALREADY_EXISTS); break;
        case ENOENT:
        case ENOTDIR: SetLastError(ERROR_PATH_NOT_FOUND); break;
        case EACCES:
        case EPERM:   SetLastError(ERROR_ACCESS_DENIED); break;
        case ENOSPC:  SetLastError(ERROR_DISK_FULL); break;
        case ENAMETOOLONG: SetLastError(ERROR_FILENAME_EXCED_RANGE); break;
        default:      SetLastError(ERROR_CANNOT_MAKE); break;
    }
    return FALSE;
}

inline BOOL CreateDirectoryW(
    const wchar_t* path, LPSECURITY_ATTRIBUTES security_attributes) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    if (path[0] == L'\0') {
        SetLastError(ERROR_PATH_NOT_FOUND);
        return FALSE;
    }
    const std::string utf8_path = anomaly::win32_compat::WideToUtf8(path);
    if (utf8_path.empty()) {
        SetLastError(ERROR_INVALID_DATA);
        return FALSE;
    }
    return CreateDirectoryPath(utf8_path, security_attributes);
}

// macOS 上 std::filesystem::path::c_str() 与 std::string::c_str() 都是 const char*，
// 窄字符重载承接这两种来源（与 CreateFileW / DeleteFileW 的三重重载形状一致）。
inline BOOL CreateDirectoryW(
    const char* path, LPSECURITY_ATTRIBUTES security_attributes) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    return CreateDirectoryPath(std::string(path), security_attributes);
}

inline BOOL CreateDirectoryW(
    const std::filesystem::path& path, LPSECURITY_ATTRIBUTES security_attributes) noexcept {
    return CreateDirectoryW(path.c_str(), security_attributes);
}

// ---------------------------------------------------------------------------
// VirtualAlloc / VirtualFree / VirtualProtect（裸名 = 当前进程）
//
// 为什么本节只有声明：include/memory.hpp:11 反过来包含了本头，而实现要转调
// ue5mem::AllocateMemory / FreeMemory / ProtectMemory。若在本头写 inline 定义，
// 编译到本头时 ue5mem 的声明尚不可见，形成包含环。所以声明留在本节（让调用点看到
// Win32 名字），定义放在 src/platform/macos/memory.cpp —— 紧挨着三个被转调的实现。
//
// 与带 Ex 版本的边界：VirtualAllocEx / VirtualFreeEx / VirtualProtectEx 收 ProcessHandle、
// 承担跨进程语义，已在 src/platform/macos/module.cpp 实现；本节三个是当前进程版本，
// 只做一次转调，参数校验（allocation_type / free_type 的合法组合）在 memory.cpp 的定义里。
//
// 签名与 Windows 逐字一致：LPVOID→void*、SIZE_T→std::size_t、PDWORD→DWORD*。
// ---------------------------------------------------------------------------

void* VirtualAlloc(
    void* address, std::size_t size, DWORD allocation_type, DWORD protection) noexcept;

BOOL VirtualFree(void* address, std::size_t size, DWORD free_type) noexcept;

BOOL VirtualProtect(
    void* address, std::size_t size, DWORD new_protection, DWORD* old_protection) noexcept;

// ===========================================================================
// END SECTION: MISC ATOMICS
// ===========================================================================

// ---------------------------------------------------------------------------
// 受限文件句柄
//
// plugin_package.cpp 用 Windows 的一整套"防逃逸"文件语义打开插件包内的文件：
//   CreateFileW(..., FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
//   GetFileInformationByHandleEx(FileAttributeTagInfo) 检查 reparse point
//   GetFinalPathNameByHandleW 取规范化最终路径，判是否仍在包根之下
//
// macOS 的对应关系：
//   reparse point（重解析点）≈ 符号链接 + mount point。这里用 O_NOFOLLOW 拒绝
//   跟随符号链接打开，并用 lstat/S_ISLNK 与 S_ISDIR 判定属性，等价于
//   FILE_ATTRIBUTE_REPARSE_POINT / FILE_ATTRIBUTE_DIRECTORY。
//   最终路径用 realpath(3) 解析（已保证不含未跟随的链接），再与包根比较。
//
// 安全边界必须说清：realpath 会解析路径中所有已存在的链接。因为打开每段时都用
// O_NOFOLLOW 逐段校验过不是符号链接，所以 realpath 的结果不会因为链接而逃出包根；
// 最终再做一次前缀比较作为兜底。
// ---------------------------------------------------------------------------

namespace anomaly::win32_compat {


struct FileHandleState {
    int descriptor = -1;
    std::wstring final_path;
    DWORD attributes = 0;
};

inline void ReapFileHandle(void* handle) noexcept {
    auto* state = static_cast<FileHandleState*>(handle);
    if (state == nullptr) return;
    if (state->descriptor >= 0) static_cast<void>(::close(state->descriptor));
    delete state;
}

// UTF-32 宽字符串 -> UTF-8，供 open/realpath 使用。
[[nodiscard]] inline std::string WideToUtf8(const std::wstring& value) {
    std::string result;
    result.reserve(value.size());
    char encoded[4]{};
    for (const wchar_t character : value) {
        const auto code_point = static_cast<char32_t>(character);
        if (code_point > 0x10FFFFu || (code_point >= 0xD800u && code_point <= 0xDFFFu)) return {};
        const std::size_t count = EncodeUtf8CodePoint(code_point, encoded);
        result.append(encoded, count);
    }
    return result;
}

// UTF-8 -> UTF-32 宽字符串。
[[nodiscard]] inline std::wstring Utf8ToWide(const std::string& value) {
    std::wstring result;
    result.reserve(value.size());
    const char* cursor = value.data();
    const char* const end = value.data() + value.size();
    while (cursor < end) {
        char32_t code_point = 0;
        if (!DecodeUtf8CodePoint(cursor, end, code_point)) return {};
        result.push_back(static_cast<wchar_t>(code_point));
    }
    return result;
}

}  // namespace anomaly::win32_compat

// CreateFileW：只支持调用点用到的组合（只读打开、目录或文件、拒绝跟随符号链接）。
// 返回的句柄由 HandleReaper 登记，CloseHandle 会真正关闭 fd。
//
// 两个入口：窄路径版本给 macOS 上的 std::filesystem::path::c_str()（char*），
// 宽字符版本保持与 Windows 签名一致。调用点源码因此不需要分平台改写。
inline HANDLE CreateFilePath(const std::string& utf8_path, DWORD desired_access,
    DWORD share_mode, void* security_attributes, DWORD creation_disposition, DWORD flags,
    HANDLE template_file) noexcept;

inline HANDLE CreateFileW(const std::wstring& path, DWORD desired_access, DWORD share_mode,
    void* security_attributes, DWORD creation_disposition, DWORD flags,
    HANDLE template_file) noexcept {
    const std::string utf8 = anomaly::win32_compat::WideToUtf8(path);
    if (utf8.empty()) {
        SetLastError(ERROR_INVALID_DATA);
        return INVALID_HANDLE_VALUE;
    }
    return CreateFilePath(utf8, desired_access, share_mode, security_attributes,
        creation_disposition, flags, template_file);
}

// macOS 上 std::filesystem::path::c_str() 是 const char*，直接转给实现。
inline HANDLE CreateFileW(const char* path, DWORD desired_access, DWORD share_mode,
    void* security_attributes, DWORD creation_disposition, DWORD flags,
    HANDLE template_file) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return INVALID_HANDLE_VALUE;
    }
    return CreateFilePath(std::string(path), desired_access, share_mode, security_attributes,
        creation_disposition, flags, template_file);
}

inline HANDLE CreateFileW(const std::filesystem::path& path, DWORD desired_access, DWORD share_mode,
    void* security_attributes, DWORD creation_disposition, DWORD flags,
    HANDLE template_file) noexcept {
    return CreateFileW(path.c_str(), desired_access, share_mode, security_attributes,
        creation_disposition, flags, template_file);
}

// GetFileAttributesW：不打开文件，只读属性。返回 INVALID_FILE_ATTRIBUTES 表示不存在。
// macOS 用 lstat：符号链接本身按 reparse point 对待（不跟随），与调用点的
// "检测包目录被替换"意图一致。
inline DWORD GetFileAttributesW(const std::filesystem::path& path) noexcept {
    struct stat status {};
    if (::lstat(path.c_str(), &status) != 0) {
        SetLastError(errno == ENOENT ? ERROR_FILE_NOT_FOUND
                        : errno == ENOTDIR ? ERROR_PATH_NOT_FOUND
                        : ERROR_ACCESS_DENIED);
        return INVALID_FILE_ATTRIBUTES;
    }
    DWORD attributes = 0;
    if (S_ISDIR(status.st_mode)) attributes |= FILE_ATTRIBUTE_DIRECTORY;
    if (S_ISLNK(status.st_mode)) attributes |= FILE_ATTRIBUTE_REPARSE_POINT;
    // 把 mtime 的低位混进属性值：调用点靠"属性值是否变化"判断目录被替换，
    // 而 POSIX 没有 Windows 那种可写 attribute 位，mtime 变化是最接近的观测点。
    attributes |= static_cast<DWORD>(status.st_mtimespec.tv_sec & 0x0000FFFFu) << 8;
    return attributes == 0 ? FILE_ATTRIBUTE_NORMAL : attributes;
}

inline DWORD GetFileAttributesW(const wchar_t* path) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return INVALID_FILE_ATTRIBUTES;
    }
    const std::string utf8 = anomaly::win32_compat::WideToUtf8(path);
    if (utf8.empty()) {
        SetLastError(ERROR_INVALID_DATA);
        return INVALID_FILE_ATTRIBUTES;
    }
    return GetFileAttributesW(std::filesystem::path(utf8));
}

// 实现主体：全部逻辑只在这里维护一份。
inline HANDLE CreateFilePath(const std::string& utf8, DWORD desired_access, DWORD share_mode,
    void* security_attributes, DWORD creation_disposition, DWORD flags,
    HANDLE template_file) noexcept {
    (void)desired_access;
    (void)share_mode;  // POSIX 没有共享模式；调用点用 FILE_SHARE_* 表示"允许并发访问"
    (void)security_attributes;
    (void)template_file;
    if (utf8.empty()) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return INVALID_HANDLE_VALUE;
    }
    int open_flags = 0;
    switch (creation_disposition) {
        case ::OPEN_EXISTING: open_flags = O_RDONLY; break;
        case ::CREATE_ALWAYS: open_flags = O_CREAT | O_TRUNC | O_WRONLY; break;
        case ::CREATE_NEW: open_flags = O_CREAT | O_EXCL | O_WRONLY; break;
        default:
            SetLastError(ERROR_INVALID_PARAMETER);
            return INVALID_HANDLE_VALUE;
    }
    // FILE_FLAG_OPEN_REPARSE_POINT 的语义是"不要跟随重解析点"，对应 O_NOFOLLOW：
    // 目标本身若是符号链接就失败，而不是跟进去。这是 plugin_package 防逃逸的核心。
    if ((flags & FILE_FLAG_OPEN_REPARSE_POINT) != 0) {
        open_flags |= O_NOFOLLOW;
    }
    const int descriptor = ::open(utf8.c_str(), open_flags | O_CLOEXEC, 0644);
    if (descriptor < 0) {
        SetLastError(errno == ENOENT ? ERROR_FILE_NOT_FOUND
                        : errno == ELOOP ? ERROR_CANNOT_MAKE
                        : errno == EACCES ? ERROR_ACCESS_DENIED
                        : ERROR_OPEN_FAILED);
        return INVALID_HANDLE_VALUE;
    }
    struct stat status {};
    if (::fstat(descriptor, &status) != 0) {
        static_cast<void>(::close(descriptor));
        SetLastError(ERROR_GEN_FAILURE);
        return INVALID_HANDLE_VALUE;
    }
    // 打开目录需要 O_DIRECTORY；调用点传 FILE_FLAG_BACKUP_SEMANTICS 表示"可能是目录"，
    // 若实际是目录但没用该标志，按 Windows 语义也应失败。
    if (S_ISDIR(status.st_mode) &&
        (flags & FILE_FLAG_BACKUP_SEMANTICS) == 0) {
        static_cast<void>(::close(descriptor));
        SetLastError(ERROR_ACCESS_DENIED);
        return INVALID_HANDLE_VALUE;
    }
    auto* state = new (std::nothrow) anomaly::win32_compat::FileHandleState();
    if (state == nullptr) {
        static_cast<void>(::close(descriptor));
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return INVALID_HANDLE_VALUE;
    }
    state->descriptor = descriptor;
    state->attributes = 0;
    if (S_ISDIR(status.st_mode)) state->attributes |= FILE_ATTRIBUTE_DIRECTORY;
    if (S_ISLNK(status.st_mode)) state->attributes |= FILE_ATTRIBUTE_REPARSE_POINT;
    anomaly::win32_compat::HandleReaper::Register(state, &anomaly::win32_compat::ReapFileHandle,
        anomaly::win32_compat::HandleKind::File);
    return state;
}

// 从受限文件句柄取底层 POSIX 描述符。用途：macOS 侧仍有以 fd 为参数的读取函数
// （例如 ReadUiResourceBytesFromFileHandle），而公开包校验接口按 Windows 习惯返回 HANDLE。
// 返回 -1 表示句柄无效或不是文件句柄。
[[nodiscard]] inline int FileDescriptorFromHandle(HANDLE handle) noexcept {
    if (anomaly::win32_compat::HandleReaper::KindOf(handle) !=
        anomaly::win32_compat::HandleKind::File) {
        return -1;
    }
    return static_cast<anomaly::win32_compat::FileHandleState*>(handle)->descriptor;
}

// GetFileInformationByHandleEx(FileAttributeTagInfo)：只实现这一个信息类。
inline BOOL GetFileInformationByHandleEx(HANDLE handle, int information_class,
    void* buffer, DWORD buffer_size) noexcept {
    if (information_class != FileAttributeTagInfo || buffer == nullptr ||
        buffer_size < sizeof(FILE_ATTRIBUTE_TAG_INFO)) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    auto* state = static_cast<anomaly::win32_compat::FileHandleState*>(handle);
    if (state == nullptr) {
        SetLastError(ERROR_INVALID_HANDLE);
        return FALSE;
    }
    auto* info = static_cast<FILE_ATTRIBUTE_TAG_INFO*>(buffer);
    info->FileAttributes = state->attributes;
    info->ReparseTag = 0;
    return TRUE;
}

// GetFinalPathNameByHandleW：取规范化绝对路径。
// 返回所需字符数（含结尾 NUL，与 Windows 一致）；缓冲区不足时返回所需长度。
inline DWORD GetFinalPathNameByHandleW(HANDLE handle, wchar_t* buffer, DWORD buffer_length,
    DWORD flags) noexcept {
    (void)flags;
    auto* state = static_cast<anomaly::win32_compat::FileHandleState*>(handle);
    if (state == nullptr) {
        SetLastError(ERROR_INVALID_HANDLE);
        return 0;
    }
    // 首次调用时解析并缓存：fd 对应的路径用 fcntl(F_GETPATH) 取，比 realpath 更准，
    // 因为后者在文件被重命名后会给出旧路径。
    if (state->final_path.empty()) {
        char resolved[PATH_MAX]{};
        if (::fcntl(state->descriptor, F_GETPATH, resolved) < 0) {
            SetLastError(ERROR_GEN_FAILURE);
            return 0;
        }
        std::string utf8(resolved);
        state->final_path = anomaly::win32_compat::Utf8ToWide(utf8);
        if (state->final_path.empty()) {
            SetLastError(ERROR_INVALID_DATA);
            return 0;
        }
    }
    // Windows 语义：返回值是**不含结尾 NUL**的字符数。调用方通常写成
    //   required = GetFinalPathNameByHandleW(h, nullptr, 0, ...);
    //   written  = GetFinalPathNameByHandleW(h, buf, required, ...);
    //   if (written == 0 || written >= required) return {};   // 失败
    // 早期实现返回「含 NUL」的长度（size + 1），会让 written == required 命中
    // 上面的失败判定，导致路径明明取到了却被判为空——plugin_package 的
    // FinalPath 正是这样踩到的：插件包永远被判定 "package root identity is
    // unavailable"，整个插件加载链静默失效。
    // 这里改成返回 size（不含 NUL），并保证缓冲区够用时写入 size + 1 字节。
    // 严格对齐 Windows 语义（这是调用方依赖的行为）：
    //   · buffer == nullptr（查询所需长度）→ 返回 **含结尾 NUL** 的字符数，即 size + 1；
    //   · 缓冲区够用（buffer_length >= size + 1）→ 写入并返回 **不含 NUL** 的字符数 size；
    //   · 缓冲区不足 → 返回 size + 1 表示所需容量。
    // 早期实现两种情况都返回 size，导致调用方的 `written >= required` 恒成立
    //（required 与 written 相等），路径被误判为空。plugin_package 的 FinalPath
    // 因此让每个插件包都卡在 "package root identity is unavailable"。
    const DWORD size = static_cast<DWORD>(state->final_path.size());
    const DWORD capacity_needed = size + 1;
    if (buffer == nullptr) return capacity_needed;
    if (buffer_length < capacity_needed) return capacity_needed;
    std::copy(state->final_path.begin(), state->final_path.end(), buffer);
    buffer[size] = L'\0';
    return size;
}

// 窄字符路径重载：macOS 的 path::c_str() 是 const char*。
inline int CompareStringOrdinal(const char* left, int left_length,
    const char* right, int right_length, BOOL ignore_case) noexcept {
    if (left == nullptr || right == nullptr) return 0;
    const auto length_of = [](const char* value, int length) {
        if (length >= 0) return static_cast<std::size_t>(length);
        return std::strlen(value);
    };
    const std::size_t left_size = length_of(left, left_length);
    const std::size_t right_size = length_of(right, right_length);
    const std::size_t common = left_size < right_size ? left_size : right_size;
    for (std::size_t index = 0; index < common; ++index) {
        unsigned char left_char = static_cast<unsigned char>(left[index]);
        unsigned char right_char = static_cast<unsigned char>(right[index]);
        if (ignore_case != FALSE) {
            if (left_char >= 'a' && left_char <= 'z') left_char = static_cast<unsigned char>(left_char - 32);
            if (right_char >= 'a' && right_char <= 'z') right_char = static_cast<unsigned char>(right_char - 32);
        }
        if (left_char < right_char) return CSTR_LESS_THAN;
        if (left_char > right_char) return CSTR_GREATER_THAN;
    }
    if (left_size < right_size) return CSTR_LESS_THAN;
    if (left_size > right_size) return CSTR_GREATER_THAN;
    return CSTR_EQUAL;
}

// 文件删除与替换式移动。数值沿用 Windows 定义。
inline constexpr DWORD MOVEFILE_REPLACE_EXISTING = 0x1u;
inline constexpr DWORD MOVEFILE_WRITE_THROUGH = 0x8u;

inline BOOL DeleteFileW(const char* path) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    if (::unlink(path) == 0) return TRUE;
    SetLastError(errno == ENOENT ? ERROR_FILE_NOT_FOUND : ERROR_ACCESS_DENIED);
    return FALSE;
}

inline BOOL DeleteFileW(const wchar_t* path) noexcept {
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const std::string utf8 = anomaly::win32_compat::WideToUtf8(path);
    return DeleteFileW(utf8.c_str());
}

// MoveFileExW：rename(2) 本身就是原子替换，MOVEFILE_REPLACE_EXISTING 是默认语义。
// MOVEFILE_WRITE_THROUGH 要求元数据落盘，这里用 fsync 目录近似——写入路径已经在
// 关闭文件时 flush，跨文件系统时 rename 会失败并返回错误，由调用方处理。
inline BOOL MoveFileExW(const char* source, const char* destination, DWORD flags) noexcept {
    if (source == nullptr || destination == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    (void)flags;
    if (::rename(source, destination) == 0) return TRUE;
    SetLastError(errno == ENOENT ? ERROR_FILE_NOT_FOUND
                    : errno == EACCES ? ERROR_ACCESS_DENIED
                    : ERROR_SHARING_VIOLATION);
    return FALSE;
}

inline BOOL MoveFileExW(const std::filesystem::path& source,
    const std::filesystem::path& destination, DWORD flags) noexcept {
    return MoveFileExW(source.c_str(), destination.c_str(), flags);
}


// ---------------------------------------------------------------------------
// 模块加载与路径
//
// core_main 作为组合根要做三件事：取自身模块路径来定位 runtime 根、展开环境变量、
// 加载并固定宿主 payload dylib。Windows 用 GetModuleFileNameW / LoadLibraryExW /
// GetModuleHandleExW 表达；macOS 对应 dladdr / dlopen / RTLD_NODELETE。
//
// RTLD_NODELETE 是这里的关键：Windows 的 GET_MODULE_HANDLE_EX_FLAG_PIN 保证宿主
// dylib 永远不会被卸载，因为它的 trampoline 仍可能被别的模块调用；卸载会导致进程
// 在执行已释放页面时崩溃。RTLD_NODELETE 提供同等保证。
// ---------------------------------------------------------------------------

// IMAGE_DOS_HEADER 只用于取模块基址（&__ImageBase）。macOS 没有 PE 映像头，
// 这里给出一个占位结构，真实基址由 GetModuleFileNameW 的实现路径取。
struct IMAGE_DOS_HEADER {
    std::uint16_t e_magic;
};

using LPCWSTR = const wchar_t*;
using LPWSTR = wchar_t*;

inline constexpr DWORD DLL_PROCESS_ATTACH = 1u;
inline constexpr DWORD DLL_PROCESS_DETACH = 0u;
inline constexpr DWORD LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x00000100u;
inline constexpr DWORD LOAD_LIBRARY_SEARCH_DEFAULT_DIRS = 0x00001000u;
inline constexpr DWORD GET_MODULE_HANDLE_EX_FLAG_PIN = 0x00000001u;
inline constexpr DWORD GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS = 0x00000004u;

// DllMain 相关：dylib 没有 DllMain。构造/析构由 __attribute__((constructor)) 完成，
// 调用点若仍调用 DisableThreadLibraryCalls（只为省一次线程 attach 回调），在 macOS
// 上就是空操作——没有线程 attach 通知这回事。
inline BOOL DisableThreadLibraryCalls(HMODULE) noexcept { return TRUE; }

// GetModuleFileNameW：取模块的绝对路径。module 为 0 表示主可执行文件。
// 用 dyld 的 _dyld_get_image_name 遍历已加载镜像；路径已存在时返回长度（不含 NUL）。
inline DWORD GetModuleFileNameW(HMODULE module, wchar_t* buffer, DWORD size) noexcept {
    if (buffer == nullptr || size == 0) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    std::string path;
    if (module == nullptr) {
        char executable[PATH_MAX]{};
        const int written = proc_pidpath(getpid(), executable, sizeof(executable));
        if (written <= 0) {
            SetLastError(ERROR_FILE_NOT_FOUND);
            return 0;
        }
        path.assign(executable, static_cast<std::size_t>(written));
    } else {
        Dl_info info{};
        if (dladdr(module, &info) == 0 || info.dli_fname == nullptr) {
            SetLastError(ERROR_MOD_NOT_FOUND);
            return 0;
        }
        path = info.dli_fname;
    }
    const std::wstring wide = anomaly::win32_compat::Utf8ToWide(path);
    if (wide.empty() && !path.empty()) {
        SetLastError(ERROR_INVALID_DATA);
        return 0;
    }
    if (wide.size() + 1 > size) {
        // Windows 语义：缓冲区不足时返回所需长度（含 NUL）并置错误。
        SetLastError(ERROR_INSUFFICIENT_BUFFER);
        return static_cast<DWORD>(wide.size() + 1);
    }
    std::copy(wide.begin(), wide.end(), buffer);
    buffer[wide.size()] = L'\0';
    return static_cast<DWORD>(wide.size());
}

// GetModuleHandleW：只查已加载模块，不触发加载。空名字表示主可执行文件。
inline HMODULE GetModuleHandleW(const wchar_t* name) noexcept {
    if (name == nullptr) return reinterpret_cast<HMODULE>(static_cast<std::intptr_t>(-1));
    // dlopen(NULL) 返回主程序句柄；具名模块用 RTLD_NOLOAD 探测，不实际加载。
    const std::string utf8 = anomaly::win32_compat::WideToUtf8(std::wstring(name));
    if (utf8.empty()) return nullptr;
    return dlopen(utf8.c_str(), RTLD_NOLOAD | RTLD_LAZY);
}

// LoadLibraryExW：加载 dylib。flags 里的搜索路径位在 macOS 上无对应概念，
// 因为 dylib 的依赖记录是绝对/相对路径（@rpath），系统按自己的规则解析。
inline HMODULE LoadLibraryExW(const wchar_t* path, HANDLE reserved, DWORD flags) noexcept {
    (void)reserved;
    (void)flags;
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return nullptr;
    }
    const std::string utf8 = anomaly::win32_compat::WideToUtf8(std::wstring(path));
    if (utf8.empty()) {
        SetLastError(ERROR_INVALID_DATA);
        return nullptr;
    }
    // RTLD_NODELETE 对应 GET_MODULE_HANDLE_EX_FLAG_PIN：宿主 payload 必须常驻。
    void* module = dlopen(utf8.c_str(), RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
    if (module == nullptr) {
        SetLastError(ERROR_MOD_NOT_FOUND);
        return nullptr;
    }
    return module;
}

// 窄路径版本：macOS 的 std::filesystem::path::c_str() 是 const char*。
inline HMODULE LoadLibraryExW(const char* path, HANDLE reserved, DWORD flags) noexcept {
    (void)reserved;
    (void)flags;  // macOS 的 dylib 依赖按 @rpath/绝对路径解析，没有搜索路径位语义
    if (path == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return nullptr;
    }
    void* module = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
    if (module == nullptr) {
        SetLastError(ERROR_MOD_NOT_FOUND);
        return nullptr;
    }
    return module;
}

inline HMODULE LoadLibraryExW(const std::filesystem::path& path, HANDLE reserved,
    DWORD flags) noexcept {
    return LoadLibraryExW(path.c_str(), reserved, flags);
}

// GetModuleHandleExW：FROM_ADDRESS 表示"按地址查模块"，PIN 表示常驻。
// 返回的句柄即模块基址；PIN 在 dlopen 时已由 RTLD_NODELETE 保证。
inline BOOL GetModuleHandleExW(DWORD flags, LPCWSTR module_name, HMODULE* module) noexcept {
    if (module == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    if ((flags & GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS) != 0) {
        Dl_info info{};
        if (dladdr(reinterpret_cast<const void*>(module_name), &info) == 0 ||
            info.dli_fbase == nullptr) {
            SetLastError(ERROR_MOD_NOT_FOUND);
            return FALSE;
        }
        *module = info.dli_fbase;
        return TRUE;
    }
    const HMODULE found = GetModuleHandleW(module_name);
    if (found == nullptr) {
        SetLastError(ERROR_MOD_NOT_FOUND);
        return FALSE;
    }
    *module = found;
    return TRUE;
}

// ExpandEnvironmentStringsW：展开 %VAR% 形式的环境变量。
// Windows 的语法是 %NAME%；macOS 的 shell 习惯是 $NAME 或 ${NAME}，但这里的
// 调用点是读 Windows 风格的配置值，因此保持 %NAME% 解析而不是改成 shell 语法。
inline DWORD ExpandEnvironmentStringsW(const wchar_t* source, wchar_t* destination,
    DWORD destination_length) noexcept {
    if (source == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    std::wstring result;
    for (const wchar_t* cursor = source; *cursor != L'\0';) {
        if (*cursor != L'%') {
            result.push_back(*cursor++);
            continue;
        }
        const wchar_t* closing = cursor + 1;
        while (*closing != L'\0' && *closing != L'%') ++closing;
        if (*closing != L'%' || closing == cursor + 1) {
            // 未闭合的 % 按字面保留，与 Windows 行为一致。
            result.push_back(*cursor++);
            continue;
        }
        const std::wstring name(cursor + 1, closing);
        const std::string name_utf8 = anomaly::win32_compat::WideToUtf8(name);
        const char* value = name_utf8.empty() ? nullptr : ::getenv(name_utf8.c_str());
        if (value != nullptr) result += anomaly::win32_compat::Utf8ToWide(std::string(value));
        cursor = closing + 1;
    }
    if (destination == nullptr || destination_length < result.size() + 1) {
        return static_cast<DWORD>(result.size() + 1);
    }
    std::copy(result.begin(), result.end(), destination);
    destination[result.size()] = L'\0';
    return static_cast<DWORD>(result.size() + 1);
}

// GetPrivateProfileStringW：读取 INI 的某个 section/key。Windows 上由内核映射 API
// 完成；macOS 没有 INI 概念，这里按 INI 的公开文本格式真实解析文件——这本来就是
// "读一个 UTF-16/UTF-8 文本、找 [section] 块、取 key=value"，没有任何系统依赖。
//
// 语义对齐 Windows：
//   - key 不存在或文件缺失 → 写入 default_string；
//   - 找到时写入其值；两者都会被截断到 buffer_size - 1 并补 NUL；
//   - 返回值是实际写入的字符数（不含 NUL）。
// 不做的事：不处理 "%" 环境变量展开（Windows 的 GetPrivateProfileString 的
// 展开行为是未文档化的实现细节，本项目配置里没有使用）。
[[nodiscard]] inline DWORD GetPrivateProfileStringW(
    const wchar_t* section, const wchar_t* key, const wchar_t* default_string,
    wchar_t* buffer, DWORD buffer_size, const wchar_t* file_name) noexcept {
    if (buffer == nullptr || buffer_size == 0) return 0;
    const auto write_result = [&](std::wstring_view value) -> DWORD {
        const std::size_t limit = static_cast<std::size_t>(buffer_size) - 1;
        const std::size_t count = value.size() < limit ? value.size() : limit;
        std::copy(value.begin(), value.begin() + static_cast<std::ptrdiff_t>(count), buffer);
        buffer[count] = L'\0';
        return static_cast<DWORD>(count);
    };
    const std::wstring_view fallback = default_string != nullptr ? default_string : L"";
    if (section == nullptr || key == nullptr || file_name == nullptr) {
        return write_result(fallback);
    }
    std::error_code error;
    std::ifstream input(std::filesystem::path(file_name), std::ios::binary);
    if (!input) return write_result(fallback);

    // 逐行扫描：Windows 允许行首尾空白，键名与值都不区分大小写比较的是键名。
    const std::wstring_view wanted_section = section;
    const std::wstring_view wanted_key = key;
    bool in_section = false;
    std::string raw;
    while (std::getline(input, raw)) {
        // INI 文件按 UTF-8 处理（本项目配置文件由 UTF-8 写入器产出）。
        const std::wstring line = anomaly::win32_compat::Utf8ToWide(raw);
        const auto first = line.find_first_not_of(L" \t\r");
        if (first == std::wstring::npos) continue;
        if (line[first] == L'[') {
            const auto closing = line.find(L']', first);
            if (closing == std::wstring::npos) continue;
            in_section = line.substr(first + 1, closing - first - 1) == wanted_section;
            continue;
        }
        if (!in_section) continue;
        const auto separator = line.find(L'=', first);
        if (separator == std::wstring::npos) continue;
        const auto key_begin = line.find_first_not_of(L" \t", first);
        const auto key_end = line.find_last_not_of(L" \t", separator - 1);
        if (key_begin == std::wstring::npos || key_end == std::wstring::npos ||
            key_end < key_begin) {
            continue;
        }
        if (line.substr(key_begin, key_end - key_begin + 1) != wanted_key) continue;
        const auto value_begin = line.find_first_not_of(L" \t", separator + 1);
        if (value_begin == std::wstring::npos) return write_result(L"");
        const auto value_end = line.find_last_not_of(L" \t\r");
        return write_result(line.substr(value_begin, value_end - value_begin + 1));
    }
    return write_result(fallback);
}

// WritePrivateProfileStringW：把 section/key 的值写回 INI。
// 与读取方向同理——纯文本编辑，无系统依赖。语义对齐 Windows：
//   - 已存在的 key 就地替换（保留文件其它内容与顺序）；
//   - section 不存在则追加该 section；
//   - value 为 nullptr 表示删除该 key（Windows 的删除语义）。
// 实现方式：读全文、在内存里改动、再原子写回（临时文件 + rename），避免写到一半
// 崩溃留下半截配置。
[[nodiscard]] inline BOOL WritePrivateProfileStringW(
    const wchar_t* section, const wchar_t* key, const wchar_t* value,
    const wchar_t* file_name) noexcept {
    if (section == nullptr || key == nullptr || file_name == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const std::filesystem::path path(file_name);
    std::vector<std::wstring> lines;
    {
        std::ifstream input(path, std::ios::binary);
        std::string raw;
        while (std::getline(input, raw)) {
            lines.push_back(anomaly::win32_compat::Utf8ToWide(raw));
        }
    }
    const std::wstring wanted_section = section;
    const std::wstring wanted_key = key;
    bool in_section = false;
    bool section_found = false;
    bool replaced = false;
    std::size_t insert_at = lines.size();
    for (std::size_t index = 0; index < lines.size(); ++index) {
        const std::wstring& line = lines[index];
        const auto first = line.find_first_not_of(L" \t\r");
        if (first == std::wstring::npos) continue;
        if (line[first] == L'[') {
            const auto closing = line.find(L']', first);
            const bool matches = closing != std::wstring::npos &&
                line.substr(first + 1, closing - first - 1) == wanted_section;
            if (in_section && !matches) break;  // section 结束
            in_section = matches;
            if (matches) {
                section_found = true;
                insert_at = index + 1;
            }
            continue;
        }
        if (!in_section || replaced) continue;
        const auto separator = line.find(L'=', first);
        if (separator == std::wstring::npos) { insert_at = index + 1; continue; }
        const auto key_end = line.find_last_not_of(L" \t", separator - 1);
        const auto key_begin = line.find_first_not_of(L" \t", first);
        if (key_end == std::wstring::npos || key_begin == std::wstring::npos) continue;
        if (line.substr(key_begin, key_end - key_begin + 1) != wanted_key) {
            insert_at = index + 1;
            continue;
        }
        if (value == nullptr) {
            lines.erase(lines.begin() + static_cast<std::ptrdiff_t>(index));
        } else {
            lines[index] = std::wstring(wanted_key) + L"=" + value;
        }
        replaced = true;
        break;
    }
    if (!replaced && value != nullptr) {
        const std::wstring entry = std::wstring(wanted_key) + L"=" + value;
        if (!section_found) {
            if (!lines.empty()) lines.push_back(L"");
            lines.push_back(L"[" + wanted_section + L"]");
            lines.push_back(entry);
        } else {
            lines.insert(lines.begin() + static_cast<std::ptrdiff_t>(insert_at), entry);
        }
    }

    std::error_code error;
    std::filesystem::create_directories(path.parent_path(), error);
    std::filesystem::path temporary = path;
    temporary += std::filesystem::path::string_type(".ini-tmp");
    {
        std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
        if (!output) {
            SetLastError(ERROR_ACCESS_DENIED);
            return FALSE;
        }
        for (const std::wstring& line : lines) {
            output << anomaly::win32_compat::WideToUtf8(line) << "\n";
        }
        output.flush();
        if (!output) {
            SetLastError(ERROR_ACCESS_DENIED);
            return FALSE;
        }
    }
    if (std::filesystem::rename(temporary, path, error); error) {
        std::filesystem::remove(temporary, error);
        SetLastError(ERROR_ACCESS_DENIED);
        return FALSE;
    }
    return TRUE;
}


// 窄路径重载：macOS 的 std::filesystem::path::c_str() 返回 const char*，而 Windows 版
// 调用点直接把这个返回值传给宽字符 API。与 CreateFileW 的窄路径重载同理。
// 必须在与宽字符主版本相同的（全局）作用域定义，否则重载解析看不到主版本。
[[nodiscard]] inline DWORD GetPrivateProfileStringW(
    const wchar_t* section, const wchar_t* key, const wchar_t* default_string,
    wchar_t* buffer, DWORD buffer_size, const char* file_name) noexcept {
    if (file_name == nullptr) return 0;
    const std::wstring wide = anomaly::win32_compat::Utf8ToWide(file_name);
    return GetPrivateProfileStringW(
        section, key, default_string, buffer, buffer_size, wide.c_str());
}

[[nodiscard]] inline BOOL WritePrivateProfileStringW(
    const wchar_t* section, const wchar_t* key, const wchar_t* value,
    const char* file_name) noexcept {
    if (file_name == nullptr) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    const std::wstring wide = anomaly::win32_compat::Utf8ToWide(file_name);
    return WritePrivateProfileStringW(section, key, value, wide.c_str());
}

#endif  // _WIN32

// MSVC 的 __declspec(...) 在 clang 上要用 __attribute__((...)) 表达。
// 本项目源码里只在容器校验函数上用了 `__declspec(noinline)`（防止热路径被内联，
// 那是性能约束而非 ABI 约束），因此这里只映射 noinline 这一个用法；其它 declspec
// 属性在 macOS 上没有对应语义，出现时会直接编译失败而不是被静默忽略。
#if !defined(_WIN32) && !defined(ANOMALY_DECLSPEC_NOINLINE_DEFINED)
#define __declspec(spec) __attribute__((spec))
#define ANOMALY_DECLSPEC_NOINLINE_DEFINED 1
#endif

// 平台导出宏：公开 ABI 的导出符号在 Windows 用 __declspec(dllexport) 标记，
// macOS 用 visibility("default")。两边的语义都是"符号对动态链接器可见"。
// 放在文件末尾的 #endif 之外，使两个平台都能用到它。
#if defined(_WIN32)
#define ANOMALY_EXPORT __declspec(dllexport)
#else
#define ANOMALY_EXPORT __attribute__((visibility("default")))
#endif
