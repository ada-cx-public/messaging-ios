@testable import AdaMessaging
import Testing
import WebKit

@MainActor
struct VoiceCaptureTests {
    private let assets = "https://messaging-assets.ada.support"
    private let fallback = "https://static.ada.support"
    private let preprod = "https://messaging-assets.ada-dev2.support"
    private let local = "https://localhost:4913"

    @Test(arguments: [
        ("Speak to support", true),
        (nil, false),
        ("", false),
        (" \n", false),
    ])
    func `voice config requires a microphone usage description`(usage: String?, expected: Bool) throws {
        let host = AdaWebHost(handle: "example", environment: .local(), webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture.usageDescription = usage
        let script = try #require(host.makeWebviewConfigScript())
        let config = try AdaWebViewConfigScriptTests.configPayload(from: script)
        if expected {
            #expect(config["nativeVoiceCapability"] as? String == "v1")
        } else {
            #expect(config["nativeVoiceCapability"] == nil)
        }
    }

    @Test(arguments: [
        ("https://cdn.example", nil as String?),
        ("https://static.ada.support/messaging/12ab34c", "v1"),
    ])
    func `custom Messaging mounts advertise voice only for Ada assets`(base: String, capability: String?) throws {
        let url = try #require(URL(string: base))
        let host = AdaWebHost(handle: "example", environment: .custom(assetsOrigin: url), webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture.usageDescription = "Speak to support"
        let script = try #require(host.makeWebviewConfigScript())
        let config = try AdaWebViewConfigScriptTests.configPayload(from: script)
        #expect(config["nativeViewVisibilitySupported"] as? Bool == true)
        if let capability {
            #expect(config["nativeVoiceCapability"] as? String == capability)
        } else {
            #expect(config["nativeVoiceCapability"] == nil)
        }
    }

    @Test
    func `legacy mounts keep WebKit media permissions and playback defaults`() async throws {
        let mounts: [(AdaWebSdk, AdaEnvironment?)] = [(.legacy, .production), (.legacy, .local()), (.messaging, nil)]
        for (sdk, environment) in mounts {
            let origin = environment?.cdnOrigin ?? assets
            let host = AdaWebHost(handle: "example", environment: environment, webSdk: sdk)
            defer { host.teardownWebView() }
            host.voiceCapture = optedInCapture()
            let view = try #require(host.webView)
            #expect(view.configuration.allowsInlineMediaPlayback == WKWebViewConfiguration().allowsInlineMediaPlayback)
            for type in [WKMediaCaptureType.microphone, .camera, .cameraAndMicrophone] {
                let decision = await captureDecision(host, view, type: type, origin: origin, frameOrigin: origin)
                #expect(decision == .prompt)
            }
            host.teardownWebView()
            let staleDecision = await captureDecision(host, view, origin: origin, frameOrigin: origin)
            #expect(staleDecision == .deny)
        }
    }

    @Test
    func `a Messaging mount handles the WebKit media capture permission selector`() throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        #expect(view.configuration.allowsInlineMediaPlayback)
        #expect(view.uiDelegate === host)
        let captureSelector = #selector(WKUIDelegate.webView(
            _:requestMediaCapturePermissionFor:initiatedByFrame:type:decisionHandler:
        ))
        #expect(host.responds(to: captureSelector))
    }

    @Test
    func `replacing a Messaging WebView before the task runs skips the microphone prompt`() async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .undetermined }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        let decision = await withCheckedContinuation { continuation in
            host.decideMediaCapturePermission(
                for: view, type: .microphone, origin: assets, frameOrigin: assets,
            ) { continuation.resume(returning: $0) }
            host.launchHeadlessWebSupport()
        }
        #expect(decision == .deny)
        #expect(await captureDecision(host, view, type: .camera, origin: assets, frameOrigin: assets) == .deny)
    }

    @Test
    func `replacing a Messaging WebView during the iOS permission request discards the grant`() async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .undetermined }
        host.voiceCapture.requestRecordPermission = { [weak host] in
            host?.launchHeadlessWebSupport()
            return true
        }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        #expect(await captureDecision(host, view, origin: assets, frameOrigin: assets) == .deny)
        #expect(host.webView !== view)
    }

    @Test
    func `dismissing an injected chat during the iOS permission request discards the grant`() async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        try #require(view.window === window)
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .undetermined }
        host.voiceCapture.requestRecordPermission = {
            view.removeFromSuperview()
            return true
        }

        let decision = await captureDecision(host, view, origin: assets, frameOrigin: assets)

        #expect(view.window == nil)
        #expect(host.webView === view)
        #expect(decision == .deny)
    }

    @Test
    func `an unpresented Messaging chat denies the microphone without prompting`() async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .undetermined }
        let view = try #require(host.webView)
        #expect(await captureDecision(host, view, origin: assets, frameOrigin: assets) == .deny)
    }

    @Test
    func `hiding and showing the chat during the prompt invalidates only the pending grant`() async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .undetermined }
        host.voiceCapture.requestRecordPermission = {
            view.isHidden = true
            view.isHidden = false
            return true
        }
        #expect(await captureDecision(host, view, origin: assets, frameOrigin: assets) == .deny)
        try #require(host.isChatViewVisible)
        host.voiceCapture.recordPermission = { .granted }
        #expect(await captureDecision(host, view, origin: assets, frameOrigin: assets) == .grant)
    }

    @Test
    func `the configured environment determines which microphone requests use Ada voice permissions`() async throws {
        func custom(_ base: String) throws -> AdaEnvironment {
            try .custom(assetsOrigin: #require(URL(string: base)))
        }
        for (environment, origin, frame, expected) in try [
            (AdaEnvironment.production, assets, assets, WKPermissionDecision.grant),
            (.production, assets, fallback, .grant),
            (custom(fallback + "/messaging/"), fallback, fallback, .grant),
            (custom(fallback + "/messaging/pr-123"), fallback, fallback, .grant),
            (custom(fallback + "/messaging/PR-123"), fallback, fallback, .grant),
            (custom(fallback), fallback, fallback, .prompt),
            (custom(fallback + "/other"), fallback, fallback, .prompt),
            (custom(fallback + "/messaging/images"), fallback, fallback, .prompt),
            (custom(fallback + "/messaging-other/12ab34c"), fallback, fallback, .prompt),
            (custom(fallback + "/messaging/12ab34c/other"), fallback, fallback, .prompt),
            (custom(assets), assets, assets, .grant),
            (custom(preprod), preprod, preprod, .grant),
            (custom("https://cdn.example"), "https://cdn.example", "https://cdn.example", .prompt),
            (.production, assets, preprod, .prompt),
            (.production, preprod, assets, .prompt),
            (.production, assets, assets + ".example", .prompt),
            (.production, assets, "http://messaging-assets.ada.support", .prompt),
            (.production, assets, assets + ":8443", .prompt),
            (.preprod(branch: "test"), preprod, preprod, .grant),
            (.preprod(), preprod, assets, .prompt),
            (.local(port: 4913), local, local, .grant),
            (.local(port: 443), "https://localhost", "https://localhost", .grant),
            (.local(port: 4913), local, "https://localhost:4900", .prompt),
        ] {
            let host = AdaWebHost(handle: "example", environment: environment, webSdk: .messaging)
            defer { host.teardownWebView() }
            host.voiceCapture = optedInCapture()
            let view = try #require(host.webView)
            let window = presentChat(host)
            defer { window.isHidden = true }
            let decision = await captureDecision(host, view, origin: origin, frameOrigin: frame)
            #expect(decision == expected, "\(environment), top \(origin), frame \(frame)")
        }
    }

    @Test(arguments: [nil, "Speak to support"])
    func `a Messaging mount defers other capture requests to WebKit`(usage: String?) async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.usageDescription = usage
        host.voiceCapture.recordPermission = {
            Issue.record("Unexpected iOS record permission check for a WebKit request")
            return .granted
        }
        let view = try #require(host.webView)
        let widget = "https://widget.example"
        for (type, origin, frame) in [
            (WKMediaCaptureType.camera, assets, assets), (.cameraAndMicrophone, assets, assets),
            (.microphone, assets, widget), (.microphone, widget, assets),
            (.microphone, assets, nil), (.microphone, nil, assets),
        ] {
            let decision = await captureDecision(host, view, type: type, origin: origin, frameOrigin: frame)
            #expect(decision == .prompt, "\(type), top \(origin ?? "nil"), frame \(frame ?? "nil")")
        }
    }

    @Test(arguments: [nil, "", " \n"])
    func `denies Ada microphone capture without a usage description`(usage: String?) async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.usageDescription = usage
        host.voiceCapture.recordPermission = { .undetermined }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        #expect(await captureDecision(host, view, origin: assets, frameOrigin: assets) == .deny)
    }

    @Test
    func `denies previously refused permission`() async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .denied }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        #expect(await captureDecision(host, view, origin: assets, frameOrigin: assets) == .deny)
    }

    @Test(arguments: [true, false])
    func `requests undetermined permission`(granted: Bool) async throws {
        let host = AdaWebHost(handle: "example", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        host.voiceCapture = optedInCapture()
        host.voiceCapture.recordPermission = { .undetermined }
        var requests = 0
        host.voiceCapture.requestRecordPermission = {
            requests += 1
            return granted
        }
        let view = try #require(host.webView)
        let window = presentChat(host)
        defer { window.isHidden = true }
        let decision = await captureDecision(host, view, origin: assets, frameOrigin: assets)
        #expect(decision == (granted ? .grant : .deny))
        #expect(requests == 1)
    }

    private func presentChat(_ host: AdaWebHost) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.isHidden = false
        host.launchInjectingWebSupport(into: window)
        window.layoutIfNeeded()
        return window
    }

    private func optedInCapture() -> AdaVoiceCapture {
        AdaVoiceCapture(
            usageDescription: "Speak to support",
            recordPermission: { .granted },
            requestRecordPermission: {
                Issue.record("Unexpected microphone permission prompt")
                return false
            },
        )
    }
}

