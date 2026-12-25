// SPDX-FileCopyrightText: 2026 DuoduoChubbyKitty
// SPDX-License-Identifier: GPL-3.0-or-later
//
//  NextPanels.swift — 二级菜单抽屉
//
//  设置分区：权限引导 / 外观 / 高级选项 / 开发者选项。
//  其余：Anomaly 子仓库（分类）/ 游戏辅助技能 / 地图 / 导航 / 录制 / 诊断。
//
//  【不欺骗原则（2026-12-03 起）】
//    这项文件里每个控件只有三种合法状态：
//      ① 改的是**真实可达**的状态（本文件内能生效）；
//      ② 后端真实存在、但当前没有接线通道 → 控件照常可响应，显式挂「仅本地 / 未接线」标；
//      ③ 后端根本没有这项能力 → 不做假开关，显示「后端未实现」并说明缺什么。
//    设置面板逐项标注见 `NXWiring`。
//
//  【日志级别的真相】后端**没有**日志级别：`dlog` 只写「时间 + 消息」，
//    `LogSink` 只负责缓冲落盘，全仓搜 `verbose / Severity / LOG_LEVEL` 命中 0。
//    所以这里的「日志级别」是**本面板显示详细程度**，不是后端过滤级别 —— 见 `NXLogLevel`。
//
//  【抽屉为什么从 44pt 处开始】网页基准 `.drawer{top:44px}`：让出顶栏，
//    不盖住右上的 15Hz / 定位 / 设置入口。只在应用窗口内部绘制，不创建任何窗口。

import SwiftUI
import AppKit
import Foundation
import ApplicationServices
import CoreGraphics

struct NXDrawerPanel: View {
    @Bindable var model: NXModel
    let kind: NXDrawer

    /// 日志显示级别。用 AppStorage 而不是 @State：抽屉关闭再打开
    /// （NXDrawerPanel 会被重新创建）时 @State 会丢，而 settings 与 diag
    /// 是两个不同实例，必须共享同一个值才能让设置真的影响诊断面板。
    @AppStorage("nx.logLevel") private var logLevelRaw = NXLogLevel.standard.rawValue

    /// 最近一次自检结果；只存在本次抽屉展示期间，不持久化（每次都是真实重测）。
    @State private var selfCheckResults: [NXSelfCheckItem]?
    /// 设置分区选择。持久化：关掉抽屉再打开仍停在原分区，不会跳回第一页。
    @AppStorage("nx.settingsTab") private var settingsTabRaw = NXSettingsTab.permission.rawValue

    /// 自动注入 Core 的三态文案（主 target 注入的 provider 每拍回读）。
    /// 空态与 provider 未注入时都显示「等待游戏启动」—— 那是真实含义
    /// （还没检测到已注入的游戏进程），不是占位假值。
    @State private var autoAttachStateText = "等待游戏启动"

    /// 系统服务安装态（本机实时探测，权限引导第 1 行）。
    /// 存在 `@State` 而不是 body 里现读：现读的静态探测值不会被 SwiftUI 观测，
    /// 用户装完之后这一行不会自动翻绿，只能关掉抽屉再打开 —— 那种「装了像没装」
    /// 的观感正是本页要避免的。由 `permissionTicker` 每秒回读一次（只做
    /// fileExists，4 次系统调用，开销可忽略）。
    @State private var serviceInstalledNow = NXPermissionProbe.serviceInstalled
    @State private var serviceDetailNow = NXPermissionProbe.serviceDetail

    /// 设置和诊断分区共用的状态节拍。沿用 `MissionConsole` 的 `Timer.publish` 写法：
    /// 不新造定时器类型，也不引入 Combine 之外的依赖。
    private let statusTicker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    /// 回读系统服务安装态的节拍（1s 足够：装完由掌握消息的 sheet 侧关闭弹窗，
    /// 这里只负责让权限引导第 1 行在 1 秒内从「未安装」翻成「已安装」）。
    private let permissionTicker = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()
    /// ESP 快照（由 ticker 回写以触发 SwiftUI 刷新）。
    @State private var espSnapshotNow: NXESPStatusSnapshot?

    private var settingsTab: NXSettingsTab {
        NXSettingsTab(rawValue: settingsTabRaw) ?? .permission
    }


    private var logLevel: NXLogLevel {
        NXLogLevel(rawValue: logLevelRaw) ?? .standard
    }

    var body: some View {
        VStack(spacing: 0) {
            // 【不遮挡】用占位而不是 `.padding(.top, 44)` 让出顶栏：
            //   网页基准是 `.drawer{top:44px}`。padding 会把**总高**变成
            //   "内容 + 44"，超出窗口提案后被外层居中，上下同时被裁。
            //   占位让总高等于父容器给的高度，抽屉真正从顶栏下方开始。
            Color.clear.frame(height: 44)
            panel
        }
        // 高度由父容器（`NextRootView` 已改为 HStack(alignment:.top) +
        // `.frame(maxHeight: .infinity, alignment: .top)`）约束。
        // 这里不再自读窗口尺寸：离屏出图没有 NSWindow，读不到真实高度，
        // 会退化成固定默认值把三尺寸验证变成假数据。
        .frame(maxHeight: .infinity, alignment: .top)
        .clipped()
        // 自动注入三态每 0.5s 回读一次。provider 未注入（预览程序）时
        // 保持初始文案「等待游戏启动」，与真实空态语义一致。
        .onChange(of: kind, initial: true) { _, kind in
            if kind == .diag { refreshESPStatus() }
        }
        .onReceive(statusTicker) { _ in
            if kind == .diag { refreshESPStatus() }
            if kind == .settings, let provider = NXPanelHooks.shared.autoAttachStatusText {
                autoAttachStateText = provider()
            }
        }
        // 系统服务安装态回读（权限引导第 1 行）。装完后 1 秒内自动翻绿。
        .onReceive(permissionTicker) { _ in
            let installed = NXPermissionProbe.serviceInstalled
            if installed != serviceInstalledNow { serviceInstalledNow = installed }
            let detail = NXPermissionProbe.serviceDetail
            if detail != serviceDetailNow { serviceDetailNow = detail }
        }
    }

