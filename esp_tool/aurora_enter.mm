// aurora_enter — 在游戏主线程上触发「进入游戏」按钮
//
// 【为什么用 dispatch main queue 而不是新线程】
//   UHTUI_Button::DoClickEvent 内部会调 UWorld::GetGameViewport()、
//   UHTGameViewportClient::IsDisableInput()，这些都读主线程的引擎状态。
//   从新线程直接调会崩。游戏的 "com.apple.main-thread" 就是 Slate 的
//   主运行队列（sample 实测：DispatchQueue_1: com.apple.main-thread serial），
//   所以 dispatch_async 投递过去的 block 由游戏自己的主线程执行 —— 正是 UMG 的合法上下文。
//
// 【调用的是什么】
//   UHTUI_Button::DoClickEvent()  @ 静态 0x10ac91ed0
//   反汇编确认前置条件 this+0x1b59 == 1（实测按钮该值为 1）。
//
// 【怎么定位按钮】
//   不硬编码地址：扫 GObjects 找类名 W_HTButton_C 且对象名 UI_Button_Login。

#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace {

// ── 真机验证过的布局偏移 ─────────────────────────────────────────────
constexpr std::uint64_t kNamePoolBlocksOffset = 208;
constexpr std::uint64_t kUStructPropertyLink = 112;
constexpr std::uint64_t kFieldNext = 24;
constexpr std::uint64_t kFieldName = 32;
constexpr std::uint64_t kObjectClass = 16;
constexpr std::uint64_t kObjectName = 24;

// UHTUI_Button::DoClickEvent 的静态地址
constexpr std::uint64_t kDoClickEventStatic = 0x10ac91ed0ULL;
// DoClickEvent 的前置条件：this+0x1b59 必须为 1
constexpr std::uint64_t kClickReadyFlag = 0x1b59ULL;

std::uint64_t g_slide = 0;        // 运行时代址 = 静态地址 - 0x100000000 + slide
std::uint64_t g_name_pool = 0;
std::uint64_t g_gobjects = 0;

bool ReadSelf(std::uint64_t address, void* out, std::size_t size) {
    return mach_vm_read_overwrite(mach_task_self(), address, size,
                                  reinterpret_cast<mach_vm_address_t>(out),
                                  &size) == KERN_SUCCESS;
}

std::string ResolveName(std::uint32_t id) {
    if (g_name_pool == 0 || id == 0) return {};
    const std::uint32_t block_index = id >> 16;
    const std::uint32_t entry_index = id & 0xFFFF;
    std::uint64_t block = 0;
    if (!ReadSelf(g_name_pool + kNamePoolBlocksOffset + std::uint64_t(block_index) * 8, &block, 8) ||
        block == 0) {
        return {};
    }
    const std::uint64_t entry = block + std::uint64_t(entry_index) * 2;
    std::uint16_t header = 0;
    if (!ReadSelf(entry, &header, 2)) return {};
    const std::size_t length = header >> 6;
    const bool is_wide = (header & 1) != 0;
    if (length == 0 || length > 200) return {};
    if (!is_wide) {
        std::string text(length, '\0');
        if (!ReadSelf(entry + 2, text.data(), length)) return {};
        return text;
    }
    std::vector<char16_t> wide(length);
    if (!ReadSelf(entry + 2, wide.data(), length * 2)) return {};
    std::string text;
    for (char16_t code : wide) {
        text.push_back(code >= 32 && code < 127 ? static_cast<char>(code) : '?');
    }
    return text;
}

// 沿属性链找成员偏移；找不到返回 -1。
std::int32_t FindPropertyOffset(std::uint64_t object, const std::string& want) {
    std::uint64_t klass = 0;
    if (!ReadSelf(object + kObjectClass, &klass, 8) || klass == 0) return -1;
    for (int depth = 0; depth < 20 && klass != 0; ++depth) {
        std::uint64_t field = 0;
        if (ReadSelf(klass + kUStructPropertyLink, &field, 8) && field != 0) {
            std::vector<std::uint64_t> visited;
            while (field != 0) {
                if (std::find(visited.begin(), visited.end(), field) != visited.end()) break;
                visited.push_back(field);
                std::uint32_t name_index = 0;
                if (ReadSelf(field + kFieldName, &name_index, 4) &&
                    ResolveName(name_index) == want) {
                    std::int32_t offset = 0;
                    if (ReadSelf(field + 68, &offset, 4)) return offset;
                    return -1;
                }
                std::uint64_t next = 0;
                if (!ReadSelf(field + kFieldNext, &next, 8) || next == 0) break;
                field = next;
            }
        }
        std::uint64_t parent = 0;
        if (!ReadSelf(klass + 64, &parent, 8)) break;
        klass = parent;
    }
    return -1;
}

