#include "headless_ui_channel_runtime.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <thread>

namespace anomaly::headless_ui {
namespace {

using ui_channel::FrameControl;
using ui_channel::FrameWindow;
using ui_channel::Writer;

// 窗口在登记表里的存活时间：超过它没有再次 begin_window 就被移除。
// 取值依据：后端循环是 16ms 一拍（platform_host_macos.cpp kBackendTickInterval），
// 1.0s = 62 拍。插件正常绘制时每拍刷新一次，余量极大；插件卸载/关窗口后
// 最多晚 1.0s 从画面上消失，用户感知为"稍有延迟地关闭"，不会闪。
// 不能取太小（< 0.2s）：某拍插件因内部分支没有绘制窗口，会被误判成消失而闪烁。
constexpr double kWindowTtlSeconds = 1.0;

// 窗口过期扫描与心跳共用 20ms 节拍。
constexpr auto kPublishInterval = std::chrono::duration<double>(ui_channel::kHeartbeatIntervalSec);

struct Entry {
    // 槽位是否被占用。**不能用"标题与插件 ID 都为空"来判断**：插件真的画了
    // 一个无标题、且拿不到插件 ID 的窗口时，那个启发式会把它当成空槽位，
    // 于是它永不过期、下标永不回收。用显式布尔量。
    bool live{false};
    // 登记表的 map key。**在这里存一份**而不是每次 MakeKey 重算：过期扫描在
    // noexcept 链上，而 MakeKey 会分配字符串，一旦 bad_alloc 就是 terminate。
    std::string key;
    std::string plugin_id;
    std::string display_name;
    std::string title;
    std::uint32_t flags{0};
    std::uint32_t dropped_controls{0};
    std::vector<FrameControl> controls;
    double last_seen{0.0};
};

struct State {
    std::mutex mutex;
    std::deque<Entry> entries;              // deque：元素地址稳定，下标不受扩容影响
    std::map<std::string, std::size_t> index;  // key -> entries 下标
    std::vector<std::size_t> free_slots;    // 已删除条目的下标复用池

    // 窗口栈：**定长数组**，push/pop 都不分配、不可能抛异常。
    // 为什么必须是定长的：插件用 anomaly::sdk::UiWindow 的 RAII 包装，
    // 它的析构**无条件**调用 end_window —— 即使 begin_window 因为分配失败
    // 提前返回，end_window 也一定会来。若栈用 vector 且 begin 失败时没压栈，
    // 这个 end 就会把**父窗口**弹掉，导致后续控件挂错窗口。
    // 定长栈让"压一个哨兵"永远成功，从而天然配平。
    static constexpr std::size_t kMaxWindowDepth = 16;  // 实测插件最多 1 层，16 层余量极大
    static constexpr std::size_t kNoWindow = static_cast<std::size_t>(-1);
    std::array<std::size_t, kMaxWindowDepth> window_stack{};
    std::size_t window_depth{0};
    // begin 因栈溢出被放弃的次数：对应的 end 到来时直接吞掉（不弹父窗口）。
    std::size_t orphan_ends{0};

