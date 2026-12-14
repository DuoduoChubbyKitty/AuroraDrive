#include "anomaly/ui_channel_writer.hpp"

#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <cmath>
#include <cstring>
#include <limits>

#include <mach/mach_time.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

namespace anomaly::ui_channel {
namespace {

// 写共享内存用 memcpy（与 esp_writer 同款）：目标不是 C++ 对象，而是按字节
// 排布的协议区。用 reinterpret_cast<Header*> 直接赋值会引入未定义行为
// （严格别名 + 对齐），且 __atomic 在 packed struct 上不可移植。
inline void StoreU32(std::uint8_t* base, const std::size_t off, const std::uint32_t value) {
    std::memcpy(base + off, &value, sizeof(value));
}
inline void StoreU64(std::uint8_t* base, const std::size_t off, const std::uint64_t value) {
    std::memcpy(base + off, &value, sizeof(value));
}
inline void StoreF64(std::uint8_t* base, const std::size_t off, const double value) {
    std::memcpy(base + off, &value, sizeof(value));
}

// 把 UTF-8 文本写进定长区：截断必须落在字符边界，否则读端会拿到半个码点，
// Swift 的 String(decoding:as:) 虽然不会崩，但会显示成 U+FFFD 乱码。
// 返回实际写入字节数与是否发生截断。
std::uint32_t CopyTextToField(char* const destination, const std::size_t capacity,
                              const std::string_view text, bool* const truncated) noexcept {
    if (destination == nullptr || capacity == 0) {
        if (truncated != nullptr) *truncated = !text.empty();
        return 0;
    }
    std::size_t length = text.size() < capacity ? text.size() : capacity;
    if (length < text.size()) {
        if (truncated != nullptr) *truncated = true;
        // 回退到 UTF-8 字符起始字节（0b10xxxxxx 是续字节）。
        while (length > 0 && (static_cast<unsigned char>(text[length]) & 0xC0u) == 0x80u) {
            --length;
        }
    } else if (truncated != nullptr) {
        *truncated = false;
    }
    if (length != 0) std::memcpy(destination, text.data(), length);
    return static_cast<std::uint32_t>(length);
}

// 通道名合法性：POSIX shm 要求以 '/' 开头、不含其它 '/'，且总长 <= 31
// （含前导 '/'）。超了 shm_open 返回 ENAMETOOLONG(63)。
bool IsValidChannelName(const std::string_view name) noexcept {
    if (name.size() < 2 || name.size() > 31) return false;
    if (name.front() != '/') return false;
    return name.find('/', 1) == std::string_view::npos;
}

std::string ResolveChannelName() {
    const char* const configured = std::getenv(kChannelNameEnvironment);
    if (configured != nullptr) {
        const std::string_view candidate{configured};
        if (IsValidChannelName(candidate)) return std::string(candidate);
        // 非法覆盖不改变行为，但必须留痕：静默忽略会让"为什么读不到"无从排查。
    }
    return std::string(kChannelName);
}

// 既有通道对象的归属探测结果。
enum class ExistingChannel {
    kAbsent,            // 名字不存在：正常新建
    kOwnProcess,        // 同一进程的旧实例（本进程上个 generation）：可以接管
    kStaleResidue,      // 合法头部但心跳明确过期：上次异常退出的残骸，可以接管
    kLiveForeign,       // 合法头部 + 可能是活写端：**拒绝接管**
    kNotOurs,           // 名字被别的程序占用（magic/版本不符）：拒绝接管
};

// 探测 channel_name 当前指向的对象。只读 open+mmap 头部，失败按"不存在"处理。
//
// 为什么要探测：Open 里无条件 shm_unlink 会把**另一个正在运行的写端**的通道
// 整体替换掉（核验实测：预置 pid=999999 的合法活通道被第二个 Open 改写）。
// 现实场景是模拟数据源与生产写端同时存在时互相踩踏。
//
// 判据（保守优先，宁可拒绝也不误删）：
//   · 头部非法（magic/version/header_size 不符）→ kNotOurs，不碰；
//   · writer_pid == 本进程 → kOwnProcess（本进程旧实例，允许接管）；
//   · heartbeat <= 0 → kLiveForeign。**0 不是合法的 mach 采样**
//     （开机后 uptime 恒 > 0），说明对象没被真正初始化过；此时无法证明对方已死，
//     按活通道对待（核验 TEST 15 的预置对象正是 heartbeat=0）。
//   · age = now - heartbeat：
//       age < -0.05 → 时钟不一致，无法判断，按活处理；
//       age <= 5.0  → 仍在接管保护期内，拒绝替换此对象；
//       age >  5.0  → 超过外部写端的 5 秒接管保护期，允许回收残骸。
ExistingChannel ProbeExistingChannel(const std::string& name, double* const out_age,
                                     std::uint32_t* const out_pid) noexcept {
    if (out_age != nullptr) *out_age = 0.0;
    if (out_pid != nullptr) *out_pid = 0;
    const int fd = ::shm_open(name.c_str(), O_RDONLY, 0);
    if (fd < 0) return ExistingChannel::kAbsent;
    struct stat info {};
    if (::fstat(fd, &info) != 0 ||
        static_cast<std::size_t>(info.st_size) < kHeaderSize) {
        ::close(fd);
        return ExistingChannel::kNotOurs;   // 尺寸都不对：不是我们的对象
    }
    void* mapped = ::mmap(nullptr, kHeaderSize, PROT_READ, MAP_SHARED, fd, 0);
    ::close(fd);
    if (mapped == MAP_FAILED) return ExistingChannel::kNotOurs;
    const auto* const base = static_cast<const std::uint8_t*>(mapped);
    const auto load_u32 = [base](const std::size_t offset) {
        std::uint32_t value{};
        std::memcpy(&value, base + offset, sizeof(value));
        return value;
    };
    const auto load_f64 = [base](const std::size_t offset) {
        double value{};
        std::memcpy(&value, base + offset, sizeof(value));
        return value;
    };
    const bool header_ok = load_u32(kOffMagic) == kChannelMagic &&
        load_u32(kOffVersion) == kChannelVersion &&
        load_u32(kOffHeaderSize) == kHeaderSize;
    const std::uint32_t pid = load_u32(kOffWriterPid);
    const double heartbeat = load_f64(kOffHeartbeat);
    ::munmap(mapped, kHeaderSize);
    if (!header_ok) return ExistingChannel::kNotOurs;
    if (out_pid != nullptr) *out_pid = pid;
    if (pid == static_cast<std::uint32_t>(::getpid())) return ExistingChannel::kOwnProcess;
    if (!(heartbeat > 0.0)) {
        // 0/负/NaN：不是真实采样值，无法证明对方已死 → 按活处理。
        if (out_age != nullptr) *out_age = 0.0;
        return ExistingChannel::kLiveForeign;
    }
    const double age = Writer::MachSeconds() - heartbeat;
    if (out_age != nullptr) *out_age = age;
    if (age < -0.05) return ExistingChannel::kLiveForeign;   // 时钟不一致，保守
    return age > 5.0 ? ExistingChannel::kStaleResidue : ExistingChannel::kLiveForeign;
}

bool SameBytes(const std::vector<std::uint8_t>& left, const std::uint8_t* right,
               const std::size_t length) noexcept {
    if (left.size() != length) return false;
    // 长度为 0 时必须视为相同：空 vector 的 data() 可能是 nullptr，若要求
    // right != nullptr，"空状态"就会被判成每帧都变，白白推进 seq 让读端重解析。
    if (length == 0) return true;
    return right != nullptr && std::memcmp(left.data(), right, length) == 0;
}

}  // namespace

double Writer::MachSeconds() noexcept {
    mach_timebase_info_data_t timebase{};
    if (::mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0) return 0.0;
    return static_cast<double>(::mach_absolute_time()) *
           static_cast<double>(timebase.numer) / static_cast<double>(timebase.denom) / 1e9;
}

bool Writer::HeartbeatClockMatchesUptime(double (*sample)() noexcept, double* delta) noexcept {
    const double sampled = sample != nullptr ? sample() : 0.0;
    struct timespec uptime {};
    if (!(sampled > 0.0) || ::clock_gettime(CLOCK_UPTIME_RAW, &uptime) != 0) {
        if (delta != nullptr) *delta = std::numeric_limits<double>::quiet_NaN();
        return false;
    }
    const double uptime_seconds =
        static_cast<double>(uptime.tv_sec) + static_cast<double>(uptime.tv_nsec) / 1e9;
    const double measured = sampled - uptime_seconds;
    if (delta != nullptr) *delta = measured;
    return std::fabs(measured) < kHeartbeatClockToleranceSeconds;
}

Header* Writer::Header() noexcept {
    return base_ == nullptr ? nullptr : reinterpret_cast<struct Header*>(base_);
}

Writer::~Writer() {
    Close();
}

void Writer::Close() noexcept {
    if (base_ != nullptr) {
        WipeAndMarkGone();
        ::munmap(base_, kTotalSize);
        base_ = nullptr;
    }
    if (fd_ >= 0) {
        ::close(fd_);
        fd_ = -1;
    }
    // 只在名字仍指向自己创建的对象时 unlink：新写端 Open() 会先 unlink 重建，
    // 旧实例的 Close 若无条件删，会把新通道删掉（ESP/Equip 都踩过）。
    //
    // 归属判定不能靠 fstat 的 dev/ino —— macOS 的 POSIX shm 对象恒为 0/0，任何
    // 两个对象都"相同"。改用 writer_started：每个实例建链时刻唯一。
    if (writer_started_ <= 0.0) return;
    const int probe = ::shm_open(channel_name_.c_str(), O_RDONLY, 0);
    if (probe < 0) return;
    void* mapped = ::mmap(nullptr, kHeaderSize, PROT_READ, MAP_SHARED, probe, 0);
    if (mapped != MAP_FAILED) {
        const auto* header = static_cast<const struct Header*>(mapped);
        if (header->magic == kChannelMagic && header->version == kChannelVersion &&
            header->writer_started == writer_started_) {
            ::shm_unlink(channel_name_.c_str());
        }
        ::munmap(mapped, kHeaderSize);
    }
    ::close(probe);
}

void Writer::WipeAndMarkGone() noexcept {
    if (base_ == nullptr) return;
    // 与 ESP/Equip 同款顺序：seq 变奇（读端知道正在写）→ 写失效标记 → seq 变偶。
    ++seq_;
    StoreU64(base_, kOffSeq, seq_);
    StoreU32(base_, kOffFlags, kFlagInvalid | kFlagWriterGone);
    StoreU32(base_, kOffCount, 0);
    StoreU32(base_, kOffWindowCount, 0);
    StoreF64(base_, kOffHeartbeat, MachSeconds());
    ++seq_;
    StoreU64(base_, kOffSeq, seq_);
}

bool Writer::Open(std::string& error) {
    if (base_ != nullptr) return true;
    // 先校验取时基准，再建通道：基准错了，后续每个 heartbeat 都是误导读端的假信号。
    double clock_delta = 0.0;
    if (!HeartbeatClockMatchesUptime(&Writer::MachSeconds, &clock_delta)) {
        error = "ui channel heartbeat clock self-check failed: own clock sample differs from "
                "CLOCK_UPTIME_RAW by " + std::to_string(clock_delta) +
                "s (limit 0.05s); channel not created";
        last_error_ = error;
        return false;
    }
    channel_name_ = ResolveChannelName();

    // P1-4：**先探测再决定是否清理**。无条件 unlink 会把另一个正在运行的
    // 写端整体替换掉（核验实测到 pid 被改写）。只有"自己的旧实例"、
    // "明确陈旧的残骸"、"没有对象"三种情况才允许继续。
    double existing_age = 0.0;
    std::uint32_t existing_pid = 0;
    const ExistingChannel existing =
        ProbeExistingChannel(channel_name_, &existing_age, &existing_pid);
    const char* const force = std::getenv("ANOMALY_UI_CHANNEL_FORCE");
    const bool forced = force != nullptr && force[0] == '1';
    if (!forced && (existing == ExistingChannel::kLiveForeign ||
                    existing == ExistingChannel::kNotOurs)) {
        error = std::string(existing == ExistingChannel::kNotOurs
                                ? "refusing to replace channel "
                                : "refusing to take over live channel ") +
            channel_name_ + " (owner pid=" + std::to_string(existing_pid) +
            ", heartbeat age=" + std::to_string(existing_age) + "s); " +
            "set ANOMALY_UI_CHANNEL_FORCE=1 to override";
        last_error_ = error;
        return false;
    }
    // 到这里只可能是：没有对象 / 本进程旧实例 / 明确陈旧残骸（或被强制）。
    ::shm_unlink(channel_name_.c_str());
    const int fd = ::shm_open(channel_name_.c_str(), O_CREAT | O_RDWR, 0600);
    if (fd < 0) {
        error = "shm_open failed for " + channel_name_ + ": " + std::strerror(errno);
        last_error_ = error;
        return false;
    }
    if (::ftruncate(fd, static_cast<off_t>(kTotalSize)) != 0) {
        error = "ftruncate failed for " + channel_name_ + ": " + std::strerror(errno);
        last_error_ = error;
        ::close(fd);
        return false;
    }
    void* mapped = ::mmap(nullptr, kTotalSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
        error = "mmap failed for " + channel_name_ + ": " + std::strerror(errno);
        last_error_ = error;
        ::close(fd);
        return false;
    }
    fd_ = fd;
    base_ = static_cast<std::uint8_t*>(mapped);
    std::memset(base_, 0, kTotalSize);

    // 重开通道必须清空"上一帧影子副本"。**这不是多余的重置**：
    // Stop() → EnsureStarted() 会重新 Open 一个全新的映射区，若不清空，
    // 新会话的第一帧一旦与上一个会话内容相同，content_same 会误判为"内容未变"
    // 而只刷心跳、不写数据区，头部 count 就永远停在 0 —— 前端看到空面板，
    // 但心跳正常，是最难查的一类静默失效。
    shadow_controls_.clear();
    shadow_windows_.clear();
    shadow_control_count_ = 0;
    shadow_window_count_ = 0;
    shadow_flags_ = 0;
    published_once_ = false;

    const double now = MachSeconds();
    writer_started_ = now;
    last_heartbeat_ = now;
    seq_ = 0;

    StoreU32(base_, kOffMagic, kChannelMagic);
    StoreU32(base_, kOffVersion, kChannelVersion);
    StoreU32(base_, kOffHeaderSize, kHeaderSize);
    StoreU32(base_, kOffCapacity, kMaxControls);
    StoreU32(base_, kOffStride, kControlStride);
    StoreU32(base_, kOffWindowCapacity, kMaxWindows);
    StoreU32(base_, kOffWindowStride, kWindowStride);
    StoreU32(base_, kOffControlOffset, static_cast<std::uint32_t>(kControlOffset));
    StoreU32(base_, kOffWindowOffset, static_cast<std::uint32_t>(kWindowOffset));
    StoreU32(base_, kOffWriterPid, static_cast<std::uint32_t>(::getpid()));
    StoreU32(base_, kOffInputAreaOffset, 0);
    StoreU32(base_, kOffInputAreaBytes, 0);
    StoreU32(base_, kOffInputProtocol, 0);
    StoreF64(base_, kOffWriterStarted, now);
    StoreU64(base_, kOffFrameSerial, 0);
    // 初始状态：通道存在、但没有帧。读端据此显示「已连接，等待插件数据」。
    StoreU32(base_, kOffFlags, kFlagNoFrame);
    StoreF64(base_, kOffHeartbeat, now);
    // seq 最后写 0：读端看到 0 之前不该认为这块内存已初始化完毕。
    StoreU64(base_, kOffSeq, 0);
    return true;
}

PublishResult Writer::Publish(const Frame& frame) noexcept {
    PublishResult result{};
    if (base_ == nullptr) {
        result.channel_open = false;
        return result;
    }
    result.channel_open = true;

    // Publish 是 noexcept（每帧都调用，绝不能把异常抛给宿主）。而下面的
    // 记录镜像用的是 vector —— 分配失败会抛 bad_alloc。所以整段兜住：
    // 这一帧发布失败就返回 written=false，下一帧重试即可，绝不 terminate。
    try {

    // ── 1) 先按容量裁剪，算出本帧真实要写的条数与标志 ──
    const std::size_t window_count =
        (std::min)(frame.windows.size(), static_cast<std::size_t>(kMaxWindows));
    result.dropped_windows =
        static_cast<std::uint32_t>(frame.windows.size() - window_count);

    std::uint32_t control_count = 0;
    std::uint32_t flags = 0;
    if (result.dropped_windows != 0) flags |= kFlagWindowsTruncated;

    // 逐窗口分配控件区间：单窗口上限 kMaxControlsPerWindow，全局上限 kMaxControls。
    std::vector<std::uint32_t> control_first(window_count, 0);
    std::vector<std::uint32_t> control_in_window(window_count, 0);
    for (std::size_t w = 0; w < window_count; ++w) {
        control_first[w] = control_count;
        const std::size_t room = static_cast<std::size_t>(kMaxControls) - control_count;
        const std::size_t wanted = (std::min)(frame.windows[w].controls.size(),
                                              static_cast<std::size_t>(kMaxControlsPerWindow));
        const std::size_t take = (std::min)(wanted, room);
        control_in_window[w] = static_cast<std::uint32_t>(take);
        control_count += static_cast<std::uint32_t>(take);
        // P1-1：运行时层（登记表）已经因为单窗口上限丢弃过控件时，
        // 写端这里看到的 controls.size() 已经被裁到 512，`take < size` 永远为假，
        // 于是 kFlagTruncated 永不置位 → 前端拿不到"面板过长"提示。
        // 所以要把运行时的丢弃事实也反映到标志位上。
        if (frame.windows[w].dropped_controls != 0) {
            flags |= kFlagTruncated;
        }
        result.dropped_controls += frame.windows[w].dropped_controls;
        if (take < frame.windows[w].controls.size()) {
            flags |= kFlagTruncated;
            result.dropped_controls +=
                static_cast<std::uint32_t>(frame.windows[w].controls.size() - take);
        }
    }

    // ── 2) 在本地组装整块镜像：先写影子缓冲，最后一次性 memcpy 进 shm ──
    // 「先组装、后拷贝」让 shm 写入窗口尽可能短，降低读端撞上奇 seq 的概率。
    std::vector<std::uint8_t> controls(
        static_cast<std::size_t>(control_count) * kControlStride, 0);
    std::vector<std::uint8_t> windows(window_count * kWindowStride, 0);

    for (std::size_t w = 0; w < window_count; ++w) {
        const FrameWindow& source = frame.windows[w];
        std::uint8_t* record = windows.data() + w * kWindowStride;
        std::uint32_t record_flags = source.flags;
        bool title_truncated = false;
        bool plugin_truncated = false;
        bool display_truncated = false;
        const std::uint32_t title_length = CopyTextToField(
            reinterpret_cast<char*>(record + offsetof(WindowRecord, title)),
            kTitleMaxBytes, source.title, &title_truncated);
        const std::uint32_t plugin_length = CopyTextToField(
            reinterpret_cast<char*>(record + offsetof(WindowRecord, plugin_id)),
            kPluginIdMaxBytes, source.plugin_id, &plugin_truncated);
        const std::uint32_t display_length = CopyTextToField(
            reinterpret_cast<char*>(record + offsetof(WindowRecord, display_name)),
            kDisplayNameMaxBytes, source.display_name, &display_truncated);
        if (title_truncated) record_flags |= kWindowFlagTitleTruncated;
        if (plugin_truncated) record_flags |= kWindowFlagPluginIdTruncated;
        if (title_truncated || plugin_truncated || display_truncated) flags |= kFlagLabelsTruncated;

        StoreU32(record, offsetof(WindowRecord, flags), record_flags);
        StoreU32(record, offsetof(WindowRecord, title_length), title_length);
        StoreU32(record, offsetof(WindowRecord, control_first), control_first[w]);
        StoreU32(record, offsetof(WindowRecord, control_count), control_in_window[w]);
        StoreU32(record, offsetof(WindowRecord, plugin_id_length), plugin_length);
        StoreU32(record, offsetof(WindowRecord, display_name_length), display_length);
    }

    std::uint32_t written_controls = 0;
    for (std::size_t w = 0; w < window_count; ++w) {
        const FrameWindow& source = frame.windows[w];
        const std::size_t take = control_in_window[w];
        for (std::size_t c = 0; c < take; ++c) {
            const FrameControl& control = source.controls[c];
            std::uint8_t* record = controls.data() +
                static_cast<std::size_t>(written_controls) * kControlStride;
            std::uint32_t record_flags = control.flags;
            bool label_truncated = false;
            bool value_truncated = false;
            const std::uint32_t label_length = CopyTextToField(
                reinterpret_cast<char*>(record + offsetof(ControlRecord, label)),
                kLabelMaxBytes, control.label, &label_truncated);
            const std::uint32_t value_length = CopyTextToField(
                reinterpret_cast<char*>(record + offsetof(ControlRecord, value_text)),
                kValueTextMaxBytes, control.value_text, &value_truncated);
            if (label_truncated) record_flags |= kControlFlagLabelTruncated;
            if (value_truncated) record_flags |= kControlFlagValueTextTruncated;
            if (label_truncated || value_truncated) flags |= kFlagLabelsTruncated;

            StoreU32(record, offsetof(ControlRecord, kind), static_cast<std::uint32_t>(control.kind));
            StoreU32(record, offsetof(ControlRecord, flags), record_flags);
            StoreU32(record, offsetof(ControlRecord, window_index), static_cast<std::uint32_t>(w));
            StoreU32(record, offsetof(ControlRecord, label_length), label_length);
            StoreU32(record, offsetof(ControlRecord, value_int),
                     static_cast<std::uint32_t>(control.value_int));
            std::memcpy(record + offsetof(ControlRecord, value_float), &control.value_float, sizeof(float));
            std::memcpy(record + offsetof(ControlRecord, value_min), &control.value_min, sizeof(float));
            std::memcpy(record + offsetof(ControlRecord, value_max), &control.value_max, sizeof(float));
            std::memcpy(record + offsetof(ControlRecord, value_double), &control.value_double, sizeof(double));
            StoreU32(record, offsetof(ControlRecord, value_text_length), value_length);
            StoreU32(record, offsetof(ControlRecord, value_color_rgba), control.value_color_rgba);
            ++written_controls;
        }
    }

    // ── 3) 内容未变：只刷心跳，不动数据区 ──
    // 读端按 seq 变化判断"有没有新帧"；这里不推进 seq，避免空转时读端每帧
    // 都重解析一遍完全相同的 400KB。frame_serial 同理不推进。
    // 比较只看"本帧实际用到"的区间，不是整块 412KB：插件每帧各发一次，
    // 全量 memcmp 会让空转时也跑到几百 MB/s。
    const bool content_same =
        published_once_ &&
        shadow_control_count_ == written_controls &&
        shadow_window_count_ == static_cast<std::uint32_t>(window_count) &&
        shadow_flags_ == flags &&
        SameBytes(shadow_controls_, controls.data(), controls.size()) &&
        SameBytes(shadow_windows_, windows.data(), windows.size());
    if (content_same) {
        // 内容没变也必须刷新心跳：读端判活只认 heartbeat，不认 seq。
        const double now = MachSeconds();
        StoreF64(base_, kOffHeartbeat, now);
        last_heartbeat_ = now;
        result.written = true;
        return result;
    }

    // ── 4) 发布：seq 加一（奇，写入中）→ 写头与数据 → seq 再加一（偶，稳定）──
    // ⚠️ 严格按这个顺序：读端只在「读到偶数 seq 且前后两次一致」时接受数据。
    const double now = MachSeconds();
    const std::uint64_t serial = [&] {
        std::uint64_t current = 0;
        std::memcpy(&current, base_ + kOffFrameSerial, sizeof(current));
        return current + 1;
    }();

    ++seq_;
    StoreU64(base_, kOffSeq, seq_);

    StoreU32(base_, kOffFlags, flags);
    StoreU32(base_, kOffCount, written_controls);
    StoreU32(base_, kOffWindowCount, static_cast<std::uint32_t>(window_count));
    StoreU32(base_, kOffDroppedControls, result.dropped_controls);
    StoreU32(base_, kOffDroppedWindows, result.dropped_windows);
    StoreF64(base_, kOffBuiltAt, now);
    StoreF64(base_, kOffHeartbeat, now);
    StoreU64(base_, kOffFrameSerial, serial);

    if (!controls.empty()) {
        std::memcpy(base_ + kControlOffset, controls.data(), controls.size());
    }
    if (!windows.empty()) {
        std::memcpy(base_ + kWindowOffset, windows.data(), windows.size());
    }
    // 收缩时把「上一帧用到、本帧不再用到」的那段清零，其余不动：
    // 读端只按 count 读记录，count 之外的字节对它不可见；整块清零既慢又没必要。
    const std::size_t used_controls = static_cast<std::size_t>(written_controls) * kControlStride;
    const std::size_t previous_controls = shadow_controls_.size();
    if (used_controls < previous_controls) {
        std::memset(base_ + kControlOffset + used_controls, 0, previous_controls - used_controls);
    }
    const std::size_t used_windows = static_cast<std::size_t>(window_count) * kWindowStride;
    const std::size_t previous_windows = shadow_windows_.size();
    if (used_windows < previous_windows) {
        std::memset(base_ + kWindowOffset + used_windows, 0, previous_windows - used_windows);
    }

    ++seq_;
    StoreU64(base_, kOffSeq, seq_);

    shadow_controls_ = std::move(controls);
    shadow_windows_ = std::move(windows);
    shadow_control_count_ = written_controls;
    shadow_window_count_ = static_cast<std::uint32_t>(window_count);
    shadow_flags_ = flags;
    published_once_ = true;
    last_heartbeat_ = now;
    result.written = true;

    } catch (...) {
        // 记录镜像分配失败：本帧不写，读端继续看到上一帧（seq 仍是偶数，
        // 不会撕裂）。下一拍会自动重试。
        result.written = false;
    }
    return result;
}

void Writer::Heartbeat() noexcept {
    if (base_ == nullptr) return;
    // 调用方按 20ms 节拍刷新，读端超过 0.75s 标陈旧、超过 1.25s 判失联。
    const double now = MachSeconds();
    // 只改 heartbeat 一个字段：读端判活读它，不需要 seq 参与。
    StoreF64(base_, kOffHeartbeat, now);
    last_heartbeat_ = now;
}

void SplitNamespacedTitle(const std::string_view raw, std::string& visible_title,
                          std::string& plugin_id) {
    visible_title.assign(raw);
    plugin_id.clear();
    constexpr std::string_view marker = "###anomaly-plugin:";
    const std::size_t position = raw.rfind(marker);
    if (position == std::string_view::npos) return;

    visible_title.assign(raw.substr(0, position));
    const std::string_view encoded = raw.substr(position + marker.size());
    const std::size_t colon = encoded.find(':');
    const std::string_view hex = colon == std::string_view::npos ? encoded : encoded.substr(0, colon);
    if (hex.size() % 2 != 0) return;

    std::string decoded;
    decoded.reserve(hex.size() / 2);
    const auto nibble = [](const char value) -> int {
        if (value >= '0' && value <= '9') return value - '0';
        if (value >= 'a' && value <= 'f') return value - 'a' + 10;
        if (value >= 'A' && value <= 'F') return value - 'A' + 10;
        return -1;
    };
    for (std::size_t i = 0; i < hex.size(); i += 2) {
        const int high = nibble(hex[i]);
        const int low = nibble(hex[i + 1]);
        if (high < 0 || low < 0) return;
        decoded.push_back(static_cast<char>((high << 4) | low));
    }
    plugin_id = std::move(decoded);
}

}  // namespace anomaly::ui_channel
