#include "anomaly/macos_headless_ui.hpp"

#include "headless_ui_channel_runtime.hpp"
#include "anomaly/ui_channel.h"

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <string_view>

namespace anomaly {
namespace {

// macOS 后端不创建窗口、不初始化 ImGui，但 anomaly.ui 是插件 ABI 的一部分
// （46 个 manifest 硬依赖它）。这张表只满足 ABI 与「服务可用」判定，不做绘制：
//
//   · 交互类一律返回 0（未点击 / 未修改），插件走「无输入设备」路径；
//   · 出参型函数写 0，调用方按「没有可用尺寸」自行降级；
//   · 不写入插件持有的任何缓冲区 —— on_draw 每帧都跑，写入会把插件配置清空。
//
// 未使用的参数一律写成无名形参：签名本身已经说明语义，headless 版本不读它们，
// 也避免 -Wunused-parameter 的噪音。

namespace {

std::string_view View(const AnomalyStringViewV1 text) noexcept {
    return text.data == nullptr ? std::string_view{} : std::string_view(text.data, text.size);
}

// 统一的控件上报入口：所有"有标签/有值"的控件都必须经过这里，
// 否则前端看到的面板会缺项。
//
// ⚠️ 这个函数是 noexcept，而 `label.assign()` 会分配内存。**必须在函数内部
// 包 try/catch**：异常若逃出 noexcept 边界会直接 std::terminate —— 也就是
// 游戏进程崩溃。注意不能只依赖 EmitControl 的 try/catch：`assign` 发生在
// 调用 EmitControl **之前**，那里根本没被保护（上一轮就是这么漏的）。
// 分配失败 = 本帧少一个控件，插件照常绘制，绝不崩宿主。
void Report(const anomaly::ui_channel::ControlKind kind,
            const AnomalyStringViewV1 label) noexcept {
    try {
        anomaly::ui_channel::FrameControl control;
        control.kind = kind;
        control.label.assign(View(label));
        anomaly::headless_ui::EmitControl(std::move(control));
    } catch (...) {
        // 丢弃这一个控件。不计数、不日志：内存不足时刷日志只会更糟。
    }
}

}  // namespace

void ANOMALY_CALL SetNextWindowSize(void*, float, float, std::uint32_t) {}

int ANOMALY_CALL BeginWindow(
    void* user, AnomalyStringViewV1 title, int* open, std::uint32_t) {
    static_cast<void>(user);
    // open 是插件持有的窗口关闭态。为 0 表示用户此前关闭了窗口，headless 没有
    // 重开入口，必须返回 0 让插件跳过内容（但仍要求它配对调用 end_window）。
    // 不修改 *open：没有用户动作，就不能替用户改变窗口状态。
    const bool visible = open == nullptr || *open != 0;
    anomaly::headless_ui::BeginWindow(View(title), visible);
    return visible ? 1 : 0;
}

void ANOMALY_CALL EndWindow(void* user) {
    static_cast<void>(user);
    anomaly::headless_ui::EndWindow();
}

void ANOMALY_CALL Text(void* user, AnomalyStringViewV1 text) {
    static_cast<void>(user);
    Report(anomaly::ui_channel::ControlKind::kText, text);
}

int ANOMALY_CALL Button(
    void* user, AnomalyStringViewV1 label, float, float) {
    static_cast<void>(user);
    Report(anomaly::ui_channel::ControlKind::kButton, label);
    return 0;
}

int ANOMALY_CALL DrawEntityBbox(
    void*, const AnomalyEspCameraV1*, const AnomalyEspEntityBoundsV1*,
    const AnomalyEspBoxStyleV1*) {
    // 实体框属于游戏画面叠加，走 ESP 共享内存通道，不经过 anomaly.ui。
    return 0;
}

int ANOMALY_CALL Checkbox(void* user, AnomalyStringViewV1 label, int* value) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kCheckbox;
    control.label.assign(View(label));
    // 只读导出：**绝不写回 value**（插件把它当配置存储），只快照当前值。
    control.value_int = value != nullptr && *value != 0 ? 1 : 0;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

int ANOMALY_CALL SliderFloat(
    void* user, AnomalyStringViewV1 label, float* value,
    float minimum, float maximum) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kSliderFloat;
    control.label.assign(View(label));
    // 只读快照；不写回 *value。
    control.value_float = value != nullptr ? *value : 0.0F;
    control.value_min = minimum;
    control.value_max = maximum;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

int ANOMALY_CALL ColorEdit4(void* user, AnomalyStringViewV1 label, float* rgba) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kColorEdit4;
    control.label.assign(View(label));
    if (rgba != nullptr) {
        // 协议里颜色是 RGBA 小端打包，与 ANOMALY_RGBA_V1 同一约定。
        const auto channel = [](const float value) -> std::uint32_t {
            const float clamped = std::clamp(value, 0.0F, 1.0F);
            return static_cast<std::uint32_t>(clamped * 255.0F + 0.5F);
        };
        control.value_color_rgba = channel(rgba[0]) |
            (channel(rgba[1]) << 8u) | (channel(rgba[2]) << 16u) | (channel(rgba[3]) << 24u);
    }
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

int ANOMALY_CALL DrawEntityBox3d(
    void*, const AnomalyEspCameraV1*, const AnomalyEspEntityBoundsV1*,
    const AnomalyEspBoxStyleV1*) {
    return 0;
}

int ANOMALY_CALL DrawEntityLabel(
    void*, const AnomalyEspCameraV1*, const AnomalyEspEntityBoundsV1*,
    AnomalyStringViewV1, std::uint32_t) {
    return 0;
}

void ANOMALY_CALL Separator(void*) {}

int ANOMALY_CALL BeginChild(void*, AnomalyStringViewV1, float, float, std::uint32_t) {
    return 1;
}

void ANOMALY_CALL EndChild(void*) {}

int ANOMALY_CALL BeginTable(
    void*, AnomalyStringViewV1, std::int32_t columns, std::uint32_t, float, float) {
    // 列数非正时 ImGui 不建表；这里同样返回 0，插件会跳过表格内容与 EndTable。
    return columns > 0 ? 1 : 0;
}

void ANOMALY_CALL TableNextRow(void*) {}

int ANOMALY_CALL TableNextColumn(void*) {
    // 恒返回 1 表示「还有下一列」；仓库内所有调用点都是顺序推进列，
    // 没有把它当循环条件，因此不会造成死循环。
    return 1;
}

void ANOMALY_CALL EndTable(void*) {}

int ANOMALY_CALL BeginMenu(void*, AnomalyStringViewV1, int) {
    // 无窗口即无弹出菜单可打开；返回 0 时插件按合同跳过 EndMenu。
    return 0;
}

void ANOMALY_CALL EndMenu(void*) {}

void ANOMALY_CALL OpenPopup(void*, AnomalyStringViewV1) {}

int ANOMALY_CALL BeginPopupModal(
    void*, AnomalyStringViewV1, int*, std::uint32_t) {
    return 0;
}

void ANOMALY_CALL EndPopup(void*) {}

void ANOMALY_CALL CloseCurrentPopup(void*) {}

int ANOMALY_CALL FilterMatch(
    void*, AnomalyStringViewV1 filter, AnomalyStringViewV1 value) {
    // 与 Windows 实现一致：空过滤串匹配全部，其余为大小写无关的子串匹配。
    // 这是纯字符串语义，不依赖输入设备，headless 下必须真实可用 —— 插件用它
    // 决定哪些条目被过滤掉。
    if (filter.data == nullptr || filter.size == 0) return 1;
    if (value.data == nullptr || value.size == 0) return 0;
    const std::string_view needle{filter.data, filter.size};
    const std::string_view haystack{value.data, value.size};
    const auto equal_folded = [](const char left, const char right) {
        return std::tolower(static_cast<unsigned char>(left)) ==
            std::tolower(static_cast<unsigned char>(right));
    };
    const auto found = std::search(
        haystack.begin(), haystack.end(), needle.begin(), needle.end(), equal_folded);
    return found != haystack.end() ? 1 : 0;
}

std::uint32_t ANOMALY_CALL FrameState(void*) {
    // 没有输入设备，也就没有悬停/聚焦/激活状态。
    return ANOMALY_UI_FRAME_V1_NONE;
}

void ANOMALY_CALL SetNextWindowSizeConstraints(
    void*, float, float, float, float) {}

void ANOMALY_CALL GetWindowSize(
    void*, float* width, float* height) {
    // 写 0 而不是留旧值：调用方按「宽度 > 0」判断是否有可用布局，
    // 保留未初始化栈值会让他们算出错误的列宽。
    if (width != nullptr) *width = 0.0F;
    if (height != nullptr) *height = 0.0F;
}

int ANOMALY_CALL InputUInt32(
    void* user, AnomalyStringViewV1 label, std::uint32_t* value,
    std::uint32_t, std::uint32_t) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kInputUInt32;
    control.label.assign(View(label));
    // 32 位无符号可能超过 int32：按位保留，读端按 uint32 解释 value_int 字段。
    control.value_int = value != nullptr ? static_cast<std::int32_t>(*value) : 0;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

int ANOMALY_CALL InputDouble(
    void* user, AnomalyStringViewV1 label, double* value, double, double) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kInputDouble;
    control.label.assign(View(label));
    control.value_double = value != nullptr ? *value : 0.0;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

int ANOMALY_CALL DeveloperModeEnabled(void*) {
    // 无窗口环境没有开发者模式开关，与 Windows 默认值一致。
    return 0;
}

int ANOMALY_CALL InputText(
    void* user, AnomalyStringViewV1 label, char* buffer,
    std::size_t buffer_capacity, std::uint32_t) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kInputText;
    control.label.assign(View(label));
    // 只读快照：读出 buffer 当前文本供前端显示，但**绝不写回**（插件把它当
    // 自己的配置存储）。读取上限用插件声明的容量，不信任其是否写 NUL。
    if (buffer != nullptr && buffer_capacity != 0) {
        std::size_t length = 0;
        while (length < buffer_capacity && buffer[length] != '\0') ++length;
        control.value_text.assign(buffer, length);
    }
    anomaly::headless_ui::EmitControl(std::move(control));
    // 永远返回「未编辑」。
    return 0;
}

int ANOMALY_CALL ButtonEnabled(
    void* user, AnomalyStringViewV1 label, float, float, int enabled) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kButtonEnabled;
    control.label.assign(View(label));
    control.value_int = enabled != 0 ? 1 : 0;
    if (enabled == 0) control.flags |= anomaly::ui_channel::kControlFlagDisabled;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

void ANOMALY_CALL SameLine(void*, float, float) {}

void ANOMALY_CALL SetCursorPosX(void*, float) {}

int ANOMALY_CALL TextLink(
    void* user, AnomalyStringViewV1 label, AnomalyStringViewV1 url) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kTextLink;
    control.label.assign(View(label));
    control.value_text.assign(View(url));
    anomaly::headless_ui::EmitControl(std::move(control));
    // 不排队任何浏览器启动请求：宿主侧没有 URL 消费方，排队只会积压。
    return 0;
}