// 找主二进制基址：读 mach_header 魔数确认。
std::uint64_t FindImageSlide() {
    mach_vm_address_t address = 0;
    mach_vm_size_t size = 0;
    while (true) {
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        if (mach_vm_region(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64,
                           reinterpret_cast<vm_region_info_t>(&info), &count, &object) != KERN_SUCCESS) {
            break;
        }
        std::uint32_t magic = 0;
        if (ReadSelf(address, &magic, 4) && magic == 0xfeedfacf) return address;
        address += size;
    }
    return 0;
}

// 从 profile 里的锚点扫 GObjects / FNamePool。
bool FindGlobals(std::uint64_t slide) {
    // 这两个 pattern 在真机上验证过唯一命中（见 esp_read.cpp）
    struct Pattern {
        std::vector<std::uint8_t> bytes;
        std::uint64_t addend;
        std::uint64_t* out;
    };
    const auto parse = [](const char* text) {
        std::vector<std::uint8_t> out;
        unsigned int value = 0;
        const char* cursor = text;
        while (std::sscanf(cursor, "%2x", &value) == 1) {
            out.push_back(static_cast<std::uint8_t>(value));
            cursor += 2;
            while (*cursor == ' ') ++cursor;
        }
        return out;
    };

    std::uint64_t gobjects = 0, name_pool = 0;
    Pattern patterns[] = {
        {parse("16 BB 08 B0 D6 82 2D 91 C9 26 40 B9 3F 01 08 6B "
               "0D 01 00 54 09 3D 00 12 CA 0A 40 F9 08 FD 4D D3"),
         0x11760ca8ULL, &gobjects},
        {parse("C0 C6 08 B0 00 00 3E 91"), 0x118d9510ULL, &name_pool},
    };

    constexpr std::uint64_t kTextSize = 0xfa4c000ULL;
    const std::size_t chunk = 8u << 20;
    std::vector<std::uint8_t> buffer(chunk + 32);

    for (auto& pattern : patterns) {
        if (pattern.bytes.empty()) return false;
        bool found = false;
        for (std::uint64_t offset = 0; offset + pattern.bytes.size() < kTextSize && !found;
             offset += chunk) {
            mach_vm_size_t want = chunk + pattern.bytes.size();
            if (offset + want > kTextSize) want = kTextSize - offset;
            mach_vm_size_t got = 0;
            if (mach_vm_read_overwrite(mach_task_self(), slide + offset, want,
                                       reinterpret_cast<mach_vm_address_t>(buffer.data()),
                                       &got) != KERN_SUCCESS) {
                continue;
            }
            for (std::size_t i = 0; i + pattern.bytes.size() <= got; ++i) {
                if (std::memcmp(buffer.data() + i, pattern.bytes.data(),
                                pattern.bytes.size()) == 0) {
                    *pattern.out = slide + offset + i + pattern.addend;
                    found = true;
                    break;
                }
            }
        }
        if (!found) return false;
    }
    g_gobjects = gobjects;
    g_name_pool = name_pool;
    return true;
}

struct LoginButton {
    std::uint64_t button = 0;
    std::uint64_t klass = 0;
};

