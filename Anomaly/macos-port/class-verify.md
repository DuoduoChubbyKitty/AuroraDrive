# 类名真机核实

核实时间：2026-11-27 21:16 (+0800)

## 结论

**全部目标类已加载到内存，类名真实存在。**二进制 vtable 符号里的 641 个 `AHT*` 类名，
在 GObjects 里全部找到对应的 UClass 对象，缺失 0 个。其中：

- 可作为世界实体的 **Character / Monster / NPC 类：55 个**
- 可作为世界实体的 **Item / TreasureBox / DropBox 类：10 个**
- 去重后共 **64 个不同类**（`HTMonsterDropBoxActor` 名字同时含 `Monster` 与 `DropBox`，两组各计一次）
- 其余 719 个是同名关键词的 UI 控件、状态机、组件、配置资产、ListObject 等非 Actor 类

这意味着游戏进世界后，用 `FindObjectsByClass` 按这些类名找实例的前提条件成立。

## 关键发现：`A` 前缀必须剥掉

二进制符号是 C++ 名 `AHTCharacter`，但它在 UE 反射系统里注册的类名是 `HTCharacter`。
UE 的 `A`（Actor）/ `U`（UObject）/ `F`（普通结构）前缀属于 C++ 命名约定，注册到 UClass 时会被剥掉。

实测证据：GObjects 里 104058 个带名对象中，以 `AHT` 开头的 **0 个**，
以 `HT` 开头的 **7720 个**。因此代码里匹配类名必须用 `HT` 前缀，写 `AHT` 会全部失配。

## 实测环境

| 项目 | 值 |
| --- | --- |
| 游戏进程 | `异环` PID 52639（`/Volumes/游戏/Applications/异环_nosandbox.app`） |
| 游戏版本 | 1.5.1 (0.0.62)，arm64 |
| 当前地图 | `Updater_P` 更新器地图（未进世界） |
| GObjects | `0x112835B60`（与已知真机值一致） |
| FNamePool | `0x11290AF80`（与已知真机值一致） |
| 对象总数 | count=105186，有效对象 104058 |
| 类对象总数 | 11988 |

## 读取方式（为何没有用 sudo）

`task_for_pid` 对游戏进程在非 root 下返回 `KERN_FAILURE(5)`：
游戏签名是 adhoc 且 entitlements 为空，没有 `get-task-allow`，自签名附加该权限会被内核直接 SIGKILL。

实际采用的是 Apple 签名的 `lldb`：它自带调试凭证，**免 root 即可 attach**。
扫描在 lldb 内用 Python 完成，只调用 `SBProcess.ReadMemory`（纯读），扫完立刻 `detach`，游戏继续运行。

```bash
PID=$(pgrep -x 异环 | head -1)
lldb -p $PID \
  -o "script exec(open('/tmp/gobjects_scan3.py').read())" \
  -o "detach" -o "quit" --batch
```

扫描耗时约 5 秒，输出 1467 行。

## 已加载的 Character/Monster/NPC 类（55 个）

判定口径：能沿 `SuperStruct` 上溯到 `Actor` / `Pawn` / `Character`，即世界实体类。