int ANOMALY_CALL BeginTabBar(void*, AnomalyStringViewV1, std::uint32_t) { return 1; }

int ANOMALY_CALL BeginTabItem(
    void*, AnomalyStringViewV1, int* open, std::uint32_t, int) {
    // 无选中态概念，默认每个标签页都可见；但插件显式关掉（*open == 0）时尊重它。
    return open != nullptr && *open == 0 ? 0 : 1;
}

void ANOMALY_CALL EndTabItem(void*) {}

void ANOMALY_CALL EndTabBar(void*) {}

void ANOMALY_CALL TextWrapped(void* user, AnomalyStringViewV1 text) {
    static_cast<void>(user);
    Report(anomaly::ui_channel::ControlKind::kTextWrapped, text);
}

int ANOMALY_CALL BeginChildAutoFitY(
    void*, AnomalyStringViewV1, float, float) {
    return 1;
}

int ANOMALY_CALL SliderFloatEnabled(
    void* user, AnomalyStringViewV1 label, float* value,
    float minimum, float maximum, int enabled) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kSliderFloat;
    control.label.assign(View(label));
    control.value_float = value != nullptr ? *value : 0.0F;
    control.value_min = minimum;
    control.value_max = maximum;
    if (enabled == 0) control.flags |= anomaly::ui_channel::kControlFlagDisabled;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

