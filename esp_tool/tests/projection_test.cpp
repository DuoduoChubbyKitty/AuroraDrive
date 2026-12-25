// esp_projection_test.cpp — esp_projection.h 的纯函数单测（不需要游戏/共享内存）
// 编译：clang++ -std=c++17 -Wall -Wextra -o /tmp/esp_projection_test esp_tool/tests/projection_test.cpp
#include "../esp_projection.h"

#include <cmath>
#include <cstdio>

namespace {

int g_pass = 0;
int g_fail = 0;

void Check(bool condition, const char* name) {
    if (condition) {
        ++g_pass;
        std::printf("  PASS %s\n", name);
    } else {
        ++g_fail;
        std::printf("  FAIL %s\n", name);
    }
}

bool Near(double a, double b, double epsilon = 1e-9) {
    return std::fabs(a - b) <= epsilon * (1.0 + std::fabs(a) + std::fabs(b));
}

constexpr double kDegreeToRadian = 3.14159265358979323846 / 180.0;

}  // namespace

int main() {
    using esp_tool::CameraPose;
    using esp_tool::ProjectedBox;
    using esp_tool::ProjectWorldToNormalizedBox;

    CameraPose camera;
    camera.valid = true;
    camera.field_of_view_degrees = 90.0;
    const double aspect = 1470.0 / 923.0;
    const double tan_half = std::tan(45.0 * kDegreeToRadian);
    const double focal_in_heights = aspect / (2.0 * tan_half);

    {
        ProjectedBox box;
        const double world[3] = {1000.0, 0.0, 0.0};
        Check(ProjectWorldToNormalizedBox(camera, world, aspect, box), "正前方点可投影");
        Check(Near(box.center_x, 0.5) && Near(box.center_y, 0.5),
              "正前方点中心 = 屏幕中心 (0.5, 0.5)");
        Check(Near(box.height, focal_in_heights * 180.0 / 1000.0),
              "高度 = focal_in_heights × 180cm / depth（归一化）");
        Check(Near(box.width, focal_in_heights * 90.0 / 1000.0 / aspect),
              "宽度按像素比例 0.5 并除以视口纵横比");
        Check(Near(box.width / box.height, 0.5 / aspect), "宽高比按屏幕像素仍是 0.5");
    }
    {
        ProjectedBox box;
        const double right_world[3] = {1000.0, 1000.0, 0.0};
        Check(ProjectWorldToNormalizedBox(camera, right_world, aspect, box),
              "+Y 世界点可投影");
        Check(Near(box.center_x, 1.0), "UE +Y（右）映射到归一化 x=1.0（旧代码会镜像到 0.0）");
        const double up_world[3] = {1000.0, 0.0, 1000.0};
        Check(ProjectWorldToNormalizedBox(camera, up_world, aspect, box), "+Z 世界点可投影");
        Check(Near(box.center_y, 0.5 - aspect / 2.0),
              "UE +Z（上）映射到 y<0.5（y 向下，水平 90° FOV 且 vfov 更窄）");
    }
    {
        ProjectedBox box;
        const double world[3] = {1000.0, 100.0, 100.0};
        Check(ProjectWorldToNormalizedBox(camera, world, aspect, box), "斜前方点可投影");
        Check(Near(box.center_x, 0.5 + 0.1 / (2.0 * tan_half)), "x = 0.5 + (right/depth)/(2tan(hfov/2))");
        Check(Near(box.center_y, 0.5 - 0.1 * focal_in_heights), "y = 0.5 - (up/depth)×focal_in_heights");
    }
    {
        ProjectedBox box;
        const double world_near[3] = {1000.0, 0.0, 0.0};
        ProjectWorldToNormalizedBox(camera, world_near, 1.0, box);
        const double h1 = box.height;
        ProjectWorldToNormalizedBox(camera, world_near, 2.0, box);
        Check(Near(box.height, 2.0 * h1), "水平 FOV 固定时，归一化高度随纵横比线性变化");
    }
    {
        ProjectedBox box;
        const double behind[3] = {-100.0, 0.0, 0.0};
        Check(!ProjectWorldToNormalizedBox(camera, behind, aspect, box), "相机后方返回 false");
        const double at_camera[3] = {0.0, 0.0, 0.0};
        Check(!ProjectWorldToNormalizedBox(camera, at_camera, aspect, box), "depth<=1 返回 false");
        const double nan_world[3] = {NAN, 0.0, 0.0};
        Check(!ProjectWorldToNormalizedBox(camera, nan_world, aspect, box), "非有限世界坐标返回 false");
        const double normal[3] = {1000.0, 0.0, 0.0};
        Check(!ProjectWorldToNormalizedBox(camera, normal, 0.0, box), "纵横比 0 返回 false");
        CameraPose invalid = camera;
        invalid.valid = false;
        Check(!ProjectWorldToNormalizedBox(invalid, normal, aspect, box), "相机无效返回 false");
        CameraPose bad_fov = camera;
        bad_fov.field_of_view_degrees = 180.0;
        Check(!ProjectWorldToNormalizedBox(bad_fov, normal, aspect, box), "FOV=180 返回 false");
    }
    {
        // 与旧代码「1470x923 像素再除」「浮层再乘屏幕尺寸」错误链路做定量对照：
        // 旧输出 center_x=735px → 若按协议归一化会给 0.5；新输出直接就是 0.5。
        ProjectedBox box;
        const double world[3] = {1000.0, 0.0, 0.0};
        ProjectWorldToNormalizedBox(camera, world, aspect, box);
        Check(box.center_x >= 0.0 && box.center_x <= 1.0 && box.center_y >= 0.0 && box.center_y <= 1.0,
              "输出在归一化 [0,1] 内（不是 735 这样的像素值）");
    }

    std::printf("projection: %d passed, %d failed\n", g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}
