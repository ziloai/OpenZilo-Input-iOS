import SwiftUI
import Translation

/// "同传" tab: a two-sided conversation. Hold the ring to speak your language; the other person
/// holds the button and speaks into the phone.
@MainActor
struct TranslatorView: View {
    let model: AppModel
    @State private var showSettings = false
    @State private var holding = false

    var body: some View {
        let translator = model.translator
        NavigationStack {
            VStack(spacing: 0) {
                languageBar(translator)
                conversation(translator)
                controls(translator)
            }
            .navigationTitle(L("ui_tab_translator"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { translator.clear() } label: { Image(systemName: "trash") }
                        .disabled(translator.entries.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { TranslatorSettings(translator: translator) }
            .modifier(TranslationDriver(translator: translator))
            .onAppear { translator.setActive(true) }
            .onDisappear { translator.setActive(false) }
        }
    }

    private func languageBar(_ translator: TranslatorService) -> some View {
        HStack {
            languageMenu(title: "我说", selection: Binding(get: { translator.myLanguage }, set: { translator.myLanguage = $0 }))
            Button { translator.swapLanguages() } label: {
                Image(systemName: "arrow.left.arrow.right").font(.headline)
            }
            .buttonStyle(.bordered)
            .clipShape(Circle())
            languageMenu(title: "对方说", selection: Binding(get: { translator.theirLanguage }, set: { translator.theirLanguage = $0 }))
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func languageMenu(title: String, selection: Binding<TalkLanguage>) -> some View {
        Menu {
            Picker(title, selection: selection) {
                ForEach(TalkLanguage.all) { Text($0.name).tag($0) }
            }
        } label: {
            VStack(spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(selection.wrappedValue.name).font(.headline)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func conversation(_ translator: TranslatorService) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if translator.entries.isEmpty { emptyState(translator) }
                    ForEach(translator.entries) { entry in
                        Bubble(entry: entry).id(entry.id)
                    }
                }
                .padding()
            }
            .onChange(of: translator.entries.last?.translation) { _, _ in scrollToEnd(proxy, translator) }
            .onChange(of: translator.entries.last?.source) { _, _ in scrollToEnd(proxy, translator) }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, _ translator: TranslatorService) {
        guard let last = translator.entries.last?.id else { return }
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .bottom) }
    }

    private func emptyState(_ translator: TranslatorService) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "circle.circle").font(.system(size: 44)).foregroundStyle(.tint)
            Text("按住戒指说\(translator.myLanguage.name)").font(.title3.bold())
            Text("松开后手机用\(translator.theirLanguage.name)读出来。\n对方按住下面的按钮对着手机说话，你会听到\(translator.myLanguage.name)。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !translator.ringConnected {
                Label("戒指未连接，请先在「戒指」页连接", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if translator.canUseMyVoice {
                Label("对方会听到你本人的声音", systemImage: "person.wave.2.fill")
                    .font(.footnote).foregroundStyle(.tint)
            } else if translator.isConfigured {
                Button("录一段声音，用你自己的声音说外语") { showSettings = true }
                    .font(.footnote)
            }
            if !translator.isConfigured {
                Button("填写豆包 API Key") { showSettings = true }.buttonStyle(.borderedProminent)
            }
            if !translationAvailable {
                Text("翻译需要 iOS 18；当前系统只会显示识别出的原文。")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(.top, 60)
    }

    private var translationAvailable: Bool {
        if #available(iOS 18.0, *) { return true } else { return false }
    }

    private func controls(_ translator: TranslatorService) -> some View {
        VStack(spacing: 8) {
            if let error = translator.lastError {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            if translator.activeSpeaker == .me {
                Label("正在听你说…", systemImage: "waveform").foregroundStyle(.tint)
                LevelBar(level: translator.level)
            }
            let theirsActive = translator.activeSpeaker == .them
            Text(theirsActive ? "松开结束" : "对方按住说\(translator.theirLanguage.name)")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 64)
                .background(RoundedRectangle(cornerRadius: 18).fill(theirsActive ? Color.orange : Color.accentColor))
                .overlay(alignment: .bottom) {
                    if theirsActive { LevelBar(level: translator.level).padding(.horizontal, 24).padding(.bottom, 8) }
                }
                .scaleEffect(holding ? 0.97 : 1)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !holding else { return }
                            holding = true
                            Task { await translator.startTheirTurn() }
                        }
                        .onEnded { _ in
                            holding = false
                            translator.endTheirTurn()
                        }
                )
        }
        .padding()
        .background(.bar)
    }
}

private struct Bubble: View {
    let entry: TalkEntry

    var body: some View {
        let mine = entry.speaker == .me
        HStack {
            if mine { Spacer(minLength: 40) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 6) {
                Text(entry.source.isEmpty ? "…" : entry.source)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !entry.translation.isEmpty {
                    Text(entry.translation).font(.title3.weight(.semibold))
                }
                switch entry.state {
                case .listening: ProgressView().controlSize(.mini)
                case .recognizing: Text("识别中…").font(.caption2).foregroundStyle(.secondary)
                case .failed(let message): Text(message).font(.caption2).foregroundStyle(.red)
                case .done: EmptyView()
                }
            }
            .multilineTextAlignment(mine ? .trailing : .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 16).fill(mine ? Color.accentColor.opacity(0.15) : Color(.secondarySystemBackground)))
            if !mine { Spacer(minLength: 40) }
        }
    }
}

private struct LevelBar: View {
    let level: Float

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(.white.opacity(0.35))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: geometry.size.width * CGFloat(max(level, 0.03)))
                }
        }
        .frame(height: 4)
        .animation(.linear(duration: 0.08), value: level)
    }
}