// 扫 GObjects 找 UI_Button_Login 的实例（不是类对象）。
LoginButton FindLoginButton() {
    LoginButton result;
    std::uint64_t chunks_address = 0;
    std::uint32_t count = 0, chunk_count = 0;
    if (!ReadSelf(g_gobjects + 16, &chunks_address, 8) ||
        !ReadSelf(g_gobjects + 36, &count, 4) ||
        !ReadSelf(g_gobjects + 44, &chunk_count, 4)) {
        return result;
    }
    if (chunks_address == 0 || count == 0 || chunk_count == 0 || chunk_count > 64) return result;

    std::vector<std::uint64_t> chunks(chunk_count, 0);
    for (std::uint32_t index = 0; index < chunk_count; ++index) {
        ReadSelf(chunks_address + std::uint64_t(index) * 8, &chunks[index], 8);
    }

    for (std::uint32_t index = 0; index < count; ++index) {
        const std::uint32_t chunk = index / 65536;
        const std::uint32_t within = index % 65536;
        if (chunk >= chunks.size() || chunks[chunk] == 0) continue;
        std::uint64_t object = 0;
        if (!ReadSelf(chunks[chunk] + std::uint64_t(within) * 24, &object, 8) || object == 0) {
            continue;
        }
        std::uint32_t name_index = 0;
        if (!ReadSelf(object + kObjectName, &name_index, 4)) continue;
        if (ResolveName(name_index) != "UI_Button_Login") continue;

        std::uint64_t klass = 0;
        if (!ReadSelf(object + kObjectClass, &klass, 8) || klass == 0) continue;
        std::uint32_t class_name_index = 0;
        if (!ReadSelf(klass + kObjectName, &class_name_index, 4)) continue;
        // 类对象自己是 WidgetBlueprintGeneratedClass；实例的类是 W_HTButton_C。
        if (ResolveName(class_name_index) != "W_HTButton_C") continue;

        result.button = object;
        result.klass = klass;
        return result;
    }
    return result;
}

void WriteLog(const char* text) {
    // 日志写到固定路径，方便外部用 tail 观察（不依赖 stdout 被重定向到哪）。
    if (std::FILE* file = std::fopen("/tmp/aurora_enter.log", "a")) {
        std::fprintf(file, "%s\n", text);
        std::fclose(file);
    }
}

void WriteLogFmt(const char* format, ...) {
    char buffer[512];
    va_list args;
    va_start(args, format);
    std::vsnprintf(buffer, sizeof(buffer), format, args);
    va_end(args);
    WriteLog(buffer);
}

void TriggerOnMainThread(std::uint64_t button, std::uint64_t do_click_event) {
    WriteLogFmt("[enter] 主线程执行，按钮=0x%llx", (unsigned long long)button);
    unsigned char ready = 0;
    if (!ReadSelf(button + kClickReadyFlag, &ready, 1) || ready != 1) {
        WriteLogFmt("[enter] 前置条件不满足 (+0x1b59=%u)，放弃", ready);
        return;
    }
    WriteLog("[enter] 前置条件满足，调用 DoClickEvent");
    // UHTUI_Button::DoClickEvent(void) —— 只接受 this。
    using ClickFn = void (*)(void*);
    auto* fn = reinterpret_cast<ClickFn>(do_click_event);
    fn(reinterpret_cast<void*>(button));
    WriteLog("[enter] DoClickEvent 返回");
}

}  // namespace

__attribute__((constructor)) static void AuroraEnterInit() {
    // 构造器跑在 dyld 阶段，此时只能做「安排」不能做「执行」：
    // 把真正的探测+点击整体投递到主队列，由游戏主线程在执行时做。
    dispatch_async(dispatch_get_main_queue(), ^{
        WriteLog("[enter] 主队列任务开始");

        g_slide = FindImageSlide();
        if (g_slide == 0) {
            WriteLog("[enter] 未找到主二进制基址，放弃");
            return;
        }
        WriteLogFmt("[enter] 基址=0x%llx", (unsigned long long)g_slide);

        if (!FindGlobals(g_slide)) {
            WriteLog("[enter] 符号扫描失败（版本可能已变化），放弃");
            return;
        }
        WriteLogFmt("[enter] GObjects=0x%llx FNamePool=0x%llx",
                    (unsigned long long)g_gobjects, (unsigned long long)g_name_pool);

        const LoginButton button = FindLoginButton();
        if (button.button == 0) {
            WriteLog("[enter] 未找到 UI_Button_Login 实例，放弃");
            return;
        }
        WriteLogFmt("[enter] 找到按钮 0x%llx", (unsigned long long)button.button);

        const std::uint64_t do_click_event =
            kDoClickEventStatic - 0x100000000ULL + g_slide;
        TriggerOnMainThread(button.button, do_click_event);
    });
}