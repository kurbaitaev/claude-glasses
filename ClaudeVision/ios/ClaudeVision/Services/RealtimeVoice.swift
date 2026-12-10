import AVFoundation
import Foundation

/// Live speech-to-speech with OpenAI Realtime (gpt-realtime-2.1).
/// The Mac mini mints a short-lived key (POST /realtime/session); the phone then talks to OpenAI directly.
/// Anything visual or any task is handed to Claude through the `ask_claude` tool.
final class RealtimeVoice: NSObject, ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var lastError: String?

    /// Called with the user's request; return Claude's answer text.
    var onToolCall: ((String) async -> String)?
    var onUserText: ((String) -> Void)?
    var onAssistantText: ((String) -> Void)?
    var onEnded: (() -> Void)?

    private var ws: URLSessionWebSocketTask?
    private var session: URLSession?
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let sendFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var pendingPlayback = 0
    private let audioQueue = DispatchQueue(label: "realtime.audio")

    // MARK: - Start / stop

    func start(config: ClaudeConfig) async {
        guard !isActive else { return }
        await MainActor.run { lastError = nil }
        do {
            let (key, model) = try await mintKey(config: config)
            try startAudio()
            connect(key: key, model: model)
            await MainActor.run { isActive = true }
            print("[Realtime] started \(model)")
        } catch {
            print("[Realtime] start failed: \(error)")
            await MainActor.run { lastError = error.localizedDescription }
            stop()
        }
    }

    func stop() {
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

    // MARK: - Key from the Mac mini

    private struct KeyResponse: Decodable {
        let value: String?
        let model: String?
        let error: String?
    }

    private func mintKey(config: ClaudeConfig) async throws -> (String, String) {
        var req = URLRequest(url: config.baseURL.appendingPathComponent("realtime/session"))
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.channelToken)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15
        let (data, resp) = try await URLSession.shared.data(for: req)
        let decoded = try? JSONDecoder().decode(KeyResponse.self, from: data)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let key = decoded?.value else {
            throw NSError(
                domain: "Realtime", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Realtime key failed: \(decoded?.error ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")"
                ])
        }
        return (key, decoded?.model ?? "gpt-realtime-2.1")
    }

    // MARK: - Audio

    private func startAudio() throws {
        try AudioSessionManager.shared.configureForVoiceChat()
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)  // echo cancellation so it doesn't hear itself

        if player.engine == nil { engine.attach(player) }
        engine.connect(player, to: engine.mainMixerNode, format: outFormat)

        let inFormat = input.outputFormat(forBus: 0)
        converter = AVAudioConverter(from: inFormat, to: sendFormat)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2400, format: inFormat) { [weak self] buffer, _ in
            self?.sendMic(buffer)
        }
        engine.prepare()
        try engine.start()
        player.play()
    }

    private func sendMic(_ buffer: AVAudioPCMBuffer) {
        guard let converter, ws != nil else { return }
        let ratio = sendFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: sendFormat, frameCapacity: capacity) else { return }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let data = Data(bytes: ch[0], count: Int(out.frameLength) * 2)
        send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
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
                return self.pendingPlayback
            }
            if left <= 0 { DispatchQueue.main.async { self.isSpeaking = false } }
        }
        if !player.isPlaying { player.play() }
    }

    /// The user started talking: cut our own voice immediately.
    private func interruptPlayback() {
        player.stop()
        audioQueue.sync { pendingPlayback = 0 }
        player.play()
        DispatchQueue.main.async { self.isSpeaking = false }
    }

    // MARK: - WebSocket

    private func connect(key: String, model: String) {
        var req = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?model=\(model)")!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let s = URLSession(configuration: .default)
        session = s
        let task = s.webSocketTask(with: req)
        task.maximumMessageSize = 16 * 1024 * 1024
        ws = task
        task.resume()
        receive()
    }

    private func send(_ obj: [String: Any]) {
        guard let ws, let d = try? JSONSerialization.data(withJSONObject: obj),
            let s = String(data: d, encoding: .utf8)
        else { return }
        ws.send(.string(s)) { err in
            if let err { print("[Realtime] send error: \(err.localizedDescription)") }
        }
    }

    private func receive() {
        ws?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                if case .string(let text) = msg {
                    self.handle(text)
                } else if case .data(let d) = msg, let text = String(data: d, encoding: .utf8) {
                    self.handle(text)
                }
                self.receive()
            case .failure(let error):
                print("[Realtime] socket closed: \(error.localizedDescription)")
                if self.isActive {
                    DispatchQueue.main.async { self.lastError = "Realtime disconnected" }
                    self.stop()
                }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
            let m = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = m["type"] as? String
        else { return }
        switch type {
        case "response.output_audio.delta", "response.audio.delta":
            if let delta = m["delta"] as? String { play(base64: delta) }
        case "input_audio_buffer.speech_started":
            interruptPlayback()
        case "conversation.item.input_audio_transcription.completed":
            if let t = m["transcript"] as? String, !t.isEmpty {
                DispatchQueue.main.async { self.onUserText?(t) }
            }
        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            if let t = m["transcript"] as? String, !t.isEmpty {
                DispatchQueue.main.async { self.onAssistantText?(t) }
            }
        case "response.function_call_arguments.done":
            let callId = m["call_id"] as? String ?? ""
            let args = (m["arguments"] as? String).flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let request = args?["request"] as? String ?? ""
            print("[Realtime] ask_claude: \(request)")
            Task { [weak self] in
                guard let self else { return }
                let answer = await self.onToolCall?(request) ?? "Claude is not available right now."
                self.send([
                    "type": "conversation.item.create",
                    "item": ["type": "function_call_output", "call_id": callId, "output": answer],
                ])
                self.send(["type": "response.create"])
            }
        case "error":
            let msg = (m["error"] as? [String: Any])?["message"] as? String ?? "unknown"
            print("[Realtime] error: \(msg)")
            DispatchQueue.main.async { self.lastError = msg }
        default:
            break
        }
    }
}
