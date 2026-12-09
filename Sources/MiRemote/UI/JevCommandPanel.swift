import AppKit
import SwiftUI

/// 可获取键盘焦点的无边框浮窗：用于 JEV 语音/文字指令输入与全流程状态展示。
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct JevCandidate: Identifiable, Equatable {
    let id: String
    let kind: String
    let label: String
    let summary: String
    let statusLabel: String
    let updatedLabel: String
}

@MainActor
final class JevCommandModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case routing
        case disambiguate
        case confirmRequired
        case done
        case error
    }

    @Published var query: String = ""
    @Published var phase: Phase = .idle
    @Published var stageText: String = "说一句话或输入指令（回车提交 · Esc 取消）"
    @Published var tierBadge: String = ""
    @Published var backendLabel: String = ""
    @Published var candidates: [JevCandidate] = []
    @Published var selectedIndex: Int = 0
    @Published var confirmDetail: String = ""
    @Published var resultDetail: String = ""
    @Published var latencyMs: Double?
    @Published var focusToken: Int = 0

    func resetForOpen() {
        query = ""
        phase = .idle
        stageText = "说一句话或输入指令（回车提交 · Esc 取消）"
        tierBadge = ""
        backendLabel = ""
        candidates = []
        selectedIndex = 0
        confirmDetail = ""
        resultDetail = ""
        latencyMs = nil
        focusToken &+= 1
    }
}

@MainActor
final class JevCommandPanelController {
    static let shared = JevCommandPanelController()

    private var panel: KeyablePanel?
    private let model = JevCommandModel()
    private var dismissWork: DispatchWorkItem?
    private var keyMonitor: Any?
    private var autoVoiceActive = false
    private var previousApp: NSRunningApplication?
    private var requestGeneration: UInt64 = 0
    weak var engine: MappingEngine?
    var resolveTriggerContext: (() -> VoiceTriggerContext)?