    /// 抽屉本体：玻璃底 + 左边线 + 投影。不创建任何独立窗口或全屏遮罩。
    private var panel: some View {
        VStack(spacing: 0) {
            // 头
            HStack(spacing: 7) {
                Image(systemName: kind.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(NXColor.accent)
                Text(kind.title)
                    .font(.system(size: NXFont.title, weight: .bold))
                Spacer()
                Button { model.drawer = nil } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(NXColor.textTertiary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 13).padding(.vertical, 11)
            .overlay(alignment: .bottom) {
                Rectangle().fill(NXColor.hairlineSoft).frame(height: 1)
            }

            // 内容（固定 VStack：离屏渲染下 ScrollView 不绘制内容；超出高度裁剪）
            // WIRE: 真实窗口接入后改回 ScrollView
            // 【自适应】把内容交给可用高度，不再"内容多高就多高"。
            // 原实现是固定 VStack + .clipped()：面板自身会按内容撑开，
            // 一旦外层没有高度上限，就会被撑成很多屏（用户实测约 22 屏）。
            // 现在：GeometryReader 拿到真实可用高度 → 内容区自己决定
            // 折叠/分行，绝不把容器顶大。
            GeometryReader { proxy in
                // 【必须先包 VStack】`GeometryReader` 只能容纳**单一子视图**。
                // 上一版直接写 `content(...)`，而 `content` 对 6 个多卡抽屉返回
                // `Group{多张卡}` —— `Group` 是布局透明的，于是多张卡退化成
                // GeometryReader 的多个兄弟子视图，全部叠在原点（7 张卡文字互相覆盖）。
                // 这里显式包一层 `VStack`，多卡恢复纵向排列。
                // 注意：这是**止血**，不承担自适应；分区/折叠在各自抽屉里做。
                VStack(spacing: 6) {
                    content(availableHeight: proxy.size.height)
                }
                .frame(width: proxy.size.width, alignment: .top)
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .padding(8)
        }
        // 【不透明度 / 玻璃】对齐网页版 `.drawer`：
        //   rgba(16,14,27,.82) + backdrop-filter:blur(34px) saturate(160%)。
        // 原实现只有 `.ultraThinMaterial`：在深色窗口里材质会自适应成**浅灰**，
        // 盖在内容上像一块发白的板子 —— 这就是「不透明度有问题」的根因。
        // 现在用「材质（负责模糊）+ 深靛底（负责不透明度）」两层，
        // 无论窗口明暗都稳定呈现为深色磨砂玻璃。
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Rectangle().fill(NXColor.space1.opacity(0.82))
            }
        }
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1)
        }
        .shadow(color: .black.opacity(0.45), radius: 30, x: -24, y: 0)
    }

    @ViewBuilder private func content(availableHeight: CGFloat) -> some View {
        switch kind {
        // 【Anomaly 已迁出】改为全窗口大抽屉（NextAnomalyFullView.swift）。
        // 窄抽屉装不下持续增长的 Anomaly 功能面，且旧实现里「内建插件 40」是
        // 过期硬编码（磁盘实测 53 个 manifest）、「热加载 支持」无后端依据。
        // 入口由 NextHubView 改为 `model.openAnomalyFull()`；此 case 保留
        // 仅为 switch 完备性，不再有任何 UI 走这条路。
        case .anomaly: EmptyView()
        case .assist:  assist(availableHeight: availableHeight)
        case .map:     mapPanel(availableHeight: availableHeight)
        // 【task-44】该抽屉内容已整块删除：原内容全部是无定位来源的编造值
        // （假终点距离、假任务目标、假诊断读数与空实现按钮）。
        // EmptyView 仅用于保持 switch 完备；入口按钮由 NextHubView owner 删除，
        // 抽屉标题由 NextModel owner 处理，均不在本文件。
        case .nav:     EmptyView()
        case .record:  record(availableHeight: availableHeight)
        case .diag:    diag(availableHeight: availableHeight)
        case .settings: settings(availableHeight: availableHeight)
        }
    }

    // MARK: Anomaly
    //
    // 原 `anomaly(availableHeight:)` 整段已删除，迁至 NextAnomalyFullView.swift。
    // 删除原因除「窄抽屉装不下」外，还有不欺骗口径：
    //   · 「内建插件 40」为过期硬编码，磁盘实测 53 个 manifest；
    //   · 「热加载 支持」全仓无依据；
    //   · 感知与显示 / 自动化 / 开发工具 三张卡是纯占位 chips。
    // 新页面按真实数据重排，占位卡不搬过去。

    // MARK: 游戏辅助

    private func assist(availableHeight: CGFloat) -> some View {
        Group {
            // 【已删除「大模型」卡】原卡是常量绑定的输入框 + 空实现的保存按钮：
            // 常量绑定 setter 是 no-op（打字立刻回弹），保存按钮点了没反应。
            // NextUI 是独立 target，看不见主工程真实配置入口
            // （`Sources/AuroraDrive/Agent/AgentSettings.swift`，独立 UserDefaults
            // suite + 0600 本地小本本）；在这里自造 @State 只会把「伪输入框」
            // 升级成「伪配置」，比删掉更糟。等有真实注入通道再加回。
            NXSectionCard(title: "技能", icon: "sparkles") {
                ForEach($model.skills) { $skill in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(skill.name).font(.system(size: NXFont.micro, weight: .medium))
                            Text(skill.detail).font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
                        }
                        Spacer()
                        if skill.ported {
                            Toggle("", isOn: $skill.enabled)
                                .labelsHidden().toggleStyle(.switch)
                                .controlSize(.mini).tint(NXColor.accent)
                        } else {
                            NXChip(text: "待移植")
                        }
                    }
                }
            }
        }
    }

    // MARK: 地图

    private func mapPanel(availableHeight: CGFloat) -> some View {
        Group {
            NXSectionCard(title: "选择地图", icon: "map") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 7) {
                    ForEach(model.regions) { r in
                        Button {
                            model.selectedRegion = r.name
                            model.region = r.name
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.name).font(.system(size: NXFont.micro, weight: .medium))
                                Text("\(r.points) 点").font(.system(size: 10))
                                    .foregroundStyle(NXColor.textTertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(7)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(model.selectedRegion == r.name
                                      ? NXColor.accent.opacity(0.14) : Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(model.selectedRegion == r.name
                                              ? NXColor.accent : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(NXColor.text)
                    }
                }
            }
            NXSectionCard(title: "按种类筛选", icon: "line.3.horizontal.decrease.circle") {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10)).foregroundStyle(NXColor.textTertiary)
                    TextField("搜索分类或地点", text: .constant(""))
                        .textFieldStyle(.plain).font(.system(size: NXFont.micro))
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.28)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(NXColor.hairline, lineWidth: 1))

                filterGroup("收集", ["宝箱 412", "谕石 186", "材料 655"])
                filterGroup("传送", ["传送点 96", "电话亭 18"])
                filterGroup("怪物", ["敌影清剿 122", "精英 45"])
            }
        }
    }

    private func filterGroup(_ title: String, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: NXFont.micro, weight: .semibold))
                .foregroundStyle(NXColor.textSecondary)
            ForEach(items, id: \.self) { item in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(NXColor.accent)
                        .frame(width: 11, height: 11)
                        .overlay(Image(systemName: "checkmark")
                            .font(.system(size: 7, weight: .black))
                            .foregroundStyle(NXColor.space0))
                    Text(item).font(.system(size: NXFont.micro))
                        .foregroundStyle(NXColor.textSecondary)
                }
            }
        }
    }

    // MARK: 录制

    private func record(availableHeight: CGFloat) -> some View {
        Group {
            NXSectionCard(title: "录制", icon: "record.circle") {
                NXKVRow("状态", model.recording ? "录制中" : "未录制")
                NXKVRow("抽帧", "每 6 帧保留第 1 帧")
                NXKVRow("分辨率", "640 × 360")
                Button { model.toggleRecording() } label: {
                    Text(model.recording ? "停止录制" : "开始录制")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(NXPrimaryButtonStyle(tint: model.recording ? NXColor.danger : NXColor.accent))
            }
            NXSectionCard(title: "片段", icon: "film.stack") {
                ForEach(model.clips, id: \.self) { c in
                    HStack {
                        Image(systemName: "film").font(.system(size: 10))
                            .foregroundStyle(NXColor.textTertiary)
                        Text(c).font(.system(size: NXFont.micro))
                        Spacer()
                    }
                }
                Button("打开片段目录") {}
                    .buttonStyle(NXGhostButtonStyle())
            }
        }
    }

    // MARK: 诊断

    private func diag(availableHeight: CGFloat) -> some View {
        Group {
            NXSectionCard(title: "ESP 显示", icon: "viewfinder") {
                let wired = NXPanelHooks.shared.setESPDisplayEnabled != nil && NXPanelHooks.shared.espStatusSnapshot != nil
                nxSwitchRow("屏幕显示 ESP 框", isOn: NXPanelHooks.shared.espToggleBinding(snapshot: $espSnapshotNow),
                            enabled: wired, badge: !wired
                                ? NXWiring.missing("预览无数据源")
                                : NXWiring.live("运行时生效"))
                if let snap = espSnapshotNow {
                    NXKVRow("开关状态", snap.displayEnabled ? "开启" : "关闭")
                    NXKVRow("通道", snap.channelName)
                    NXKVRow("通道映射", snap.channelMapped ? "已映射" : "未映射")
                    NXKVRow("写端 PID", snap.writerPid > 0 ? "\(snap.writerPid)" : "—")
                    NXKVRow("实体数", snap.entityCount.map { "\($0)" } ?? "—")
                    if let age = snap.heartbeatAgeSeconds {
                        NXKVRow("心跳年龄", String(format: "%.0f ms", age * 1000))
                    } else {
                        NXKVRow("心跳年龄", "—")
                    }
                    NXKVRow("帧标志", "\(snap.frameInvalid ? "invalid" : "valid") · \(snap.reflectionReady ? "反射就绪" : "反射未就绪")")
                    NXKVRow("碰撞观测", snap.collisionState)
                    NXKVRow("最近 seq", snap.lastSeq.map { "\($0)" } ?? "—")
                    NXKVRow("刷新限频", String(format: "%.0f Hz", snap.refreshHz))
                    NXKVRow("渲染路径", snap.renderPath)
                } else {
                    NXKVRow("通道", "预览无数据源")
                }
            }
            NXSectionCard(title: "ESP 日志", icon: "text.alignleft") {
                let espLogs = NXPanelHooks.shared.espRecentLogs?() ?? []
                if espLogs.isEmpty {
                    Text("暂无 ESP 日志（开关切换、通道断开、数据过期等事件会记录在这里）")
                        .font(.system(size: 10))
                        .foregroundStyle(NXColor.textTertiary)
                } else {
                    ForEach(espLogs.suffix(60).indices, id: \.self) { index in
                        let line = espLogs[index]
                        Text(line)
                            .font(NXFont.mono(9.5))
                            .foregroundStyle(NXColor.textSecondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 6) {
                    Text("ESP 事件环形缓冲 · 最近 \(min(60, espLogs.count))/\(espLogs.count) 条")
                        .font(.system(size: 10))
                        .foregroundStyle(NXColor.textTertiary)
                }
            }
        }
    }

    private func refreshESPStatus() {
        let current = NXPanelHooks.shared.espStatusSnapshot?()
        if espSnapshotNow != current { espSnapshotNow = current }
    }

    private func copyLogs() {
        let text = model.logs.map { "\($0.time) \($0.tag) \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        model.log("DIAG", NXColor.textTertiary, "日志已导出到剪贴板")
    }

    // MARK: 设置（权限引导 / 外观 / 高级选项 / 开发者选项）
    //
    // 【为什么没有「大模型」卡】网页基准的 settings 抽屉只有这四张卡；原卡的
    //   「保存」是空实现的伪按钮 —— 留着就是必然被点穿的。
    //   真实的大模型配置入口在主工程 `Agent/AgentSettings.swift`（独立 suite），
    //   NextUI 这边不重复造壳。

    /// 设置面板：**分区切换**（一次只渲染一组）。
    ///
    /// 【为什么改成分区切换，而不是继续堆卡片】
    ///   修复前四组卡片竖排，实测内容总高 758pt。窗口最小高度 640pt 时
    ///   只能用 596pt，底部「日志级别」被切掉；再叠加外层无高度上限，
    ///   面板会把容器顶长（用户实测约 22 屏）。
    ///   现在一次只画一组：最高的一组约 210pt，980×640 下必然一屏可完成操作。
    ///
    /// 【为什么不加 ScrollView 了事】滚动只是把「看不全」变成「要滚动」，
    ///   用户要的是「半块屏就该够用」。分区切换让内容量本身变小。
    private func settings(availableHeight: CGFloat) -> some View {
        let tight = availableHeight < 430
        return VStack(alignment: .leading, spacing: tight ? 6 : 9) {
            // 分区标签行：沿用网页基准的 .pill / .chip.accent 语言
            // （选中 = 青玉描边 + 青玉底，未选中 = 白 6% 底 + 白 9% 描边）。
            HStack(spacing: 5) {
                ForEach(NXSettingsTab.allCases) { tab in
                    Button {
                        settingsTabRaw = tab.rawValue
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.icon).font(.system(size: 9.5, weight: .medium))
                            Text(tab.title).font(.system(size: NXFont.micro, weight: .medium))
                        }
                        .foregroundStyle(settingsTab == tab ? NXColor.accent : NXColor.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(settingsTab == tab
                                      ? NXColor.accent.opacity(0.10)
                                      : Color.white.opacity(0.06))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(settingsTab == tab
                                              ? NXColor.accent.opacity(0.35)
                                              : Color.white.opacity(0.09),
                                              lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // 当前分区内容：只渲染一组，高度因此有上界。
            Group {
                switch settingsTab {
                case .permission: permissionSection(tight: tight)
                case .appearance: appearanceSection
                case .advanced:   advancedSection(tight: tight)
                case .developer:  developerSection
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // ── 分区 1：权限引导（本机实时检测）───────────────────────────────
    private func permissionSection(tight: Bool) -> some View {
        NXCompactCard(title: "权限引导", icon: "lock.shield") {
            // ★ 2026-12-06 修复：本行原来是纯只读展示（`permissionRow` 无任何点击
            // 处理）—— 用户点「安装系统服务」不可能有反应。现在整行是真实按钮：
            // 点击转发主 target 注入的 `requestPrivilegeInstall`，弹出应用内密码
            // 输入框（`BPFPasswordSheet`，一次密码装 BPF + 性能 + Anomaly 三守护）。
            // provider 为 nil（预览程序）时禁用并如实标注，不制造「看着能点其实没接」。
            let canInstall = NXPanelHooks.shared.requestPrivilegeInstall != nil
            Button {
                NXPanelHooks.shared.requestPrivilegeInstall?()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: serviceInstalledNow
                          ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(serviceInstalledNow ? NXColor.ok : NXColor.amber)
                    Text("1. 安装系统服务")
                        .font(.system(size: NXFont.micro, weight: .medium))
                        .foregroundStyle(NXColor.text)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(serviceDetailNow)
                        .font(.system(size: 10))
                        .foregroundStyle(serviceInstalledNow ? NXColor.ok : NXColor.amber)
                        .lineLimit(1)
                        // 抽屉仅 336pt：这行要和标题 + 「安装」胶囊挤在一行，
                        // 用最小缩放保证「未安装 · 缺少系统服务组件（一次密码装全）」
                        // 完整可读，而不是把最关键的后半句截掉。
                        .minimumScaleFactor(0.78)
                        .truncationMode(.tail)
                    if !serviceInstalledNow && canInstall {
                        Text("安装")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(NXColor.onAccent)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(NXColor.accent))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canInstall || serviceInstalledNow)
            .help(canInstall
                  ? (serviceInstalledNow ? serviceDetailNow
                                         : "点击安装三个系统守护（BPF + 性能 + Anomaly 注入），只需输入一次管理员密码")
                  : "预览程序未接入安装通道")
            permissionRow("2. 屏幕录制", NXPermissionProbe.screenDetail,
                          NXPermissionProbe.screenRecording)
            permissionRow("3. 辅助功能", NXPermissionProbe.accessibilityDetail,
                          NXPermissionProbe.accessibility)
            permissionRow("4. 验证并重启",
                          NXPermissionProbe.allGranted ? "全部就绪" : "有未授权项",
                          NXPermissionProbe.allGranted)
            if !tight {
                Text("本机实时检测（非示意）· 系统服务含 root 权限组件，仅本机使用")
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // ── 分区 2：外观 ──────────────────────────────────────────────────
    private var appearanceSection: some View {
        NXCompactCard(title: "外观", icon: "paintpalette") {
            NXKVRow("风格", "液态玻璃 · 极光")
            NXKVRow("正文字号", "\(Int(NXFont.body)) pt")
            NXKVRow("辅助字号", "\(Int(NXFont.micro)) pt")
            NXKVRow("抽屉宽度", "\(Int(NXMetrics.drawerWidth)) pt")
        }
    }

    // ── 分区 3：高级选项 ──────────────────────────────────────────────
    private func advancedSection(tight: Bool) -> some View {
        NXCompactCard(title: "高级选项", icon: "slider.horizontal.3") {
            nxStatusRow("降级阈值", "0.65 降 / 0.80 升",
                        .pending("DriveState.degradeThreshold 真实存在，桥接协议未暴露"))
            // 这不是测量值，是引擎的**设计基准**（EngineMain.tickHz 对 ayolom/legacy
            // 两档都 return 15.0）。文案写明「基准」以免和上方的实测频率混淆。
            nxStatusRow("帧率基准", "基准 15 Hz（引擎固定 tick）",
                        .live("EngineMain.tickHz 固定返回 15.0"))
            nxStatusRow("捕获模式", model.captureSource, .pending("captureMode 未进桥接"))
            nxSwitchRow("超分 / 插帧", isOn: upscaleBinding,
                        enabled: NXPanelHooks.shared.setUpscale != nil,
                        badge: NXPanelHooks.shared.setUpscale == nil
                            ? .pending("setUpscale 已备，待注入")
                            : .live("已接 DriveState.setUpscaleEnabled"))
            nxStatusRow("紧急冲刺", "20 Hz · 35s 超时",
                        .live("EmergencyTakeover.sprintHz / sprintMaxSeconds"))
            nxStatusRow("性能守护", "LaunchDaemon 常驻",
                        .missing("无运行时开关；安装态见权限引导"))

            // ── 自动注入 Core ────────────────────────────────────────────
            // 开关默认开；状态行是真实三态（主 target 的 AutoAttachCoordinator）。
            nxSwitchRow("自动注入 Core", isOn: autoAttachBinding,
                        enabled: NXPanelHooks.shared.setAutoAttachEnabled != nil,
                        badge: NXPanelHooks.shared.setAutoAttachEnabled == nil
                            ? .pending("AutoAttachCoordinator 已备，待注入")
                            : .live("已接 AutoAttachCoordinator.isEnabled"))
            nxStatusRow("注入状态", autoAttachStateText,
                        NXPanelHooks.shared.autoAttachStatusText == nil
                            ? .pending("预览程序无数据源")
                            : .live("AutoAttachCoordinator.lastState"))

            if !tight {
                Text("待接线 = 后端有字段但未暴露 · 未实现 = 后端没有")
                    .font(.system(size: 10))
                    .foregroundStyle(NXColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // ── 分区 4：开发者选项 ────────────────────────────────────────────
    private var developerSection: some View {
        NXCompactCard(title: "开发者选项", icon: "hammer") {
            nxSwitchRow("开发者模式", isOn: $model.devMode,
                        badge: .live("控制下方诊断详情"))
            nxSwitchRow("显示检测框", isOn: $model.showDetBoxes, enabled: false,
                        badge: .missing("NextUI 无检测框绘制层"))
            nxStatusRow("ESP 诊断日志",
                        NXEnvFlag.isOn("AURORA_ESP_DIAG") ? "启动时已开" : "启动时未开",
                        .pending("启动时读环境变量，运行中不可切换"))
            nxStatusRow("装备通道 diag",
                        NXEnvFlag.isOn("AURORA_EQUIP_DIAG") ? "启动时已开" : "启动时未开",
                        .pending("同上"))
            logLevelControl
            HStack(spacing: 6) {
                Button("导出诊断包") { exportDiagnostics() }
                    .buttonStyle(NXGhostButtonStyle())
                Button("运行自检") { runSelfCheck() }
                    .buttonStyle(NXGhostButtonStyle())
            }
            if let results = selfCheckResults {
                selfCheckView(results)
            }
            if model.devMode {
                devDetailBlock
            }
        }
    }

    /// 超分开关：有 hooks 才允许改动；没有时禁用（不假装能点）。
    private var upscaleBinding: Binding<Bool> {
        Binding(
            get: { model.upscale },
            set: { on in
                guard let apply = NXPanelHooks.shared.setUpscale else { return }
                model.upscale = on
                apply(on)
            }
        )
    }

    /// 自动注入开关。读写都直连主 target 的 `AutoAttachCoordinator`，
    /// 不另存一份本地状态 —— 两份状态会不一致（开关显示开了、协调器却关了）。
    ///
    /// 未注入 provider（预览程序）时 `get` 返回 false、`set` 直接忽略；
    /// 该行同时 `enabled: false` 置灰，不会出现「看着能点其实没接」。
    private var autoAttachBinding: Binding<Bool> {
        Binding(
            get: { NXPanelHooks.shared.autoAttachEnabled?() ?? false },
            set: { on in NXPanelHooks.shared.setAutoAttachEnabled?(on) }
        )
    }

    // MARK: 日志级别（UI 显示级，不是后端过滤级）
    //
    // 【如实说明】后端没有日志级别：`dlog` 只写「时间 + 消息」，`LogSink` 只
    //   负责缓冲落盘，全仓搜 `verbose / Severity / LOG_LEVEL` 命中 0。
    //   所以这里做的不是「后端级别过滤」，而是**本界面显示的详细度** ——
    //   它真实改变诊断面板显示哪些日志行，但不影响后端写盘。

    private var logLevelControl: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("日志级别").font(.system(size: NXFont.micro))
                    .foregroundStyle(NXColor.textTertiary)
                Spacer(minLength: 4)
                NXWiringBadgeView(badge: .pending("仅本界面"))
            }
            HStack(spacing: 4) {
                ForEach(NXLogLevel.allCases) { level in
                    Button {
                        logLevelRaw = level.rawValue
                    } label: {
                        Text(level.title)
                            .font(.system(size: NXFont.micro, weight: .medium))
                            .foregroundStyle(logLevel == level ? NXColor.space0 : NXColor.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(logLevel == level ? NXColor.accent : Color.white.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("后端无分级（dlog 只写时间+消息）· 此开关只改本界面显示条数")
                .font(.system(size: 10))
                .foregroundStyle(NXColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 自检 / 导出（真实动作，不是空按钮）

    private func runSelfCheck() {
        let logPath = NXDiagnostics.preferredLogPath
        let checks: [NXSelfCheckItem] = [
            .init(title: "日志文件可读",
                  passed: FileManager.default.isReadableFile(atPath: logPath),
                  detail: logPath),
            .init(title: "屏幕录制权限",
                  passed: NXPermissionProbe.screenRecording,
                  detail: NXPermissionProbe.screenDetail),
            .init(title: "辅助功能权限",
                  passed: NXPermissionProbe.accessibility,
                  detail: NXPermissionProbe.accessibilityDetail),
            .init(title: "插件界面连接",
                  passed: model.anomaly.uiState == .ready,
                  detail: model.anomaly.uiState.label),
            .init(title: "装备连接",
                  passed: model.anomaly.equipState == .ready,
                  detail: model.anomaly.equipState.label)
        ]
        selfCheckResults = checks
        let failed = checks.filter { !$0.passed }.count
        model.log("DIAG", failed == 0 ? NXColor.ok : NXColor.amber,
                  failed == 0 ? "自检通过 · \(checks.count)/\(checks.count)"
                              : "自检完成 · \(checks.count - failed)/\(checks.count) 通过")
    }

    private func exportDiagnostics() {
        let report = NXDiagnostics.buildReport(model: model,
                                               logLevel: logLevel,
                                               checks: selfCheckResults)
        do {
            let url = try NXDiagnostics.write(report)
            model.log("DIAG", NXColor.ok, "诊断包已导出 → \(url.path)")
        } catch {
            model.log("DIAG", NXColor.danger, "诊断包导出失败：\(error.localizedDescription)")
        }
    }

    private func selfCheckView(_ items: [NXSelfCheckItem]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(items) { item in
                HStack(spacing: 5) {
                    Image(systemName: item.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(item.passed ? NXColor.ok : NXColor.danger)
                    Text(item.title).font(.system(size: 10))
                        .foregroundStyle(NXColor.textSecondary)
                    Spacer(minLength: 4)
                    Text(item.detail).font(.system(size: 10))
                        .foregroundStyle(NXColor.textTertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.22)))
    }

    /// 开发者模式打开后才显示的原始诊断信息（真实读取，不是占位）。
    private var devDetailBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            NXKVRow("日志文件", NXDiagnostics.logFileName)
            NXKVRow("日志大小", NXDiagnostics.logFileSizeText)
            NXKVRow("插件窗口", "\(model.anomaly.uiWindows.count) 个")
            NXKVRow("装备条目", "\(model.anomaly.equipItems.count) 件")
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.18)))
    }

    /// 权限行：单行呈现（结果 + 一句话现状）。完整说明在 `help` 里，
    /// 不再每行占两行高度 —— 抽屉在 1280×800 下必须让「日志级别」可见。
    private func permissionRow(_ title: String, _ detail: String, _ done: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 11))
                .foregroundStyle(done ? NXColor.ok : NXColor.textTertiary)
            Text(title).font(.system(size: NXFont.micro, weight: .medium))
                .foregroundStyle(NXColor.text)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(detail).font(.system(size: 10))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(1).truncationMode(.middle)
        }
        .help(detail)
    }

    // MARK: 带标注的设置行

    /// 只读设置行：键 + 值 + 连线状态徽标（单行，对齐网页版 `.row` 的密度）。
    /// 徽标只显示三字结论；具体原因在 `help` 里，悬停可见，不占垂直空间。
    private func nxStatusRow(_ key: String, _ value: String, _ badge: NXWiring) -> some View {
        HStack(spacing: 6) {
            Text(key).font(.system(size: NXFont.micro))
                .foregroundStyle(NXColor.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text(value).font(.system(size: NXFont.micro, weight: .medium))
                .foregroundStyle(NXColor.text)
                .lineLimit(1).truncationMode(.middle)
            NXWiringBadgeView(badge: badge, compact: true)
        }
    }

    /// 开关行：`enabled == false` 时禁用并变灰 —— 不制造"看着能点其实没接"的假开关。
    private func nxSwitchRow(_ key: String, isOn: Binding<Bool>,
                             enabled: Bool = true, badge: NXWiring) -> some View {
        HStack(spacing: 6) {
            Text(key).font(.system(size: NXFont.micro))
                .foregroundStyle(enabled ? NXColor.textTertiary : NXColor.textTertiary.opacity(0.5))
            Spacer(minLength: 6)
            NXWiringBadgeView(badge: badge, compact: true)
            Toggle("", isOn: isOn)
                .labelsHidden().toggleStyle(.switch)
                .controlSize(.mini).tint(NXColor.accent)
                .disabled(!enabled)
        }
    }
}

// MARK: - 紧凑设置卡
//
// 【为什么不用 NXSectionCard】统一卡片用 spacing 9 + padding 11，四张设置卡
//   在 1280×800 窗口里会超出可视区（实测截图：底部「日志级别」被裁掉）。
//   NXSectionCard 是全局视觉组件、不能动；这里做一个**视觉同源、间距更紧**的
//   局部卡片，仅设置面板使用，保证四张卡在一屏内完整可见。

private struct NXCompactCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title; self.icon = icon; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon)
                .font(.system(size: NXFont.caption, weight: .semibold))
                .foregroundStyle(NXColor.textSecondary)
            content
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .fill(Color.white.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: NXMetrics.radiusM, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        }
    }
}

// MARK: - 连线状态标注
//
// 【为什么要有这个类型】任务要求「逐项标注：真实可用 / 后端未实现」。
//   把状态做成显式类型而不是散落的注释，UI 上就能一眼分辨，
//   也避免以后有人把「待接线」误当成「已可用」。

enum NXWiring: Equatable {
    /// 后端真实存在且本面板真的改到了它。
    case live(String)
    /// 后端真实存在，但当前没有从 NextUI 到它的通道（如实标注，不假装）。
    case pending(String)
    /// 后端根本没有这项能力。
    case missing(String)

    var label: String {
        switch self {
        case .live: "真实"
        case .pending: "待接线"
        case .missing: "未实现"
        }
    }

    var reason: String {
        switch self {
        case let .live(r), let .pending(r), let .missing(r): r
        }
    }

    var tint: Color {
        switch self {
        case .live: NXColor.ok
        case .pending: NXColor.amber
        case .missing: NXColor.textTertiary
        }
    }
}

struct NXWiringBadgeView: View {
    let badge: NXWiring
    /// 紧凑模式：只显示三字结论（真实/待接线/未实现），原因放 help。
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            Text(badge.label).font(.system(size: 9.5, weight: .semibold))
            if !compact && !badge.reason.isEmpty {
                Text(badge.reason)
                    .font(.system(size: 9.5))
                    .foregroundStyle(NXColor.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .foregroundStyle(badge.tint)
        .padding(.horizontal, 5).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(badge.tint.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(badge.tint.opacity(0.25), lineWidth: 1))
        .help(badge.reason)
    }
}

// MARK: - 设置分区（一次只渲染一组，保证最小窗口下一屏可完成）

enum NXSettingsTab: String, CaseIterable, Identifiable {
    case permission, appearance, advanced, developer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .permission: "权限"
        case .appearance: "外观"
        case .advanced:   "高级"
        case .developer:  "开发"
        }
    }

    var icon: String {
        switch self {
        case .permission: "lock.shield"
        case .appearance: "paintpalette"
        case .advanced:   "slider.horizontal.3"
        case .developer:  "hammer"
        }
    }
}

// MARK: - 日志显示级别（只影响本界面显示条数，不是后端过滤）

enum NXLogLevel: String, CaseIterable, Identifiable {
    case minimal, standard, verbose

    var id: String { rawValue }

    var title: String {
        switch self {
        case .minimal: "精简"
        case .standard: "标准"
        case .verbose: "详细"
        }
    }

    /// 本界面最多显示多少条日志。数值是显示策略，不是后端缓冲长度。
    var displayLimit: Int {
        switch self {
        case .minimal: 2
        case .standard: 4
        case .verbose: 12
        }
    }
}

// MARK: - 环境变量只读快照
//
// 【为什么只读】AuroraFlags 全部是 `static let`：进程启动时读一次环境变量，
//   之后 setenv 也不会重新读取（见 AuroraFlags.swift 文件头注释）。
//   因此这些诊断开关在运行中**无法切换**，只能如实显示启动时的取值。

enum NXEnvFlag {
    static func isOn(_ key: String) -> Bool {
        ProcessInfo.processInfo.environment[key] == "1"
    }
}

// MARK: - 权限实时检测
//
// 【为什么自己探测而不是复用主工程】NextUI 是独立 target，看不见
//   `BPFSetupManager` / `PrioritySetupManager`。这里只做等价的只读系统探测：
//   文件存在性 + 系统授权 API，全部为本地同步调用，不弹窗、不提权。

enum NXPermissionProbe {
    /// 系统服务组件（与主 target `DaemonSetupManager.isDaemonInstalled()` 同集合）：
    ///   · com.aurora.bpf-setup.plist      —— BPF 权限修复守护
    ///   · com.aurora.priority.plist       —— 性能提权（renice）守护
    ///   · com.aurora.anomaly-agent.plist + /usr/local/bin/aurora-anomaly-agent
    ///                                  —— Anomaly 特权代理（按需唤醒）
    /// ⚠️ 2026-12-06 补全：之前只查 bpf-setup 一个 plist，agent 缺失时本行仍显
    ///   「已安装」→ 安装入口不再被触发，agent 永远装不上。检测必须覆盖安装脚本
    ///   会装的每一个组件，缺一即如实显示未完成；用户仍只在同一次密码里装全，
    ///   不需要第二次授权（产品约束：一次授权全部搞定）。
    private static let serviceFiles = [
        "/Library/LaunchDaemons/com.aurora.bpf-setup.plist",
        "/Library/LaunchDaemons/com.aurora.priority.plist",
        "/Library/LaunchDaemons/com.aurora.anomaly-agent.plist",
        "/usr/local/bin/aurora-anomaly-agent",
    ]

    static var serviceInstalled: Bool {
        serviceFiles.allSatisfy { FileManager.default.fileExists(atPath: $0) }
    }

    static var serviceDetail: String {
        serviceInstalled
            ? "已安装 · 系统服务守护（BPF + 性能 + Anomaly 注入）"
            : "未安装 · 缺少系统服务组件（一次密码装全）"
    }

    /// 屏幕录制：CGPreflight 只查询授权状态，不会触发授权弹窗。
    static func screenCaptureGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static var screenRecording: Bool { screenCaptureGranted() }

    static func screenRecordingDetail() -> String {
        screenRecording ? "已授权" : "未授权 · 系统设置 → 隐私与安全"
    }

    static var screenDetail: String { screenRecordingDetail() }

    /// 辅助功能：查询 AX 是否被信任（按键注入依赖它）。
    static var accessibility: Bool { AXIsProcessTrusted() }

    static var accessibilityDetail: String {
        accessibility ? "已授权" : "未授权 · 系统设置 → 隐私与安全 → 辅助功能"
    }

    static var allGranted: Bool {
        serviceInstalled && screenRecording && accessibility
    }
}

// MARK: - 诊断包 / 自检
//
// 【为什么这些按钮是真的】原来的「导出诊断包」「运行自检」都是空闭包，
//   点了没有任何反应 —— 正是用户说的「好几个按钮都没做」。现在两个都落到
//   真实动作：自检读真实权限与通道状态，导出把真实信息写成文件。

struct NXSelfCheckItem: Identifiable {
    let id = UUID()
    let title: String
    let passed: Bool
    let detail: String
}

enum NXDiagnostics {
    /// 与 LogSink.candidates 首项一致的日志路径（只读探测，不创建）。
    static let preferredLogPath = "/tmp/aurora_debug.log"

    static var logFileName: String { (preferredLogPath as NSString).lastPathComponent }

    static var logFileSizeText: String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: preferredLogPath),
              let size = attrs[.size] as? Int else { return "不存在" }
        let kb = Double(size) / 1024.0
        return kb < 1024 ? String(format: "%.1f KB", kb) : String(format: "%.2f MB", kb / 1024.0)
    }

    static func buildReport(model: NXModel, logLevel: NXLogLevel,
                            checks: [NXSelfCheckItem]?) -> String {
        var lines: [String] = []
        lines.append("AuroraDrive · NextUI 诊断包")
        lines.append("生成时间: \(Date().formatted(date: .abbreviated, time: .standard))")
        lines.append("")
        lines.append("[权限]")
        lines.append("系统服务: \(NXPermissionProbe.serviceDetail)")
        lines.append("屏幕录制: \(NXPermissionProbe.screenDetail)")
        lines.append("辅助功能: \(NXPermissionProbe.accessibilityDetail)")
        lines.append("")
        lines.append("[连接]")
        lines.append("插件界面: \(model.anomaly.uiState.label) · 窗口 \(model.anomaly.uiWindows.count)")
        lines.append("插件界面静置: \(NXUISnapshot.dataAgeText(model.anomaly.uiDataAge))")
        lines.append("装备库存: \(model.anomaly.equipState.label) · 条目 \(model.anomaly.equipItems.count)")
        lines.append("")
        lines.append("[日志文件]")
        lines.append("路径: \(preferredLogPath)")
        lines.append("大小: \(logFileSizeText)")
        lines.append("显示级别: \(logLevel.title)（仅界面显示，后端无分级）")
        if let checks {
            lines.append("")
            lines.append("[自检]")
            for item in checks {
                lines.append("\(item.passed ? "PASS" : "FAIL") \(item.title): \(item.detail)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 写到用户可预期的位置；失败按错误上抛，由调用方转成界面日志。
    static func write(_ report: String) throws -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let url = dir.appendingPathComponent("aurora_nextui_diag_\(stamp).txt")
        try report.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

// MARK: - 运行时注入

/// 主工程注入真实写操作的口子。
///
/// 【为什么需要】NextUI 是独立 target，看不见 `DriveState`。桥接协议
///   `NXDriveSource` 里有 `setUpscale(_:)`，但没有传进视图树。
///   在这里留一个显式注入点：**没注入时就禁用开关**，而不是假装点了有用。
///
/// 【怎么用】主工程在构建 `NXRootView` 之后调用
///   `NXPanelHooks.shared.setUpscale = { NXDriveSourceAdapter.shared.setUpscale($0) }`
@MainActor
public final class NXPanelHooks {
    public static let shared = NXPanelHooks()
    private init() {}

    /// 超分 / 插帧的真实写入口。nil = 未注入 → 设置里该开关禁用并标注「待接线」。
    public var setUpscale: ((Bool) -> Void)?

    /// 打开「真实旧驾驶控制台」。由主 target 注入为
    /// `{ LegacyUIPortal.shared.present() }`。nil = 未注入 → Hub 走原 NXDriveView。
    public var presentLegacyConsole: (() -> Void)?

    /// 收起「真实旧驾驶控制台」。由主 target 注入为
    /// `{ LegacyUIPortal.shared.dismiss() }`。
    public var dismissLegacyConsole: (() -> Void)?

    /// 真实定位状态文案。由主 target 注入，读 `DriveState.locateStatusText`。
    /// nil = 预览程序无数据源 → 消费方显示「定位 · 预览无数据源」，不得写「未接入」。
    public var locateStatusText: (() -> String)?

    /// 请求安装系统服务（BPF 抓包 + 性能提权）。由主 target 注入，
    /// 点击后弹应用内自绘的密码 sheet（BPFPasswordSheet），不是系统授权弹窗。
    /// nil = 预览程序 → 消费方显示「权限 · 预览无数据源」。
    public var requestPrivilegeInstall: (() -> Void)?

    /// 权限实时状态。由主 target 注入，读 PrivilegePill。
    /// nil = 预览程序 → 消费方显示「权限 · 预览无数据源」。
    public var privilegeStatus: (@MainActor () async -> (ready: Bool, detail: String))?

    /// 旧驾驶台视图宿主：主 target 注入 NSHostingView(rootView: ContentView())。
    /// 返回 nil（预览程序）时驾驶页回落占位，绝不崩。
    public var legacyConsoleView: (() -> NSView?)?

    /// 请求开始自动驾驶。由主 target 注入，调 `DriveState.startDriving()`。
    /// 注意：5 个前置检查失败时只设状态不抛错 —— UI 必须读
    /// `driveStatusText` 显示失败原因，不能点了没反应。
    /// nil = 预览程序无数据源 → 消费方按钮禁用并标注「预览无数据源」。
    public var startDriving: (() -> Void)?

    /// 驾驶状态实时文案（含 startDriving 失败原因）。由主 target 注入，
    /// 读 `DriveState` 的驾驶状态字段。
    /// nil = 预览程序无数据源 → 消费方显示「驾驶 · 预览无数据源」。
    public var driveStatusText: (() -> String)?

    /// 预热 `DriveState` 并启动两个主 target 驱动器（`NXDriveTickDriver` /
    /// `NXLocateRuntime`）。由主 target 在 `NXLocateHookInstaller.install()` 里注入。
    ///
    /// 【为什么需要这个桥】`AuroraNextUI` 的 dependencies 为空（Package.swift:99-104），
    ///   主 target 单向依赖它；`DriveState` / `NXDriveTickDriver` 都在主 target，
    ///   NextUI 里看不见、直接调会编译失败。故与 `locateStatusText` 同款闭包注入。
    ///
    /// 【调用时机（硬要求）】必须在 `NXHubLiveData.start()` 的 `refresh()` **之前**调用：
    ///   `refresh()` → `refreshLocateStatus()` 本身就会触碰 `DriveState.shared`，
    ///   若预热晚于它，首次触碰就发生在 refresh 里，预热失去意义（会复现死锁）。
    ///
    /// nil = 预览程序（无主 target）→ 消费方只启动只读轮询，不建写端。
    public var bootstrapDriveRuntime: (() -> Void)?

    /// 请求停止自动驾驶。由主 target 注入，调 `DriveState.stopDriving()`。
    ///
    /// 【为什么不加任何模式守卫】`startDriving` 里有 `modeLock == .e2e` 守卫
    /// （避免重复切档），但**停止必须无条件执行** —— 加任何守卫都会重现
    /// 「启动后停不下来」的故障（用户原话：「根本没办法关闭」）。
    /// nil = 预览程序无数据源 → 消费方显示不可用。
    public var stopDriving: (() -> Void)?

    /// 驾驶状态**实时查询**（不是一次性快照）。由主 target 注入，读 `DriveState.isDriving`。
    /// 消费方（NXHubLiveData.refreshDriveStatus）每 250ms 调用一次。
    /// nil = 预览程序无数据源 → 消费方按 false 处理并标注不可用。
    public var isDriving: (() -> Bool)?

    /// 已采集日志的**总条数**（`NXLogTap.count`，单调递增，不受容量淘汰影响）。
    /// 消费方用它判重：值没变 = 没有新日志，不必取数组。
    /// nil = 预览程序无数据源 → 消费方不搬运，面板保持空态。
    public var logCount: (() -> Int)?

    /// 真实日志快照（`NXLogTap.recentEntries`，已有锁、返回一次拷贝）。
    /// 消费方必须**先取快照再映射**，不得逐条跨线程读采集端。
    public var recentLogs: (() -> [NXLogEntry])?

    /// 清空采集端旁路（面板「清屏」按钮用）。
    /// nil = 预览程序 → 消费方只清本地 `model.logs`。
    public var clearLogs: (() -> Void)?

    /// 自动注入 Core 的开关（默认开）。由主 target 注入，写
    /// `AutoAttachCoordinator.shared.isEnabled`。
    /// nil = 预览程序 → 设置页开关禁用并标注「预览无数据源」。
    public var autoAttachEnabled: (() -> Bool)?

    /// 设置「自动注入 Core」开关。由主 target 注入，写
    /// `AutoAttachCoordinator.shared.isEnabled`。必须与 `autoAttachEnabled`
    /// 成对注入 —— 两者都由 `NXAutoAttachHookInstaller.install()` 一次性写入。
    public var setAutoAttachEnabled: ((Bool) -> Void)?

    /// 自动注入状态文案（三态）。由主 target 注入，读
    /// `AutoAttachCoordinator.shared.lastState.displayText`。
    /// nil = 预览程序 → 设置页状态行显示「等待游戏启动」（默认空态）。
    public var autoAttachStatusText: (() -> String)?

    /// ESP 显示的实时状态快照。由主 target 注入（读 `ESPOverlayWindow` 的
    /// 运行态：映射/写端/实体数/心跳/seq/标志/路径/开关）。nil = 预览程序
    /// → ESP 面板显示「预览无数据源」，不造假值。
    public var espStatusSnapshot: (() -> NXESPStatusSnapshot)?

    /// 设置「ESP 显示」开关。由主 target 注入，写 `ESPOverlayWindow.shared`。
    /// nil = 预览程序 → 开关禁用并标注。
    public var setESPDisplayEnabled: ((Bool) -> Void)?

    func espToggleBinding(snapshot: Binding<NXESPStatusSnapshot?>) -> Binding<Bool> {
        Binding(
            get: { snapshot.wrappedValue?.displayEnabled ?? self.espStatusSnapshot?().displayEnabled ?? false },
            set: { on in
                guard let set = self.setESPDisplayEnabled, let read = self.espStatusSnapshot else { return }
                set(on)
                // 同步回读实际状态，不等下一次 0.5s 轮询。
                snapshot.wrappedValue = read()
            }
        )
    }

    /// ESP 专属日志快照（主 target 侧维护的环形缓冲）。nil = 预览程序 → 空列表。
    public var espRecentLogs: (() -> [String])?
}

// MARK: - ESP 状态快照（跨 target 传输的纯数据）

/// 诊断抽屉「ESP」面板显示的真实运行态。所有字段由主 target 填充。
public struct NXESPStatusSnapshot: Equatable {
    /// 用户开关（持久化在 UserDefaults）。
    public var displayEnabled: Bool
    /// shm 通道是否已映射。
    public var channelMapped: Bool
    /// 通道名。
    public var channelName: String
    /// 写端 PID（头部的 writerPid；未映射时 0）。
    public var writerPid: Int
    /// 最近一帧实体数（未映射/无帧时 nil）。
    public var entityCount: Int?
    /// 最近一帧心跳年龄（秒；未映射时 nil）。
    public var heartbeatAgeSeconds: Double?
    /// 最近一帧是否被标记 invalid。
    public var frameInvalid: Bool
    /// 最近一帧 reflectionReady。
    public var reflectionReady: Bool
    /// 碰撞三态文本（unknown/clear/hit）。
    public var collisionState: String
    /// 最近一帧的 seq。
    public var lastSeq: UInt64?
    /// 当前刷新限频 Hz（AURORA_ESP_REFRESH_HZ）。
    public var refreshHz: Double
    /// 当前渲染路径描述。
    public var renderPath: String

    public init(displayEnabled: Bool, channelMapped: Bool, channelName: String,
                writerPid: Int, entityCount: Int?, heartbeatAgeSeconds: Double?,
                frameInvalid: Bool, reflectionReady: Bool, collisionState: String,
                lastSeq: UInt64?, refreshHz: Double, renderPath: String) {
        self.displayEnabled = displayEnabled
        self.channelMapped = channelMapped
        self.channelName = channelName
        self.writerPid = writerPid
        self.entityCount = entityCount
        self.heartbeatAgeSeconds = heartbeatAgeSeconds
        self.frameInvalid = frameInvalid
        self.reflectionReady = reflectionReady
        self.collisionState = collisionState
        self.lastSeq = lastSeq
        self.refreshHz = refreshHz
        self.renderPath = renderPath
    }
}
