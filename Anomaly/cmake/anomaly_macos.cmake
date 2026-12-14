# Anomaly macOS (arm64) 构建定义。
#
# 为什么是独立文件而不是在根 CMakeLists 里到处插 if(APPLE)：
# 根构建图是围绕 Windows 手工映射 loader 设计的——dwmapi 代理、MASM stub、
# .rc 资源、MinHook 后端、DX12 渲染、Win32 UI 宿主。这些在 macOS 上不是"改个
# 编译选项"能救的，而是整个 target 不存在。把两套构建图分别写在各自文件里，
# Windows 图一行不改（回归风险为零），macOS 图只声明真正能在这台机器上构建的
# 目标。共用的是源码与 include/ 头，构建定义不共用。
#
# 本文件只做 Core/Runtime；53 个内建插件与 UI/render 不在本阶段范围。

include(FetchContent)

# ---------------------------------------------------------------------------
# 工具链：显式钉死到 Command Line Tools，禁止用 /usr/bin/c++ 这类 wrapper。
#
# 【为什么必须钉死】本机 xcode-select 曾指向一个位于外部卷、路径含中文的
# Xcode.app。/usr/bin/c++ 是随 DEVELOPER_DIR 变化的 wrapper：有环境变量时解析到
# CLT clang（21.0.4.1），没有时解析到 Xcode clang（21.0.1.1）。两者产出的
# ABI 标记不同（实测 CLT = B9nqe220106，Xcode = B9nqe210106），std::string
# 布局不兼容 —— 混链时会在 std::sort 阶段 SIGBUS。
#
# 让 CMake 记录 /usr/bin/c++ 是不够的：缓存里存的只是这个 wrapper 路径，
# 下一次构建若环境变量丢失就会静默换回 Xcode clang，故障与构建时机相关、
# 极难排查。所以这里写绝对路径，把工具链从「环境决定」变成「配置决定」。
#
# 允许通过 -DANOMALY_MACOS_TOOLCHAIN_DIR=... 覆盖（CI 或换机器时用），
# 默认值是本机已验证可用的一组。
# ---------------------------------------------------------------------------
set(ANOMALY_MACOS_TOOLCHAIN_DIR "/Library/Developer/CommandLineTools"
    CACHE PATH "Command Line Tools 根目录（提供 clang++ 与 MacOSX.sdk）")
set(ANOMALY_MACOS_CLT_C "${ANOMALY_MACOS_TOOLCHAIN_DIR}/usr/bin/clang")
set(ANOMALY_MACOS_CLT_CXX "${ANOMALY_MACOS_TOOLCHAIN_DIR}/usr/bin/clang++")
set(ANOMALY_MACOS_CLT_SDK "${ANOMALY_MACOS_TOOLCHAIN_DIR}/SDKs/MacOSX.sdk")

if(NOT EXISTS "${ANOMALY_MACOS_CLT_CXX}" OR NOT EXISTS "${ANOMALY_MACOS_CLT_SDK}")
    message(FATAL_ERROR
        "找不到 Command Line Tools 工具链：\n"
        "  clang++: ${ANOMALY_MACOS_CLT_CXX}\n"
        "  SDK    : ${ANOMALY_MACOS_CLT_SDK}\n"
        "请安装 Command Line Tools（xcode-select --install），或用 "
        "-DANOMALY_MACOS_TOOLCHAIN_DIR=<路径> 指定。")
endif()

# 在 project() 之后设置编译器无效（CMake 已缓存），所以这里只对「本文件创建的
# target」强制指定编译器与 SDK：这是兜底，真正的统一来自 preset 传
# CMAKE_C_COMPILER/CMAKE_CXX_COMPILER（见 CMakePresets.json）。
set(ANOMALY_MACOS_C_COMPILER "${ANOMALY_MACOS_CLT_C}")
set(ANOMALY_MACOS_CXX_COMPILER "${ANOMALY_MACOS_CLT_CXX}")
set(ANOMALY_MACOS_SYSROOT "${ANOMALY_MACOS_CLT_SDK}")

# ---------------------------------------------------------------------------
# 依赖：全部用本机已就位的源码，不联网。
#
# 根 CMakeLists 用 FetchContent 从 GitHub 拉 9 个依赖。本会话禁止联网，且用户
# 机器上只有其中 4 个的副本。这里按"本地存在才定义 target"的方式处理：缺失的
# 依赖对应的功能在 macOS 上本来就不构建（音频、imgui、minhook）。
# ---------------------------------------------------------------------------

set(ANOMALY_THIRD_PARTY "${CMAKE_CURRENT_SOURCE_DIR}/third_party")

# Generate schema and provenance headers from the tracked sources.
file(READ
    "${CMAKE_SOURCE_DIR}/schemas/plugin-manifest.schema.json"
    ANOMALY_PLUGIN_MANIFEST_SCHEMA_JSON)
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/plugin_manifest_schema.hpp.in"
    "${GENERATED_DIR}/plugin_manifest_schema.hpp"
    @ONLY)
file(READ
    "${CMAKE_SOURCE_DIR}/schemas/plugin-profile.schema.json"
    ANOMALY_PLUGIN_PROFILE_SCHEMA_JSON)
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/plugin_profile_schema.hpp.in"
    "${GENERATED_DIR}/plugin_profile_schema.hpp"
    @ONLY)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${CMAKE_SOURCE_DIR}/schemas/plugin-profile.schema.json")
file(READ
    "${CMAKE_SOURCE_DIR}/schemas/build-profile.schema.json"
    ANOMALY_BUILD_PROFILE_SCHEMA_JSON)
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/build_profile_schema.hpp.in"
    "${GENERATED_DIR}/build_profile_schema.hpp"
    @ONLY)
file(READ
    "${CMAKE_SOURCE_DIR}/schemas/repository-index.schema.json"
    ANOMALY_REPOSITORY_INDEX_SCHEMA_JSON)
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/repository_index_schema.hpp.in"
    "${GENERATED_DIR}/repository_index_schema.hpp"
    @ONLY)
file(READ
    "${CMAKE_SOURCE_DIR}/schemas/repository-config.schema.json"
    ANOMALY_REPOSITORY_CONFIG_SCHEMA_JSON)
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/repository_config_schema.hpp.in"
    "${GENERATED_DIR}/repository_config_schema.hpp"
    @ONLY)
file(READ
    "${CMAKE_SOURCE_DIR}/schemas/repository-cache.schema.json"
    ANOMALY_REPOSITORY_CACHE_SCHEMA_JSON)
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/repository_cache_schema.hpp.in"
    "${GENERATED_DIR}/repository_cache_schema.hpp"
    @ONLY)
set(ANOMALY_SOURCE_COMMIT "")
set(ANOMALY_SOURCE_DIRTY true)
find_package(Git QUIET)
if(GIT_FOUND)
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" rev-parse HEAD
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        RESULT_VARIABLE ANOMALY_GIT_REVISION_RESULT
        OUTPUT_VARIABLE ANOMALY_SOURCE_COMMIT
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET)
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" status --porcelain --untracked-files=no
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        RESULT_VARIABLE ANOMALY_GIT_STATUS_RESULT
        OUTPUT_VARIABLE ANOMALY_GIT_STATUS
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET)
    if(ANOMALY_GIT_REVISION_RESULT EQUAL 0 AND
       ANOMALY_GIT_STATUS_RESULT EQUAL 0 AND
       ANOMALY_GIT_STATUS STREQUAL "")
        set(ANOMALY_SOURCE_DIRTY false)
    endif()
endif()
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/build_provenance.hpp.in"
    "${GENERATED_DIR}/build_provenance.hpp"
    @ONLY)
set(ANOMALY_SCHEMA_INCLUDE_DIRS "${GENERATED_DIR}")

# nlohmann/json：header-only。本机副本只有 include/，没有 CMakeLists，
# 因此直接建 INTERFACE target，而不是 FetchContent_MakeAvailable。
add_library(anomaly_json INTERFACE)
target_include_directories(anomaly_json INTERFACE "${ANOMALY_THIRD_PARTY}/nlohmann/include")

# json-schema-validator：自带 CMakeLists，但它的工程会建测试/示例，改用直接
# 编译源码的方式，避免它的 option 与本项目冲突。
add_library(anomaly_json_schema_validator STATIC
    "${ANOMALY_THIRD_PARTY}/json-schema-validator/src/json-schema-draft7.json.cpp"
    "${ANOMALY_THIRD_PARTY}/json-schema-validator/src/json-uri.cpp"
    "${ANOMALY_THIRD_PARTY}/json-schema-validator/src/json-validator.cpp"
    "${ANOMALY_THIRD_PARTY}/json-schema-validator/src/json-patch.cpp"
    "${ANOMALY_THIRD_PARTY}/json-schema-validator/src/smtp-address-validator.cpp")
