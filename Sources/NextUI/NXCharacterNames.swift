// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NXCharacterNames.swift — character_id → 中文名（静态回退表）
//
//  【为什么需要它】`/aurora_char_v1` 的 `name` 由写端用游戏 FText 解析得到，
//    正常情况下已经是中文。但写端在两种情况下给空串：① 角色定义表那一行还没
//    加载；② 该 actor 尚未与背包名册 join（identity_resolved=false）。
//    这时 UI 需要一个**有出处**的回退，而不是显示一串数字或编个名字。
//
//  【数据出处】逐字复制自
//    Anomaly/plugins/EquipmentManager/assets/web/recommended_weights.json
//    的 `characters[*].name`（26 条，generated_at 2026-11-23）。
//    这是全项目唯一一份 id→中文 的角色名表，不新造第二份翻译。
//
//  【纪律】查不到就返回 nil，由调用方显示「角色#<id>」或「角色 #N（未解析）」。
//    宁可显示生 id，也不让猜出来的名字冒充真名。

import Foundation

public enum NXCharacterNames {
    /// 表来源：recommended_weights.json `characters`（26 条）。
    public static let sourceDescription = "recommended_weights.json · characters[].name"

    /// character_id（十进制字符串）→ 中文名。
    public static let byID: [String: String] = [
        "1003": "早雾",
        "1004": "安魂曲",
        "1008": "翳",
        "1010": "娜娜莉",
        "1019": "薄荷",
        "1020": "哈尼娅",
        "1021": "埃德嘉",
        "1023": "白藏",
        "1025": "哈索尔",
        "1033": "阿德勒",
        "1036": "残虹",
        "1039": "法帝娅",
        "1042": "黑羽",
        "1046": "异能者(男)",
        "1051": "异能者(女)",
        "1052": "浔",
        "1054": "达芙蒂尔",
        "1055": "九原",
        "1057": "明音凛",
        "1070": "海月",
        "1071": "卡厄斯",
        "1072": "灵可",
        "1073": "小吱",
        "1075": "伊洛伊",
        "1076": "真红",
        "1090": "曳尔沐",
    ]

    /// 按 character_id 查中文名；查不到返回 nil（不编造）。
    public static func name(for characterID: UInt64) -> String? {
        guard characterID != 0 else { return nil }
        guard let value = byID[String(characterID)], !value.isEmpty else { return nil }
        return value
    }

    /// 供 `NXCharRecord.displayName(table:)` 使用的同一张表。
    public static var displayTable: [String: String] { byID }
}
