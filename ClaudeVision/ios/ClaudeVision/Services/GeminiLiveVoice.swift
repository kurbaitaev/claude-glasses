import AVFoundation
import Foundation
import UIKit

/// Live speech-to-speech with Gemini Live (gemini-4-live), which also watches the camera.
/// The Mac mini gives a one-use token plus the setup message (POST /gemini/session);
/// the phone then streams mic audio and a camera frame per second straight to Google.
/// Tasks on the computer go to Claude through the `ask_claude` tool.
final class GeminiLiveVoice: NSObject, ObservableObject, URLSessionWebSocketDelegate {
    @Published private(set) var isActive = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var lastError: String?

    var onToolCall: ((String) async -> String)?
    var onUserText: ((String) -> Void)?
    var onAssistantText: ((String) -> Void)?
    var onEnded: (() -> Void)?
    /// Latest camera frame (JPEG), read about once per second.
    var frameProvider: (() -> Data?)?
    /// Diagnostics sent to the Mac (shows in the gate log)
    var log: ((String) -> Void)?
    private var pendingSetup: [String: Any]?
    private var micChunks = 0
    private var audioChunks = 0

    private var ws: URLSessionWebSocketTask?
    private var session: URLSession?
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let sendFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var pendingPlayback = 0
    private let audioQueue = DispatchQueue(label: "gemini.audio")
    private var ready = false
    private var frameTimer: Timer?
    private var lastFrameHash = 0
    private var userBuf = ""
    private var modelBuf = ""

    // MARK: - Start / stop