target_include_directories(anomaly_json_schema_validator
    PUBLIC "${ANOMALY_THIRD_PARTY}/json-schema-validator/src")
target_link_libraries(anomaly_json_schema_validator PUBLIC anomaly_json)
# 该库需要 C++17 以上；nlohmann 的 NLOHMANN_JSON_NAMESPACE 默认配置即可。
set_target_properties(anomaly_json_schema_validator PROPERTIES CXX_STANDARD 20)

# blake3：可移植 C 实现。关闭所有 SIMD 派发，只留 portable 路径——macOS arm64
# 上 BLAKE3 有 NEON 实现，但根构建图在 Windows 上就是这么配的；保持与 Windows
# 产物一致的哈希输入输出比多榨一点性能重要（哈希值要跨平台一致）。
add_library(anomaly_blake3 STATIC
    "${ANOMALY_THIRD_PARTY}/blake3/BLAKE3-1.3.1/c/blake3.c"
    "${ANOMALY_THIRD_PARTY}/blake3/BLAKE3-1.3.1/c/blake3_dispatch.c"
    "${ANOMALY_THIRD_PARTY}/blake3/BLAKE3-1.3.1/c/blake3_portable.c")
target_include_directories(anomaly_blake3 PUBLIC "${ANOMALY_THIRD_PARTY}/blake3/BLAKE3-1.3.1/c")
target_compile_definitions(anomaly_blake3 PRIVATE
    BLAKE3_NO_SSE2 BLAKE3_NO_SSE41 BLAKE3_NO_AVX2 BLAKE3_NO_AVX512 BLAKE3_USE_NEON=0)

# miniz：单文件 ZIP 实现。
add_library(anomaly_miniz STATIC "${ANOMALY_THIRD_PARTY}/miniz/miniz.c")
target_include_directories(anomaly_miniz PUBLIC "${ANOMALY_THIRD_PARTY}/miniz")
target_compile_options(anomaly_miniz PRIVATE -w)

# ---------------------------------------------------------------------------
# 平台层：macOS 实现（src/platform/macos/），与 src/platform/windows/ 逐符号对应。
# ---------------------------------------------------------------------------

add_library(ue5mem_memory STATIC
    src/platform/macos/memory.cpp
    src/platform/windows/pattern.cpp)
