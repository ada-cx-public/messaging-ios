@testable import AdaMessaging
import Combine
import Testing
import WebKit

@Suite(.serialized)
@MainActor
struct VoiceVisibilityTests {
    private final class ModalPresenter: UIViewController {
        // A hostless window has no scene to finish the first transition and allow a second presentation.
        private var modal: UIViewController?
        override var presentedViewController: UIViewController? { modal }

        override func present(
            _ viewControllerToPresent: UIViewController, animated _: Bool, completion: (() -> Void)? = nil,
        ) {
            modal = viewControllerToPresent
            completion?()
        }
    }

    private let origin = AdaEnvironment.production.cdnOrigin
    private let ticks = PassthroughSubject<Date, Never>()

    @Test
    func `cover and uncover reach the document before microphone capture starts`() async throws {
        let host = makeHost()
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        let window = makeWindow()
        defer { window.isHidden = true }
        let chat = try #require(window.rootViewController)
        host.launchInjectingWebSupport(into: chat.view)
        window.layoutIfNeeded()
        try await loadVoiceTestDocument(host, view)
        try #require(try await view.evaluateJavaScript("window.chatVisible") as? Bool == true)
        try #require(view.microphoneCaptureState == .none)

        let cover = presentCover(over: chat, in: window)
        try #require(view.window === window)
        ticks.send(Date())
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == false)

