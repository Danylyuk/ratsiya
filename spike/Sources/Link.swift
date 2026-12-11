import SwiftUI
import MultipeerConnectivity
import Translation

// MARK: - Повідомлення між рацій (по мережі летить ТЕКСТ, не аудіо)

struct Envelope: Codable {
    var type: String        // "msg" | "ack" | "ping" | "pong"
    var id: String = ""
    var text: String = ""
    var lang: String = ""   // мова мовця
    var t: Double = 0       // час відправника (для ping/pong)
    var trMs: Int = 0       // скільки отримувач перекладав
    var ttsMs: Int = 0      // скільки отримувач стартував озвучку
}

// MARK: - Зв'язок поруч (Multipeer: Bluetooth / Wi-Fi напряму)

final class Link: NSObject, ObservableObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {
    @Published var peers: [String] = []
    @Published var rttMs: Int?

    var onEnvelope: ((Envelope) -> Void)?

    private let me: MCPeerID
    private let session: MCSession
    private let advertiser: MCNearbyServiceAdvertiser
    private let browser: MCNearbyServiceBrowser
    private var pingTimer: Timer?
    private static let service = "ratsiya"

    override init() {
        me = MCPeerID(displayName: "\(UIDevice.current.name)-\(Int.random(in: 100...999))")
        session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: Link.service)
        browser = MCNearbyServiceBrowser(peer: me, serviceType: Link.service)
        super.init()
        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self
    }

    func start() {
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.send(Envelope(type: "ping", t: now()))
        }
    }

    func stop() {
        pingTimer?.invalidate()
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        session.disconnect()
    }

    func send(_ env: Envelope) {
        guard !session.connectedPeers.isEmpty, let data = try? JSONEncoder().encode(env) else { return }
        try? session.send(data, toPeers: session.connectedPeers, with: .reliable)
    }

    // MCSessionDelegate
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async { self.peers = session.connectedPeers.map(\.displayName) }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let env = try? JSONDecoder().decode(Envelope.self, from: data) else { return }
        if env.type == "ping" {
            send(Envelope(type: "pong", t: env.t))
            return
        }
        if env.type == "pong" {
            let rtt = ms(env.t, now())
            DispatchQueue.main.async { self.rttMs = rtt }
            return
        }
        DispatchQueue.main.async { self.onEnvelope?(env) }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}

    // Advertiser: у спайку приймаємо всіх (у продукті буде «Прийняти рацію»)
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        invitationHandler(true, session)
    }

    // Browser: запрошує лише «менший» за ім'ям, щоб не було подвійних запрошень
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard !session.connectedPeers.contains(peerID), me.displayName < peerID.displayName else { return }
        browser.invitePeer(peerID, to: session, withContext: nil, timeout: 10)
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
}

// MARK: - 3. Два телефони: справжня рація

struct LinkView: View {
    @StateObject private var link = Link()
    @StateObject private var rec = Recognizer()
    @StateObject private var tr = TranslatorBox()
    @State private var speaker = Speaker()
    @State private var myCode = "uk-UA"
    @State private var offline = true
    @State private var busy = false
    @State private var log: [String] = []
    @State private var sentAt: [String: (release: Double, asr: Int)] = [:]
    @State private var tRelease = 0.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    LangPicker(title: "Мова цього телефона", code: $myCode)
                    Toggle("Розпізнавання лише офлайн", isOn: $offline).padding(.horizontal)

                    HStack(spacing: 8) {
                        Circle().fill(link.peers.isEmpty ? Color.red : Color.green).frame(width: 10, height: 10)
                        Text(link.peers.isEmpty ? "Шукаю рацію поруч…" : "На зв'язку: \(link.peers.joined(separator: ", "))")
                            .font(.footnote)
                    }
                    if let rtt = link.rttMs {
                        Text("Пінг туди-назад: \(rtt) мс").font(.caption.monospacedDigit()).foregroundColor(.secondary)
                    }

                    TalkButton(label: "Говорити", disabled: busy || link.peers.isEmpty, onDown: press, onUp: release)
                        .padding(.vertical, 6)

                    Text(rec.partial).font(.body).multilineTextAlignment(.center).padding(.horizontal)

                    if !log.isEmpty {
                        Button("📋 Скопіювати журнал") { UIPasteboard.general.string = log.joined(separator: "\n") }
                    }
                    ForEach(Array(log.reversed().enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.footnote, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.white.opacity(0.06))
                            .cornerRadius(10)
                    }
                }
                .padding()
            }
            .navigationTitle("2 телефони")
            .translationTask(tr.config) { session in await tr.run(session) }
            .onAppear {
                link.onEnvelope = handle
                link.start()
            }
        }
    }

    private func press() {
        try? rec.start(lang: langByCode(myCode), preferOnDevice: offline)
    }

    private func release() {
        tRelease = now()
        busy = true
        let me = langByCode(myCode)
        let release = tRelease
        rec.stop { text, _ in
            busy = false
            guard !text.isEmpty else { log.append("🙉 нічого не почув"); return }
            let id = UUID().uuidString
            sentAt[id] = (release, ms(release, now()))
            link.send(Envelope(type: "msg", id: id, text: text, lang: me.code))
            log.append("📤 \(me.flag) «\(text)»")
        }
    }

    private func handle(_ env: Envelope) {
        switch env.type {
        case "msg":
            // Отримувач: перекладає СВОЄЮ мовою і озвучує на своєму телефоні
            let from = langByCode(env.lang), to = langByCode(myCode)
            tr.translate(env.text, from: from, to: to) { result, trMs in
                let tTr = now()
                switch result {
                case .failure(let e):
                    log.append("⚠️ переклад: \(e.localizedDescription)")
                case .success(let out):
                    speaker.speak(out, lang: to) {
                        let tts = ms(tTr, now())
                        link.send(Envelope(type: "ack", id: env.id, trMs: trMs, ttsMs: tts))
                        log.append("📥 \(from.flag)→\(to.flag) «\(out)» (переклад \(trMs) мс, озвучка \(tts) мс)")
                    }
                }
            }
        case "ack":
            // Відправник: від «відпустив» до звуку в співрозмовника ≈ (зараз − відпустив) − пінг/2
            guard let s = sentAt.removeValue(forKey: env.id) else { return }
            let oneWay = (link.rttMs ?? 0) / 2
            let total = ms(s.release, now()) - oneWay
            log.append("⏱️ РАЗОМ ≈ \(total) мс (ASR \(s.asr) · переклад \(env.trMs) · озвучка \(env.ttsMs) · мережа ~\(oneWay))")
        default:
            break
        }
    }
}