| 类名 | UClass 地址 | 父类 | 默认对象（CDO） |
| --- | --- | --- | --- |
| `HTAICharacter` | `0x12D780148` | `HTAbilityCharacter` | `Default__HTAICharacter` |
| `HTAbilityCharacter` | `0x12D7804C8` | `HTCharacter` | `Default__HTAbilityCharacter` |
| `HTCharacter` | `0x12D766EC8` | `HottaCharacter` | `Default__HTCharacter` |
| `HTCharacterActor` | `0x12D767248` | `Actor` | `Default__HTCharacterActor` |
| `HTCloneMonsterPositionManager` | `0x12D77CCC8` | `HTVisualActor` | `Default__HTCloneMonsterPositionManager` |
| `HTCompanionCharacter` | `0x12D77FA48` | `HTNPCCharacter` | `Default__HTCompanionCharacter` |
| `HTCrowdAgentCharacter` | `0x12D784748` | `HTCrowdCharacterBase` | `Default__HTCrowdAgentCharacter` |
| `HTCrowdBattleCharacter` | `0x12D7851C8` | `HTCrowdCharacterBase` | `Default__HTCrowdBattleCharacter` |
| `HTCrowdCharacterActorBase` | `0x12D6C7048` | `Pawn` | `Default__HTCrowdCharacterActorBase` |
| `HTCrowdCharacterActorLow_ShareAnim` | `0x12D7858C8` | `HTCrowdCharacterActorBase` | `Default__HTCrowdCharacterActorLow_ShareAnim` |
| `HTCrowdCharacterBase` | `0x12D784AC8` | `HTMonsterCharacter` | `Default__HTCrowdCharacterBase` |
| `HTCrowdCharacter_NPC` | `0x12D785FC8` | `HTNPCCharacter_Sub` | `Default__HTCrowdCharacter_NPC` |
| `HTDroneCharacter` | `0x12DB632C8` | `Character` | `Default__HTDroneCharacter` |
| `HTFTCharacterActor` | `0x12D7AA4C8` | `HTCharacterActor` | `Default__HTFTCharacterActor` |
| `HTFTNPCCharacter` | `0x12DB81CC8` | `HTNPCCharacter` | `Default__HTFTNPCCharacter` |
| `HTFinalTowerPlayerCharacter` | `0x12DB815C8` | `HTPlayerCharacter` | `Default__HTFinalTowerPlayerCharacter` |
| `HTInviteCharacterMgrActor` | `0x12D7E01C8` | `HTVisualActor` | `Default__HTInviteCharacterMgrActor` |
| `HTMassTrafficMonsterVehicle` | `0x12D801248` | `HTMassTrafficMonsterVehicleBase` | `Default__HTMassTrafficMonsterVehicle` |
| `HTMassTrafficMonsterVehicleBase` | `0x12D8015C8` | `Actor` | `Default__HTMassTrafficMonsterVehicleBase` |
| `HTMassTrafficMonsterVehicleLowRes` | `0x12D801948` | `HTMassTrafficMonsterVehicleBase` | `Default__HTMassTrafficMonsterVehicleLowRes` |
| `HTModsCharacter` | `0x12D80BDC8` | `HTMonsterCharacter` | `Default__HTModsCharacter` |
| `HTMonsterAreaActor` | `0x12D80F5C8` | `HTVisualActor` | `Default__HTMonsterAreaActor` |
| `HTMonsterCharacter` | `0x12D784E48` | `HTAICharacter` | `Default__HTMonsterCharacter` |
| `HTMonsterCharacter_Sub` | `0x12D80F948` | `HTMonsterCharacter` | `Default__HTMonsterCharacter_Sub` |
| `HTMonsterController` | `0x12D80C4C8` | `HTAIController` | `Default__HTMonsterController` |
| `HTMonsterDropBoxActor` | `0x12D80FCC8` | `HTVisualActor` | `Default__HTMonsterDropBoxActor` |
| `HTMonsterTriggerBox` | `0x12D8103C8` | `HTTriggerBox` | `Default__HTMonsterTriggerBox` |
| `HTNPCCharacter` | `0x12D77FDC8` | `HTAICharacter` | `Default__HTNPCCharacter` |
| `HTNPCCharacterDriver` | `0x12D821848` | `HTNPCCharacter_Sub` | `Default__HTNPCCharacterDriver` |
| `HTNPCCharacter_Police` | `0x12D821BC8` | `HTNPCCharacter_Sub` | `Default__HTNPCCharacter_Police` |
| `HTNPCCharacter_Sub` | `0x12D786348` | `HTNPCCharacter` | `Default__HTNPCCharacter_Sub` |
| `HTNPCCharacter_TaTa` | `0x12D821F48` | `HTNPCCharacter` | `Default__HTNPCCharacter_TaTa` |
| `HTNPCController` | `0x12D8222C8` | `HTAIController` | `Default__HTNPCController` |
| `HTNPCPoliceController` | `0x12D8229C8` | `HTMonsterController` | `Default__HTNPCPoliceController` |
| `HTNPCRoamVolume` | `0x12D822D48` | `Volume` | `Default__HTNPCRoamVolume` |
| `HTPillowDreamNPC` | `0x12D83A048` | `HTSimpleSceneActor` | `Default__HTPillowDreamNPC` |
| `HTPillowDreamNPCFlowController` | `0x12D83AE48` | `HTActor` | `Default__HTPillowDreamNPCFlowController` |
| `HTPlayerCharacter` | `0x12DB81948` | `HTAbilityCharacter` | `Default__HTPlayerCharacter` |
| `HTPlayerNPCCharacter` | `0x12D841E48` | `HTNPCCharacter` | `Default__HTPlayerNPCCharacter` |
| `HTPoliceCharacterActorLow` | `0x12D849FC8` | `CrowdCharacterActorLow` | `Default__HTPoliceCharacterActorLow` |
| `HTPreviewActorCharacter` | `0x12D84C9C8` | `HTPreviewActor` | `Default__HTPreviewActorCharacter` |
| `HTPropHuntRobotCharacter` | `0x12D855CC8` | `HTCharacter` | `Default__HTPropHuntRobotCharacter` |
| `HTPukalandHauntedHouseMonster` | `0x12D860148` | `HTMonsterCharacter` | `Default__HTPukalandHauntedHouseMonster` |
| `HTRideAlongAICharacter` | `0x12D8803C8` | `HTPlayerNPCCharacter` | `Default__HTRideAlongAICharacter` |
| `HTSequenceAppearanceCharacter` | `0x12D892D48` | `HTCharacter` | `Default__HTSequenceAppearanceCharacter` |
| `HTSequenceCharacter` | `0x12D893448` | `HTCharacter` | `Default__HTSequenceCharacter` |
| `HTStoreBrandNPCPointManager` | `0x12D8ACA48` | `HTVisualActor` | `Default__HTStoreBrandNPCPointManager` |
| `HTTrafficMonsterAISpawnManager` | `0x12D8C71C8` | `HTAISpawnManager` | `Default__HTTrafficMonsterAISpawnManager` |
| `HTTrafficMonsterMassSpawner` | `0x12D8C9848` | `MassVehicleOrderSpawner` | `Default__HTTrafficMonsterMassSpawner` |
| `HTTrafficMonsterStreamingLevelProxy` | `0x12D8C9BC8` | `HTActorBundle` | `Default__HTTrafficMonsterStreamingLevelProxy` |
| `HTTrialCharacterLogicActor` | `0x12D8B9C48` | `HTCloneBaseLogicActor` | `Default__HTTrialCharacterLogicActor` |
| `HTTrialCharacterPreloadActor` | `0x12D8CE548` | `HTVisualActor` | `Default__HTTrialCharacterPreloadActor` |
| `HTUIShowSimpleCharacter` | `0x12D8D2448` | `Actor` | `Default__HTUIShowSimpleCharacter` |
| `HTUpdateMonsterPointActor` | `0x12DAE36C8` | `HTVisualActor` | `Default__HTUpdateMonsterPointActor` |
| `HTVolleyballAICharacter` | `0x12DB06DC8` | `HTNPCCharacter` | `Default__HTVolleyballAICharacter` |