target_include_directories(ue5mem_memory PUBLIC include)
# 让 src/platform/macos/memory.hpp 遮蔽 include/memory.hpp：同名头，但前者是
# macOS 实现声明的唯一定义处。放在 include 之前是关键。
target_include_directories(ue5mem_memory PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")

add_library(anomaly_platform_macos STATIC
    src/platform/macos/module.cpp
    src/platform/macos/remote_thread.cpp
    src/platform/macos/privilege_agent_client.cpp
    src/platform/macos/thread.cpp
    src/platform/macos/file.cpp
    src/platform/macos/time.cpp
    src/platform/macos/registry.cpp)
target_include_directories(anomaly_platform_macos PUBLIC
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_link_libraries(anomaly_platform_macos PUBLIC anomaly_json)

add_library(anomaly_internal_memory_services STATIC
    src/platform/windows/module_memory_service.cpp
    src/platform/windows/pattern_service.cpp)
target_include_directories(anomaly_internal_memory_services PUBLIC
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_link_libraries(anomaly_internal_memory_services PUBLIC ue5mem_memory)

# ---------------------------------------------------------------------------
# 服务层
# ---------------------------------------------------------------------------

# 嵌入式图像资源（header logo 与 esc 菜单 logo）同样在 configure 期从 PNG 生成。
file(TO_CMAKE_PATH "${CMAKE_SOURCE_DIR}/logo-header.png" ANOMALY_PLATFORM_LOGO_PATH)
file(TO_CMAKE_PATH "${CMAKE_SOURCE_DIR}/logo.png" ANOMALY_ESC_MENU_LOGO_PATH)
file(READ "${ANOMALY_PLATFORM_LOGO_PATH}" ANOMALY_PLATFORM_LOGO_HEX HEX)
file(READ "${ANOMALY_ESC_MENU_LOGO_PATH}" ANOMALY_ESC_MENU_LOGO_HEX HEX)
string(REGEX REPLACE "([0-9a-f][0-9a-f])" "0x\\1,"
    ANOMALY_PLATFORM_LOGO_BYTES "${ANOMALY_PLATFORM_LOGO_HEX}")
string(REGEX REPLACE "([0-9a-f][0-9a-f])" "0x\\1,"
    ANOMALY_ESC_MENU_LOGO_BYTES "${ANOMALY_ESC_MENU_LOGO_HEX}")
string(LENGTH "${ANOMALY_PLATFORM_LOGO_HEX}" ANOMALY_PLATFORM_LOGO_HEX_LENGTH)
string(LENGTH "${ANOMALY_ESC_MENU_LOGO_HEX}" ANOMALY_ESC_MENU_LOGO_HEX_LENGTH)
math(EXPR ANOMALY_PLATFORM_LOGO_COUNT "${ANOMALY_PLATFORM_LOGO_HEX_LENGTH} / 2")
math(EXPR ANOMALY_ESC_MENU_LOGO_COUNT "${ANOMALY_ESC_MENU_LOGO_HEX_LENGTH} / 2")
file(MAKE_DIRECTORY "${GENERATED_DIR}/anomaly")
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/embedded_artwork.hpp.in"
    "${GENERATED_DIR}/anomaly/embedded_artwork.hpp" @ONLY)

# i18n 的嵌入式英文目录由 configure_file 从 locales/host/en-US.json 生成。这段
# 生成逻辑与 Windows 图相同（读 JSON、按定长切块写成 raw string 字面量），只是
# 落到本构建树的 GENERATED_DIR 里。
file(MAKE_DIRECTORY "${GENERATED_DIR}/anomaly")
file(READ "${CMAKE_SOURCE_DIR}/locales/host/en-US.json" ANOMALY_HOST_EN_US_CATALOG_JSON)
set(ANOMALY_HOST_EN_US_CATALOG_LITERALS "")
string(LENGTH "${ANOMALY_HOST_EN_US_CATALOG_JSON}" ANOMALY_HOST_EN_US_CATALOG_LENGTH)
set(ANOMALY_HOST_EN_US_CATALOG_OFFSET 0)
while(ANOMALY_HOST_EN_US_CATALOG_OFFSET LESS ANOMALY_HOST_EN_US_CATALOG_LENGTH)
    math(EXPR ANOMALY_HOST_EN_US_CATALOG_REMAINING
        "${ANOMALY_HOST_EN_US_CATALOG_LENGTH} - ${ANOMALY_HOST_EN_US_CATALOG_OFFSET}")
    if(ANOMALY_HOST_EN_US_CATALOG_REMAINING GREATER 8000)
        set(ANOMALY_HOST_EN_US_CATALOG_CHUNK_LENGTH 8000)
    else()
        set(ANOMALY_HOST_EN_US_CATALOG_CHUNK_LENGTH ${ANOMALY_HOST_EN_US_CATALOG_REMAINING})
    endif()
    string(SUBSTRING "${ANOMALY_HOST_EN_US_CATALOG_JSON}"
        ${ANOMALY_HOST_EN_US_CATALOG_OFFSET}
        ${ANOMALY_HOST_EN_US_CATALOG_CHUNK_LENGTH}
        ANOMALY_HOST_EN_US_CATALOG_CHUNK)
    string(APPEND ANOMALY_HOST_EN_US_CATALOG_LITERALS
        "    R\"anomaly_catalog(${ANOMALY_HOST_EN_US_CATALOG_CHUNK})anomaly_catalog\"\n")
    math(EXPR ANOMALY_HOST_EN_US_CATALOG_OFFSET
        "${ANOMALY_HOST_EN_US_CATALOG_OFFSET} + ${ANOMALY_HOST_EN_US_CATALOG_CHUNK_LENGTH}")
endwhile()
configure_file(
    "${CMAKE_SOURCE_DIR}/cmake/i18n_embedded_catalog.hpp.in"
    "${GENERATED_DIR}/anomaly/i18n_embedded_catalog.hpp"
    @ONLY)

add_library(anomaly_i18n STATIC src/i18n/i18n.cpp)
target_include_directories(anomaly_i18n PUBLIC include PRIVATE "${GENERATED_DIR}")
# 嵌入式 i18n 目录由 configure 期生成；Windows 图写进 GENERATED_DIR，macOS 图用仓库里
# 已提交的生成物。
target_include_directories(anomaly_i18n PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(anomaly_i18n PRIVATE anomaly_json "-framework CoreFoundation")

# config：Windows 版读 INI（GetPrivateProfileStringW）。macOS 侧尚无对应实现，
# 本阶段不构建（AnalyzerConfig 的加载随之缺失，见报告"未解决"）。

add_library(anomaly_structured_logger STATIC
    src/services/log_retention.cpp
    src/services/structured_logger.cpp)
target_include_directories(anomaly_structured_logger PUBLIC include)

# Windows 版基于 NT 原生文件语义（NtCreateFile/FileRenameInformationEx/重解析点），
# macOS 用 POSIX 等价实现（O_NOFOLLOW + fsync + rename），语义逐条对应。
add_library(anomaly_reliable_storage STATIC src/services/reliable_storage_macos.cpp)
target_include_directories(anomaly_reliable_storage PUBLIC include)

add_library(anomaly_semver STATIC src/plugin/semver.cpp)
target_include_directories(anomaly_semver PUBLIC include)

# ---------------------------------------------------------------------------
# 游戏层（与 UI 无关的部分）
# ---------------------------------------------------------------------------

add_library(anomaly_build_profile STATIC src/game/ue5/build_profile.cpp)
target_include_directories(anomaly_build_profile PUBLIC include)
target_include_directories(anomaly_build_profile PRIVATE ${ANOMALY_SCHEMA_INCLUDE_DIRS})
target_link_libraries(anomaly_build_profile
    PRIVATE anomaly_json anomaly_json_schema_validator ue5mem_memory)

add_library(anomaly_symbol_resolver STATIC src/game/ue5/symbol_resolver.cpp)
target_include_directories(anomaly_symbol_resolver PUBLIC include)
target_link_libraries(anomaly_symbol_resolver PUBLIC anomaly_internal_memory_services)
target_link_libraries(anomaly_symbol_resolver PRIVATE anomaly_build_profile anomaly_blake3)

add_library(anomaly_ue5_ftext STATIC src/game/ue5/ue5_ftext.cpp)
target_include_directories(anomaly_ue5_ftext PUBLIC include)
target_link_libraries(anomaly_ue5_ftext PUBLIC anomaly_symbol_resolver)

add_library(anomaly_ue5_bit_reader STATIC src/game/ue5/ue5_bit_reader.cpp)
target_include_directories(anomaly_ue5_bit_reader PUBLIC include)

add_library(anomaly_ue5_reflection_query STATIC src/game/ue5/ue5_reflection_query.cpp)
target_include_directories(anomaly_ue5_reflection_query PUBLIC include)
target_link_libraries(anomaly_ue5_reflection_query PUBLIC
    anomaly_symbol_resolver anomaly_ue5_ftext)

# ---------------------------------------------------------------------------
# macOS 注入后的内存探测/改写能力。
#
# 三个单元的分工：
#   ue5_rtti              —— 类名 <-> vtable 地址映射表（供类识别与按类 hook）
#   macos_memory_probe    —— 进程内读对象/读属性/写属性/写 ESP 通道
#   hook_macos            —— arm64 inline hook（dylib 内函数）+ vtable 槽 hook
#
# 为什么单独成 target 而不是并进 anomaly_core：这些能力只在「已注入游戏进程」
# 的上下文里有意义，测试程序和未来的 AuroraDrive 后端也要单独链接它们。
# ---------------------------------------------------------------------------

add_library(anomaly_ue5_rtti STATIC src/game/ue5/ue5_rtti.cpp)
target_include_directories(anomaly_ue5_rtti PUBLIC include)

add_library(anomaly_macos_memory_probe STATIC
    src/game/ue5/macos_memory_probe.cpp)
target_include_directories(anomaly_macos_memory_probe PUBLIC
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
# 不链 rt：macOS 没有独立 librt（shm_open/mmap 在 libSystem 里），
# 写 rt 会让链接阶段报 "library 'rt' not found"。
target_link_libraries(anomaly_macos_memory_probe PUBLIC
    ue5mem_memory anomaly_ue5_rtti)

add_library(anomaly_hook_macos STATIC
    src/hook/macos/arm64_backend.cpp
    src/hook/macos/vtable_hook.cpp
    src/hook/macos/vtable_slot_backend.cpp
    src/hook/macos/class_hook_adapter.cpp
    # Variant A 注入跳板的**构造器**（只造字节，不碰进程）。跨进程的挂起/改寄存器
    # 是 Stage 2 的 `RunDlopen`，本文件刻意不实现；放进本 target 是因为它与
    # arm64 后端共享同一套「arm64 指令字 + 手工映射」的假设。
    src/hook/macos/inject_trampoline.cpp)
target_include_directories(anomaly_hook_macos PUBLIC include)
target_compile_options(anomaly_hook_macos PRIVATE -Wall -Wextra -Werror)
target_link_libraries(anomaly_hook_macos PUBLIC anomaly_hook_manager anomaly_ue5_rtti)

# ---------------------------------------------------------------------------
# 内存探测模块的自检可执行文件。
#
# Local fixture targets are opt-in and their sources remain under .local/.
#
# 【为什么显式指定编译器】见文件开头的工具链说明。这里再对 target 显式设一次
# CMAKE_CXX_COMPILER 是无效的（编译器在 project() 阶段已确定），所以真正的保障
# 来自 preset；此处只确保包含路径与 SDK 指向 CLT，不引入第二套工具链假设。
# ---------------------------------------------------------------------------
if(ANOMALY_BUILD_TEST_FIXTURES AND EXISTS "${CMAKE_SOURCE_DIR}/.local/macos_probe_selftest/main.cpp")
add_executable(anomaly_probe_selftest .local/macos_probe_selftest/main.cpp)
target_include_directories(anomaly_probe_selftest PRIVATE
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_compile_options(anomaly_probe_selftest PRIVATE -Wall -Wextra -Werror)
set_target_properties(anomaly_probe_selftest PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_link_libraries(anomaly_probe_selftest PRIVATE
    anomaly_macos_memory_probe ue5mem_memory)
target_link_options(anomaly_probe_selftest PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")
endif()

# ---------------------------------------------------------------------------
# 独立内存读取工具 anomaly-inspect（对应 Windows 图的 anomaly_inspect）。
#
# 【为什么需要】root 下按 PID 直接读游戏进程内存，供手工核对偏移/指针链。
# Windows 版是 OpenProcess + ReadProcessMemory；macOS 版是 task_for_pid +
# mach_vm_read_overwrite。两者命令行与 JSON 输出保持一致，但实现不能共用：
# Windows.h 与对应 API 在 macOS 上不存在，而 macOS 的 OpenProcess 只能取
# 自身进程。因此这里单独编一个可执行文件，只依赖 libSystem（mach 接口）。
#
# 【输出位置】放到构建树根目录，与 Windows 版 `anomaly-inspect` 的使用习惯
# 一致（build-macos/anomaly-inspect）。
# ---------------------------------------------------------------------------
add_executable(anomaly_inspect_macos apps/macos_inspect/main.cpp)
set_target_properties(anomaly_inspect_macos PROPERTIES
    OUTPUT_NAME "anomaly-inspect"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_compile_options(anomaly_inspect_macos PRIVATE -Wall -Wextra -Werror)
target_link_options(anomaly_inspect_macos PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")

# ---------------------------------------------------------------------------
# macOS 静态预检 + 启动时 DYLD 装载。attach 保留只读诊断入口；RunDlopen 未启用。
#
# 【为什么把 inject_macos 编成库而不接进流程】它的 LC_LOAD_DYLIB + 重签路径会
# 改 CDHash、令 TCC 授权失效，是用户明令禁止的操作。这里只把它作为"可用的库"
# （预检/状态/还原能力可被复核与复用），不在任何启动/注入流程里调用它。
# ---------------------------------------------------------------------------
add_library(anomaly_inject_macos STATIC src/launcher/inject_macos.cpp)
target_include_directories(anomaly_inject_macos PUBLIC include)
target_compile_options(anomaly_inject_macos PRIVATE -Wall -Wextra -Werror)

add_executable(anomaly_attach_macos apps/macos_attach/main.cpp)
set_target_properties(anomaly_attach_macos PROPERTIES
    OUTPUT_NAME "anomaly-attach"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_include_directories(anomaly_attach_macos PRIVATE
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_compile_options(anomaly_attach_macos PRIVATE -Wall -Wextra -Werror)
target_link_libraries(anomaly_attach_macos PRIVATE
    anomaly_inject_macos anomaly_platform_macos)
target_link_options(anomaly_attach_macos PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")

add_executable(anomaly_launch_macos apps/macos_launch/main.cpp)
set_target_properties(anomaly_launch_macos PROPERTIES
    OUTPUT_NAME "anomaly-launch"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_compile_options(anomaly_launch_macos PRIVATE -Wall -Wextra -Werror)
target_link_libraries(anomaly_launch_macos PRIVATE
    "-framework CoreFoundation" "-framework Security")
target_link_options(anomaly_launch_macos PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")

# ---------------------------------------------------------------------------
# Win32 兼容层合同测试：文件 IO / 线程进程锁 / 目录虚拟内存 / 挂起计数。
# 与 anomaly_probe_selftest 一样是“跑一次、返回非零即失败”的独立可执行文件。
# 链接 anomaly_platform_macos 是为了让 OpenThread/SuspendThread/ResumeThread
# 走真实的平台层实现，而不是只验证头文件里的声明。
# ---------------------------------------------------------------------------
if(ANOMALY_BUILD_TEST_FIXTURES AND EXISTS "${CMAKE_SOURCE_DIR}/.local/win32_compat_contract_test/main.cpp")
add_executable(anomaly_win32_compat_contract_test .local/win32_compat_contract_test/main.cpp)
target_include_directories(anomaly_win32_compat_contract_test PRIVATE
    include "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_compile_options(anomaly_win32_compat_contract_test PRIVATE -Wall -Wextra -Werror)
set_target_properties(anomaly_win32_compat_contract_test PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_link_libraries(anomaly_win32_compat_contract_test PRIVATE
    anomaly_platform_macos ue5mem_memory)
target_link_options(anomaly_win32_compat_contract_test PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")
endif()

# ---------------------------------------------------------------------------
# ESP 写端插件。
#
# esp_writer.cpp 导出的是 Anomaly 插件 ABI（AnomalyPluginGetDescriptor + Load/
# Start/Stop/Unload），不是普通库，所以是 SHARED 而不是 STATIC。它只依赖 SDK
# 头（include/anomaly/sdk/），不依赖宿主内部实现——这正是插件边界的验证点。
#
# 产物命名遵循插件约定：plugin.dylib（Windows 图上是 plugin.dll）。
# ---------------------------------------------------------------------------
add_library(anomaly_esp_writer SHARED src/game/ue5/esp_writer.cpp)
target_include_directories(anomaly_esp_writer PRIVATE include)
target_compile_options(anomaly_esp_writer PRIVATE -Wall -Wextra -Werror)
# 产物落到与 manifest 同名的目录：manifest 里 entry = "plugin.dylib"，
# 宿主按插件包目录查找，所以输出目录必须与包名 EspWriter 一致。
#
# 【目录与内建插件同一处】宿主扫的是 runtime_root/plugins（runtime_root =
# <ModuleDirectory>/Anomaly），不是构建树根。放在 ${CMAKE_BINARY_DIR}/plugins 的包
# 永远不会被 DiscoverPluginCatalog 看见，因此这里与下方 anomaly_add_macos_plugin
# 使用同一个 runtime 插件目录。
set_target_properties(anomaly_esp_writer PROPERTIES
    OUTPUT_NAME "plugin"
    PREFIX ""
    SUFFIX ".dylib"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin/Anomaly/plugins/EspWriter")
target_link_options(anomaly_esp_writer PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")

# 插件包不只包含 dylib。宿主（PluginCatalog::DiscoverPluginCatalog）按
# <包目录>/manifest.json 发现插件，缺它整个包被判非法（issues: manifest-read）。
# locales/ 是 AGENTS.md 强制的本地化目录，也随包发布。
# 这三条必须跟着 target 走，否则构建产物"看起来有 dylib"却永远加载不上。
add_custom_command(TARGET anomaly_esp_writer POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_SOURCE_DIR}/plugins/EspWriter/manifest.json"
            "${CMAKE_BINARY_DIR}/bin/Anomaly/plugins/EspWriter/manifest.json"
    COMMAND ${CMAKE_COMMAND} -E copy_directory
            "${CMAKE_CURRENT_SOURCE_DIR}/plugins/EspWriter/locales"
            "${CMAKE_BINARY_DIR}/bin/Anomaly/plugins/EspWriter/locales"
    COMMENT "Staging EspWriter plugin package (manifest + locales)")


# ---------------------------------------------------------------------------
# 内建插件（macOS）：第一批 13 个（7 个常驻 + 6 个测试包）。
#
# 【为什么不用根构建图的 anomaly_add_plugin】那个 helper 承载的是 Windows 图的包
# 语义：产物 plugin.dll、Anomaly/plugins 安装组件。本文件不产出安装组件（全文件
# 没有 install()），GameRuntime/TestPlugins 的划分在这里没有承载物，所以 macOS 用
# 下面这张显式的图：target 定义与包语义（dylib + manifest + 资源目录）由 helper
# 自己保证，构建时机与 Windows 保持一致。
#
# 【TEST_PLUGIN 语义与 Windows 对齐】Windows 图用 `option(ANOMALY_BUILD_TEST_PLUGINS …)`
# 控制开发者测试包：默认 OFF、不构建，打开后才构建。这个 option 定义在根
# CMakeLists 的 APPLE 分流 `return()` 之后，macOS 图里读不到，所以在下方单独声明
# 同名 option，helper 的 TEST_PLUGIN 分支据此 `return()`。默认关闭时这些包连
# target 都不存在，与 Windows 的「默认不构建」逐条一致。
#
# 【target 名沿用 Windows 图】anomaly_builtin_<snake>，与根 CMakeLists 里的注册逐条
# 对应（含 anomaly_builtin_nte_navigation 对应包 NteNavmeshDemo 这种包名与 target
# 不同名的历史情况），便于两张图对照与后续批量移植。
# ---------------------------------------------------------------------------
option(ANOMALY_BUILD_TEST_PLUGINS
    "Build and install the developer test plugin packages" OFF)

function(anomaly_add_macos_plugin target)
    set(options TEST_PLUGIN)
    set(oneValueArgs MANIFEST PACKAGE_NAME)
    set(multiValueArgs SOURCES LINK_LIBRARIES)
    cmake_parse_arguments(ANOMALY "${options}" "${oneValueArgs}" "${multiValueArgs}" ${ARGN})
    # 与根构建图 anomaly_add_plugin 的首个分支同一语义：开关 OFF 时整包不构建，
    # 连 target 都不创建，因此不会有任何东西依赖到不存在的 target。
    if(ANOMALY_TEST_PLUGIN AND NOT ANOMALY_BUILD_TEST_PLUGINS)
        return()
    endif()
    if(NOT ANOMALY_SOURCES)
        message(FATAL_ERROR "anomaly_add_macos_plugin(${target}) requires SOURCES")
    endif()
    if(NOT ANOMALY_MANIFEST)
        message(FATAL_ERROR "anomaly_add_macos_plugin(${target}) requires MANIFEST")
    endif()
    if(NOT ANOMALY_PACKAGE_NAME)
        set(ANOMALY_PACKAGE_NAME "${target}")
    endif()
    set(anomaly_manifest "${CMAKE_CURRENT_SOURCE_DIR}/${ANOMALY_MANIFEST}")
    if(NOT EXISTS "${anomaly_manifest}")
        message(FATAL_ERROR "plugin manifest does not exist: ${anomaly_manifest}")
    endif()
    get_filename_component(anomaly_package_source_directory "${anomaly_manifest}" DIRECTORY)
    # 包目录必须落在宿主实际扫描的位置：Core 的 runtime_root 是
    # <ModuleDirectory>/Anomaly（macOS 上即 build-macos/bin/Anomaly），
    # AnalyzerConfig::plugin_directory 默认 "plugins"，于是宿主扫的是
    # runtime_root/plugins。Windows 图把包 install 到 `Anomaly/plugins/<包名>`
    # （cmake/sdk/AnomalyPlugin.cmake:122），这正是同一个布局，这里直接对齐，
    # 不再经过 install（本图没有 install 阶段）。
    #
    # 【为什么不能留在 ${CMAKE_BINARY_DIR}/plugins】宿主扫的是 runtime_root 下的
    # plugins，不是构建树根。落在根上的包永远不会被 DiscoverPluginCatalog 看见，
    # 表现为 plugin_host=ready count=0 而目录里"明明有 dylib"。
    set(anomaly_package_directory "${CMAKE_BINARY_DIR}/bin/Anomaly/plugins/${ANOMALY_PACKAGE_NAME}")

    add_library(${target} SHARED ${ANOMALY_SOURCES})
    # 插件只允许依赖 SDK 头（include/anomaly/sdk/），这正是插件边界的验证点；
    # 需要 nlohmann 这类第三方头的包通过 LINK_LIBRARIES 显式声明，不靠全局 include。
    target_link_libraries(${target} PRIVATE anomaly_sdk ${ANOMALY_LINK_LIBRARIES})
    # 插件源码之间存在 "plugins/<名>/<头>" 这种仓库根相对引用（ModelScale 就是），
    # 与根构建图给 ANOMALY_BUILTIN_PLUGIN_TARGETS 统一加 ${CMAKE_SOURCE_DIR} 同因。
    target_include_directories(${target} PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    # 根构建图给插件的是 /W4（只看不拦），不是 /WX。这里对齐语义：警告照常输出，
    # 但不把插件代码里的既有警告升级成构建失败——那是源码治理范围，不是移植范围。
    target_compile_options(${target} PRIVATE -Wall -Wextra)
    set_target_properties(${target} PROPERTIES
        OUTPUT_NAME "plugin"
        PREFIX ""
        SUFFIX ".dylib"
        LIBRARY_OUTPUT_DIRECTORY "${anomaly_package_directory}")
    target_link_options(${target} PRIVATE
        "-isysroot${ANOMALY_MACOS_SYSROOT}")

    # manifest 的 entry 在源码里写死 "plugin.dll"（Windows 图共用同一份），这里产出的是
    # plugin.dylib；宿主按 manifest 声明的文件名在包目录里打开入口，名字对不上整包会被判
    # 非法（package-* 问题）。改写只发生在构建树的包目录，源码 manifest 保持 .dll 不动。
    add_custom_command(TARGET ${target} POST_BUILD
        COMMAND "${CMAKE_COMMAND}"
                "-DANOMALY_MANIFEST_SOURCE=${anomaly_manifest}"
                "-DANOMALY_MANIFEST_DESTINATION=$<TARGET_FILE_DIR:${target}>/manifest.json"
                -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/anomaly_macos_plugin_manifest.cmake"
        COMMENT "Staging ${ANOMALY_PACKAGE_NAME} manifest (entry -> plugin.dylib)")
    # locales/assets/profile 与 manifest 同级：locales 是 AGENTS.md 强制的本地化目录，
    # profile 是插件兼容数据。profile 先清目录再拷贝，否则删掉的 profile 文件会残留成
    # 旧副本继续被宿主读到（与根构建图的 anomaly_add_plugin 同一处理）。
    foreach(anomaly_resource_directory IN ITEMS locales assets profile)
        if(NOT EXISTS "${anomaly_package_source_directory}/${anomaly_resource_directory}")
            continue()
        endif()
        if(anomaly_resource_directory STREQUAL "profile")
            add_custom_command(TARGET ${target} POST_BUILD
                COMMAND "${CMAKE_COMMAND}" -E rm -rf
                        "$<TARGET_FILE_DIR:${target}>/profile"
                VERBATIM)
        endif()
        add_custom_command(TARGET ${target} POST_BUILD
            COMMAND "${CMAKE_COMMAND}" -E copy_directory
                    "${anomaly_package_source_directory}/${anomaly_resource_directory}"
                    "$<TARGET_FILE_DIR:${target}>/${anomaly_resource_directory}"
            VERBATIM)
    endforeach()
endfunction()

anomaly_add_macos_plugin(anomaly_builtin_camera_blur_fix
    SOURCES plugins/CameraBlurFix/plugin.cpp
    MANIFEST plugins/CameraBlurFix/manifest.json
    PACKAGE_NAME CameraBlurFix)

# EquipmentManager 是 Windows 图里的内建插件，这里先只把平台外壳接入 macOS
# 构建图：Profile 布局数值与 arm64 对象注册表解码仍由后续任务处理。
anomaly_add_macos_plugin(anomaly_builtin_equipment_manager
    SOURCES
        plugins/EquipmentManager/plugin.cpp
        plugins/EquipmentManager/operations.cpp
        plugins/EquipmentManager/game_bridge.cpp
        plugins/EquipmentManager/algorithm.cpp
        plugins/EquipmentManager/algorithm_multi.cpp
        plugins/EquipmentManager/algorithm_blueprint.cpp
        plugins/EquipmentManager/algorithm_rewind.cpp
        plugins/EquipmentManager/workspace_store.cpp
        plugins/EquipmentManager/account_archive.cpp
        plugins/EquipmentManager/avatar_images.cpp
        plugins/EquipmentManager/character_math.cpp
        plugins/EquipmentManager/progression_math.cpp
        plugins/EquipmentManager/warehouse_rules.cpp
        plugins/EquipmentManager/reference_stamina_model.cpp
        plugins/EquipmentManager/recommended_weights.cpp
        plugins/EquipmentManager/char_channel.hpp
        plugins/EquipmentManager/char_shm_writer.hpp
        plugins/EquipmentManager/char_attr_probe.hpp
    MANIFEST plugins/EquipmentManager/manifest.json
    PACKAGE_NAME EquipmentManager
    LINK_LIBRARIES anomaly_json anomaly_miniz sqlite3 "-framework Security")
# DamageDashboard 已归档，与 Windows 一致：根 CMakeLists 不再注册它
# （CMakeLists.txt:1781 的注释、plugins/DamageDashboard/ARCHIVED.md），macOS 图同样
# 不注册，因此不构建、不产出包。
anomaly_add_macos_plugin(anomaly_builtin_map_spawn_exporter TEST_PLUGIN
    SOURCES plugins/MapSpawnExporter/plugin.cpp
    MANIFEST plugins/MapSpawnExporter/manifest.json
    PACKAGE_NAME MapSpawnExporter)
anomaly_add_macos_plugin(anomaly_builtin_mod_name_export TEST_PLUGIN
    SOURCES plugins/ModNameExport/plugin.cpp
    MANIFEST plugins/ModNameExport/manifest.json
    PACKAGE_NAME ModNameExport
    LINK_LIBRARIES anomaly_json)
anomaly_add_macos_plugin(anomaly_builtin_model_scale
    SOURCES plugins/ModelScale/plugin.cpp
    MANIFEST plugins/ModelScale/manifest.json
    PACKAGE_NAME ModelScale)
anomaly_add_macos_plugin(anomaly_builtin_nte_free_fly
    SOURCES plugins/NteFreeFly/plugin.cpp
    MANIFEST plugins/NteFreeFly/manifest.json
    PACKAGE_NAME NteFreeFly)
anomaly_add_macos_plugin(anomaly_builtin_nte_movement_hold TEST_PLUGIN
    SOURCES plugins/NteMovementHold/plugin.cpp
    MANIFEST plugins/NteMovementHold/manifest.json
    PACKAGE_NAME NteMovementHold)
anomaly_add_macos_plugin(anomaly_builtin_nte_navigation TEST_PLUGIN
    SOURCES plugins/NteNavmeshDemo/plugin.cpp
    MANIFEST plugins/NteNavmeshDemo/manifest.json
    PACKAGE_NAME NteNavmeshDemo)
anomaly_add_macos_plugin(anomaly_builtin_nte_pickup_demo TEST_PLUGIN
    SOURCES plugins/NtePickupDemo/plugin.cpp
    MANIFEST plugins/NtePickupDemo/manifest.json
    PACKAGE_NAME NtePickupDemo)
anomaly_add_macos_plugin(anomaly_builtin_nte_position
    SOURCES plugins/NtePosition/plugin.cpp
    MANIFEST plugins/NtePosition/manifest.json
    PACKAGE_NAME NtePosition)
# SkinChanger 是这批里唯一多实现文件的包（与根构建图的 6 个源文件一致）。
#
# 【暂不参与默认构建】它当前编译不过，原因在源码而不在构建图：5 个 .cpp 无条件
# `#include <Windows.h>`，而且其中 4 个用了 MSVC 专有的 SEH（`__try` /
# `__except(EXCEPTION_EXECUTE_HANDLER)`）与 `__fastcall`，另有一批
# `std::atomic<std::shared_ptr<T>>`（libc++ 未提供该特化）。clang 在 arm64 macOS 上
# 直接报 `use of undeclared identifier '__try'`——把 Windows.h 换成仓库的
# win32_compat.hpp 之后仍然在这里失败，所以不是补一个 include 能解决的，属于要单独
# 一批修的源码可移植性问题。
#
# 为什么不直接删掉注册：target 保留在构建图里，失败原因可随时用
# `--target anomaly_builtin_skin_changer` 复现；而默认 `cmake --build --preset
# macos-arm64` 是所有人共用的命令，不能因为一个已知待修的插件而整体变红。
anomaly_add_macos_plugin(anomaly_builtin_skin_changer
    SOURCES
        plugins/SkinChanger/plugin.cpp
        plugins/SkinChanger/cosmetics.cpp
        plugins/SkinChanger/awakening.cpp
        plugins/SkinChanger/plates.cpp
        plugins/SkinChanger/vehicle.cpp
        plugins/SkinChanger/hud_theme.cpp
    MANIFEST plugins/SkinChanger/manifest.json
    PACKAGE_NAME SkinChanger)
set_target_properties(anomaly_builtin_skin_changer PROPERTIES
    EXCLUDE_FROM_ALL TRUE
    # CMake 在 generate 阶段就会创建 target 的输出目录。如果它指向宿主扫描的
    # bin/Anomaly/plugins，构建图里就会多出一个"空包目录"，被 DiscoverPluginCatalog
    # 扫到后记成 manifest-read 错误，污染插件列表。因此这个待修 target 的输出留在
    # 不被扫描的路径下，修好后连同 EXCLUDE_FROM_ALL 一起移除即可。
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/plugins-unbuilt/SkinChanger")
anomaly_add_macos_plugin(anomaly_builtin_teleport_landmarks_probe TEST_PLUGIN
    SOURCES plugins/TeleportLandmarksProbe/plugin.cpp
    MANIFEST plugins/TeleportLandmarksProbe/manifest.json
    PACKAGE_NAME TeleportLandmarksProbe)
anomaly_add_macos_plugin(anomaly_builtin_training_dummy
    SOURCES plugins/TrainingDummy/plugin.cpp
    MANIFEST plugins/TrainingDummy/manifest.json
    PACKAGE_NAME TrainingDummy)
anomaly_add_macos_plugin(anomaly_builtin_wallet_collector
    SOURCES plugins/WalletCollector/plugin.cpp
    MANIFEST plugins/WalletCollector/manifest.json
    PACKAGE_NAME WalletCollector)


# ---------------------------------------------------------------------------
# 插件与仓库层（与 UI 无关的部分）
# ---------------------------------------------------------------------------

add_library(anomaly_plugin_manifest STATIC src/plugin/plugin_manifest.cpp)
target_include_directories(anomaly_plugin_manifest PUBLIC include)
target_include_directories(anomaly_plugin_manifest PRIVATE ${ANOMALY_SCHEMA_INCLUDE_DIRS})
target_link_libraries(anomaly_plugin_manifest PRIVATE
    anomaly_json anomaly_json_schema_validator)

add_library(anomaly_plugin_profile STATIC src/plugin/plugin_profile.cpp)
target_include_directories(anomaly_plugin_profile PUBLIC include)
target_include_directories(anomaly_plugin_profile PRIVATE ${ANOMALY_SCHEMA_INCLUDE_DIRS})
target_link_libraries(anomaly_plugin_profile PRIVATE
    anomaly_json anomaly_json_schema_validator anomaly_reliable_storage)

add_library(anomaly_plugin_compatibility STATIC src/plugin/plugin_compatibility.cpp)
target_include_directories(anomaly_plugin_compatibility PUBLIC include)
target_link_libraries(anomaly_plugin_compatibility PUBLIC anomaly_plugin_manifest)

add_library(anomaly_plugin_package STATIC src/plugin/plugin_package.cpp)
target_include_directories(anomaly_plugin_package PUBLIC include)
target_link_libraries(anomaly_plugin_package PUBLIC anomaly_plugin_compatibility)

add_library(anomaly_artifact_crypto STATIC src/repository/artifact_crypto.cpp)
target_include_directories(anomaly_artifact_crypto PUBLIC include)
target_link_libraries(anomaly_artifact_crypto PRIVATE
    "-framework Security" "-framework CoreFoundation")

add_library(anomaly_artifact_bundle STATIC src/repository/artifact_bundle.cpp)
target_include_directories(anomaly_artifact_bundle PUBLIC include)
target_link_libraries(anomaly_artifact_bundle PUBLIC
    anomaly_artifact_crypto anomaly_plugin_package)

add_library(anomaly_repository_index STATIC src/repository/repository_index.cpp)
target_include_directories(anomaly_repository_index PUBLIC include)
target_include_directories(anomaly_repository_index PRIVATE ${ANOMALY_SCHEMA_INCLUDE_DIRS})
target_link_libraries(anomaly_repository_index PRIVATE
    anomaly_json anomaly_json_schema_validator)

add_library(anomaly_repository_configuration STATIC
    src/repository/repository_configuration.cpp)
target_include_directories(anomaly_repository_configuration PUBLIC include)
target_include_directories(anomaly_repository_configuration PRIVATE ${ANOMALY_SCHEMA_INCLUDE_DIRS})
target_link_libraries(anomaly_repository_configuration PRIVATE
    anomaly_json anomaly_json_schema_validator)

add_library(anomaly_plugin_list STATIC src/repository/plugin_list.cpp)
target_include_directories(anomaly_plugin_list PUBLIC include)
target_link_libraries(anomaly_plugin_list PRIVATE anomaly_json)

add_library(anomaly_plugin_repository_config STATIC
    src/repository/plugin_repository_config.cpp)
target_include_directories(anomaly_plugin_repository_config PUBLIC include)
target_link_libraries(anomaly_plugin_repository_config PRIVATE anomaly_json)

add_library(anomaly_repository_policy STATIC src/repository/repository_policy.cpp)
target_include_directories(anomaly_repository_policy PUBLIC include)
target_include_directories(anomaly_repository_policy PRIVATE ${ANOMALY_SCHEMA_INCLUDE_DIRS})
target_link_libraries(anomaly_repository_policy PRIVATE
    anomaly_json anomaly_json_schema_validator anomaly_artifact_crypto)

add_library(anomaly_update_transaction STATIC src/repository/update_transaction.cpp)
target_include_directories(anomaly_update_transaction PUBLIC include)
target_link_libraries(anomaly_update_transaction PUBLIC anomaly_json)

add_library(anomaly_repository_network STATIC src/repository/repository_network.cpp)
target_include_directories(anomaly_repository_network PUBLIC include)
# 系统自带 libcurl（SDK 里就有头，链接 -lcurl 到系统 dylib）。
target_link_libraries(anomaly_repository_network PRIVATE
    curl "-framework CoreFoundation")

add_library(anomaly_repository_coordinator STATIC
    src/repository/repository_coordinator.cpp)
target_include_directories(anomaly_repository_coordinator PUBLIC include)
target_link_libraries(anomaly_repository_coordinator PUBLIC
    anomaly_repository_index anomaly_repository_configuration
    anomaly_plugin_list anomaly_plugin_repository_config
    anomaly_repository_policy anomaly_repository_network
    anomaly_update_transaction anomaly_artifact_bundle)

# ---------------------------------------------------------------------------
# Runtime 内核（不含 UI）
# ---------------------------------------------------------------------------

add_library(anomaly_dispatcher STATIC src/runtime/dispatcher.cpp)
target_include_directories(anomaly_dispatcher PUBLIC include)

add_library(anomaly_runtime_dispatchers STATIC src/runtime/runtime_dispatchers.cpp)
target_include_directories(anomaly_runtime_dispatchers PUBLIC include)
target_link_libraries(anomaly_runtime_dispatchers PUBLIC anomaly_dispatcher)

add_library(anomaly_runtime_kernel STATIC src/runtime/runtime_session.cpp)
target_include_directories(anomaly_runtime_kernel PUBLIC include)
target_link_libraries(anomaly_runtime_kernel PUBLIC anomaly_runtime_dispatchers)

add_library(anomaly_service_graph STATIC src/runtime/service_graph.cpp)
target_include_directories(anomaly_service_graph PUBLIC include)



# ---------------------------------------------------------------------------
# Core 依赖的其余子系统（只收macOS编译通过的部分）
# ---------------------------------------------------------------------------

add_library(anomaly_plugin_manager STATIC src/plugin/plugin_manager.cpp)
target_include_directories(anomaly_plugin_manager PUBLIC include)
target_link_libraries(anomaly_plugin_manager PUBLIC
    anomaly_plugin_manifest anomaly_plugin_profile anomaly_plugin_compatibility
    anomaly_plugin_package anomaly_structured_logger anomaly_i18n
    anomaly_semver anomaly_json anomaly_safe_zip anomaly_reliable_storage)

add_library(anomaly_safe_zip STATIC src/repository/safe_zip.cpp)
target_include_directories(anomaly_safe_zip PUBLIC include "${ANOMALY_THIRD_PARTY}/miniz")
target_link_libraries(anomaly_safe_zip PRIVATE anomaly_miniz)

add_library(anomaly_pak_mod_catalog STATIC src/game/nte/pak_mod_catalog.cpp)
target_include_directories(anomaly_pak_mod_catalog PUBLIC include)
target_link_libraries(anomaly_pak_mod_catalog PRIVATE anomaly_json)

add_library(anomaly_pak_mod_runtime STATIC src/runtime/pak_mod_runtime.cpp)
target_include_directories(anomaly_pak_mod_runtime PUBLIC include)
target_link_libraries(anomaly_pak_mod_runtime PUBLIC
    anomaly_pak_mod_catalog anomaly_reliable_storage anomaly_json)

add_library(anomaly_ue5_mod_compatibility STATIC src/game/ue5/ue5_mod_compatibility.cpp)
target_include_directories(anomaly_ue5_mod_compatibility PUBLIC include)
target_link_libraries(anomaly_ue5_mod_compatibility PUBLIC
    anomaly_blake3 anomaly_miniz anomaly_ue5_reflection_query)

add_library(anomaly_ue5_pak STATIC src/game/ue5/ue5_pak.cpp)
target_include_directories(anomaly_ue5_pak PUBLIC include)
target_link_libraries(anomaly_ue5_pak PUBLIC
    anomaly_symbol_resolver anomaly_ue5_ftext anomaly_build_profile
    anomaly_ue5_mod_compatibility)

add_library(anomaly_ue5_network_profile STATIC src/game/ue5/ue5_network_profile.cpp)
target_include_directories(anomaly_ue5_network_profile PUBLIC include)
target_link_libraries(anomaly_ue5_network_profile PUBLIC anomaly_symbol_resolver)

add_library(anomaly_ue5_object_lookup STATIC src/game/ue5/ue5_object_lookup.cpp)
target_include_directories(anomaly_ue5_object_lookup PUBLIC include)
target_link_libraries(anomaly_ue5_object_lookup PUBLIC anomaly_ue5_reflection_query)

add_library(anomaly_ue5_assets STATIC src/game/ue5/ue5_assets.cpp)
target_include_directories(anomaly_ue5_assets PUBLIC include)
target_link_libraries(anomaly_ue5_assets PUBLIC anomaly_ue5_object_lookup)


# 适配器服务注册表与 IPC：纯逻辑，与平台无关。
add_library(anomaly_adapter_services STATIC src/game/ue5/adapter_service_registry.cpp)
target_include_directories(anomaly_adapter_services PUBLIC include)

add_library(anomaly_scoped_platform STATIC src/plugin/scoped_platform_services.cpp)
target_include_directories(anomaly_scoped_platform PUBLIC include)
target_link_libraries(anomaly_scoped_platform PUBLIC anomaly_plugin_manifest anomaly_json anomaly_json_schema_validator)

add_library(anomaly_ipc_registry STATIC src/plugin/ipc_registry.cpp)
target_include_directories(anomaly_ipc_registry PUBLIC include)

# 插件存储与策略：文件系统 + JSON 逻辑，已确认在 macOS 可编译。
add_library(anomaly_plugin_shadow_store STATIC src/plugin/plugin_shadow_store.cpp)
target_include_directories(anomaly_plugin_shadow_store PUBLIC include)
target_link_libraries(anomaly_plugin_shadow_store PRIVATE anomaly_json)

add_library(anomaly_plugin_capability_policy STATIC src/plugin/plugin_capability_policy.cpp)
target_include_directories(anomaly_plugin_capability_policy PUBLIC include)

add_library(anomaly_plugin_file_watcher STATIC src/plugin/plugin_file_watcher.cpp)
target_include_directories(anomaly_plugin_file_watcher PUBLIC include)

add_library(anomaly_plugin_config_watcher STATIC src/plugin/plugin_config_watcher.cpp)
target_include_directories(anomaly_plugin_config_watcher PUBLIC include)

add_library(anomaly_plugin_scope STATIC src/plugin/plugin_scope.cpp)
target_include_directories(anomaly_plugin_scope PUBLIC include)

add_library(anomaly_plugin_catalog STATIC src/plugin/plugin_catalog.cpp)
target_include_directories(anomaly_plugin_catalog PUBLIC include)
target_link_libraries(anomaly_plugin_catalog PUBLIC
    anomaly_plugin_manifest anomaly_plugin_compatibility anomaly_json)

add_library(anomaly_plugin_dependency_resolver STATIC
    src/plugin/plugin_dependency_resolver.cpp)
target_include_directories(anomaly_plugin_dependency_resolver PUBLIC include)

add_library(anomaly_plugin_enablement STATIC src/plugin/plugin_enablement.cpp)
target_include_directories(anomaly_plugin_enablement PUBLIC include)
target_link_libraries(anomaly_plugin_enablement PRIVATE anomaly_json)

add_library(anomaly_plugin_native_dependency STATIC
    src/plugin/plugin_native_dependency.cpp)
target_include_directories(anomaly_plugin_native_dependency PUBLIC include)

# HookManager 依赖 HookBackend 抽象；具体后端（MinHook / macOS arm64）由调用方注入，
# 因此这里不反向链接 anomaly_hook_macos，避免与 260 行的定义形成循环依赖。
add_library(anomaly_hook_manager STATIC src/hook/hook_manager.cpp)
target_include_directories(anomaly_hook_manager PUBLIC include)
target_link_libraries(anomaly_hook_manager PUBLIC ue5mem_memory anomaly_structured_logger)

add_library(anomaly_service_graph_diagnostics STATIC
    src/runtime/service_graph_diagnostics.cpp)
target_include_directories(anomaly_service_graph_diagnostics PUBLIC include)
target_link_libraries(anomaly_service_graph_diagnostics PRIVATE anomaly_json)


# UI 资源登记表与平台设置：虽然在 src/ui/ 下，但它们是纯数据逻辑
# （资源句柄表 / INI 配置读写），不创建窗口、不碰 D3D11/ImGui，因此按真实实现
# 编进来而不是降级——GUI 由 AuroraDrive 负责，但资源注册与设置持久化是后端也要的。
add_library(anomaly_ui_resource_registry STATIC src/ui/ui_resource_registry.cpp)
target_include_directories(anomaly_ui_resource_registry PUBLIC include)
target_link_libraries(anomaly_ui_resource_registry PRIVATE
    anomaly_plugin_scope anomaly_json)

# NTE 策略层：纯逻辑（Profile 选择、Feature Gate、hook 编排），不碰 GUI。
add_library(anomaly_nte_profile_runtime STATIC src/game/nte/nte_profile_runtime.cpp)
target_include_directories(anomaly_nte_profile_runtime PUBLIC include)
target_link_libraries(anomaly_nte_profile_runtime PUBLIC
    anomaly_symbol_resolver anomaly_build_profile anomaly_adapter_services
    anomaly_hook_manager anomaly_json)

# InputService：NteProfileRuntime 与插件管理器的输入派发依赖它。
# 实测在 macOS 上可直接编译（纯状态机 + 回调表，不碰 Win32 消息循环），
# 因此编真实实现而不是降级。
add_library(anomaly_input_service STATIC src/ui/input_service.cpp)
target_include_directories(anomaly_input_service PUBLIC include)
target_link_libraries(anomaly_input_service PRIVATE anomaly_plugin_scope)

# Ue5ProcessEventHook：与 anomaly_ue5_hooks 里的 ue5_process_event.cpp 配套，
# 提供 Ue5ProcessEventHook 的 Snapshot()/Attempted() 等诊断接口。
# 它单独成文件是因为 Windows 根图里也是独立 target。
add_library(anomaly_ue5_process_event_hook STATIC src/game/ue5/ue5_process_event_hook.cpp)
target_include_directories(anomaly_ue5_process_event_hook PUBLIC include)
target_link_libraries(anomaly_ue5_process_event_hook PUBLIC
    anomaly_hook_manager anomaly_symbol_resolver anomaly_ue5_rtti)

add_library(anomaly_platform_settings STATIC src/ui/platform_settings.cpp)
target_include_directories(anomaly_platform_settings PUBLIC include)
target_link_libraries(anomaly_platform_settings PRIVATE
    anomaly_reliable_storage anomaly_json)

# Headless anomaly.ui 服务表：macOS 不创建窗口、不初始化 ImGui/D3D/Metal，但
# `anomaly.ui` 是插件 ABI 的一部分（全仓 46 个 manifest 硬依赖它）。这张表提供
# 55 个合法实现：不绘制、交互类返回「未交互」、出参型函数写 0，足以让依赖 UI 的
# 插件从 waiting-for-service 变为可加载并执行 on_update。
#
# 只产出「表」本身，不注册：宿主拿到 HeadlessUiServiceTable() 后交给
# PluginManager::SetUiService —— 注册点在平台宿主，不在本文件。
add_library(anomaly_headless_ui_service STATIC
    src/ui/headless_ui_service_macos.cpp
    # 状态登记与发布：把插件每帧的 begin_window/控件调用累积成"每个插件一份
    # 最新界面"，按 50Hz（20ms，见 ui_channel.h 的 kHeartbeatIntervalSec）发布心跳并
    # 仅在内容变化时重建数据帧到 /aurora_ui_v1（协议见 include/anomaly/ui_channel.h）。
    src/ui/headless_ui_channel_runtime.cpp
    # shm 写端：建链、seq 奇偶发布、心跳。只依赖 mach 时间与 POSIX shm。
    src/ui/ui_channel_writer_macos.cpp)
target_include_directories(anomaly_headless_ui_service PUBLIC include)
target_include_directories(anomaly_headless_ui_service PRIVATE src/ui)
target_compile_options(anomaly_headless_ui_service PRIVATE -Wall -Wextra -Werror)

# 服务表合同测试：遍历 55 个函数指针（合法参数 + 全 nullptr），并走 SDK 真实的
# Host::Query 路径验证 `anomaly.ui` 可解析。与 anomaly_probe_selftest 一样是
# “跑一次、返回非零即失败”的独立可执行文件，源码留在 .local/ 不进版本控制。
# /aurora_ui_v1 通道验收测试：模拟插件调用 headless UI 函数 → 从 shm 读回，
# 覆盖 seq 奇偶、心跳、容量截断、空状态，并用 --mutate 做阴性对照。
if(ANOMALY_BUILD_TEST_FIXTURES AND EXISTS "${CMAKE_SOURCE_DIR}/.local/ui_channel_selftest/main.cpp")
add_executable(anomaly_ui_channel_selftest .local/ui_channel_selftest/main.cpp)
target_include_directories(anomaly_ui_channel_selftest PRIVATE include src/ui)
target_compile_options(anomaly_ui_channel_selftest PRIVATE -Wall -Wextra -Werror)
set_target_properties(anomaly_ui_channel_selftest PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_link_libraries(anomaly_ui_channel_selftest PRIVATE
    anomaly_headless_ui_service)
target_link_options(anomaly_ui_channel_selftest PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")
endif()

if(ANOMALY_BUILD_TEST_FIXTURES AND EXISTS "${CMAKE_SOURCE_DIR}/.local/headless_ui_contract_test/main.cpp")
add_executable(anomaly_headless_ui_contract_test .local/headless_ui_contract_test/main.cpp)
target_include_directories(anomaly_headless_ui_contract_test PRIVATE include)
target_compile_options(anomaly_headless_ui_contract_test PRIVATE -Wall -Wextra -Werror)
set_target_properties(anomaly_headless_ui_contract_test PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
target_link_libraries(anomaly_headless_ui_contract_test PRIVATE
    anomaly_headless_ui_service)
target_link_options(anomaly_headless_ui_contract_test PRIVATE
    "-isysroot${ANOMALY_MACOS_SYSROOT}")
endif()


# 游戏 hook 层：macOS 已用 arm64 后端替换 MinHook（见 anomaly_hook_macos），
# 这些 hook 实现本身与平台无关，走真实实现。
add_library(anomaly_ue5_hooks STATIC
    src/game/ue5/ue5_process_event.cpp
    src/game/ue5/ue5_damage_function_hook.cpp
    src/game/ue5/ue5_actor_process_event_hook.cpp
    src/game/ue5/ue5_outbound_bit_count_probe.cpp
    src/game/ue5/game_tick_hook.cpp
    src/game/ue5/ue5_nte_adapter.cpp
    src/game/nte/nte_navigation_input_policy.cpp
    src/game/ue5/ue5_streaming_source_override.cpp)
target_include_directories(anomaly_ue5_hooks PUBLIC include)
target_link_libraries(anomaly_ue5_hooks PUBLIC
    anomaly_hook_manager anomaly_symbol_resolver anomaly_ue5_ftext
    anomaly_build_profile anomaly_adapter_services anomaly_structured_logger
    anomaly_json)

# ---------------------------------------------------------------------------
# Core：与 Windows 图同名的输出（Anomaly.Core），导出 AnomalyStart 等 C 入口。
#
# core_main.cpp 依赖的头都已具备平台分支，因此这里能直接编。链接时缺的是 UI 宿主
# 那几个符号（PlatformHostQuarantined 等）——它们查询"UI 宿主是否已隔离"，在没有
# UI 宿主的 macOS 构建里恒为 false 就是正确语义（没有任何宿主被隔离）。
# 提供在 src/platform/macos/core_host_stubs.cpp，而不是改动 UI 源码。
# ---------------------------------------------------------------------------

# Core 的 dylib 目前**链接不完整**：core_main.cpp 依赖 RunPlatform/RunEmbeddedPlatform
# （定义在 src/ui/platform_host.cpp，9492 行 Windows UI 宿主）以及 WebServer/
# WebSocketServer/Npcap/NTE 适配层共 100 个符号。这些属于"UI 与 Win32 服务"，
# 不在本次移植范围。target 仍然定义，但用 EXCLUDE_FROM_ALL 排除出默认构建，
# 不假装它已可用；等 UI/服务层补齐后去掉这一行即可。
add_library(anomaly_core SHARED EXCLUDE_FROM_ALL
    src/runtime/core_main.cpp
    src/platform/macos/core_unavailable_stubs.cpp
    src/platform/macos/core_host_stubs.cpp
    src/platform/macos/platform_host_macos.cpp
    src/platform/macos/symbol_memory_macos.cpp
    src/platform/macos/memory_probe_runtime.cpp)
set_target_properties(anomaly_core PROPERTIES
    OUTPUT_NAME "Anomaly.Core"
    PREFIX ""
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin/Anomaly")
target_include_directories(anomaly_core PRIVATE
    include src "${GENERATED_DIR}" ${ANOMALY_SCHEMA_INCLUDE_DIRS}
    "${CMAKE_CURRENT_SOURCE_DIR}/src/platform/macos")
target_compile_definitions(anomaly_core PRIVATE UNICODE _UNICODE NOMINMAX)
target_link_libraries(anomaly_core PRIVATE
    anomaly_platform_macos
    ue5mem_memory anomaly_internal_memory_services anomaly_runtime_kernel
    anomaly_runtime_dispatchers anomaly_service_graph
    anomaly_structured_logger anomaly_i18n anomaly_reliable_storage
    anomaly_plugin_manifest anomaly_plugin_profile anomaly_plugin_compatibility
    anomaly_plugin_package anomaly_repository_coordinator anomaly_build_profile
    anomaly_symbol_resolver anomaly_ue5_ftext anomaly_ue5_bit_reader
    anomaly_ue5_reflection_query anomaly_semver
    anomaly_plugin_manager anomaly_safe_zip anomaly_pak_mod_runtime
    anomaly_pak_mod_catalog anomaly_ue5_mod_compatibility anomaly_ue5_pak
    anomaly_ue5_network_profile anomaly_ue5_object_lookup anomaly_ue5_assets
    anomaly_hook_manager anomaly_hook_macos anomaly_adapter_services
    anomaly_ipc_registry anomaly_plugin_shadow_store anomaly_plugin_capability_policy
    anomaly_plugin_scope
    anomaly_plugin_config_watcher anomaly_plugin_file_watcher anomaly_plugin_catalog
    anomaly_plugin_dependency_resolver anomaly_plugin_enablement
    anomaly_plugin_native_dependency anomaly_scoped_platform
    anomaly_service_graph_diagnostics anomaly_ui_resource_registry
    anomaly_headless_ui_service
    anomaly_platform_settings anomaly_nte_profile_runtime anomaly_ue5_hooks
    anomaly_input_service anomaly_ue5_process_event_hook
    anomaly_macos_memory_probe
    anomaly_json anomaly_json_schema_validator anomaly_blake3 anomaly_miniz
    curl "-framework CoreFoundation" "-framework Security")
# 导出白名单：只暴露 SDK 的 C ABI 入口，其余符号不导出。
# 见 cmake/anomaly_core_exports.txt 的说明（符号冲突 + 内部实现暴露）。
target_link_options(anomaly_core PRIVATE
    "-Wl,-exported_symbols_list,${CMAKE_CURRENT_SOURCE_DIR}/cmake/anomaly_core_exports.txt")


# Profile 是运行期兼容数据：Core 的内存探测按 <runtime_root>/profiles/nte/
# 查找 nte-mac-arm64.json（布局+锚点）与 nte-class-vtables.json（类识别）。
# 与 Windows 构建图的做法一致，随产物一起拷贝，避免真机上"找不到 profile"
# 导致探测降级。
# 必须是独立 staging target 而不是 anomaly_core 的 POST_BUILD：POST_BUILD 只在
# Core 链接时触发，单独改 profile（新增 feature/布局键）不会重新链接，构建目录
# 里会留下旧副本，运行时按旧副本判定 feature 可用性。2026-11-28 的
# ue5.process-event 门控失效就是这么来的。
# 【只能逐个拷贝 macOS 运行文件，不能 copy_directory】源目录 profiles/nte 同时存放
# Windows 的 nte-current.json。BuildProfileCatalog::ScanLayered 按文件名排序且同一
# game=nte 只保留第一个合法 profile，nte-current.json 会排在 nte-mac-arm64.json 前
# 面把后者 shadow 掉；它的 symbol module 还是 HTGame.exe，macOS 上必然 module
# unavailable。因此 staging 必须按白名单拷贝，构建目录里绝不能出现 Windows profile。
add_custom_target(anomaly_stage_nte_profiles ALL
    COMMAND ${CMAKE_COMMAND} -E remove_directory
            "${CMAKE_BINARY_DIR}/bin/Anomaly/profiles/nte"
    COMMAND ${CMAKE_COMMAND} -E make_directory
            "${CMAKE_BINARY_DIR}/bin/Anomaly/profiles/nte"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${CMAKE_CURRENT_SOURCE_DIR}/profiles/nte/nte-mac-arm64.json"
            "${CMAKE_CURRENT_SOURCE_DIR}/profiles/nte/nte-class-vtables.json"
            "${CMAKE_BINARY_DIR}/bin/Anomaly/profiles/nte"
    COMMENT "Synchronizing bundled NTE Profiles"
    VERBATIM)
add_dependencies(anomaly_core anomaly_stage_nte_profiles)