        cover.dismiss(animated: false)
        cover.view.removeFromSuperview()
        ticks.send(Date())
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == true)
    }

    @Test
    func `a cover shown and removed during the permission prompt invalidates the grant`() async throws {
        let host = makeHost()
        defer { host.teardownWebView() }
        let view = try #require(host.webView)
        let window = makeWindow()
        defer { window.isHidden = true }
        let chat = try #require(window.rootViewController)
        host.launchInjectingWebSupport(into: chat.view)
        window.layoutIfNeeded()
        var prompted = false
        host.voiceCapture.recordPermission = { .undetermined }
        host.voiceCapture.requestRecordPermission = {
            prompted = true
            let cover = presentCover(over: chat, in: window)
            ticks.send(Date())
            cover.dismiss(animated: false)
            cover.view.removeFromSuperview()
            ticks.send(Date())
            return true
        }

        #expect(await captureDecision(host, view, origin: origin, frameOrigin: origin) == .deny)
        #expect(prompted)
        host.voiceCapture.recordPermission = { .granted }
        #expect(await captureDecision(host, view, origin: origin, frameOrigin: origin) == .grant)
    }

    @Test(arguments: [false, true])
    func `visible modal chat reports visible and grants capture`(opaque: Bool) async throws {
        let host = makeHost()
        defer { host.teardownWebView() }
        host.navigationBarOpaqueBackground = opaque
        let view = try #require(host.webView)
        try await loadVoiceTestDocument(host, view)
        try #require(try await view.evaluateJavaScript("window.chatVisible") as? Bool == false)
        let window = makeWindow()
        defer { window.isHidden = true }
        let modal = try launchModal(host, in: window)
        #expect(modal.modalPresentationStyle == (opaque ? .fullScreen : .overFullScreen))
        try #require(view.window === window)
        try #require(view.isDescendant(of: modal.view))
        ticks.send(Date())
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == true)
        #expect(await captureDecision(host, view, origin: origin, frameOrigin: origin) == .grant)
    }

    @Test(arguments: [false, true])
    func `a full-screen controller over the modal chat denies capture`(opaque: Bool) async throws {
        let host = makeHost()
        defer { host.teardownWebView() }
        host.navigationBarOpaqueBackground = opaque
        let view = try #require(host.webView)
        let window = makeWindow(root: ModalPresenter())
        defer { window.isHidden = true }
        let modal = try launchModal(host, in: window)
        try await loadVoiceTestDocument(host, view)
        try #require(await captureDecision(host, view, origin: origin, frameOrigin: origin) == .grant)
        _ = presentCover(over: modal, in: window, style: .fullScreen)
        try #require(view.window === window)
        ticks.send(Date())
        #expect(try await view.evaluateJavaScript("window.chatVisible") as? Bool == false)
        #expect(await captureDecision(host, view, origin: origin, frameOrigin: origin) == .deny)
    }

    @Test
    func `only the attached current voice WebView has a timer`() throws {
        var subscriptions = 0
        var timers = 0
        let host = makeHost(timer: {
            timers += 1
            return ticks.handleEvents(receiveSubscription: { _ in subscriptions += 1 }, receiveCancel: {
                subscriptions -= 1
            }).eraseToAnyPublisher()
        })
        defer { host.teardownWebView() }
        let window = makeWindow()
        defer { window.isHidden = true }
        let view = try #require(host.webView)
        #expect(subscriptions == 0)
        host.launchInjectingWebSupport(into: window)
        #expect(subscriptions == 1)
        view.removeFromSuperview()
        #expect(subscriptions == 0)
        host.launchInjectingWebSupport(into: window)
        #expect(subscriptions == 1)

        let replacement = host.makeRecoverableWebView(configuration: WKWebViewConfiguration())
        window.addSubview(replacement)
        host.webView = replacement
        #expect(timers == 3)
        #expect(subscriptions == 1)
        view.removeFromSuperview()
        #expect(subscriptions == 1)
        replacement.removeFromSuperview()
        #expect(subscriptions == 0)
        window.addSubview(view)
        #expect(subscriptions == 0)
        host.launchInjectingWebSupport(into: window)
        #expect(subscriptions == 1)
        host.teardownWebView()
        #expect(subscriptions == 0)
    }

    @Test
    func `an attached host without the voice capability creates no timer`() throws {
        var timers = 0
        let custom = AdaEnvironment.custom(assetsOrigin: try #require(URL(string: "https://cdn.example")))
        let window = makeWindow()
        defer { window.isHidden = true }
        for (sdk, environment, usage) in [
            (AdaWebSdk.messaging, AdaEnvironment.production, nil as String?),
            (.messaging, custom, "Speak to support"),
            (.legacy, .production, "Speak to support"),
        ] {
            let host = makeHost(sdk: sdk, environment: environment, usage: usage, timer: {
                timers += 1
                return ticks.eraseToAnyPublisher()
            })
            defer { host.teardownWebView() }
            host.launchInjectingWebSupport(into: window)
            let view = try #require(host.webView)
            #expect(view.window === window)
            #expect(timers == 0)
        }
    }

    private func makeHost(
        sdk: AdaWebSdk = .messaging, environment: AdaEnvironment = .production, usage: String? = "Speak to support",
        timer: (() -> AnyPublisher<Date, Never>)? = nil,
    ) -> AdaWebHost {
        let host = AdaWebHost(handle: "voice-test", environment: environment, webSdk: sdk)
        host.teardownWebView()
        host.voiceCapture = AdaVoiceCapture(
            usageDescription: usage, visibilityTimer: timer ?? { ticks.eraseToAnyPublisher() },
            recordPermission: { .granted },
        )
        host.setupWebView()
        return host
    }

    private func makeWindow(root: UIViewController = UIViewController()) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.rootViewController = root
        window.isHidden = false
        return window
    }

    private func launchModal(_ host: AdaWebHost, in window: UIWindow) throws -> UIViewController {
        let presenter = try #require(window.rootViewController)
        host.launchModalWebSupport(from: presenter)
        let modal = try #require(presenter.presentedViewController)
        attachPresentedView(modal, to: window)
        return modal
    }

    private func presentCover(
        over presenter: UIViewController, in window: UIWindow, style: UIModalPresentationStyle = .overFullScreen,
    ) -> UIViewController {
        let cover = UIViewController()
        cover.modalPresentationStyle = style
        presenter.present(cover, animated: false)
        #expect(presenter.presentedViewController === cover)
        attachPresentedView(cover, to: window)
        return cover
    }

    private func attachPresentedView(_ controller: UIViewController, to window: UIWindow) {
        // The hostless test runner has no scene to attach the presented view.
        controller.view.frame = window.bounds
        window.addSubview(controller.view)
        controller.view.layoutIfNeeded()
    }
}