/// Runs one Apple Translation session per direction for as long as the tab is on screen.
private struct TranslationDriver: ViewModifier {
    let translator: TranslatorService

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(SessionDriver(translator: translator))
        } else {
            content
        }
    }
}

@available(iOS 18.0, *)
private struct SessionDriver: ViewModifier {
    let translator: TranslatorService

    func body(content: Content) -> some View {
        let mine = Locale.Language(identifier: translator.myLanguage.id)
        let theirs = Locale.Language(identifier: translator.theirLanguage.id)
        content
            .translationTask(TranslationSession.Configuration(source: mine, target: theirs)) { session in
                await serve(session, speaker: .me)
            }
            .translationTask(TranslationSession.Configuration(source: theirs, target: mine)) { session in
                await serve(session, speaker: .them)
            }
    }

    private func serve(_ session: TranslationSession, speaker: Speaker) async {
        // Downloads the language pair on first use (the system asks the user).
        try? await session.prepareTranslation()
        let requests = await translator.translationRequests(for: speaker)
        for await request in requests {
            if !request.isFinal, await translator.isStale(request) { continue }
            let text = try? await session.translate(request.text).targetText
            await translator.applyTranslation(request, text: text)
        }
    }
}

private struct TranslatorSettings: View {
    @Bindable var translator: TranslatorService
    @Environment(\.dismiss) private var dismiss

