// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXEquipLabels.swift — 装备通道的中文显示名（纯翻译层）
//
//  【定位】只把「数值 id / 资产名 / 形状串」翻译成中文展示文本。不解析共享内存、不做布局、
//    不持有状态。调用方是装备面板；本文件除 Foundation 外不依赖任何东西。
//
//  【为什么整张表只能是 unverified】游戏内唯一有出处的属性中文名，是按「字符串属性名」索引的
//    本地化词表（Anomaly/plugins/EquipmentManager/locales/zh-CN.json:827-850，正好 24 个
//    web.preference_stat_<lowercased> 键）。但装备通道给出的是数值 attr_id —— 它是游戏 FName
//    的 key，只有运行时才由 Name(id) 解析成字符串、再拿去查定义表
//    （见 Anomaly/plugins/EquipmentManager/game_bridge.cpp 的 Attributes/Statistics）。
//    也就是说：仓库里不存在、也不可能存在「数值 id → 中文」的静态权威表。
//    本文件里的数值映射全部来自结构证据（记录中的位置、percent 标记、量级），
//    所以 isVerified = false 是事实陈述，不是保守措辞 —— UI 必须把未确认项如实标注。
//
//  【降级原则】查不到就返回 nil，由调用方显示「属性#<id>（待核对）」。
//    宁可显示生 id，也不要让猜出来的名字冒充真名。

import Foundation

public enum NXEquipLabels {
    /// 该表为人工整理，未经游戏内权威表核对。UI 必须把未确认项如实标注。
    public static let isVerified = false

    // MARK: - 数值属性（attr_id → 中文）

    /// 24 个 `web.preference_stat_<lowercased>` 键的中文值，逐字复制自
    /// Anomaly/plugins/EquipmentManager/locales/zh-CN.json:827-850。
    ///
    /// 这是全项目唯一有出处的属性中文名。下面所有数值映射的中文都从这里取，
    /// 保证不会出现第二份翻译。键已去掉 `web.preference_stat_` 前缀并小写。
    private static let statVocabulary: [String: String] = [
        "damageupgeneralbase": "通用增伤",        // zh-CN.json:827
        "critbase": "暴击率",                     // zh-CN.json:828
        "critdamagebase": "暴击伤害",             // zh-CN.json:829
        "atkup": "攻击加成",                      // zh-CN.json:830
        "atkbase": "基础攻击力",                  // zh-CN.json:831
        "atkadd": "攻击力",                       // zh-CN.json:832
        "defbase": "基础防御力",                  // zh-CN.json:833
        "defup": "防御加成",                      // zh-CN.json:834
        "defadd": "防御力",                       // zh-CN.json:835
        "hpmaxbase": "基础生命值",                // zh-CN.json:836
        "hpmaxup": "生命加成",                    // zh-CN.json:837
        "hpmaxadd": "生命值",                     // zh-CN.json:838
        "magbase": "环合强度",                    // zh-CN.json:839
        "unbalintensitybase": "倾陷强度",         // zh-CN.json:840
        "healup": "治疗加成",                     // zh-CN.json:841
        "healbeup": "受治疗加成",                 // zh-CN.json:842
        "chargegetefficiencybase": "充能效率",    // zh-CN.json:843
        "damageupcosmosbase": "光属性增伤",       // zh-CN.json:844
        "damageupnaturebase": "灵属性增伤",       // zh-CN.json:845
        "damageupincantationbase": "咒属性增伤",  // zh-CN.json:846
        "damageupchaosbase": "暗属性增伤",        // zh-CN.json:847
        "damageuppsychebase": "魂属性增伤",       // zh-CN.json:848
        "damageuplakshanabase": "相属性增伤",     // zh-CN.json:849
        "damageuppsychicallybase": "心灵增伤",    // zh-CN.json:850
    ]

    /// 数值属性 id → 中文名。只收录有结构证据的 id，其余一律 nil（调用方降级）。
    ///
    /// 已核对、但**故意不收录**的事实，留在这里避免后人再猜：
    ///   · kind=2 模组 78/78 条记录的主属性恒为 main[0]=25090872、main[1]=25090888，且都是
    ///     flat（pct=0）。位置稳定，但位置本身并不说明「哪一条是攻击、哪一条是生命」。
    ///   · kind=1 核心的主属性是**逐件随机**的：仅 Attack_purple 一个套装，7 个实例的主属性就
    ///     分别是 125924 / 25090753 / 25090777 / 25090787 / 25090820 / 25090876 / 25090893。
    ///     因此「套装名 → 主属性 id」不成立，按套装反推一定是错的。
    ///   · 副属性池更无名称线索：6 个 percent id（25090893/25090876/25090851/25090859/
    ///     25090840/25090681）与 5 个 flat id（25090888/25090677/25090872/125924/125919）
    ///     只能区分「百分比 / 绝对值」，无法落到某一个具体属性。
    private static let statNamesByID: [UInt64: String] = {
        // 键必须存在于 statVocabulary：缺键说明词表被改坏了，要求构建期就炸出来，
        // 而不是静默产出半张表让 UI 显示空白。
        func label(_ key: String) -> String {
            guard let value = statVocabulary[key] else {
                preconditionFailure("NXEquipLabels：statVocabulary 缺少键 \(key)")
            }
            return value
        }
        return [
            // 攻击力：78/78 条模组记录都把它放在 main[0]，flat（pct=0），满级 34/50/67 随格数
            // 2/3/4 递增；它作为副属性出现时取值 13~64（小量级）。
            // 依据只有「位置 + 量级」，没有权威表核对；与 25090888 谁攻谁命属推断。
            25090872: label("atkadd"),
            // 生命值：78/78 条模组记录把它放在 main[1]，flat，满级 448/672/896；作为副属性
            // 出现时取值 160~800（大量级，约为上一条的 13 倍）。同样只是位置 + 量级推断。
            25090888: label("hpmaxadd"),
        ]
    }()

