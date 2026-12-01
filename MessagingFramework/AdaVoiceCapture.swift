import AVFAudio
import Combine
import WebKit

@MainActor
struct AdaVoiceCapture {
    var usageDescription = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String
    var visibilityTimer: () -> AnyPublisher<Date, Never> = {
        Timer.publish(every: 1, on: .main, in: .common).autoconnect().eraseToAnyPublisher()
    }
    var recordPermission: () -> AVAudioSession.RecordPermission = {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .undetermined: return .undetermined
            default: return .denied
            }
        }
        return AVAudioSession.sharedInstance().recordPermission
    }

    var requestRecordPermission: @MainActor () async -> Bool = {
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        }
        return await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    var hasUsageDescription: Bool {
        guard let usageDescription else { return false }
        return !usageDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func decision() async -> WKPermissionDecision {
        guard hasUsageDescription else { return .deny }
        switch recordPermission() {
        case .granted: return .grant
        case .undetermined: return await requestRecordPermission() ? .grant : .deny
        default: return .deny
        }
    }
}

extension AdaWebHost {
    var hasNativeVoiceCapability: Bool {
        webSdk == .messaging && messagingMicrophoneOrigins?.isEmpty == false && voiceCapture.hasUsageDescription
    }

    func observeVoiceVisibility(replacing oldView: WKWebView?) {
        (oldView as? AdaRecoverableWebView)?.onWindowChanged = nil
        visibilityTimerSubscription = nil
        guard hasNativeVoiceCapability, let view = webView as? AdaRecoverableWebView else { return }
        view.onWindowChanged = { [weak self] in self?.updateVisibilityTimer() }
        updateVisibilityTimer()
    }

    private func updateVisibilityTimer() {
        guard webView?.window != nil else {
            visibilityTimerSubscription = nil
            return
        }
        guard visibilityTimerSubscription == nil else { return }
        visibilityTimerSubscription = voiceCapture.visibilityTimer().sink { [weak self] _ in
            self?.reportViewVisibility()
        }
    }

    @available(iOS 15.0, *)
    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void,
    ) {
        // WebKit supplies the top-level origin separately from the frame that wants the microphone.
        decideMediaCapturePermission(
            for: webView, type: type, origin: origin.normalizedOrigin,
            frameOrigin: frame.securityOrigin.normalizedOrigin,
            decisionHandler: decisionHandler,
        )
    }

    func decideMediaCapturePermission(
        for webView: WKWebView,
        type: WKMediaCaptureType,
        origin: String?,
        frameOrigin: String?,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void,
    ) {
        guard self.webView === webView else {
            decisionHandler(.deny)
            return
        }
        guard let trustedOrigins = messagingMicrophoneOrigins, type == .microphone,
              let origin, trustedOrigins.contains(origin),
              let frameOrigin, trustedOrigins.contains(frameOrigin) else {
            decisionHandler(.prompt)
            return
        }
        guard reportViewVisibility() else {
            decisionHandler(.deny)
            return
        }
        let generation = visibilityGeneration
        Task { @MainActor in
            guard self.webView === webView, reportViewVisibility(), generation == visibilityGeneration else {
                decisionHandler(.deny)
                return
            }
            let decision = await voiceCapture.decision()
            guard self.webView === webView, reportViewVisibility(), generation == visibilityGeneration else {
                decisionHandler(.deny)
                return
            }
            decisionHandler(decision)
        }
    }
}