void ANOMALY_CALL SetNextItemWidth(void*, float) {}

void ANOMALY_CALL OverlayViewportSize(void*, float* width, float* height) {
    if (width != nullptr) *width = 0.0F;
    if (height != nullptr) *height = 0.0F;
}

int ANOMALY_CALL OverlayGlass(
    void*, float, float, float, float, const AnomalyUiGlassStyleV1*) {
    // 合同：返回 1 表示画了玻璃材质，返回 0 表示走实色回退。headless 两者都不画，
    // 返回 0 让调用方知道「没有材质可用」。
    return 0;
}

void ANOMALY_CALL OverlayRectFilled(
    void*, float, float, float, float, std::uint32_t, float) {}

void ANOMALY_CALL OverlayLine(
    void*, float, float, float, float, std::uint32_t, float) {}

void ANOMALY_CALL OverlayCircle(
    void*, float, float, float, std::uint32_t, float) {}

void ANOMALY_CALL OverlayRingSector(
    void*, float, float, float, float, float, float, std::uint32_t) {}

void ANOMALY_CALL OverlayMeasureText(
    void*, AnomalyStringViewV1, float, float* width, float* height) {
    // 没有字体度量可用，高度写 0：调用方据此跳过整块覆盖层布局，
    // 而不是拿 0 当实际行高去算间距。
    if (width != nullptr) *width = 0.0F;
    if (height != nullptr) *height = 0.0F;
}

