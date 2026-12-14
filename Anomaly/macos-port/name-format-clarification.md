# 类名格式澄清：AHT vs HT（2026-11-27 21:30）

## 结论

`FindObjectsByClass` 用 **vtable 反查**，清单里是 `AHT*` 格式，**代码写 `AHTPlayerCharacter` 是正确的**。
class-verify 报告中「A 前缀必须剥掉」的结论**只适用于 FName 路径，不适用于当前实现**。

## 两条路径的名字来源不同

| 路径 | 名字来源 | 格式 | 谁在用 |
| --- | --- | --- | --- |
| `ClassOf(object)` | `profiles/nte/nte-class-vtables.json` | **`AHT*`** | `FindObjectsByClass` ✅ 当前实现 |
| FName 解析 | GObjects 里 UObject 的 nameOffset | **`HT*`** | 仅用于日志/调试显示 |

## 实测证据

### FName 路径（`HT*`）
扫 GObjects 104058 个命名对象：
```
AHT 开头: 0
HT  开头: 7720
样例: HTML/MassSimpleVisualizationProcessor、HTNPCCharacter ...
```
这与 class-verify 报告数字完全一致。

### vtable 清单路径（`AHT*`）
`ntprofiles/nte/nte-class-vtables.json` 的 `comment` 字段写明来源：
> macOS arm64 __ZTV vmaddrs from the unstripped symbol table.
> Regenerate with: `nm -a <binary> | grep '__ZTV[0-9]*AHT'`

抽查确认清单内是 `AHTAICharacter`、`AHTDiceTreasureBoxActor` 等格式。

## 为什么不能按 class-verify 的建议改

如果按报告把代码里的 `AHTPlayerCharacter` 改成 `HTPlayerCharacter`：

1. `ClassOf` 返回的是 vtable 清单里的 `AHTPlayerCharacter`
2. 比较 `"AHTPlayerCharacter" != "HTPlayerCharacter"`
3. **所有实体都命中不了**，ESP 一个框都画不出来

## 相关代码位置

- `src/game/ue5/macos_memory_probe.cpp` 的 `Impl::ClassOf`（约 205-222 行）
- `src/game/ue5/macos_memory_probe.cpp` 的 `MemoryProbe::FindObjectsByClass`（约 364-383 行）

## class-verify 报告里同样有价值的发现

1. **641 个 AHT 类全部加载到内存**，miss=0，其中 Character/Monster/NPC 55 个、Item 10 个
2. 三重交叉校验：CDO 存在 641/641、CDO 名 `Default__<类名>` 641/641、SuperStruct 641/641
3. **719 个类名含关键词但非 Actor 派生**（UI 控件 568、状态机 45 等），
   这些 `FindObjectsByClass` 拿不到世界坐标，不能作为 ESP 目标
4. 建议按父类链再细分：`HTCloneMonsterPositionManager`、`HTMonsterAreaActor`
   的父类是 `HTVisualActor` 而非 Character
5. `lldb attach` 免 root 可读内存（游戏 adhoc 无 get-task-allow，自签名提权会被 SIGKILL）
