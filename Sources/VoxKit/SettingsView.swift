import SwiftUI
import AppKit
import ServiceManagement

struct SettingsView: View {
    @EnvironmentObject var state: AppState

    @AppStorage("hotkey") private var hotkeyID = "optSpace"
    @AppStorage("launchAtLogin") private var launchAtLogin = false
    @AppStorage("showDock") private var showDock = false
    @AppStorage("quickReview") private var quickReview = true
    @AppStorage("review.autoCloseSeconds") private var reviewAutoClose = 12
    @AppStorage("autoPaste") private var autoPaste = false
    @AppStorage("skipSilence") private var skipSilence = true
    @AppStorage("cleanup.enabled") private var cleanupEnabled = true
    @AppStorage("cleanup.longMinutes") private var cleanupLongMinutes = 5
    @AppStorage("cleanup.deleteDays") private var cleanupDeleteDays = 7
    @AppStorage("cleanup.autoSummary") private var cleanupAutoSummary = true
    @AppStorage("ai.auto") private var aiAuto = false
    @AppStorage("ai.provider") private var aiProvider = AICorrector.providerID
    @AppStorage("whisperLocal.python") private var whisperPython = ""
    @AppStorage("base.custom") private var customURL = ""
    @AppStorage("models.custom") private var customModels = ""

    var body: some View {
        Form {
            generalSection
            dictationSection
            recordingsSection
            cleanupSection
            servicesSection
            aboutSection
        }
        .formStyle(.grouped)
    }

    // MARK: General

    private var generalSection: some View {
        Section(L.t("General", "通用")) {
            Picker(L.t("Interface Language", "界面语言"), selection: $state.uiLangPref) {
                Text(L.t("Follow System", "跟随系统")).tag("system")
                Text("English").tag("en")
                Text("简体中文").tag("zh")
                Text("Español").tag("es")
                Text("Français").tag("fr")
                Text("日本語").tag("ja")
            }
            Picker(L.t("Global Hotkey", "全局快捷键"), selection: $hotkeyID) {
                ForEach(HotkeyPreset.all) { Text($0.label).tag($0.id) }
            }
            .onChange(of: hotkeyID) { _ in HotKeyManager.shared.applyFromDefaults() }
            Toggle(L.t("Launch at login", "登录时启动"), isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch {
                        state.errorMessage = L.t("Launch-at-login failed: \(error.localizedDescription) (requires running the packaged .app)",
                                                 "设置开机启动失败：\(error.localizedDescription)（从 dist 目录运行打包后的 App 才支持）")
                    }
                }
            Toggle(L.t("Always show Dock icon", "在 Dock 中常驻图标"), isOn: $showDock)
                .onChange(of: showDock) { _ in WindowPolicy.applyDockPreference() }
        }
    }

    // MARK: Dictation

    private var dictationSection: some View {
        Section(L.t("Dictation", "听写")) {
            Picker(L.t("Review panel after dictation", "听写后的修正窗"), selection: reviewChoice) {
                Text(L.t("Off", "关闭")).tag(-1)
                ForEach(reviewDelays, id: \.self) { seconds in
                    Text(L.t("Closes after \(seconds) s", "\(seconds) 秒后关闭")).tag(seconds)
                }
                Text(L.t("Stays open", "保持打开")).tag(0)
            }
            Toggle(L.t("Paste into the frontmost app", "自动粘贴到当前输入框"), isOn: $autoPaste)
                .onChange(of: autoPaste) { on in
                    if on && !Paster.trusted { Paster.requestTrust() }
                }
            if autoPaste && !Paster.trusted {
                Text(L.t("Needs Accessibility permission: System Settings → Privacy & Security → Accessibility",
                         "需要辅助功能权限：系统设置 → 隐私与安全性 → 辅助功能 中勾选「声记」"))
                    .font(.caption).foregroundStyle(.orange)
            }
            Toggle(L.t("Skip long silences", "跳过长静音"), isOn: $skipSilence)
        }
    }

    /// One picker instead of a toggle plus a nested delay: -1 = off, 0 = stays open.
    private var reviewChoice: Binding<Int> {
        Binding(get: { quickReview ? reviewAutoClose : -1 },
                set: { choice in
                    quickReview = choice >= 0
                    if choice >= 0 { reviewAutoClose = choice }
                })
    }

    private var reviewDelays: [Int] {
        Set([3, 6, 12, 30, reviewAutoClose]).filter { $0 > 0 }.sorted()
    }

    // MARK: Recordings

