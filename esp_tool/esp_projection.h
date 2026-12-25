#pragma once

// ============================================================================
//  esp_projection.h — 世界坐标 → 屏幕归一化包围盒（纯函数，可单测）
//
//  【输出空间】屏幕归一化 [0,1]，左上原点、y 向下 —— 与
//  Anomaly/include/anomaly/esp_channel.h 和 EspIpc.swift 的坐标约定一致。
//  Swift 浮层 ESPOverlayGeometry.screenRect 会再乘屏幕尺寸并翻转 y；
//  所以这里绝不能输出像素（以前写死 1470×923 像素，浮层再乘一次屏幕尺寸，
//  框会放大到屏幕外）。
//
//  【视口】归一化坐标本身不依赖像素尺寸，但透视投影的纵横比依赖视口。
//  调用方传入 viewport_aspect = 视口宽 / 视口高。默认沿用旧代码假设的
//  1470×923 视口的宽高比，可用 --viewport WxH 覆盖。
//
//  【FOV】UE `UCameraComponent::FieldOfView` 是**水平**视场角。旧代码按
//  垂直 FOV 算 (height/2)/tan(fov/2)，在 16:9 下会把框算小；这里按水平 FOV
//  换算：f_px = (W/2)/tan(hfov/2)，再除以视口高度得到「以视口高为单位」
//  的焦距 focal_in_heights = aspect / (2 tan(hfov/2))。
//
//  【人物锚点】世界位置按 UE 角色根组件的**底部中心**处理（脚底）：
//  纵向框向上延伸 1.8m，横向 0.9m（与原实现的 0.5 宽高比一致）。
// ============================================================================

#include <cmath>
#include <cstddef>

namespace esp_tool {

struct CameraPose {
    double location[3] = {0.0, 0.0, 0.0};
    double rotation[3] = {0.0, 0.0, 0.0};  // Pitch, Yaw, Roll（度，FRotator）
    double field_of_view_degrees = 90.0;   // UE UCameraComponent::FieldOfView（水平）
    bool valid = false;
};

struct ProjectedBox {
    double center_x = 0.0;  // 归一化，左上原点
    double center_y = 0.0;
    double width = 0.0;     // 归一化宽/高
    double height = 0.0;
    double depth = 0.0;     // 沿相机前向的距离（UE 厘米）
};

inline bool ProjectWorldToNormalizedBox(const CameraPose& camera,
                                        const double world[3],
                                        double viewport_aspect,
                                        ProjectedBox& out) {
    out = ProjectedBox{};
    if (!camera.valid) return false;
    if (!std::isfinite(viewport_aspect) || !(viewport_aspect > 0.0)) return false;
    for (int axis = 0; axis < 3; ++axis) {
        if (!std::isfinite(camera.location[axis]) || !std::isfinite(camera.rotation[axis]) ||
            !std::isfinite(world[axis])) {
            return false;
        }
    }
    if (!(camera.field_of_view_degrees > 1.0 && camera.field_of_view_degrees < 179.0)) return false;

    constexpr double kDegreeToRadian = 3.14159265358979323846 / 180.0;
    const double pitch = camera.rotation[0] * kDegreeToRadian;
    const double yaw = camera.rotation[1] * kDegreeToRadian;
    const double roll = camera.rotation[2] * kDegreeToRadian;
    const double sp = std::sin(pitch), cp = std::cos(pitch);
    const double sy = std::sin(yaw), cy = std::cos(yaw);
    const double sr = std::sin(roll), cr = std::cos(roll);

    // UE 的 FRotationMatrix 基向量（前向 +X、右向 +Y、上向 +Z，左手系）。
    // 与 Anomaly/src/game/ue5/macos_memory_probe.cpp 的 ProjectPointToScreen
    // 同口径；旧 esp_read 的 right=(sinYaw,-cosYaw,0) 符号相反，会把左右镜像。
    const double forward_x = cp * cy;
    const double forward_y = cp * sy;
    const double forward_z = sp;
    const double right_x = cy * sp * sr - sy * cr;
    const double right_y = sy * sp * sr + cy * cr;
    const double right_z = -cp * sr;
    const double up_x = -cy * sp * cr - sy * sr;
    const double up_y = -sy * sp * cr + cy * sr;
    const double up_z = cp * cr;

    const double dx = world[0] - camera.location[0];
    const double dy = world[1] - camera.location[1];
    const double dz = world[2] - camera.location[2];
    const double depth = dx * forward_x + dy * forward_y + dz * forward_z;
    if (!(depth > 1.0)) return false;  // 相机前方 1cm 以内 / 后方：丢弃

    const double tan_half_horizontal =
        std::tan(camera.field_of_view_degrees * kDegreeToRadian * 0.5);
    if (!(tan_half_horizontal > 1.0e-9)) return false;
    // 视口高为单位的焦距（见文件头 FOV 推导）。
    const double focal_in_heights = viewport_aspect / (2.0 * tan_half_horizontal);

    const double right = dx * right_x + dy * right_y + dz * right_z;
    const double up = dx * up_x + dy * up_y + dz * up_z;

    // 归一化：x 除以视口宽（= focal_in_heights / aspect），y 除以视口高。
    out.center_x = 0.5 + (right / depth) / (2.0 * tan_half_horizontal);
    out.center_y = 0.5 - (up / depth) * focal_in_heights;
    // 1.8m（180cm）高、0.9m（90cm）宽的盒（UE 世界单位是厘米）。
    out.height = focal_in_heights * 180.0 / depth;
    out.width = focal_in_heights * 90.0 / depth / viewport_aspect;
    out.depth = depth;
    return std::isfinite(out.center_x) && std::isfinite(out.center_y) &&
           std::isfinite(out.width) && std::isfinite(out.height) &&
           out.width > 0.0 && out.height > 0.0;
}

}  // namespace esp_tool
