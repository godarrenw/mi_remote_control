import SwiftUI
import Carbon.HIToolbox

/// 当前键盘输入法的 InputSourceID（如 "com.bytedance.inputmethod.Doubao..."）。
func currentInputSourceID() -> String? {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
}

@MainActor
struct VoicePage: View {
    @EnvironmentObject var model: AppModel
    @State private var selectedProfile = "global"
    @State private var showAddApp = false
    // 链路自检状态（N-17：跨 3 个 App 的语音链路逐项亮灯）
    @State private var hadAudioFrames = false
    @State private var imeIsDoubao = false
    @State private var remoteSeen = false
    @State private var checkTimer: Timer?
    // JEV 意图路由模型配置（写入 ~/Library/Application Support/MiRemote/jev_config.json）
    @State private var jevProvider = "magpie"
    @State private var jevApiKey = ""
    @State private var jevModel = ""
    @State private var jevBaseURL = ""
    @State private var jevSavedNotice = false

    private let triggerKeys: [(String, String)] = [
        ("right_option", "右 Option ⌥（推荐）"), ("left_option", "左 Option ⌥"),
        ("f13", "F13（Typeless / Superwhisper 常用）"), ("f5", "F5"), ("fn", "Fn"),
        ("right_cmd", "右 Command ⌘"), ("left_cmd", "左 Command ⌘"),
        ("right_ctrl", "右 Control ⌃"), ("left_ctrl", "左 Control ⌃"),
        ("right_shift", "右 Shift ⇧"), ("left_shift", "左 Shift ⇧"),
    ]

    private var selectableProfiles: [String] {
        ["global"] + model.config.profiles.keys.filter { $0 != "global" }.sorted {
            profileDisplayName($0) < profileDisplayName($1)
        }
    }

    private static let defaultBridgeName = "BlackHole 2ch"
    private static let alternativeBridgeName = "MiRemoteV 2ch"
    @State private var availableBridgeNames: Set<String> = []

    private var bridgeName: String {
        model.config.settings.voiceOutputDevice ?? Self.defaultBridgeName
    }

    private var bridgeChoices: [String] {
        var names = [Self.defaultBridgeName]
        if availableBridgeNames.contains(Self.alternativeBridgeName) {
            names.append(Self.alternativeBridgeName)
        }
        if let custom = model.config.settings.voiceCustomOutputDevice, !names.contains(custom) {
            names.append(custom)
        }
        if !names.contains(bridgeName) { names.append(bridgeName) }
        return names
    }