    private static let directSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 30
        return URLSession(configuration: cfg)
    }()

    func show() {
        dismissWork?.cancel()
        dismissWork = nil
        requestGeneration &+= 1
        model.resetForOpen()

        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }

        if panel == nil {
            let view = JevCommandPanelView(
                model: model,
                onSubmit: { [weak self] in self?.submitCurrent(confirm: false) },
                onConfirm: { [weak self] in self?.submitCurrent(confirm: true) },
                onSelectCandidate: { [weak self] cand in self?.executeCandidate(cand) },
                onClose: { [weak self] in self?.close() }
            )
            let hosting = NSHostingView(rootView: view)
            let p = KeyablePanel(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 240),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = hosting
            panel = p
        }

        if let p = panel {
            let screen = NSScreen.main ?? NSScreen.screens.first
            if let frame = screen?.visibleFrame {
                let x = frame.midX - p.frame.width / 2
                let y = frame.maxY - p.frame.height - 96
                p.setFrameOrigin(NSPoint(x: x, y: y))
            }
            NSApp.unhide(nil)
            NSApp.activate(ignoringOtherApps: true)
            p.makeKeyAndOrderFront(nil)
            installKeyMonitor()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, self.panel?.isVisible == true else { return }
                self.model.focusToken &+= 1
                self.autoVoiceActive = true
                self.beginVoiceTrigger()
                self.model.stageText = "正在收音…松开电源键自动执行，按其他键取消"
            }
            engine?.setOverlayCapture { [weak self] event, isCurrent in
                DispatchQueue.main.async {
                    guard let self, isCurrent(), self.panel?.isVisible == true else { return }
                    if event.key == .voice {
                        if event.isDown {
                            // 误开意图识别面板后按麦克风键：立即关闭面板、恢复原窗口焦点并触发常规语音听写
                            self.close(restorePreviousApp: true)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                                self?.beginVoiceTrigger()
                            }
                        }
                        return
                    }
                    if !event.isDown {
                        // 长按电源键松开时：立刻结束收音并自动提交执行（无需再按 Enter）
                        if event.key == .power && self.autoVoiceActive && self.model.phase == .idle {
                            self.submitCurrent(confirm: true)
                        }
                        return
                    }
                    self.handleRemoteKey(event.key)
                }
            }
        }
    }

    func close(restorePreviousApp: Bool = true) {
        dismissWork?.cancel()
        dismissWork = nil
        requestGeneration &+= 1
        if autoVoiceActive {
            autoVoiceActive = false
            VoiceTrigger.end(keepTapOpen: false)
        }
        engine?.setOverlayCapture(nil)
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        panel?.orderOut(nil)
        if restorePreviousApp, let prev = previousApp, !prev.isTerminated {
            prev.activate()
        } else if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier,
                  let prev = previousApp, !prev.isTerminated {
            prev.activate()
        }
    }

    private func handleRemoteKey(_ key: RemoteKey) {
        switch key {
        case .voice:
            // 允许语音键继续控制听写
            return
        case .ok:
            if model.phase == .disambiguate,
               model.candidates.indices.contains(model.selectedIndex) {
                executeCandidate(model.candidates[model.selectedIndex])
            } else if model.phase == .confirmRequired {
                submitCurrent(confirm: true)
            } else if model.phase == .idle {
                submitCurrent(confirm: true)
            }
        case .down:
            if model.phase == .disambiguate && !model.candidates.isEmpty {
                model.selectedIndex = (model.selectedIndex + 1) % model.candidates.count
            } else {
                close()
            }
        case .up:
            if model.phase == .disambiguate && !model.candidates.isEmpty {
                model.selectedIndex = (model.selectedIndex - 1 + model.candidates.count) % model.candidates.count
            } else {
                close()
            }
        default:
            // 按下任意其他遥控器按键即代表取消整个流程
            close()
        }
    }

    private func installKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel?.isVisible == true else { return event }
            switch event.keyCode {
            case 53: // Escape
                self.close()
                return nil
            case 125: // Down arrow（歧义候选列表导航）
                if self.model.phase == .disambiguate && !self.model.candidates.isEmpty {
                    self.model.selectedIndex = (self.model.selectedIndex + 1) % self.model.candidates.count
                    return nil
                }
            case 126: // Up arrow
                if self.model.phase == .disambiguate && !self.model.candidates.isEmpty {
                    self.model.selectedIndex = (self.model.selectedIndex - 1 + self.model.candidates.count) % self.model.candidates.count
                    return nil
                }
            case 36, 76: // Return / Enter
                if self.model.phase == .disambiguate,
                   self.model.candidates.indices.contains(self.model.selectedIndex) {
                    self.executeCandidate(self.model.candidates[self.model.selectedIndex])
                    return nil
                }
                if self.model.phase == .confirmRequired {
                    self.submitCurrent(confirm: true)
                    return nil
                }
            default:
                break
            }
            return event
        }
    }

    private func beginVoiceTrigger() {
        let resolver = resolveTriggerContext
        let fallbackPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let context = resolver?() ?? VoiceTriggerContext(processID: fallbackPID, config: VoiceTriggerConfig())
        let request = VoiceTriggerRequest(
            context: context,
            currentProcess: { resolver?().processID ?? fallbackPID }
        )
        VoiceTrigger.begin(request)
    }

    private func submitCurrent(confirm: Bool) {
        if autoVoiceActive {
            autoVoiceActive = false
            VoiceTrigger.end(keepTapOpen: false)
        }
        dismissWork?.cancel()
        model.stageText = "正在等待语音上屏…"
        waitForCommittedTextAndRoute(confirm: confirm, attempt: 0, lastText: model.query, stableTicks: 0)
    }

    /// 豆包输入法在松开触发键后通常需要 250~1500ms 才把最终文本提交到 TextField；
    /// 检测 NSTextInputClient.hasMarkedText() 只要输入法仍在整理/组合中就持续续命（最多 6s），
    /// 避免过早判空关窗导致晚到的文字串入背后窗口。
    private func waitForCommittedTextAndRoute(confirm: Bool, attempt: Int, lastText: String, stableTicks: Int) {
        let isComposing = (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
        let current = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextStable = (!isComposing && !current.isEmpty && current == lastText) ? (stableTicks + 1) : 0
        if (!isComposing && !current.isEmpty && nextStable >= 2) || (!current.isEmpty && attempt >= 45) {
            model.phase = .routing
            model.stageText = "正在并发判决：DeepSeek / Gemini / OpenCode…"
            model.candidates = []
            model.confirmDetail = ""
            model.resultDetail = ""
            requestGeneration &+= 1
            let gen = requestGeneration
            Task {
                await self.callRouter(text: current, confirm: confirm, generation: gen)
            }
            return
        }
        if attempt >= 60 && !isComposing {
            close(restorePreviousApp: true)
            return
        }
        if attempt >= 80 {
            close(restorePreviousApp: true)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.panel?.isVisible == true, self.model.phase == .idle else { return }
            self.waitForCommittedTextAndRoute(
                confirm: confirm,
                attempt: attempt + 1,
                lastText: current,
                stableTicks: nextStable
            )
        }
    }

    private func executeCandidate(_ cand: JevCandidate) {
        dismissWork?.cancel()
        model.phase = .routing
        model.stageText = "正在切换到 \(cand.label)…"
        model.candidates = []
        requestGeneration &+= 1
        let gen = requestGeneration
        Task {
            await self.callRouter(
                text: "切换到 \(cand.label)",
                confirm: true,
                generation: gen,
                targetId: cand.id,
                targetKind: cand.kind,
                targetLabel: cand.label
            )
        }
    }

    private func callRouter(
        text: String,
        confirm: Bool,
        generation: UInt64,
        targetId: String = "",
        targetKind: String = "",
        targetLabel: String = ""
    ) async {
        guard let url = URL(string: "http://127.0.0.1:18462/route") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "text": text,
            "execute": true,
            "confirm": confirm,
            "audio_path": SessionWAVArchiveSink.latestSavedPath ?? "",
        ]
        if !targetId.isEmpty {
            body["target_id"] = targetId
            body["target_kind"] = targetKind
            body["label"] = targetLabel
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (data, _) = try await Self.directSession.data(for: req)
            guard self.requestGeneration == generation else { return }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                model.phase = .error
                model.stageText = "路由返回解析失败"
                return
            }
            if let ok = root["ok"] as? Bool, !ok {
                model.phase = .error
                model.stageText = "执行出错"
                model.resultDetail = root["error"] as? String ?? "未知错误"
                return
            }
            applyResponse(root)
        } catch {
            guard self.requestGeneration == generation else { return }
            model.phase = .error
            model.stageText = "无法连接 jev-router (127.0.0.1:18462)"
            model.resultDetail = error.localizedDescription
        }
    }

    private func applyResponse(_ root: [String: Any]) {
        let decision = root["decision"] as? [String: Any] ?? [:]
        let execution = root["execution"] as? [String: Any] ?? [:]
        let tier = decision["tier"] as? Int ?? 0
        let intent = decision["intent"] as? String ?? ""
        let backend = decision["backend"] as? String ?? ""
        let action = decision["action"] as? String ?? ""
        let execAction = execution["action"] as? String ?? ""
        let ok = execution["ok"] as? Bool ?? false
        let latency = root["latency_ms"] as? Double

        model.latencyMs = latency
        model.backendLabel = backend
        model.tierBadge = tierLabel(tier: tier, intent: intent)

        if action == "disambiguate" || execAction == "disambiguate" {
            let rawCands = (decision["candidates"] as? [[String: Any]]) ?? []
            model.candidates = rawCands.prefix(5).enumerated().map { idx, c in
                JevCandidate(
                    id: c["id"] as? String ?? "cand-\(idx)",
                    kind: c["kind"] as? String ?? "",
                    label: c["label"] as? String ?? (c["id"] as? String ?? ""),
                    summary: c["summary"] as? String ?? "",
                    statusLabel: c["status_label"] as? String ?? "",
                    updatedLabel: c["updated_label"] as? String ?? ""
                )
            }
            model.selectedIndex = 0
            model.phase = .disambiguate
            model.stageText = "存在多个候选，用 ↑↓ 选择后按回车确认"
            return
        }

        if execAction == "confirm_required" {
            model.phase = .confirmRequired
            model.stageText = "高风险或派单操作，按回车确认执行"
            if let cmd = execution["command"] as? String, !cmd.isEmpty {
                model.confirmDetail = cmd
            } else if let brief = decision["params"] as? [String: Any],
                      let summary = brief["body"] as? String ?? brief["prompt"] as? String {
                model.confirmDetail = summary
            } else {
                model.confirmDetail = execution["reason"] as? String ?? "请确认是否继续"
            }
            return
        }

        if ok {
            model.phase = .done
            let targetLabel = (decision["target"] as? [String: Any])?["label"] as? String
            let cmd = execution["command"] as? String
            model.stageText = "执行完成"
            model.resultDetail = targetLabel ?? cmd ?? execAction
            let isOrcaIntent = [
                "jump_pending",
                "jump_recent_done",
                "jump_worktree",
                "open_bot_chat",
                "open_changed_files",
                "create_worktree_or_agent",
            ].contains(intent)
            let work = DispatchWorkItem { [weak self] in
                self?.close(restorePreviousApp: false)
                if isOrcaIntent,
                   let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.stablyai.orca") {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
                }
            }
            dismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        } else {
            model.phase = .error
            model.stageText = "未执行"
            model.resultDetail = execution["reason"] as? String ?? execution["error"] as? String ?? "请检查日志"
        }
    }

    private func tierLabel(tier: Int, intent: String) -> String {
        switch tier {
        case 1: return "Tier 1 · 极速技能"
        case 2: return "Tier 2 · Orca (\(intent))"
        case 3: return "Tier 3 · 候选消歧"
        case 4: return "Tier 4 · 桌面执行"
        case 5: return "Tier 5 · Pika 派单"
        default: return "JEV 路由"
        }
    }
}