    private var recordingsSection: some View {
        Section(L.t("Recordings", "录音")) {
            Toggle(L.t("Delete short recordings automatically", "自动删除短录音"), isOn: $cleanupEnabled)
            if cleanupEnabled {
                StepperRow(title: L.t("Shorter than", "短于"),
                           value: L.t("\(cleanupLongMinutes) min", "\(cleanupLongMinutes) 分钟"),
                           number: $cleanupLongMinutes, range: 1...120)
                StepperRow(title: L.t("Older than", "早于"),
                           value: cleanupDeleteDays == 1 ? L.t("1 day", "1 天")
                               : L.t("\(cleanupDeleteDays) days", "\(cleanupDeleteDays) 天"),
                           number: $cleanupDeleteDays, range: 1...365)
            }
            Toggle(L.t("Name long recordings with AI", "用 AI 为长录音命名"), isOn: $cleanupAutoSummary)
            LabeledContent(L.t("Recordings folder", "录音文件夹")) {
                Button(L.t("Show in Finder", "在访达中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([state.store.rootDir])
                }
            }
        }
    }

    // MARK: AI cleanup

    private var cleanupSection: some View {
        Section(L.t("AI Cleanup", "AI 清理润色")) {
            Picker(L.t("Service", "服务"), selection: $aiProvider) {
                Text(L.t("Apple Intelligence", "Apple 智能")).tag(AICorrector.appleID)
                ForEach(Providers.cloud) { Text($0.displayName).tag($0.id) }
            }
            if aiProvider == AICorrector.appleID {
                if !AICorrector.appleAvailable {
                    Text(L.t("Requires macOS 26+ with Apple Intelligence enabled in System Settings.",
                             "需要 macOS 26+ 并在系统设置中开启 Apple Intelligence。"))
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                AIModelField(providerID: aiProvider)
            }
            Toggle(L.t("Clean up after every transcription", "每次转写后自动清理"), isOn: $aiAuto)
        }
    }

    // MARK: Services

    private var servicesSection: some View {
        Section(L.t("Services", "服务")) {
            ForEach(Providers.cloud) { KeyRow(provider: $0) }
            TextField(L.t("Custom API URL", "自定义 API 地址"), text: $customURL, prompt: Text(verbatim: "https://…/v1"))
            TextField(L.t("Custom models", "自定义模型"), text: $customModels,
                      prompt: Text(L.t("comma-separated", "用逗号分隔")))
            LabeledContent(Providers.whisperLocal.displayName) {
                let reason = LocalWhisper.unavailableReason(model: Providers.whisperLocal.models[0])
                Text(reason == nil ? L.t("Ready", "已就绪")
                     : LocalWhisper.isInstalled ? L.t("Model not downloaded", "模型未下载")
                     : L.t("Not installed", "未安装"))
                    .foregroundStyle(reason == nil ? Color.secondary : Color.orange)
                    .help(reason ?? "")
            }
            if !LocalWhisper.isInstalled || !whisperPython.isEmpty {
                TextField(L.t("Python path", "Python 路径"), text: $whisperPython,
                          prompt: Text(verbatim: LocalWhisper.defaultPythonPath))
            }
        }
    }

    // MARK: About

    private var aboutSection: some View {
        Section(L.t("About", "关于")) {
            HStack(spacing: 12) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(LinearGradient.vox)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L.appName).font(.headline)
                    Text(L.t("Version", "版本") + " " + appVersion)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            LabeledContent(L.t("Developer", "开发者")) {
                Text("Zikai Xiong")
            }
            LabeledContent(L.t("Built with", "开发方式")) {
                Text("Claude Fable 5")
                    .foregroundStyle(LinearGradient.vox)
                    .fontWeight(.medium)
            }
            LabeledContent(L.t("Homepage", "主页")) {
                Button {
                    if let url = URL(string: "https://zikaixiong.github.io") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("zikaixiong.github.io")
                        Image(systemName: "arrow.up.right.square").font(.caption)
                    }
                }
                .buttonStyle(.link)
            }
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
}

// MARK: - Number row: label on the left, value and stepper on the right

private struct StepperRow: View {
    let title: String
    let value: String
    @Binding var number: Int
    let range: ClosedRange<Int>

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(value).monospacedDigit()
                Stepper(title, value: $number, in: range).labelsHidden()
            }
        }
    }
}

// MARK: - AI cleanup model name

private struct AIModelField: View {
    let providerID: String
    @State private var model = ""

    var body: some View {
        TextField(L.t("Model", "模型"), text: $model,
                  prompt: Text(verbatim: AICorrector.defaultModel(for: providerID)))
            .onChange(of: model) { v in
                UserDefaults.standard.set(v, forKey: "ai.model.\(providerID)")
            }
            .onAppear {
                model = UserDefaults.standard.string(forKey: "ai.model.\(providerID)") ?? ""
            }
            .id(providerID)
    }
}

// MARK: - API key row

private struct KeyRow: View {
    let provider: Provider
    @State private var key = ""
    @State private var saved = false

    var body: some View {
        LabeledContent(provider.displayName) {
            HStack(spacing: 8) {
                SecureField("", text: $key, prompt: Text(saved ? L.t("Saved", "已保存") : L.t("API key", "API Key")))
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 200)
                Button(L.t("Save", "保存")) {
                    if Keychain.set(key.trimmingCharacters(in: .whitespacesAndNewlines), account: provider.id) {
                        key = ""
                        saved = true
                    }
                }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                if saved {
                    Button(L.t("Stop using", "停用")) {
                        Keychain.deactivate(account: provider.id)
                        saved = false
                    }
                }
            }
        }
        .onAppear { saved = Keychain.has(account: provider.id) }
    }
}