    private var bridgeSelection: Binding<String> {
        Binding(get: { bridgeName }, set: { name in
            if bridgeName != Self.defaultBridgeName && bridgeName != Self.alternativeBridgeName {
                model.config.settings.voiceCustomOutputDevice = bridgeName
            }
            model.config.settings.voiceOutputDevice = name
            model.saveConfig()
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                PageHeader(title: "语音",
                           subtitle: "选择音频来源，并为不同 App 自动发送各自的语音输入快捷键。")

                if model.voiceMode == .remoteMic && !availableBridgeNames.contains(bridgeName) {
                    Label("未检测到 \(bridgeName) 的输入和输出，遥控器麦克风需要可用的虚拟声卡", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                SettingsGroup(title: "输入模式") {
                    modeRow(.remoteMic, title: "遥控器麦克风（主打）",
                            subtitle: "按住语音键说话，音频经蓝牙传回并解码为 16kHz PCM")
                    RowDivider()
                    modeRow(.macMic, title: "Mac 内置麦克风",
                            subtitle: "遥控器触发听写。请在语音工具中选择 Mac 麦克风，或让工具跟随系统默认输入")
                    RowDivider()
                    modeRow(.off, title: "关闭",
                            subtitle: "语音键可另行映射为普通按键")
                }

                SettingsGroup(title: "按 App 的语音快捷键") {
                    VStack(alignment: .leading, spacing: 12) {
                        // 三列稳定网格：标签 / 控件（等宽 250）/ 附件位，右缘对齐如系统 Form
                        Grid(alignment: .leading, horizontalSpacing: Spacing.intra, verticalSpacing: 12) {
                            GridRow {
                                Text("适用 App").font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Picker("", selection: $selectedProfile) {
                                    ForEach(selectableProfiles, id: \.self) { profile in
                                        Text(profileDisplayName(profile)).tag(profile)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 250, alignment: .leading)
                                Button { showAddApp = true } label: {
                                    Image(systemName: "plus")
                                }
                                .buttonStyle(.borderless)
                                .help("从运行中的 App 添加")
                            }
                            GridRow {
                                Text("触发按键").font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Picker("", selection: triggerKeyBinding) {
                                    ForEach(triggerKeys, id: \.0) { item in Text(item.1).tag(item.0) }
                                }
                                .labelsHidden()
                                .frame(width: 250, alignment: .leading)
                                Color.clear.frame(width: 16, height: 1)
                            }
                            GridRow {
                                Text("触发方式").font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Picker("", selection: triggerModeBinding) {
                                    Text("按住说话").tag("hold")
                                    Text("单击开始 / 再击结束").tag("tap")
                                    Text("双击开始 / 单击结束").tag("double")
                                }
                                .labelsHidden()
                                .frame(width: 250, alignment: .leading)
                                Color.clear.frame(width: 16, height: 1)
                            }
                            GridRow {
                                Text("语音工具").font(.body)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Picker("", selection: imeModeBinding) {
                                    Text("豆包输入法（自动切换）").tag("doubao")
                                    Text("独立语音 App（不切输入法）").tag("standalone")
                                }
                                .labelsHidden()
                                .frame(width: 250, alignment: .leading)
                                Color.clear.frame(width: 16, height: 1)
                            }
                        }
                        if selectedProfile != "global" {
                            HStack {
                                Text(model.hasCustomVoiceRule(for: selectedProfile)
                                     ? "此 App 使用独立设置" : "此 App 正在继承全局设置")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if model.hasCustomVoiceRule(for: selectedProfile) {
                                    Button("恢复继承全局") {
                                        model.resetVoiceRuleToGlobal(for: selectedProfile)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                        Text("请将快捷键和触发方式设得与语音工具一致。按住说话：随遥控器按下和松开。单击：每次按下发一次单击。双击：按下发双击开始，松开发单击结束。")
                            .font(.footnote).foregroundStyle(.secondary)
                        if model.voiceRule(for: selectedProfile).mode == "tap" {
                            Text("单击模式请回到发起录音的 App 再按语音键结束。MiRemote 在 60 秒后清理会话，语音工具的录音可在工具内停止。")
                                .font(.footnote).foregroundStyle(.secondary)
                            if model.voiceMode == .remoteMic {
                                Text("遥控器松手后若停止传音，虚拟声卡保持静音，直到会话结束。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(Spacing.cardPadding)
                }

                linkSelfCheckGroup

                if model.voiceMode == .remoteMic {
                    doubaoGuideGroup
                }

                SettingsGroup(title: "实时电平表") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("按住语音键说话，可实时看到波形跳动")
                            .font(.caption).foregroundStyle(.secondary)
                        LevelMeterView(bars: model.levelBars, active: model.voiceActive)
                        RowDivider().padding(.leading, -44)
                        HStack {
                            Text("输入增益").font(.body)
                            Slider(value: $model.voiceGainDb, in: -12...12, step: 1)
                            Text(String(format: "%+.0f dB", model.voiceGainDb))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 52, alignment: .trailing)
                        }
                        Text("增益改动在下次语音会话生效")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(Spacing.cardPadding)
                }

                jevRouterGroup
            }
            .padding(Spacing.page)
            .frame(maxWidth: 660, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $showAddApp) { AddRunningAppSheet() }
        .onAppear {
            loadJevConfig()
            refreshLinkCheck()
            checkTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                Task { @MainActor in refreshLinkCheck() }
            }
        }
        .onDisappear { checkTimer?.invalidate(); checkTimer = nil }
        .onChange(of: model.levelBars) { _, bars in
            // 语音会话期间收到非零电平 = 音频帧真的到了
            if model.voiceActive, (bars.last ?? 0) > 0.02 { hadAudioFrames = true }
        }
    }

    private func refreshLinkCheck() {
        imeIsDoubao = currentInputSourceID()?.hasPrefix("com.bytedance.inputmethod") == true
        remoteSeen = model.connected || EnvironmentCheck.remoteConnected().state == .granted
        let outputs = AudioBridge.listOutputDevices()
        let candidates = Set([Self.defaultBridgeName, Self.alternativeBridgeName, bridgeName])
        availableBridgeNames = candidates.filter { name in
            outputs.contains { $0.hasPrefix(name) } && DefaultInput.findInputDevice(named: name) != nil
        }
    }

    // MARK: 链路自检（逐项亮灯，每项失败给一句修法）

    private enum CheckLight { case ok, bad, pending }

    private var linkSelfCheckGroup: some View {
        SettingsGroup(title: "链路自检") {
            if model.voiceMode == .remoteMic {
                checkRow(light: availableBridgeNames.contains(bridgeName) ? .ok : .bad,
                         title: "检测虚拟声卡设备 \(bridgeName)",
                         fix: "确认设备已在「音频 MIDI 设置」中显示输入和输出。")
                RowDivider()
            }
            checkRow(light: remoteSeen ? .ok : .bad,
                     title: "遥控器已连接",
                     fix: "没连上：检查电量并靠近 Mac；仍不行就长按 主页+返回 3 秒重新配对。")
            RowDivider()
            checkRow(light: hadAudioFrames ? .ok : (model.voiceActive ? .bad : .pending),
                     title: "按语音键有音频帧",
                     fix: "现在按住遥控器语音键说一句话——下方电平表跳动即通过；不跳请确认输入模式选了「遥控器麦克风」。",
                     pendingText: "待检测（按住语音键说话）")
            RowDivider()
            checkRow(light: imeIsDoubao ? .ok : .bad,
                     title: "当前输入法是豆包",
                     fix: "点菜单栏输入法图标切到豆包输入法；没装豆包则先安装并在系统设置里启用它。")
        }
    }

    @ViewBuilder
    private func checkRow(light: CheckLight, title: String, fix: String, pendingText: String = "未通过") -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: light == .ok ? "checkmark.circle.fill"
                  : (light == .pending ? "circle.dotted" : "xmark.circle.fill"))
                .foregroundStyle(light == .ok ? Color.green : (light == .pending ? Color.secondary : Color.red))
                .frame(width: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                if light != .ok {
                    Text(fix).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if light != .ok {
                Text(light == .pending ? pendingText : "未通过")
                    .font(.caption)
                    .foregroundStyle(light == .pending ? Color.secondary : Color.orange)
            }
        }
        .padding(.horizontal, Spacing.rowH)
        .padding(.vertical, Spacing.rowV)
    }

    // MARK: JEV 意图路由模型配置（Gemini / GPT / OpenRouter / Magpie 本地）

    private static var jevConfigURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("MiRemote/jev_config.json", isDirectory: false)
    }

    private var jevModelPlaceholder: String {
        switch jevProvider {
        case "gemini": return "gemini-2.5-flash"
        case "openai": return "gpt-4o-mini"
        case "openrouter": return "google/gemini-2.5-flash"
        default: return "deepseek/deepseek-flash（本地 Magpie）"
        }
    }

    private var jevRouterGroup: some View {
        SettingsGroup(title: "JEV 意图路由模型（语音切窗）") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("模型提供方").font(.body)
                    Spacer()
                    Picker("", selection: $jevProvider) {
                        Text("本地 Magpie（默认）").tag("magpie")
                        Text("Google Gemini API").tag("gemini")
                        Text("OpenAI GPT API").tag("openai")
                        Text("OpenRouter").tag("openrouter")
                    }
                    .labelsHidden()
                    .frame(width: 210)
                }
                if jevProvider != "magpie" {
                    RowDivider()
                    HStack {
                        Text("API Key").font(.body).frame(width: 90, alignment: .leading)
                        SecureField("输入 \(jevProvider.uppercased()) API Key", text: $jevApiKey)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("模型名称").font(.body).frame(width: 90, alignment: .leading)
                        TextField(jevModelPlaceholder, text: $jevModel)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Text("Base URL").font(.body).frame(width: 90, alignment: .leading)
                        TextField("留空使用官方默认地址", text: $jevBaseURL)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                HStack {
                    Text("保存后对下次语音指令立即生效（无需重启）")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    if jevSavedNotice {
                        Text("已保存").font(.caption).foregroundStyle(.green)
                    }
                    Button("保存模型配置") { saveJevConfig() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .padding(Spacing.cardPadding)
        }
    }

    private func loadJevConfig() {
        guard let data = try? Data(contentsOf: Self.jevConfigURL),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        jevProvider = (dict["provider"] as? String) ?? "magpie"
        jevApiKey = (dict["api_key"] as? String) ?? ""
        jevModel = (dict["model"] as? String) ?? ""
        jevBaseURL = (dict["base_url"] as? String) ?? ""
    }

    private func saveJevConfig() {
        let payload: [String: String] = [
            "provider": jevProvider,
            "api_key": jevApiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            "model": jevModel.trimmingCharacters(in: .whitespacesAndNewlines),
            "base_url": jevBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        try? FileManager.default.createDirectory(at: Self.jevConfigURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: Self.jevConfigURL, options: .atomic)
            jevSavedNotice = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { jevSavedNotice = false }
        }
    }

    private var doubaoGuideGroup: some View {
        SettingsGroup(title: "豆包输入法与虚拟声卡") {
            SettingsRow(icon: "waveform", title: "虚拟声卡",
                        subtitle: "更改后请退出并重新打开 MiRemote") {
                Picker("虚拟声卡", selection: bridgeSelection) {
                    ForEach(bridgeChoices, id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
            }
            RowDivider()
            VStack(alignment: .leading, spacing: 8) {
                Text("在豆包输入法的麦克风设置中选择 \(bridgeName)。")
                Text("如果下拉列表只有「自动检测」，可切到上方的「Mac 内置麦克风」模式。要用遥控器收音，可安装兼容的 MiRemoteV 2ch，再在这里和豆包中选中它。")
                if let url = EnvironmentCheck.blackHole().guideURL {
                    Link("下载 BlackHole 2ch", destination: url)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.cardPadding)
        }
    }

    private var triggerKeyBinding: Binding<String> {
        Binding(get: { model.voiceRule(for: selectedProfile).keyName }, set: { value in
            model.updateVoiceRule(for: selectedProfile) { $0.keyName = value }
        })
    }

    private var triggerModeBinding: Binding<String> {
        Binding(get: { model.voiceRule(for: selectedProfile).mode }, set: { value in
            model.updateVoiceRule(for: selectedProfile) { $0.mode = value }
        })
    }

    private var imeModeBinding: Binding<String> {
        Binding(get: {
            model.voiceRule(for: selectedProfile).imeBundlePrefix == nil ? "standalone" : "doubao"
        }, set: { value in
            model.updateVoiceRule(for: selectedProfile) {
                $0.imeBundlePrefix = value == "standalone" ? nil : "com.bytedance.inputmethod"
            }
        })
    }

    @ViewBuilder
    private func modeRow(_ mode: VoiceMode, title: String, subtitle: String) -> some View {
        Button {
            model.voiceMode = mode
        } label: {
            SettingsRow(icon: model.voiceMode == mode ? "largecircle.fill.circle" : "circle",
                        iconColor: model.voiceMode == mode ? .accentColor : .secondary,
                        title: title, subtitle: subtitle) {
                EmptyView()
            }
        }
        .buttonStyle(.plain)
    }
}

@MainActor
struct LevelMeterView: View {
    var bars: [Float]
    var active: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(bars.enumerated()), id: \.offset) { _, level in
                let h = max(4, CGFloat(level) * 48)
                Capsule()
                    .fill(color(for: level))
                    .frame(width: 6, height: h)
            }
            Spacer()
            if active {
                Label("录音中", systemImage: "mic.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(height: 52, alignment: .bottom)
        .animation(Motion.meter, value: bars)
    }

    private func color(for level: Float) -> Color {
        if level > 0.5 { return .primary.opacity(0.85) }
        if level > 0.15 { return .secondary }
        return Color.secondary.opacity(0.35)
    }
}