    private var voiceSummary: String {
        guard let voice = translator.myVoice else { return "未录制" }
        switch voice.status {
        case 2, 4: return "已就绪"
        case 1: return "训练中"
        case 3: return "失败"
        default: return "未完成"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("API Key", text: $translator.config.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Resource ID", text: $translator.config.resourceId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("豆包流式语音识别")
                } footer: {
                    Text("火山引擎控制台新版 API Key。Resource ID 默认是 \(DoubaoASRConfig.defaultResourceId)（豆包语音识别 2.0，按时长计费）。")
                }
                Section {
                    NavigationLink {
                        MyVoiceView(translator: translator)
                    } label: {
                        LabeledContent("我的声音", value: voiceSummary)
                    }
                    Toggle("用我的声音说译文", isOn: $translator.useMyVoice)
                        .disabled(translator.myVoice?.isReady != true)
                } header: {
                    Text("声音复刻")
                } footer: {
                    Text("录一段自己的声音，对方听到的外语就是你本人的音色。需要在火山引擎开通「声音复刻 2.0」。")
                }
                Section {
                    Toggle("朗读译文", isOn: $translator.speakTranslations)
                } footer: {
                    Text("中文、英文边说边出字；其他语言松开后才出结果。翻译使用 iOS 18 的系统离线翻译，第一次用某个语言对时系统会提示下载。")
                }
            }
            .navigationTitle("同传设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

/// Records a voice sample and trains the user's cloned voice.
private struct MyVoiceView: View {
    @Bindable var translator: TranslatorService
    @State private var prepaidId = ""
    @Environment(\.openURL) private var openURL

    private static let script = """
    今天天气不错，我想出去走走。我平时喜欢听音乐、看电影，周末经常和朋友一起吃饭聊天。\
    最近在学习一门新的语言，虽然有点难，但是每天进步一点点，感觉很有成就感。\
    希望以后去旅行的时候，可以和当地人自由地交流。
    """

    var body: some View {
        Form {
            Section {
                Text(Self.script)
                    .font(.title3)
                    .lineSpacing(6)
                    .padding(.vertical, 4)
            } header: {
                Text("用平常说话的语气读出下面这段")
            } footer: {
                Text("找个安静的地方，手机离嘴 20 厘米左右。录 15–30 秒效果最好，最多 30 秒自动结束。")
            }

            Section {
                recordControls
            }

            if let voice = translator.myVoice {
                Section("当前音色") {
                    LabeledContent("音色 ID", value: voice.speakerId)
                    LabeledContent("状态", value: statusText(voice.status))
                    if voice.isReady {
                        Button("试听：用我的声音说\(translator.theirLanguage.name)") { translator.previewMyVoice() }
                    }
                    if let demo = voice.demoAudioURL, let url = URL(string: demo) {
                        Button("播放官方试听音频") { openURL(url) }
                    }
                    Button("刷新状态") { Task { await translator.refreshVoiceStatus() } }
                    Button("忘记这个音色", role: .destructive) { translator.forgetVoice() }
                }
            }

            Section {
                TextField("S_xxxxxxxx", text: $prepaidId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("使用这个音色 ID") { translator.setPrepaidSpeakerId(prepaidId) }
                    .disabled(prepaidId.trimmingCharacters(in: .whitespaces).isEmpty)
                TextField("TTS Resource ID", text: $translator.voiceResourceId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("高级")
            } footer: {
                Text("默认按后付费方式自动创建音色。如果你在控制台预付费买了音色位，把 S_ 开头的 ID 填在这里再录音。TTS Resource ID 默认 seed-icl-2.0。")
            }
        }
        .navigationTitle("我的声音")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { translator.cancelVoiceRecording() }
    }

    @ViewBuilder
    private var recordControls: some View {
        switch translator.enrollment {
        case .recording(let seconds):
            VStack(alignment: .leading, spacing: 10) {
                Label("正在录音 \(seconds) 秒", systemImage: "record.circle").foregroundStyle(.red)
                ProgressView(value: Double(min(seconds, 30)), total: 30)
                ProgressView(value: Double(translator.enrollmentLevel)).tint(.red)
            }
            Button("完成并开始训练") { Task { await translator.finishVoiceRecording() } }
                .disabled(seconds < 8)
            Button("取消", role: .cancel) { translator.cancelVoiceRecording() }
        case .uploading:
            Label { Text("正在上传…") } icon: { ProgressView() }
        case .training:
            Label { Text("正在训练你的声音，通常十几秒…") } icon: { ProgressView() }
        case .idle, .failed:
            if case .failed(let message) = translator.enrollment {
                Text(message).font(.footnote).foregroundStyle(.red)
            }
            Button {
                Task { await translator.startVoiceRecording() }
            } label: {
                Label(translator.myVoice?.isReady == true ? "重新录制" : "开始录音", systemImage: "mic.fill")
            }
        }
    }

    private func statusText(_ status: Int) -> String {
        switch status {
        case 1: return "训练中"
        case 2: return "训练成功"
        case 3: return "训练失败"
        case 4: return "已启用"
        default: return "未训练"
        }
    }
}