    std::atomic<bool> running{false};
    std::thread publisher;
    Writer writer;
    bool started{false};
    bool publish_pending{true};
};

// 进程级单例；**可返回 nullptr**。
//
// 为什么必须可空：Instance() 被 noexcept 的入口（EnsureStarted / BeginWindow /
// EmitControl / EndWindow）调用，而 `new State()` 会分配内存——bad_alloc 逃出
// noexcept 边界就是 std::terminate，即游戏进程崩溃。所以用 nothrow new：
// 分配失败返回 nullptr，调用方各自降级（丢弃本帧窗口/控件，下次 Draw 重试）。
//
// 为什么仍然泄漏（不析构）：State 里有一个 std::thread。静态对象退出时析构，
// 若发布线程仍 joinable 会 std::terminate——只在没调过 Stop() 的路径上出现
// （生产路径正是如此）。泄漏后进程退出由内核回收。
//
// 线程安全：双检 + mutex；首个调用者都在 Draw 线程上串行（发布线程只有
// EnsureStarted 成功后才启动），mutex 只防理论上的并发首调。
State* Instance() noexcept {
    static std::atomic<State*> instance{nullptr};
    static std::mutex init_mutex;
    State* current = instance.load(std::memory_order_acquire);
    if (current != nullptr) return current;
    std::lock_guard<std::mutex> lock(init_mutex);
    if (instance.load(std::memory_order_relaxed) == nullptr) {
        instance.store(new (std::nothrow) State(), std::memory_order_release);
    }
    return instance.load(std::memory_order_acquire);
}

// 条目 key：插件 ID + 分隔符 + 窗口标题。同一插件的同名窗口视为同一个。
// 用 0x1f（单元分隔符）而不是 ':' —— 插件 ID 与标题里都可能出现 ':'。
std::string MakeKey(const std::string_view plugin_id, const std::string_view title) {
    std::string key(plugin_id);
    key.push_back('\x1f');
    key.append(title);
    return key;
}

// 把 index 压栈。失败场景压哨兵 kNoWindow，保证后续 end_window 能配平。
void PushWindow(State& state, const std::size_t index) noexcept {
    if (state.window_depth >= State::kMaxWindowDepth) {
        ++state.orphan_ends;   // 栈满：本次 begin 放弃，由对应的 end 消费
        return;
    }
    state.window_stack[state.window_depth++] = index;
}

// ⚠️ **不能标 noexcept**：push_back 会分配内存。这里若标 noexcept，bad_alloc
// 会在函数边界直接 std::terminate，EmitControl 的 try/catch 根本接不到
// （P0 实测就是漏的这条）。异常必须能传到 EmitControl 被吞掉。
void AppendControl(const FrameControl& control) {
    State* state_pointer = Instance();
    if (state_pointer == nullptr) return;   // 单例未建立：丢弃本控件
    State& state = *state_pointer;
    if (state.window_depth == 0) {
        // 控件出现在 begin_window 之外（插件把控件画在窗口外面）。协议里
        // window_index 是必填的，这里直接丢弃；不是错误路径，不记日志。
        return;
    }
    const std::size_t index = state.window_stack[state.window_depth - 1];
    if (index == State::kNoWindow) return;   // 该窗口登记失败：不把控件挂到父窗口
    if (index >= state.entries.size()) return;
    Entry& entry = state.entries[index];
    if (entry.controls.size() >= ui_channel::kMaxControlsPerWindow) {
        // 单窗口上限：不静默丢，记数并通过头部标志告诉前端。
        ++entry.dropped_controls;
        return;
    }
    entry.controls.push_back(control);
}

// 构建一帧快照：把所有未过期窗口按"首次出现顺序"排好，控件紧跟在所属窗口
// 之后连续存放，窗口记录的 control_first/control_count 指向该区间。
ui_channel::Frame BuildFrame(const State& state) {
    ui_channel::Frame frame;
    frame.windows.reserve(state.entries.size());
    for (const Entry& entry : state.entries) {
        if (!entry.live) continue;
        FrameWindow window;
        window.plugin_id = entry.plugin_id;
        window.display_name = entry.display_name;
        window.title = entry.title;
        window.flags = entry.flags;
        window.dropped_controls = entry.dropped_controls;
        window.controls = entry.controls;
        frame.windows.push_back(std::move(window));
    }
    return frame;
}

void ExpireEntries(State& state, double now) noexcept;

// 持有 state.mutex。窗口栈清空后才能发布完整帧，失败时保留待发布状态。
void PublishLocked(State& state, double now) noexcept {
    if (state.window_depth == 0) {
        ExpireEntries(state, now);
        if (state.publish_pending) {
            try {
                if (state.writer.Publish(BuildFrame(state)).written) {
                    state.publish_pending = false;
                    return;
                }
            } catch (...) {
                // 内存不足时保留上一帧，下一拍重试。
            }
        }
    }
    state.writer.Heartbeat();
}

// 清理超过 TTL 的条目，并复用其下标。
//
// 这个函数在发布线程里被调用，而调用链的终点是 noexcept 的入口；任何
// 抛出都会变成 std::terminate。free_slots.push_back 会分配，所以单独兜住：
// 最坏情况只是这一轮没回收下标（下次 Draw 还会再判一次到期），不影响正确性。
void ExpireEntries(State& state, const double now) noexcept {
    for (std::size_t index = 0; index < state.entries.size(); ++index) {
        Entry& entry = state.entries[index];
        if (!entry.live) continue;  // 已释放的槽位
        if (now - entry.last_seen <= kWindowTtlSeconds) continue;
        state.publish_pending = true;
        state.index.erase(entry.key);   // 用已存的 key：不分配、不会抛
        entry = Entry{};                // 释放字符串与控件内存
        try {
            state.free_slots.push_back(index);
        } catch (...) {
            // 槽位已清空（live=false），下标暂时不可复用而已。
        }
    }
}

void PublisherLoop() {
    State* state_pointer = Instance();
    if (state_pointer == nullptr) return;   // 理论不可达：线程启动前单例必已建立
    State& state = *state_pointer;
    while (state.running.load(std::memory_order_acquire)) {
        {
            std::scoped_lock lock(state.mutex);
            PublishLocked(state, Writer::MachSeconds());
        }
        std::this_thread::sleep_for(kPublishInterval);
    }
}

}  // namespace

bool EnsureStarted() noexcept {
    // 整体包 try/catch：Open 内部会分配字符串（通道名/错误信息），异常若穿透
    // 这个 noexcept 边界会直接 terminate（游戏崩溃）。失败一律视为"未启动"，
    // 下次 Draw 会重试。
    try {
    State* state_pointer = Instance();
    if (state_pointer == nullptr) return false;   // 单例分配失败：下次 Draw 再试
    State& state = *state_pointer;
    std::scoped_lock lock(state.mutex);
    if (state.started) return state.writer.IsOpen();
    std::string error;
    if (!state.writer.Open(error)) {
        // 打不开通道不算失败：headless UI 服务必须照常工作（插件不能因为
        // 导出通道不可用而无法绘制）。下次调用会重试。
        return false;
    }
    state.publish_pending = true;
    state.started = true;
    state.running.store(true, std::memory_order_release);
    try {
        state.publisher = std::thread(PublisherLoop);
    } catch (...) {
        // 线程创建失败（资源耗尽）。这是 noexcept 函数，异常逃出去会
        // std::terminate —— 也就是**游戏崩溃**。通道是可选能力，宁可没有
        // 导出，也不能让宿主进程死掉：关闭通道、退回"只有绘制线程同步发布"
        // 的降级模式（EndWindow 里仍会发布完整帧）。
        state.running.store(false, std::memory_order_release);
        state.writer.Close();
        state.started = false;
        return false;
    }
    // 正常退出时收尾：join 发布线程 + 关闭并 unlink 自己创建的通道。
    // State 本身故意泄漏（见 Instance()），但 atexit 早于静态析构运行，
    // 所以这里能安全地 Stop()。异常退出不会走到这里，由下次 Open() 的
    // 先 unlink 再重建兜底。
    // atexit 只注册一次：C 标准保证至少 32 个槽位，反复 Start/Stop 会把
    // 槽位耗光（多余的注册会静默失败，行为不确定）。
    static bool exit_hook_registered = false;
    if (!exit_hook_registered) {
        std::atexit(&Stop);
        exit_hook_registered = true;
    }
    return true;
    } catch (...) {
        return false;
    }
}

void Stop() noexcept {
    State* state_pointer = Instance();
    if (state_pointer == nullptr) return;
    State& state = *state_pointer;
    if (!state.started) return;
    state.running.store(false, std::memory_order_release);
    try {
        if (state.publisher.joinable()) state.publisher.join();
    } catch (...) {
        // join 抛异常极罕见（同线程/已 detach）。Stop 在 atexit 路径上，
        // 这里吞掉并继续卸载资源，不让退出流程变成 terminate。
    }
    std::scoped_lock lock(state.mutex);
    state.writer.Close();
    state.started = false;
}

void BeginWindow(const std::string_view raw_title, const bool open_state) noexcept {
    // 每次绘制都可能带着新插件出现，所以在这里懒启动通道。
    static_cast<void>(EnsureStarted());

    // 这一段里可能抛异常的是字符串分配与容器插入。全部放在 push_stack **之前**：
    // 一旦 push_stack 已成功，函数就不可能再抛，也就不需要"回滚栈"。
    // （早期版本在 catch 里无条件 pop_back，若 push 本身抛异常会误弹父窗口，
    //   把嵌套窗口的栈搞乱。）
    std::size_t index = 0;
    bool entered = false;   // 本帧是否成功登记；失败时压哨兵配平
    try {
        State* state_pointer = Instance();
        if (state_pointer == nullptr) {
            // 单例都建不起来：按"登记失败"处理，下方压哨兵配平即可。
            entered = false;
        } else {
        State& state = *state_pointer;
        std::scoped_lock lock(state.mutex);

        // P1-3：深度检查必须**在任何登记动作之前**。
        // 否则第 17 层 begin 会先被登记进 entries/index，再被 PushWindow 拒栈，
        // 于是发布出一个 controls=0 的幽灵空窗口（前端看到空面板，直到 TTL 过期）。
        // 这里的判据与 PushWindow 相同：栈满即放弃，且不留任何登记痕迹。
        if (state.window_depth >= State::kMaxWindowDepth) {
            ++state.orphan_ends;   // 由随后的 end_window 消费配平
            return;                // 不登记、不压栈
        }

        std::string visible_title;
        std::string plugin_id;
        ui_channel::SplitNamespacedTitle(raw_title, visible_title, plugin_id);

        const std::string key = MakeKey(plugin_id, visible_title);
        const auto found = state.index.find(key);
        if (found != state.index.end()) {
            index = found->second;
        } else {
            // 新建条目：任何一步抛异常都必须把"已登记的下标 / 已取的 free slot"
            // 回滚，否则该下标会永久卡在 map 里指向一个 live=false 的空条目，
            // 槽位既不可见也不可复用（慢速内存泄漏 + 前端少一个窗口）。
            bool took_free_slot = false;
            try {
                if (!state.free_slots.empty()) {
                    index = state.free_slots.back();
                    state.free_slots.pop_back();
                    took_free_slot = true;
                } else {
                    index = state.entries.size();
                    state.entries.emplace_back();
                }
                state.index.emplace(key, index);
                Entry& created = state.entries[index];
                created.live = true;
                created.key = key;
                created.plugin_id = plugin_id;
                // 显示名：宿主目前只注入插件 ID，没有显示名。留空由前端回退。
                created.display_name.clear();
                // P1-2：**不要预截**。写端 CopyTextToField 会按
                // kTitleMaxBytes 截断并置 kWindowFlagTitleTruncated /
                // kFlagLabelsTruncated；这里若先 ClampUtf8，写端永远看不到
                // 超长标题，两个标志就永不置位（前端拿不到"被截断"提示）。
                created.title = visible_title;
                created.controls.clear();
                created.dropped_controls = 0;
                created.last_seen = Writer::MachSeconds();
            } catch (...) {
                state.index.erase(key);
                if (index < state.entries.size()) state.entries[index] = Entry{};
                if (took_free_slot) {
                    try { state.free_slots.push_back(index); } catch (...) {}
                }
                throw;
            }
        }

        Entry& entry = state.entries[index];
        entry.last_seen = Writer::MachSeconds();
        // 插件通过 *open 表达"用户此前关掉了这个窗口"。headless 没有重开入口，
        // 但必须如实导出这个状态，前端才能显示成"已关闭"而不是画一个空壳。
        if (open_state) {
            entry.flags &= ~ui_channel::kWindowFlagHidden;
        } else {
            entry.flags |= ui_channel::kWindowFlagHidden;
        }
        // 每次 begin_window 都重建该窗口的控件列表：插件这一帧画了哪些就是哪些，
        // 不复用上一帧的（否则插件删掉的控件会永远留在画面上）。
        entry.controls.clear();
        entry.dropped_controls = 0;

        state.publish_pending = true;
        entered = true;
        PushWindow(state, index);
        }   // end else (state_pointer != nullptr)
    } catch (...) {
        // 分配失败（字符串/map/vector）：本帧窗口不入表，插件照常绘制。
        // 不记录日志 —— 每帧都走到这里时刷日志比不记录更糟。
        entered = false;
    }
    if (!entered) {
        // 关键：仍要压一个哨兵。插件的 UiWindow 析构会无条件调 end_window，
        // 不压的话那个 end 会弹掉父窗口。压哨兵则本帧控件被丢弃、栈保持配平。
        State* state_pointer = Instance();
        if (state_pointer == nullptr) return;   // 单例都没有：连栈都没有，直接返回
        State& state = *state_pointer;
        std::scoped_lock lock(state.mutex);
        PushWindow(state, State::kNoWindow);
    }
}

void EndWindow() noexcept {
    State* state_pointer = Instance();
    if (state_pointer == nullptr) return;
    State& state = *state_pointer;
    std::scoped_lock lock(state.mutex);
    // 必须**先**消费 orphan：栈满时 begin 没有压栈，由对应的 end 配平。
    // 若先看 depth 再弹栈，这个 end 会把合法的父窗口弹掉，后续控件就挂错窗口。
    // LIFO 保证"失败的 begin 之后紧接着就是它的 end"（UiWindow 是 RAII），
    // 多个失败嵌套时也按相反顺序递减，计数天然正确。
    if (state.orphan_ends > 0) {
        --state.orphan_ends;
        return;
    }
    if (state.window_depth == 0) {
        // 多余的 end（插件没配对 begin）。吞掉，绝不提前发布或弹别人的栈。
        return;
    }
    const std::size_t index = state.window_stack[--state.window_depth];
    if (index != State::kNoWindow && index < state.entries.size()) {
        state.entries[index].last_seen = Writer::MachSeconds();
    }
    if (state.window_depth == 0) {
        // 一次 Draw 结束：立即发布完整快照，前端延迟从"最多 20ms"降到"立刻"。
        PublishLocked(state, Writer::MachSeconds());
    }
}

void EmitControl(FrameControl control) noexcept {
    State* state_pointer = Instance();
    if (state_pointer == nullptr) return;
    State& state = *state_pointer;
    std::scoped_lock lock(state.mutex);
    try {
        AppendControl(control);
    } catch (...) {
        // 单窗口控件列表分配失败：丢掉这一个控件，不影响其余控件与本帧发布。
        // 会计入 dropped 计数吗？不 —— dropped 的语义是"容量截断"，把内存
        // 失败混进去会让前端看到错误的截断原因。静默丢弃，下次 Draw 会重来。
    }
}

}  // namespace anomaly::headless_ui