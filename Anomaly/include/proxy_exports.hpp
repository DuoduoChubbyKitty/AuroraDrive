#pragma once

// 非 Windows 平台改用项目内的 Win32 类型兼容层（定宽别名 + 同值常量），
// 避免把 <Windows.h> 传染给每个包含本头的 TU；平台实现见 src/platform/macos/。
#if defined(_WIN32)
#include <Windows.h>
#else
#include "anomaly/win32_compat.hpp"
#endif

bool ResolveProxyExports(HMODULE module);
