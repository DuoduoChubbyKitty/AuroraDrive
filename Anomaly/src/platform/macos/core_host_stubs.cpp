// macOS 的 Core 宿主查询实现。
//
// Windows 版 Core 把 UI 宿主（platform_host.cpp）编进同一个 DLL，因此
// PlatformHostQuarantined 之类的查询是真实状态。macOS 这一版不移植 UI/render
// （项目已决定），没有 UI 宿主存在，于是"是否被隔离"的正确答案恒为 false——
// 没有任何宿主被隔离过。这样 Core 的行为与 Windows 版在"UI 未启用"时完全一致，
// 而不是用一个假实现掩盖问题。
//
// 这些函数必须返回 bool 且不改变任何状态：它们只出现在故障隔离的判定条件里。

#include "anomaly/win32_compat.hpp"
#include "platform_host.hpp"

namespace ue5mem {

bool PlatformHostQuarantined(const class PluginManager*) noexcept {
    // 没有 UI 宿主就没有可隔离的对象；返回 false 让 Core 继续走正常路径。
    return false;
}

}  // namespace ue5mem