void ANOMALY_CALL OverlayText(
    void*, float, float, AnomalyStringViewV1, std::uint32_t, float) {}

int ANOMALY_CALL OverlayGlassRingSector(
    void*, float, float, float, float, float, float,
    const AnomalyUiGlassStyleV1*) {
    return 0;
}

int ANOMALY_CALL DrawScreenPrimitives(
    void*, const AnomalyUiScreenPrimitiveV1*, std::size_t) {
    // 没有绘制后端，一批图元都不会落到画面上，因此返回 0（未追加）。
    // 不遍历数组：既不读插件内存，也就不依赖 count 与 struct_size 的自洽。
    return 0;
}

int ANOMALY_CALL CheckboxSquare(void* user, AnomalyStringViewV1 label, int* value) {
    static_cast<void>(user);
    anomaly::ui_channel::FrameControl control;
    control.kind = anomaly::ui_channel::ControlKind::kCheckboxSquare;
    control.label.assign(View(label));
    control.value_int = value != nullptr && *value != 0 ? 1 : 0;
    anomaly::headless_ui::EmitControl(std::move(control));
    return 0;
}

// 顺序与 include/anomaly/sdk/services/ui.h 的 AnomalyUiServiceV1 逐字段一致。
// 聚合初始化漏填的尾部字段会被补成 nullptr，而 MakeUiProxy 之后调用空指针会崩，
// 因此下面用编译期断言把「55 个槽位全部有实现」钉死。
constexpr AnomalyUiServiceV1 kHeadlessUiService{
    sizeof(AnomalyUiServiceV1), ANOMALY_UI_SERVICE_V1_VERSION, nullptr,
    SetNextWindowSize, BeginWindow, EndWindow, Text, Button, DrawEntityBbox,
    Checkbox, SliderFloat, ColorEdit4, DrawEntityBox3d, DrawEntityLabel,
    Separator, BeginChild, EndChild, BeginTable, TableNextRow, TableNextColumn,
    EndTable, BeginMenu, EndMenu, OpenPopup, BeginPopupModal, EndPopup,
    CloseCurrentPopup, FilterMatch, FrameState,
    SetNextWindowSizeConstraints, GetWindowSize, InputUInt32, InputDouble,
    DeveloperModeEnabled, InputText, ButtonEnabled, SameLine, SetCursorPosX, TextLink,
    BeginTabBar, BeginTabItem, EndTabItem, EndTabBar,
    TextWrapped, BeginChildAutoFitY, SliderFloatEnabled, SetNextItemWidth,
    OverlayViewportSize, OverlayGlass, OverlayRectFilled, OverlayLine, OverlayCircle,
    OverlayRingSector, OverlayMeasureText, OverlayText, OverlayGlassRingSector,
    DrawScreenPrimitives, CheckboxSquare};