    /// 数值属性 id（游戏 FName key）→ 中文名。未收录的返回 nil，调用方自行降级。
    public static func statName(id: UInt64) -> String? {
        statNamesByID[id]
    }

    /// 统一降级：查不到中文时返回 "属性#<id>"（UI 用它并标注待核对）。
    public static func statLabelOrFallback(id: UInt64) -> String {
        statName(id: id) ?? "属性#\(id)"
    }

    // MARK: - 物品 / 套装名

    /// 套装词干 → 中文。词干与 zh-CN 词表的对应关系：
    ///   Attack↔atkadd（攻击力, :832）、GetEfficiency↔chargegetefficiencybase（充能效率, :843）、
    ///   Chaos↔damageupchaosbase（暗属性增伤, :847）、Cosmos↔damageupcosmosbase（光属性增伤, :844）、
    ///   Psyche↔damageuppsychebase（魂属性增伤, :848）、Mag↔magbase（环合强度, :839）。
    ///
    /// 特别注意：Mag 对应 magbase「环合强度」，**不是**灵属性 —— 灵属性是 damageupnaturebase(:845)，
    /// 对应词干应为 Nature；本批 20 个资产名里没有 Nature_*，不要混用。
    private static let coreStemNames: [String: String] = [
        "Attack": "攻击",
        "GetEfficiency": "充能效率",
        "Chaos": "暗属性",
        "Cosmos": "光属性",
        "Psyche": "魂属性",
        "Mag": "环合强度",
    ]

    /// 资产名里的品质后缀 → 品质中文。大小写并不统一（dump 里同时存在 `_Purple` 与 `_blue`），
    /// 所以统一转小写比较。认不出返回 nil。
    private static func qualityToken(_ token: String?) -> String? {
        switch token?.lowercased() {
        case "purple": return qualityName(3)
        case "blue": return qualityName(2)
        default: return nil
        }
    }

    /// 物品资产名 → 中文名。覆盖 dump 中出现的全部 20 个资产名（12 个棋盘格 + 8 个核心）。
    ///
    /// 棋盘格解码规则 `cell<N>_style<M>_1_<Quality>` →「<N>格<形状>·<品质>」：
    ///   · N 必须等于记录里的 grid_count（12/12 核对一致）；
    ///   · 形状由 (N,M) 二元组查 cellStyleShape 得到，再用 shapeName 渲染；
    ///   · 第三段在所有 12 个观测名里恒为 "1"、含义未确认，故只接受 "1" 且不进入标签。
    /// 核心解码规则 `<词干>_<Quality>` →「<中文词干>·<品质>」。
    /// 认不出的资产名返回 nil —— 调用方应显示原始资产名，不要编中文。
    public static func itemName(assetName: String) -> String? {
        let parts = assetName.split(separator: "_").map(String.init)
        guard let quality = qualityToken(parts.last) else { return nil }
        if parts.count == 4, parts[0].hasPrefix("cell"), parts[1].hasPrefix("style") {
            guard parts[2] == "1",
                  let cells = Int(parts[0].dropFirst(4)),
                  let style = Int(parts[1].dropFirst(5)),
                  let shape = cellStyleShape["\(cells)_\(style)"],
                  let shapeLabel = shapeName(shape) else { return nil }
            return "\(shapeLabel)·\(quality)"
        }
        if parts.count == 2, let stem = coreStemNames[parts[0]] {
            return "\(stem)·\(quality)"
        }
        return nil
    }

    /// 套装资产名 → 中文名。套装名与核心物品名是同一批字符串（dump 中 8 个非空 suit 与 8 个
    /// 核心 name 完全一致），所以直接复用核心词干表。
    public static func suitName(assetName: String) -> String? {
        let parts = assetName.split(separator: "_").map(String.init)
        guard parts.count == 2,
              let quality = qualityToken(parts.last),
              let stem = coreStemNames[parts[0]] else { return nil }
        return "\(stem)·\(quality)"
    }

    // MARK: - 棋盘形状