## 已加载的 Item 类（10 个）

| 类名 | UClass 地址 | 父类 | 默认对象（CDO） |
| --- | --- | --- | --- |
| `HTDiceTreasureBoxActor` | `0x12D78DDC8` | `HTStaticTreasureBoxActor` | `Default__HTDiceTreasureBoxActor` |
| `HTHeistMissionItemActor` | `0x12D7D6448` | `HTHeistLootActor` | `Default__HTHeistMissionItemActor` |
| `HTMonsterDropBoxActor` | `0x12D80FCC8` | `HTVisualActor` | `Default__HTMonsterDropBoxActor` |
| `HTPointTreasureBoxActor` | `0x12D8483C8` | `HTVisualActor` | `Default__HTPointTreasureBoxActor` |
| `HTRandomItemActor` | `0x12D877B48` | `HTVisualActor` | `Default__HTRandomItemActor` |
| `HTRobBankItemActor` | `0x12D886948` | `HTRobBankItemActorBase` | `Default__HTRobBankItemActor` |
| `HTRobBankItemActorBase` | `0x12D8865C8` | `HTVisualActor` | `Default__HTRobBankItemActorBase` |
| `HTSpecialTreasureBoxActor` | `0x12D8A6F48` | `HTVisualActor` | `Default__HTSpecialTreasureBoxActor` |
| `HTStaticTreasureBoxActor` | `0x12D78E148` | `HTTreasureBoxActor` | `Default__HTStaticTreasureBoxActor` |
| `HTTreasureBoxActor` | `0x12D78E4C8` | `HTVisualActor` | `Default__HTTreasureBoxActor` |

## 二进制有但内存里没加载的类

**无。**641 个 `AHT*` 类名逐一比对，内存中全部存在：

