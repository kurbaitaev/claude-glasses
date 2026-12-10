import Combine
import Foundation
import MWDATCamera
import MWDATCore
import UIKit

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK (1.1+): DeviceSession -> Camera -> Stream
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var deviceSelector: AutoDeviceSelector?
    private var sessionStateToken: AnyListenerToken?
    private var sessionErrorToken: AnyListenerToken?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var sessionStarted = false

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector

        // Monitor device availability
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                self.glassesName = device != nil ? "Ray-Ban Meta" : "No Device"
                print("[RayBan] Active device: \(device != nil)")
            }
        }

        // 1. Wait until the SDK reports an active device (it can take a few seconds after launch
        //    or after the glasses wake), then create the session. Creating it earlier fails with
        //    DeviceSessionError.noEligibleDevice.
        Task { @MainActor in
            var found = false
            for _ in 0..<40 {  // up to ~20 s
                if self.hasActiveDevice {
                    found = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(500))
                if self.deviceSelector !== selector { return }  // stopped meanwhile
            }
            if !found {
                print("[RayBan] No active glasses after 20 s — trying anyway")
            }
            self.openSession(with: selector)
        }
    }

    private func openSession(with selector: AutoDeviceSelector) {
        let wearables = Wearables.shared
        let session: DeviceSession
        do {
            session = try wearables.createSession(deviceSelector: selector)
        } catch {
            connectionStatus = .error("Could not open glasses session: \(error.localizedDescription)")
            return
        }
        self.deviceSession = session
        sessionStarted = false

        // Subscribe before start() so no transitions are missed
        sessionStateToken = session.statePublisher.listen { [weak self] (state: DeviceSessionState) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                print("[RayBan] Session state: \(state)")
                switch state {
                case .started:
                    if !self.sessionStarted {
                        self.sessionStarted = true
                        await self.startCameraWithPermission(on: session)
                    }
                case .stopped:
                    self.isRunning = false
                    self.connectionStatus = .disconnected
                default:
                    break
                }
            }
        }
        sessionErrorToken = session.errorPublisher.listen { [weak self] (error: DeviceSessionError) in
            Task { @MainActor [weak self] in
                print("[RayBan] Session error: \(error)")
                self?.connectionStatus = .error(error.localizedDescription)
            }
        }

        do {
            try session.start()
        } catch {
            connectionStatus = .error("Glasses session failed: \(error.localizedDescription)")
        }
    }

    /// 2. Camera permission (opens Meta AI once), then 3. add camera + start stream.
    private func startCameraWithPermission(on session: DeviceSession) async {
        let wearables = Wearables.shared
        do {
            var status = try await wearables.checkPermissionStatus(.camera)
            if status != .granted {
                print("[RayBan] Requesting camera permission (opens Meta AI)...")
                status = try await wearables.requestPermission(.camera)
            }
            guard status == .granted else {
                connectionStatus = .error("Camera permission denied. Grant it in the Meta AI app.")
                return
            }
        } catch {
            print("[RayBan] Permission error: \(error) — trying the stream anyway")
        }
        beginStream(on: session)
    }

    private func beginStream(on session: DeviceSession) {
        guard camera == nil else { return }
        // .medium keeps the Wi-Fi link stable; still plenty for Claude vision.
        let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 24)
        do {
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error("Couldn't create the glasses camera. Try again.")
                return
            }
            camera = newCamera
            let stream = newCamera.stream

            stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] Stream state: \(state)")
                    switch state {
                    case .streaming:
                        self.isRunning = true
                        self.connectionStatus = .connected
                    case .stopped:
                        self.isRunning = false
                        self.connectionStatus = .disconnected
                    case .waitingForDevice, .starting, .stopping, .paused:
                        self.connectionStatus = .connecting
                    @unknown default:
                        break
                    }
                }
            }

            frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
                guard let uiImage = videoFrame.makeUIImage() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.latestImage = uiImage
                    self.frameCount += 1
                    // Throttle JPEG for Claude
                    let now = Date()
                    if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                        self.lastCaptureTime = now
                        if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                            self.latestFrame = jpegData
                        }
                    }
                }
            }

            errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let msg = self.formatError(error)
                    print("[RayBan] Stream error: \(msg)")
                    self.connectionStatus = .error(msg)
                }
            }

            stream.start()
        } catch {
            camera = nil
            connectionStatus = .error("Camera failed: \(error.localizedDescription)")
        }
    }

    func stop() {
        camera?.stop()
        deviceSession?.stop()
        for token in [stateToken, frameToken, errorToken, sessionStateToken, sessionErrorToken] {
            if let token { Task { await token.cancel() } }
        }
        stateToken = nil
        frameToken = nil
        errorToken = nil
        sessionStateToken = nil
        sessionErrorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        camera = nil
        deviceSession = nil
        deviceSelector = nil
        sessionStarted = false
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected:
            return "Glasses not connected. Allow Local Network and join the glasses Wi-Fi when asked."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges and put them on to stream."
        case .thermalHot: return "Glasses too hot. Let them cool down."
        case .batteryLow: return "Glasses battery low. Charge them."
        case .peakPowerLimit: return "Glasses at power limit. Try again in a moment."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError, .audioStreamingError:
            return "Video stream failed. Restart the stream."
        case .photoCaptureFailed: return "Photo capture failed."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Unknown glasses error."
        }
    }
}
