import SwiftUI
import Speech
import AVFoundation
import Translation

// MARK: - Застосунок

@main
struct RatsiyaSpikeApp: App {
    init() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? s.setActive(true)
    }
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    @State private var granted: Bool?
    var body: some View {
        TabView {
            ProbeView().tabItem { Label("Мови", systemImage: "globe") }
            PipelineView().tabItem { Label("1 телефон", systemImage: "iphone") }
            LinkView().tabItem { Label("2 телефони", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .task { granted = await Recognizer.requestPermissions() }
        .preferredColorScheme(.dark)
        .tint(.orange)
    }
}

// MARK: - Кнопка рації

struct TalkButton: View {
    var label: String
    var disabled: Bool = false
    var onDown: () -> Void
    var onUp: () -> Void
    @State private var down = false

    var body: some View {
        Circle()
            .fill(disabled ? Color.gray.opacity(0.4) : (down ? Color.orange : Color.yellow))
            .frame(width: 210, height: 210)
            .overlay(
                Text(down ? "Говоріть…" : label)
                    .font(.title2.bold())
                    .foregroundColor(.black)
                    .multilineTextAlignment(.center)
            )
            .scaleEffect(down ? 1.06 : 1)
            .shadow(color: .orange.opacity(down ? 0.9 : 0.3), radius: down ? 40 : 14)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !disabled, !down else { return }
                        down = true
                        RadioSound.press()
                        onDown()
                    }
                    .onEnded { _ in
                        guard down else { return }
                        down = false
                        RadioSound.release()
                        onUp()
                    }
            )
            .animation(.spring(response: 0.25), value: down)
    }
}

struct LangPicker: View {
    var title: String
    @Binding var code: String
    var body: some View {
        Picker(title, selection: $code) {
            ForEach(LANGS) { l in Text("\(l.flag) \(l.name)").tag(l.code) }
        }
        .pickerStyle(.menu)
    }
}

// MARK: - 1. Перевірка мов

@MainActor
final class ProbeModel: ObservableObject {
    @Published var lines: [String] = []
    @Published var running = false

    func run() async {
        running = true
        var out: [String] = []
        out.append("Пристрій: \(UIDevice.current.model), iOS \(UIDevice.current.systemVersion)")

        out.append("")
        out.append("— РОЗПІЗНАВАННЯ (SFSpeechRecognizer):")
        for l in LANGS {
            let r = SFSpeechRecognizer(locale: l.locale)
            out.append("\(l.flag) \(l.code): доступно=\(r?.isAvailable ?? false), офлайн=\(r?.supportsOnDeviceRecognition ?? false)")
        }

        if #available(iOS 26.0, *) {
            out.append("")
            out.append("— РОЗПІЗНАВАННЯ iOS 26 (SpeechTranscriber):")
            let supported = await SpeechTranscriber.supportedLocales
            let installed = await SpeechTranscriber.installedLocales
            for l in LANGS {
                let code = l.locale.language.languageCode
                let s = supported.contains { $0.language.languageCode == code }
                let i = installed.contains { $0.language.languageCode == code }
                out.append("\(l.flag) \(l.code): підтримка=\(s), встановлено=\(i)")
            }
        }

        out.append("")
        out.append("— ПЕРЕКЛАД (Translation, офлайн):")
        let avail = LanguageAvailability()
        for a in LANGS {
            for b in LANGS where a != b {
                let st = await avail.status(from: a.language, to: b.language)
                let txt: String
                switch st {
                case .installed: txt = "✅ встановлено"
                case .supported: txt = "⬇️ підтримується (треба завантажити)"
                case .unsupported: txt = "❌ НЕ підтримується"
                @unknown default: txt = "?"
                }
                out.append("\(a.flag)→\(b.flag) \(a.prefix)→\(b.prefix): \(txt)")
            }
        }

        out.append("")
        out.append("— ГОЛОСИ (озвучка офлайн):")
        for l in LANGS {
            let vs = Speaker.voices(l)
            let list = vs.isEmpty ? "❌ немає" : vs.map { "\($0.name) [\($0.language), \(qualityName($0.quality))]" }.joined(separator: "; ")
            out.append("\(l.flag) \(list)")
        }

        lines = out
        running = false
    }
}