private struct JevCommandPanelView: View {
    @ObservedObject var model: JevCommandModel
    let onSubmit: () -> Void
    let onConfirm: () -> Void
    let onSelectCandidate: (JevCandidate) -> Void
    let onClose: () -> Void

    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.blue)
                TextField("说一句话或输入指令（如：打开浏览器 / 铁科院 / 找 pika…）", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .medium))
                    .focused($inputFocused)
                    .onSubmit(onSubmit)
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 8) {
                if model.phase == .routing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: statusIcon)
                        .foregroundStyle(statusColor)
                }
                Text(model.stageText)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer()
                if !model.tierBadge.isEmpty {
                    Text(model.tierBadge)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                }
                if let ms = model.latencyMs {
                    Text("\(Int(ms)) ms")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if !model.backendLabel.isEmpty {
                Text("模型/通道：\(model.backendLabel)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if model.phase == .disambiguate && !model.candidates.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(model.candidates.enumerated()), id: \.element.id) { idx, cand in
                        Button {
                            onSelectCandidate(cand)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cand.label)
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                    if !cand.statusLabel.isEmpty {
                                        Text(cand.statusLabel)
                                            .font(.system(size: 10, weight: .medium))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.blue.opacity(0.16), in: Capsule())
                                    }
                                    Spacer()
                                    if !cand.updatedLabel.isEmpty {
                                        Text(cand.updatedLabel)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text(cand.kind)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if !cand.summary.isEmpty {
                                    Text(cand.summary)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                idx == model.selectedIndex ? Color.blue.opacity(0.22) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if model.phase == .confirmRequired {
                HStack {
                    Text(model.confirmDetail)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(2)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("确认执行 (Enter)", action: onConfirm)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(8)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            } else if !model.resultDetail.isEmpty {
                Text(model.resultDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(model.phase == .error ? .red : .secondary)
                    .lineLimit(2)
            }
        }
        .padding(16)
        .frame(width: 580)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .onChange(of: model.focusToken) { _, _ in
            inputFocused = true
        }
        .onAppear {
            inputFocused = true
        }
    }

    private var statusIcon: String {
        switch model.phase {
        case .idle: return "sparkles"
        case .routing: return "hourglass"
        case .disambiguate: return "list.bullet"
        case .confirmRequired: return "exclamationmark.triangle.fill"
        case .done: return "checkmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle: return .blue
        case .routing: return .blue
        case .disambiguate: return .orange
        case .confirmRequired: return .orange
        case .done: return .green
        case .error: return .red
        }
    }
}