    func start(config: ClaudeConfig) async {
        guard !isActive else { return }
        await MainActor.run { lastError = nil }
        do {
            let (token, setup) = try await mintToken(config: config)
            try startAudio()
            connect(token: token, setup: setup)
            await MainActor.run {
                isActive = true
                frameTimer?.invalidate()
                frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.sendFrame()
                }
            }
            print("[Gemini] started")
        } catch {
            print("[Gemini] start failed: \(error)")
            log?("gemini: start failed \(error.localizedDescription)")
            await MainActor.run { lastError = error.localizedDescription }
            stop()
        }
    }

    func stop() {
        ready = false
        DispatchQueue.main.async {
            self.frameTimer?.invalidate()
            self.frameTimer = nil
        }
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        session?.invalidateAndCancel()
        session = nil
        engine.inputNode.removeTap(onBus: 0)
        player.stop()
        engine.stop()
        let wasActive = isActive
        DispatchQueue.main.async {
            self.isActive = false
            self.isSpeaking = false
            if wasActive { self.onEnded?() }
        }
    }

    // MARK: - Token from the Mac mini

    private func mintToken(config: ClaudeConfig) async throws -> (String, [String: Any]) {
        var req = URLRequest(url: config.baseURL.appendingPathComponent("gemini/session"))
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.channelToken)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15
        let (data, resp) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
            let token = obj?["token"] as? String, let setup = obj?["setup"] as? [String: Any]
        else {
            let msg = obj?["error"] as? String ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)"
            throw NSError(
                domain: "Gemini", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Gemini token failed: \(msg)"])
        }
        return (token, setup)
    }

    // MARK: - Audio

    private func startAudio(voiceProcessing: Bool = true) throws {
        try AudioSessionManager.shared.configureForVoiceChat()
        let input = engine.inputNode
        if voiceProcessing {
            do { try input.setVoiceProcessingEnabled(true) }  // echo cancellation
            catch { log?("gemini: echo cancellation unavailable \(error.localizedDescription)") }
            Thread.sleep(forTimeInterval: 0.2)  // let iOS finish reconfiguring the I/O unit before we connect nodes
        }

        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: outFormat)

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1600, format: nil) { [weak self] buffer, _ in
            self?.sendMic(buffer)
        }
        engine.prepare()
        try engine.start()
        player.play()
        if !engine.isRunning {
            // Enabling voice processing triggers a configuration change that stops the engine
            Thread.sleep(forTimeInterval: 0.15)
            audioLock.sync { rebuildOutput() }
        }
        echoCancel = voiceProcessing && engine.isRunning
        observeConfigChanges()
        let inFormat = input.outputFormat(forBus: 0)
        log?(
            "gemini: audio engine running=\(engine.isRunning) in=\(Int(inFormat.sampleRate)) Hz \(inFormat.channelCount) ch echoCancel=\(echoCancel)"
        )

        // Watchdog: if the mic delivers nothing, rebuild audio without voice processing
        if voiceProcessing {
            tapCount = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.isActive || self.ws != nil, self.tapCount == 0 else { return }
                self.log?("gemini: mic silent with echo cancellation, restarting audio without it")
                self.engine.inputNode.removeTap(onBus: 0)
                self.player.stop()
                self.engine.stop()
                self.engine = AVAudioEngine()
                self.player = AVAudioPlayerNode()
                do { try self.startAudio(voiceProcessing: false) } catch {
                    self.log?("gemini: audio restart failed \(error.localizedDescription)")
                }
            }
        }
    }

    private var tapCount = 0
    private let audioLock = DispatchQueue(label: "gemini.audio.lock")
    private var playedChunks = 0
    private var echoCancel = false
    private var speakingUntil = Date.distantPast
    private var configObserver: NSObjectProtocol?

    /// After voice processing reconfigures the engine, the player node can be left silent.
    /// Re-attach it and restart so reply audio actually plays.
    private func rebuildOutput() {
        player.stop()
        engine.stop()
        if player.engine != nil { engine.detach(player) }
        player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: outFormat)
        engine.mainMixerNode.outputVolume = 1
        engine.prepare()
        do { try engine.start() } catch {
            log?("gemini: engine restart failed \(error.localizedDescription)")
        }
        player.play()
        audioQueue.sync { pendingPlayback = 0 }
        log?("gemini: output rebuilt, engine running=\(engine.isRunning) player=\(player.isPlaying)")
    }

    private func observeConfigChanges() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.ws != nil else { return }
            self.log?(
                "gemini: audio config changed (running=\(self.engine.isRunning)), rebuilding output")
            self.audioLock.sync { self.rebuildOutput() }
        }
    }
    private var peakRms: Float = 0
    private var serverMsgs = 0
    private var sendErrors = 0
    private var resamplePos: Double = 0

    /// Downsample whatever the mic gives (usually 48 kHz float) to 16 kHz Int16 by hand.
    private func sendMic(_ buffer: AVAudioPCMBuffer) {
        tapCount += 1
        if tapCount == 1 {
            log?(
                "gemini: mic tap firing, \(Int(buffer.format.sampleRate)) Hz, \(buffer.format.channelCount) ch, \(buffer.format.commonFormat.rawValue) fmt, ready=\(ready)"
            )
        }
        guard ready else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        var mono = [Float](repeating: 0, count: n)
        if let f = buffer.floatChannelData {
            for i in 0..<n { mono[i] = f[0][i] }
        } else if let s16 = buffer.int16ChannelData {
            for i in 0..<n { mono[i] = Float(s16[0][i]) / 32768 }
        } else {
            if tapCount < 3 { log?("gemini: unknown mic format") }
            return
        }
        let step = buffer.format.sampleRate / 16_000
        var out = [Int16]()
        out.reserveCapacity(Int(Double(n) / step) + 2)
        var pos = resamplePos
        while pos < Double(n - 1) {
            let i = Int(pos)
            let frac = Float(pos - Double(i))
            let v = mono[i] * (1 - frac) + mono[i + 1] * frac
            out.append(Int16(max(-1, min(1, v)) * 32767))
            pos += step
        }
        resamplePos = pos - Double(n)
        if resamplePos < 0 { resamplePos = 0 }
        guard !out.isEmpty else { return }
        if !echoCancel {
            let talking = audioQueue.sync { pendingPlayback > 0 } || Date() < speakingUntil
            if talking { for i in out.indices { out[i] = 0 } }
        }
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        send([
            "realtimeInput": [
                "audio": ["data": data.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]
            ]
        ])
        micChunks += 1
        var sum: Float = 0
        for v in mono { sum += v * v }
        let rms = sqrt(sum / Float(max(n, 1)))
        peakRms = max(peakRms, rms)
        if micChunks == 1 || micChunks % 50 == 0 {
            log?(
                "gemini: mic chunks \(micChunks), loudest \(String(format: "%.4f", peakRms)), server msgs \(serverMsgs), send errors \(sendErrors)"
            )
            peakRms = 0
        }
    }

    private func sendFrame() {
        guard ready, let jpeg = frameProvider?() else { return }
        let hash = jpeg.count ^ (jpeg.last.map(Int.init) ?? 0) << 20
        if hash == lastFrameHash { return }  // same frame as last second
        lastFrameHash = hash
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, let img = UIImage(data: jpeg) else { return }
            let maxSide: CGFloat = 768
            let scale = min(1, maxSide / max(img.size.width, img.size.height))
            let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
            let small = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.6) { _ in
                img.draw(in: CGRect(origin: .zero, size: size))
            }
            self.send([
                "realtimeInput": ["video": ["data": small.base64EncodedString(), "mimeType": "image/jpeg"]]
            ])
        }
    }

    private func play(base64: String) {
        guard let data = Data(base64Encoded: base64), data.count >= 2 else { return }
        let frames = data.count / 2
        guard let buf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(frames))
        else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let dst = buf.floatChannelData![0]
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { dst[i] = Float(Int16(littleEndian: src[i])) / 32768.0 }
        }
        audioQueue.sync { pendingPlayback += 1 }
        DispatchQueue.main.async { self.isSpeaking = true }
        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            let left = self.audioQueue.sync { () -> Int in
                self.pendingPlayback -= 1
                self.playedChunks += 1
                return self.pendingPlayback
            }
            if left <= 0 {
                self.speakingUntil = Date().addingTimeInterval(0.5)
                DispatchQueue.main.async { self.isSpeaking = false }
            }
        }
        if !player.isPlaying { player.play() }
    }

    private func interruptPlayback() {
        player.stop()
        audioQueue.sync { pendingPlayback = 0 }
        player.play()
        DispatchQueue.main.async { self.isSpeaking = false }
    }

    // MARK: - WebSocket

    private func connect(token: String, setup: [String: Any]) {
        let url = URL(
            string:
                "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContentConstrained?access_token=\(token)"
        )!
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        session = s
        let task = s.webSocketTask(with: url)
        task.maximumMessageSize = 16 * 1024 * 1024
        ws = task
        pendingSetup = setup
        micChunks = 0
        audioChunks = 0
        playedChunks = 0
        task.resume()
        receive()
        log?("gemini: connecting")
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        log?("gemini: socket open, sending setup")
        if let setup = pendingSetup {
            pendingSetup = nil
            send(setup)
        }
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        let r = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        log?("gemini: closed code=\(closeCode.rawValue) \(r)")
        if isActive {
            DispatchQueue.main.async {
                self.lastError = "Gemini closed: \(r.isEmpty ? String(closeCode.rawValue) : r)"
            }
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let ws, let d = try? JSONSerialization.data(withJSONObject: obj),
            let s = String(data: d, encoding: .utf8)
        else { return }
        ws.send(.string(s)) { [weak self] err in
            guard let self, let err else { return }
            self.sendErrors += 1
            if self.sendErrors <= 3 { self.log?("gemini: send error \(err.localizedDescription)") }
        }
    }

    private func receive() {
        ws?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let text): self.handle(Data(text.utf8))
                case .data(let d): self.handle(d)
                @unknown default: break
                }
                self.receive()
            case .failure(let error):
                print("[Gemini] socket closed: \(error.localizedDescription)")
                self.log?("gemini: receive failed \(error.localizedDescription)")
                if self.isActive {
                    DispatchQueue.main.async { self.lastError = "Gemini disconnected" }
                    self.stop()
                }
            }
        }
    }

    private func handle(_ data: Data) {
        guard let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            log?("gemini: unparsed server message \(data.count) bytes")
            return
        }
        serverMsgs += 1
        if serverMsgs <= 2 { log?("gemini: server says \(m.keys.sorted().joined(separator: ","))") }

        if m["setupComplete"] != nil {
            ready = true
            print("[Gemini] setup complete")
            log?(
                "gemini: setup complete, mic route=\(AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "none") out=\(AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "none")"
            )
            DispatchQueue.main.async { self.sendFrame() }
        }

        if let sc = m["serverContent"] as? [String: Any] {
            if sc["interrupted"] as? Bool == true { interruptPlayback() }
            if let turn = sc["modelTurn"] as? [String: Any], let parts = turn["parts"] as? [[String: Any]] {
                for p in parts {
                    if let inline = p["inlineData"] as? [String: Any], let b64 = inline["data"] as? String {
                        audioChunks += 1
                        if audioChunks == 1 || audioChunks % 40 == 0 {
                            let out =
                                AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "none"
                            log?(
                                "gemini: reply audio chunk \(audioChunks), engine running=\(engine.isRunning) player=\(player.isPlaying) out=\(out) vol=\(AVAudioSession.sharedInstance().outputVolume)"
                            )
                        }
                        audioLock.sync {
                            if !engine.isRunning || !player.isPlaying {
                                log?("gemini: output was dead, rebuilding")
                                rebuildOutput()
                            }
                            play(base64: b64)
                        }
                    }
                }
            }
            if let t = (sc["inputTranscription"] as? [String: Any])?["text"] as? String {
                userBuf += t
                log?("gemini: heard «\(t)»")
            }
            if let t = (sc["outputTranscription"] as? [String: Any])?["text"] as? String {
                if !userBuf.trimmingCharacters(in: .whitespaces).isEmpty {
                    let u = userBuf
                    userBuf = ""
                    DispatchQueue.main.async { self.onUserText?(u.trimmingCharacters(in: .whitespaces)) }
                }
                modelBuf += t
            }
            if sc["turnComplete"] as? Bool == true {
                let received = audioChunks
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self else { return }
                    let played = self.audioQueue.sync { self.playedChunks }
                    self.log?("gemini: turn done, reply chunks received \(received), played so far \(played)")
                }
            }
            if sc["turnComplete"] as? Bool == true || sc["interrupted"] as? Bool == true {
                let said = modelBuf.trimmingCharacters(in: .whitespaces)
                modelBuf = ""
                if !said.isEmpty { DispatchQueue.main.async { self.onAssistantText?(said) } }
            }
        }

        if let tc = m["toolCall"] as? [String: Any], let calls = tc["functionCalls"] as? [[String: Any]] {
            for call in calls {
                let id = call["id"] as? String ?? ""
                let name = call["name"] as? String ?? "ask_claude"
                let request = (call["args"] as? [String: Any])?["request"] as? String ?? ""
                print("[Gemini] ask_claude: \(request)")
                Task { [weak self] in
                    guard let self else { return }
                    let answer = await self.onToolCall?(request) ?? "Claude is not available right now."
                    self.send([
                        "toolResponse": [
                            "functionResponses": [["id": id, "name": name, "response": ["result": answer]]]
                        ]
                    ])
                }
            }
        }

        if m["goAway"] != nil { print("[Gemini] server will close soon") }
        if let err = m["error"] as? [String: Any] {
            let msg = err["message"] as? String ?? "unknown"
            print("[Gemini] error: \(msg)")
            log?("gemini: error \(msg)")
            DispatchQueue.main.async { self.lastError = msg }
        }
    }
}
