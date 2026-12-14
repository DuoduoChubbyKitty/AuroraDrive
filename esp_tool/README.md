# 异环 ESP 读取工具（macOS）

外部提权读取游戏内存，不注入、不修改游戏文件。

## 构建

```bash
./build.sh
```

## 使用

```bash
sudo ./esp_read <游戏pid>
```

## 已完成的能力

- 自动定位游戏主二进制基址
- 自动解析符号：GObjects / GWorld / FNamePool
- 从 ULevel::Actors 枚举实体
- 解析 FNamePool 得到真实类名
- 沿属性链读 RootComponent → RelativeLocation
- 按 UE5 LWC 读 3×double 世界坐标

## 已知限制

- 游戏必须已经进入有实体的地图；停在更新器地图时只能读到预览角色
- 需要 sudo（task_for_pid 需要特权）

## 关键技术点（踩过的坑）

1. `names.blocksOffset` = 208，不是 16
2. `fproperty.elementSize` = 48，不是 52
3. UE5 LWC：FVector 是 3×double（24 字节），不是 3×float