```
binary_symbolic=641 expected_reflected=641 loaded=641 missing=0
```

## 交叉校验

不只靠名字匹配，还用 UClass 内部字段做了三重验证：

| 校验项 | 结果 |
| --- | --- |
| 641 个类对象都有 ClassDefaultObject | 641 / 641 |
| CDO 名字符合 `Default__<类名>` 规律 | 641 / 641（100%） |
| 641 个类对象都有 SuperStruct 父类 | 641 / 641 |
| 65 个目标类 CDO 名字一致 | 65 / 65 |

CDO（ClassDefaultObject）是 UE 为每个类创建的默认实例，名字固定为 `Default__<类名>`。
它能对上，说明这些不是同名的字符串残留，而是真正初始化完成的类。

## 被排除的 719 个类（非世界实体）

这些类名也含 Character/Item/NPC 等关键词，但不是 Actor 派生类，
`FindObjectsByClass` 拿不到世界坐标，不应作为 ESP 目标：

| 类型 | 数量 | 例子 |
| --- | --- | --- |
| UI 控件（HTUI_* / HTUW_*） | 568 | `HTUW_ShopGoodsItem`、`HTUI_ListItem` |
| 数据/列表对象（ListObject 等） | 19 | `HTVehicleItemObject`、`HTLikeabilityItem` |
| 状态机（*State） | 45 | `HTCharacterDrivingState`、`HTCharacterFishingState` |
| 组件/子系统/管理器/代理 | 14 | `HTAICharacterMovementComponent`、`HTATT_CharacterAuditSubsystem` |
| 其他（物品数据资产、行为树节点、AI 分组等） | 73 | `HTArmorItem`、`HTBTDecorator_IsNPCInRoomVolume` |
| **合计** | **719** | |

## 继承树关键节点

```
HTActor → HTVisualActor ─┬─ HTTreasureBoxActor → HTStaticTreasureBoxActor → HTDiceTreasureBoxActor
                          ├─ HTMonsterDropBoxActor / HTPointTreasureBoxActor / HTRandomItemActor
                          └─ HTMonsterAreaActor / HTMonsterDropBoxActor

HTCharacter → HTAbilityCharacter ─┬─ HTAICharacter ─┬─ HTMonsterCharacter ─┬─ HTMonsterCharacter_Sub
                                  │                 │                      ├─ HTModsCharacter
                                  │                 │                      └─ HTCrowdCharacterBase
                                  │                 └─ HTNPCCharacter ─┬─ HTNPCCharacter_Sub
                                  │                                   ├─ HTCompanionCharacter
                                  │                                   └─ HTPlayerNPCCharacter
                                  └─ HTPlayerCharacter
```

## 复现方式

```bash
cd /Users/dupi/Desktop/自动驾驶系统
# 1. 提取二进制候选类名（约 6 秒）
BIN="/Volumes/游戏/Applications/异环_nosandbox.app/Contents/MacOS/异环"
nm "$BIN" 2>/dev/null | grep -oE "_ZTV[0-9]+AHT[A-Za-z0-9_]+" \
  | sed 's/_ZTV[0-9]*//' | sort -u > /tmp/ht_vtable_names.txt

# 2. 扫 GObjects（只读，扫完自动 detach）
PID=$(pgrep -x 异环 | head -1)
lldb -p $PID -o "script exec(open('/tmp/gobjects_scan3.py').read())" \
  -o "detach" -o "quit" --batch

# 3. 看结果
sed -n "1,10p" /tmp/gobjects_result.txt
```

产物：

- 扫描脚本：`/tmp/gobjects_scan3.py`
- 原始结果：`/tmp/gobjects_result.txt`（1467 行，含全部 641 个类的地址/父类/CDO）
- 候选清单：`/tmp/ht_vtable_names.txt`（641 行）

## 对后续实现的意义

1. 类名可用：ESP 的类名过滤表直接写 `HT*` 前缀，不需要等进世界验证。
2. `A` 前缀是坑：任何从二进制符号抄来的类名都要先剥 `A`，否则 100% 失配。
3. 非 root 可行：调试读取不必强依赖 sudo，Apple 签名的 lldb 已足够，
   这对最终产品形态（不要求用户输密码）是更友好的一条路。
4. 当前地图无实例：`Updater_P` 里只有 57 个实体，上述 65 个类虽然已加载，
   但地图里没有它们的实例——需要进世界后才能验证实例枚举。
