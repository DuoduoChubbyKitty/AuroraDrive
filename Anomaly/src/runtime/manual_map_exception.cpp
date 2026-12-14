// MSVC C++ 异常桥：Windows 手工映射专用。
//
// 为什么 macOS 上没有等价物：这个函数的存在理由是手工映射器要把 MSVC 的 C++ 异常
// 抛给宿主进程的 SEH 处理器（__ImageBase 用于计算模块基址、RaiseException 走
// SEH、__fastfail 在无法继续时终止进程）。macOS 没有 PE 映像、没有 SEH、没有
// __ImageBase，Core 也不以手工映射方式进入进程（走 LC_LOAD_DYLIB + dyld），
// 因此整文件在非 Windows 平台为空，而不是伪造一个语义不同的替身。
//
// 之所以保留空编译单元而不是从构建里删掉：公开 ABI 里的
// ANOMALY_CORE_MANUAL_MAP_CXX_THROW_ENTRY 常量仍被引用，保留同名符号可让构建图
// 与 SDK 头在两个平台上完全一致，避免为平台差异再分叉一份导出表。

#if defined(_WIN32)

#include <Windows.h>

#include <intrin.h>

#include <iterator>

extern "C" IMAGE_DOS_HEADER __ImageBase;

extern "C" __declspec(dllexport) __declspec(noreturn) void WINAPI
AnomalyManualMapCxxThrow(void* exception_object, const void* throw_info) {
    constexpr DWORD kMsvcCxxException = 0xE06D7363UL;
    constexpr ULONG_PTR kMsvcEhMagicNumber1 = 0x19930520UL;
    const ULONG_PTR parameters[]{
        kMsvcEhMagicNumber1,
        reinterpret_cast<ULONG_PTR>(exception_object),
        reinterpret_cast<ULONG_PTR>(throw_info),
        reinterpret_cast<ULONG_PTR>(&__ImageBase),
    };
    RaiseException(
        kMsvcCxxException, EXCEPTION_NONCONTINUABLE,
        static_cast<DWORD>(std::size(parameters)), parameters);
    __fastfail(FAST_FAIL_FATAL_APP_EXIT);
}

#endif  // _WIN32
