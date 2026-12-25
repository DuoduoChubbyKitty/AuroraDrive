# 异环 ESP 读取工具（macOS）

外部提权读取《异环》游戏进程内存，不注入、不修改游戏文件。输出 `/aurora_esp_v1` v1 共享内存协议所需的实体框。

## 构建

```bash
cd esp_tool
./build.sh
```

同时构建 `esp_read`（读内存，需 sudo）与 `esp_publish`（普通用户写共享内存）。

## 使用（两步，权限分离）

1. 游戏进入实际关卡后，以 sudo 运行读取器（写 JSON）：

```bash
sudo ./esp_read <游戏pid> --json /tmp/aurora_esp_frame.json \
  --viewport 1470x923 --symbol-profile 1.6.1
```

- `--json [path]`：写归一化 JSON；默认 `/tmp/aurora_esp_frame.json`。旧的 `ESP_JSON_OUT` 环境变量仅作兼容别名，已弃用。
- `--viewport WxH`：投影纵横比（默认 1470x923；只影响 x/y 比例，不输出像素）。
- `--symbol-profile 1.6.1`：用 1.6.1 构建的符号地址解析 UE 全局。1.6.1 必需；旧构建可省略，走兼容的字节签名扫描。

2. 以普通用户（不要在 sudo 下）把 JSON 发布到共享内存：

```bash
./esp_publish --json /tmp/aurora_esp_frame.json --loop --seconds 60 --max-age 30
```

- 每 500ms 重读 JSON 写 `/aurora_esp_v1`。`--max-age`（默认 2.0 秒）之后 JSON 会发布为 invalid 帧（count=0），不再复播陈旧框。
- `--loop --seconds N` 限时；不加 `--loop` 单次发布。

## 输出坐标

JSON 与共享内存里的实体坐标是**屏幕归一化 [0,1]、左上原点**，不是像素。AuroraDrive 浮层按显示尺寸再换算并做 y 翻转。

## 能力

- 用 `proc_pidpath` + `proc_regionfilename` 选择主可执行映像的 Mach-O 头；匹配失败回退到最大的 Mach-O 区域。
- 1.6.1 符号定位（`nm` 地址 + `text_base`）：`_GUObjectArray`、`_GWorld`、`__ZL12NamePoolData`（FNamePool 对象；blocks 数组偏移 208）。
- 从 `PersistentLevel` 的 Actors 数组枚举 Actor；解析 FNamePool 类名；沿反射属性链读 `RootComponent → RelativeLocation`（UE5 LWC 3×double）。
- gameplay 相机：`PlayerController → PlayerCameraManager → CameraCachePrivate` 的 `FMinimalViewInfo POV`（POV 在 `CameraCachePrivate+16`，POV 内 Location@0、Rotation@24、FOV@48）。
- 按世界坐标对重复 Actor 去重；归一化框裁剪到 [0,1]。

## 已知限制

- **只枚举 `PersistentLevel->Actors`**：玩家/自车 Pawn 可能位于流式关卡而不在该数组里，因此当前没有自车框。
- **相机 POV 只在正式关卡内有效**：在开始/更新器界面（如 `Updater_P`）相机缓存不是 gameplay 视角，投影值不可用。
- **浮层实际画面本轮未打开验证**（遵守不创建全屏/覆盖窗口的约束）；已用无头 Swift 读端验证到 `EspIpc.readFrame`。
- 需要 sudo（`task_for_pid` 需要特权）；游戏必须进入实际关卡。
- 符号地址是构建相关的（`--symbol-profile`）；游戏再更新后需要更新 profile。
- 本轮工作树改动尚未提交（由用户决定）。

## 关键技术点（踩过的坑）

1. `names.blocksOffset` = 208，不是 16
2. `fproperty.elementSize` = 48，不是 52
3. UE5 LWC：`FVector` / `FRotator` 是 3×double（24 字节），不是 3×float
4. `CameraCachePrivate` 内 POV 偏移 16；POV 内 Location@0、Rotation@24、FOV@48
5. 心跳用 mach 绝对秒；写端在 seq 奇偶两侧加 release 栅栏，Swift 读端在 seq 检查两侧加 `OSMemoryBarrier()` acquire
6. 1.6.1 主映像 `__TEXT` 首选基址 0x100000000 + slide（实测 slide=0x4960000）；RVA 必须加在 Mach-O 头地址 `text_base` 上，不能只加 slide