@MainActor
func captureDecision(
    _ host: AdaWebHost, _ view: WKWebView, type: WKMediaCaptureType = .microphone,
    origin: String?, frameOrigin: String?,
) async -> WKPermissionDecision {
    await withCheckedContinuation { continuation in
        host.decideMediaCapturePermission(for: view, type: type, origin: origin, frameOrigin: frameOrigin) {
            continuation.resume(returning: $0)
        }
    }
}

@MainActor
struct VoiceTeardownTests {
    private final class ChatWindow: UIWindow {
        override func willRemoveSubview(_ subview: UIView) {
            (subview as? WKWebView)?.evaluateJavaScript(
                "window.callStateAtRemoval = window.callState", completionHandler: nil,
            )
            super.willRemoveSubview(subview)
        }
    }

    @Test
    func `switching to headless reports hidden before detaching the document with the active call`() async throws {
        let host = AdaWebHost(handle: "voice-test", environment: .local(), webSdk: .messaging)
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        let window = ChatWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.isHidden = false
        defer { window.isHidden = true }
        try await startCall(host, view, in: window)

        host.launchHeadlessWebSupport(in: window)

        #expect(host.webView !== view)
        let callState = try await view.evaluateJavaScript("window.callStateAtRemoval")
        #expect(callState as? String == "ended")
    }