constexpr bool AllCallbacksPresent(const AnomalyUiServiceV1& table) noexcept {
    return table.set_next_window_size != nullptr && table.begin_window != nullptr &&
        table.end_window != nullptr && table.text != nullptr &&
        table.button != nullptr && table.draw_entity_bbox != nullptr &&
        table.checkbox != nullptr && table.slider_float != nullptr &&
        table.color_edit4 != nullptr && table.draw_entity_box3d != nullptr &&
        table.draw_entity_label != nullptr && table.separator != nullptr &&
        table.begin_child != nullptr && table.end_child != nullptr &&
        table.begin_table != nullptr && table.table_next_row != nullptr &&
        table.table_next_column != nullptr && table.end_table != nullptr &&
        table.begin_menu != nullptr && table.end_menu != nullptr &&
        table.open_popup != nullptr && table.begin_popup_modal != nullptr &&
        table.end_popup != nullptr && table.close_current_popup != nullptr &&
        table.filter_match != nullptr && table.frame_state != nullptr &&
        table.set_next_window_size_constraints != nullptr &&
        table.get_window_size != nullptr && table.input_uint32 != nullptr &&
        table.input_double != nullptr && table.developer_mode_enabled != nullptr &&
        table.input_text != nullptr && table.button_enabled != nullptr &&
        table.same_line != nullptr && table.set_cursor_pos_x != nullptr &&
        table.text_link != nullptr && table.begin_tab_bar != nullptr &&
        table.begin_tab_item != nullptr && table.end_tab_item != nullptr &&
        table.end_tab_bar != nullptr && table.text_wrapped != nullptr &&
        table.begin_child_auto_fit_y != nullptr &&
        table.slider_float_enabled != nullptr &&
        table.set_next_item_width != nullptr &&
        table.overlay_viewport_size != nullptr && table.overlay_glass != nullptr &&
        table.overlay_rect_filled != nullptr && table.overlay_line != nullptr &&
        table.overlay_circle != nullptr && table.overlay_ring_sector != nullptr &&
        table.overlay_measure_text != nullptr && table.overlay_text != nullptr &&
        table.overlay_glass_ring_sector != nullptr &&
        table.draw_screen_primitives != nullptr &&
        table.checkbox_square != nullptr;
}

static_assert(
    AllCallbacksPresent(kHeadlessUiService),
    "headless UI service table must implement every AnomalyUiServiceV1 slot; "
    "a null slot crashes once plugins call through MakeUiProxy");

}  // namespace

const AnomalyUiServiceV1* HeadlessUiServiceTable() noexcept {
    return &kHeadlessUiService;
}

bool EnsureUiChannelStarted() noexcept {
    // 直接复用登记表的懒启动入口：它已经是幂等的（started 时只返回 IsOpen），
    // 内部也会在失败后允许下一次调用重试。这里不再加一层状态，避免两处状态
    // 不一致（例如这里记成功、登记表因 OOM 失败）。
    return anomaly::headless_ui::EnsureStarted();
}

}  // namespace anomaly