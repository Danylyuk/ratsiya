import Foundation
import Speech
import AVFoundation
import Translation
import UIKit
import AudioToolbox

// MARK: - Мови спайка

struct Lang: Identifiable, Hashable {
    let code: String   // "uk-UA"
    let flag: String
    let name: String
    var id: String { code }
    var locale: Locale { Locale(identifier: code) }
    var prefix: String { String(code.prefix(2)) }
    /// Для перекладу беремо лише код мови ("uk", "sk", "en", "de")
    var language: Locale.Language { Locale.Language(identifier: prefix) }
}

let LANGS: [Lang] = [
    Lang(code: "uk-UA", flag: "🇺🇦", name: "Українська"),
    Lang(code: "sk-SK", flag: "🇸🇰", name: "Slovenčina"),
    Lang(code: "en-US", flag: "🇬🇧", name: "English"),
    Lang(code: "de-DE", flag: "🇩🇪", name: "Deutsch"),
]

func langByCode(_ code: String) -> Lang { LANGS.first { $0.code == code } ?? LANGS[0] }

/// Монотонний час у секундах (для замірів на одному пристрої)
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func ms(_ a: Double, _ b: Double) -> Int { Int(((b - a) * 1000).rounded()) }

// MARK: - Розпізнавання мовлення (SFSpeechRecognizer)

final class Recognizer: NSObject, ObservableObject {
    @Published var partial = ""
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var onFinal: ((String, Bool) -> Void)?
    private var pendingFinal: String?
    private var finished = false
    private(set) var usedOnDevice = false

    static func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech && mic
    }

    func start(lang: Lang, preferOnDevice: Bool) throws {
        finished = false
        pendingFinal = nil
        onFinal = nil
        DispatchQueue.main.async { self.partial = "" }
        let r = SFSpeechRecognizer(locale: lang.locale)
        recognizer = r
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        usedOnDevice = preferOnDevice && (r?.supportsOnDeviceRecognition ?? false)
        req.requiresOnDeviceRecognition = usedOnDevice
        request = req

        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            self?.request?.append(buf)
        }
        engine.prepare()
        try engine.start()

        task = r?.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                DispatchQueue.main.async { self.partial = text }
                if result.isFinal { self.finish(text) }
            }
            if error != nil { self.finish(self.partial) }
        }
    }

    /// Відпустили кнопку: дочекатись фінального тексту
    func stop(onFinal: @escaping (String, Bool) -> Void) {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        if finished {
            let text = pendingFinal ?? partial
            DispatchQueue.main.async { onFinal(text, self.usedOnDevice) }
            return
        }
        self.onFinal = onFinal
        // запобіжник: якщо фінал не прийшов — беремо останній частковий результат
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            self.finish(self.partial)
        }
    }

    private func finish(_ text: String) {
        DispatchQueue.main.async {
            guard !self.finished else { return }
            self.finished = true
            self.task?.cancel()
            self.task = nil
            self.request = nil
            if let cb = self.onFinal {
                self.onFinal = nil
                cb(text, self.usedOnDevice)
            } else {
                self.pendingFinal = text
            }
        }
    }
}

// MARK: - Озвучка (AVSpeechSynthesizer)

final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var onStart: (() -> Void)?

    override init() {
        super.init()
        synth.delegate = self
    }

    static func voices(_ lang: Lang) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(lang.prefix) }
    }

    static func bestVoice(_ lang: Lang) -> AVSpeechSynthesisVoice? {
        let all = voices(lang)
        let exact = all.filter { $0.language == lang.code }
        let pool = exact.isEmpty ? all : exact
        return pool.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: lang.code)
    }

    func speak(_ text: String, lang: Lang, onStart: @escaping () -> Void) {
        self.onStart = onStart
        let u = AVSpeechUtterance(string: text)
        u.voice = Speaker.bestVoice(lang)
        synth.stopSpeaking(at: .immediate)
        synth.speak(u)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let cb = onStart
        onStart = nil
        DispatchQueue.main.async { cb?() }
    }
}

func qualityName(_ q: AVSpeechSynthesisVoiceQuality) -> String {
    switch q {
    case .premium: return "premium"
    case .enhanced: return "enhanced"
    default: return "default"
    }
}

// MARK: - Переклад (Translation framework)

@MainActor
final class TranslatorBox: ObservableObject {
    @Published var config: TranslationSession.Configuration?
    private var pending: [(String, (Result<String, Error>, Int) -> Void)] = []
    var prepareOnly = false

    func translate(_ text: String, from: Lang, to: Lang, done: @escaping (Result<String, Error>, Int) -> Void) {
        if from.prefix == to.prefix { done(.success(text), 0); return }
        pending.append((text, done))
        trigger(from: from, to: to)
    }

    /// Запросити завантаження мовного пакета (системне вікно)
    func prepare(from: Lang, to: Lang) {
        prepareOnly = true
        trigger(from: from, to: to)
    }

    private func trigger(from: Lang, to: Lang) {
        let fresh = TranslationSession.Configuration(source: from.language, target: to.language)
        if config?.source == fresh.source && config?.target == fresh.target {
            config?.invalidate()
        } else {
            config = fresh
        }
    }

    func run(_ session: TranslationSession) async {
        if prepareOnly {
            prepareOnly = false
            try? await session.prepareTranslation()
        }
        let jobs = pending
        pending.removeAll()
        for (text, done) in jobs {
            let t0 = now()
            do {
                let r = try await session.translate(text)
                done(.success(r.targetText), ms(t0, now()))
            } catch {
                done(.failure(error), ms(t0, now()))
            }
        }
    }
}

// MARK: - Звуки рації

enum RadioSound {
    static func press() {
        AudioServicesPlaySystemSound(1113)
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
    }
    static func release() {
        AudioServicesPlaySystemSound(1114)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