    @Test
    func `the offline overlay and host input each keep the chat hidden until cleared`() async throws {
        let host = AdaWebHost(handle: "voice-test", environment: .production, webSdk: .messaging)
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.isHidden = false
        defer { window.isHidden = true }
        try await startCall(host, view, in: window)
        host.setChatVisible(false)
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == false)
        host.setChatVisible(true)
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == true)

        host.enterOfflineMode()
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == false)
        host.enterOfflineMode()
        host.isInOfflineMode = false
        host.setChatVisible(true)
        let offline = try #require(host.offlineViewController)
        #expect(offline.view.superview === view)
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == false)
        let origin = AdaEnvironment.production.cdnOrigin
        host.voiceCapture.usageDescription = "Speak to support"
        host.voiceCapture.recordPermission = { .granted }
        #expect(await captureDecision(host, view, origin: origin, frameOrigin: origin) == .deny)
        offline.retryBlock?()
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == true)
    }

    private func startCall(_ host: AdaWebHost, _ view: WKWebView, in container: UIView) async throws {
        host.launchInjectingWebSupport(into: container)
        container.layoutIfNeeded()
        try await loadVoiceTestDocument(host, view)
        let started = try await view.evaluateJavaScript("window.callState = window.chatVisible ? 'active' : 'idle'")
        try #require(started as? String == "active")
    }
}

@MainActor
func loadVoiceTestDocument(_ host: AdaWebHost, _ view: WKWebView) async throws {
    let entry = try #require(host.entryDocumentUrl)
    let controller = try #require(host.webviewUserContentController)
    host.stopLoadWatchdog()
    view.stopLoading()
    view.navigationDelegate = nil
    await view.loadTestDocument("""
    window.__ADA_BRIDGE_DISPATCH__ = raw => {
        const {type, payload} = JSON.parse(raw);
        if (type !== "ada.viewVisibility.set") return;
        window.chatVisible = payload.isVisible;
        if (!payload.isVisible && window.callState === "active") window.callState = "ended";
    };
    """, at: entry, controller: controller)
    host.adaBridgeDidBecomeReady(host.bridgeHandler)
}
