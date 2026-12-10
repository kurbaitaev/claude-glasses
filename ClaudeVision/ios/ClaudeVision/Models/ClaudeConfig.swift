import Foundation

struct ClaudeConfig: Codable {
    var gatewayHost: String = "your-mac.local"  // your Mac's name on the same Wi-Fi, or its Tailscale name (name.tailnet.ts.net)
    var gatewayPort: Int = 18790  // 8443 when the Mac is behind Tailscale Funnel
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM"  // Rachel (default)
    var channelToken: String = ""
    var speechLanguage: String = "ru-RU"  // "ru-RU" or "en-US"
    var realtimeVoice: Bool? = nil  // legacy toggle from the first live-voice build
    var voiceEngine: String? = nil  // "gemini" (default), "openai", "off" = Apple speech + Claude
    var liveEngine: String { voiceEngine ?? ((realtimeVoice == false) ? "off" : "gemini") }
    var useRealtime: Bool { liveEngine != "off" }

    /// Ports 443/8443 mean the server sits behind Tailscale Funnel (public HTTPS),
    /// which works over mobile data while the phone is on the glasses' Wi-Fi.
    var usesTLS: Bool { gatewayPort == 443 || gatewayPort == 8443 }

    var baseURL: URL {
        URL(string: "\(usesTLS ? "https" : "http")://\(gatewayHost):\(gatewayPort)")!
    }

    var wsURL: URL {
        var comps = URLComponents()
        comps.scheme = usesTLS ? "wss" : "ws"
        comps.host = gatewayHost
        comps.port = gatewayPort
        comps.path = "/ws"
        if !channelToken.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: channelToken)]
        }
        return comps.url!
    }

    var chatURL: URL { baseURL.appendingPathComponent("chat") }
    var healthURL: URL { baseURL.appendingPathComponent("health") }
    var toolsURL: URL { baseURL.appendingPathComponent("tools") }

    // MARK: - Persistence

    private static let storageKey = "ClaudeConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
            let config = try? JSONDecoder().decode(ClaudeConfig.self, from: data)
        else {
            return ClaudeConfig()
        }
        return config
    }
}