    /// `cellN_styleM` → 形状串。78/78 条模组记录里每个 (N,M) 组合都只落到唯一一个 shape
    /// （12/12 组合无歧义）。不能只看 style：style5 在 3 格是 L_3_TR、在 4 格却是 Trap_4_H，
    /// style6 同理（L_3_BR / Trap_4_V），所以键必须是「格数 + 样式」二元组。
    private static let cellStyleShape: [String: String] = [
        "2_1": "H_2", "2_2": "V_2",
        "3_1": "H_3", "3_2": "V_3", "3_3": "L_3_BL", "3_4": "L_3_TL",
        "3_5": "L_3_TR", "3_6": "L_3_BR",
        "4_1": "H_4", "4_2": "V_4", "4_5": "Trap_4_H", "4_6": "Trap_4_V",
    ]

    /// 棋盘形状（如 "L_3_TL" / "V_2" / "H_3" / "Trap_4_V"）→ 中文说明。
    ///
    /// 解码规则（已对 /tmp/equip_dump.txt 全量 115 条记录核对）：
    ///   H_<n>          n 格横线（水平一排）
    ///   V_<n>          n 格竖线（垂直一列）
    ///   L_<n>_<角>     n 格 L 形，TL/TR/BL/BR = 左上/右上/左下/右下
    ///   Trap_<n>_<向>  n 格陷阱形，H/V = 横向/纵向
    /// 两条独立证据支持这个读法：① 形状名里的 n 与 shape_mask 的置位数 12/12 全等；
    /// ② 形状名里的 n 与记录 grid_count 12/12 全等。掩码几何本身也自洽
    /// （L_3_TL=0x23 占 (0,0)(0,1)(1,0)，确实是左上角缺一格的 L 形）。
    /// 认不出的形状返回 nil，不硬编一个看起来像样的名字。
    public static func shapeName(_ shape: String) -> String? {
        let parts = shape.split(separator: "_").map(String.init)
        guard parts.count >= 2, let count = Int(parts[1]), count > 0 else { return nil }
        switch parts[0] {
        case "H":
            guard parts.count == 2 else { return nil }
            return "\(count)格横线"
        case "V":
            guard parts.count == 2 else { return nil }
            return "\(count)格竖线"
        case "L":
            guard parts.count == 3,
                  let corner = ["TL": "左上", "TR": "右上", "BL": "左下", "BR": "右下"][parts[2]] else { return nil }
            return "\(count)格L形(\(corner))"
        case "Trap":
            guard parts.count == 3, let axis = ["H": "横", "V": "竖"][parts[2]] else { return nil }
            return "\(count)格陷阱形(\(axis))"
        default:
            return nil
        }
    }

    // MARK: - 枚举值

    /// 品质 0..5 → 中文（白/绿/蓝/紫/金/红），越界返回 "未知"。
    ///
    /// 取值逐字来自 zh-CN.json:903-908。注意文件里是「白色/绿色/蓝色/紫色/金色/红色」两字形式，
    /// 不是「白/绿/蓝/紫/金/红」；以文件为准。越界按合同返回「未知」
    /// （词表另有 web.quality_unknown =「未知品质」，此处不用）。
    public static func qualityName(_ q: UInt8) -> String {
        switch q {
        case 0: return "白色"
        case 1: return "绿色"
        case 2: return "蓝色"
        case 3: return "紫色"
        case 4: return "金色"
        case 5: return "红色"
        default: return "未知"
        }
    }

    /// kind：1=核心/词条物品，2=棋盘模组，其余 "未知"。
    public static func kindName(_ kind: UInt8) -> String {
        switch kind {
        case 1: return "核心/词条物品"
        case 2: return "棋盘模组"
        default: return "未知"
        }
    }

    /// item_type：1=装备，其余 "未知"。
    public static func itemTypeName(_ t: UInt8) -> String {
        t == 1 ? "装备" : "未知"
    }

    // MARK: - 属性数值

    /// 属性值展示：percent 为真时按百分比（value 已是 0.03 这种小数，展示 "3.0%"），
    /// 否则整数/小数原样；maxValue 有效时展示 "值/上限"。
    ///
    /// 共享内存用 NaN 表示「无此概念」（见 equip-shm-interface.md §6），所以 NaN 判有效位，
    /// 不能拿 0 当哨兵。
    public static func statValueLabel(value: Float, maxValue: Float, percent: Bool) -> String {
        guard !value.isNaN else { return "—" }
        let current = statNumberText(value, percent: percent)
        guard !maxValue.isNaN else { return current }
        return current + "/" + statNumberText(maxValue, percent: percent)
    }

    /// 百分比固定 1 位小数（合同示例 0.03 → "3.0%"）；非百分比按「整数/小数原样」：
    /// 整数值不带小数点，其余用 Float 的最短往返表示（0.0552 仍是 "0.0552"，
    /// 若套 "%.1f" 会被截成 "0.1"，那是丢精度而不是原样）。
    private static func statNumberText(_ raw: Float, percent: Bool) -> String {
        if percent { return String(format: "%.1f%%", Double(raw) * 100) }
        return raw == raw.rounded() ? String(format: "%.0f", Double(raw)) : String(raw)
    }
}