struct ProbeView: View {
    @StateObject private var model = ProbeModel()
    @StateObject private var tr = TranslatorBox()
    @State private var prepFrom = "uk-UA"
    @State private var prepTo = "sk-SK"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(model.running ? "Перевіряю…" : "▶︎ Перевірити всі мови") {
                        Task { await model.run() }
                    }
                    .disabled(model.running)
                    Button("📋 Скопіювати результат") {
                        UIPasteboard.general.string = model.lines.joined(separator: "\n")
                    }
                    .disabled(model.lines.isEmpty)
                }
                Section("Завантажити мовний пакет перекладу") {
                    LangPicker(title: "З", code: $prepFrom)
                    LangPicker(title: "На", code: $prepTo)
                    Button("⬇️ Підготувати пару") {
                        tr.prepare(from: langByCode(prepFrom), to: langByCode(prepTo))
                    }
                }
                if !model.lines.isEmpty {
                    Section("Результат") {
                        ForEach(Array(model.lines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.footnote, design: .monospaced))
                        }
                    }
                }
            }
            .navigationTitle("Мови")
            .translationTask(tr.config) { session in await tr.run(session) }
        }
    }
}

// MARK: - 2. Один телефон: голос → текст → переклад → голос

struct Run: Identifiable {
    let id = UUID()
    let src: Lang
    let dst: Lang
    let heard: String
    let translated: String
    let asr: Int
    let tr: Int
    let tts: Int
    let total: Int
    let offline: Bool

    var logLine: String {
        "\(src.prefix)→\(dst.prefix) | ASR \(asr) мс | переклад \(tr) мс | старт озвучки \(tts) мс | РАЗОМ \(total) мс | ASR офлайн=\(offline)\n  почув: «\(heard)»\n  переклав: «\(translated)»"
    }
}

struct PipelineView: View {
    @StateObject private var rec = Recognizer()
    @StateObject private var tr = TranslatorBox()
    @State private var speaker = Speaker()
    @State private var srcCode = "uk-UA"
    @State private var dstCode = "sk-SK"
    @State private var offline = true
    @State private var busy = false
    @State private var status = "Тримай кнопку і говори"
    @State private var runs: [Run] = []
    @State private var tRelease = 0.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    HStack {
                        LangPicker(title: "Я говорю", code: $srcCode)
                        Image(systemName: "arrow.right")
                        LangPicker(title: "Переклад", code: $dstCode)
                    }
                    Toggle("Розпізнавання лише офлайн", isOn: $offline).padding(.horizontal)

                    TalkButton(label: "Говорити", disabled: busy, onDown: press, onUp: release)
                        .padding(.vertical, 8)

                    Text(rec.partial.isEmpty ? status : rec.partial)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    if !runs.isEmpty {
                        Button("📋 Скопіювати заміри") {
                            UIPasteboard.general.string = runs.map(\.logLine).joined(separator: "\n\n")
                        }
                    }

                    ForEach(runs.reversed()) { r in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(r.src.flag) «\(r.heard)»").font(.subheadline)
                            Text("\(r.dst.flag) «\(r.translated)»").font(.subheadline.bold())
                            Text("ASR \(r.asr) · переклад \(r.tr) · озвучка \(r.tts) · РАЗОМ \(r.total) мс\(r.offline ? " · офлайн" : " · ⚠️ ASR онлайн")")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(r.total < 1500 ? .green : .orange)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.white.opacity(0.06))
                        .cornerRadius(12)
                    }
                }
                .padding()
            }
            .navigationTitle("1 телефон")
            .translationTask(tr.config) { session in await tr.run(session) }
        }
    }

    private func press() {
        do {
            try rec.start(lang: langByCode(srcCode), preferOnDevice: offline)
            status = "Слухаю…"
        } catch {
            status = "Помилка мікрофона: \(error.localizedDescription)"
        }
    }

    private func release() {
        tRelease = now()
        busy = true
        status = "Розпізнаю…"
        let src = langByCode(srcCode), dst = langByCode(dstCode)
        rec.stop { text, usedOffline in
            let tAsr = now()
            guard !text.isEmpty else { busy = false; status = "Нічого не почув 🙉"; return }
            status = "Перекладаю…"
            tr.translate(text, from: src, to: dst) { result, trMs in
                let tTr = now()
                switch result {
                case .failure(let e):
                    busy = false
                    status = "Помилка перекладу: \(e.localizedDescription)"
                case .success(let out):
                    speaker.speak(out, lang: dst) {
                        let tSpk = now()
                        runs.append(Run(src: src, dst: dst, heard: text, translated: out,
                                        asr: ms(tRelease, tAsr), tr: trMs, tts: ms(tTr, tSpk),
                                        total: ms(tRelease, tSpk), offline: usedOffline))
                        busy = false
                        status = "Тримай кнопку і говори"
                    }
                }
            }
        }
    }
}
