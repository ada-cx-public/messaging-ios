//
//  AdaWebHost.swift
//  AdaSDK
//

import Combine
import Foundation
import SafariServices
import WebKit

extension UIColor {
    convenience init(red: Int, green: Int, blue: Int) {
        assert(red >= 0 && red <= 255, "Invalid red component")
        assert(green >= 0 && green <= 255, "Invalid green component")
        assert(blue >= 0 && blue <= 255, "Invalid blue component")

        self.init(red: CGFloat(red) / 255.0, green: CGFloat(green) / 255.0, blue: CGFloat(blue) / 255.0, alpha: 1.0)
    }

    convenience init(rgb: Int) {
        self.init(
            red: (rgb >> 16) & 0xFF,
            green: (rgb >> 8) & 0xFF,
            blue: rgb & 0xFF,
        )
    }
}

/// Selects which web runtime the native WebView should mount.
public enum AdaWebSdk: String, CaseIterable, Sendable {
    case messaging
    case legacy
}

/// Opaque registration token returned by ``AdaWebHost/addEventCallback(_:callback:)``
/// and ``AdaWebHost/addSdkEventCallback(_:)``. Pass it back to the matching remove
/// method to unsubscribe exactly that callback.
public final class AdaEventSubscription {}

enum AdaResourceBundle {
    static let storyboardName = "AdaWebHostViewController"

    static var current: Bundle {
        #if SWIFT_PACKAGE
            return .module
        #else
            let frameworkBundle = Bundle(for: BundleLocator.self)

            if let resourceBundleURL = frameworkBundle.url(forResource: "AdaMessaging", withExtension: "bundle"),
               let resourceBundle = Bundle(url: resourceBundleURL)
            {
                return resourceBundle
            }

            return frameworkBundle
        #endif
    }

    private final class BundleLocator {}
}

@MainActor
public class AdaWebHost: NSObject {
    public enum AdaWebHostError: Error {
        case webViewFailedToLoad
        case webViewTimeout

        /// Legacy alias — use `webViewFailedToLoad` instead.
        @available(*, deprecated, renamed: "webViewFailedToLoad")
        public static var WebViewFailedToLoad: AdaWebHostError {
            .webViewFailedToLoad
        }

        /// Legacy alias — use `webViewTimeout` instead.
        @available(*, deprecated, renamed: "webViewTimeout")
        public static var WebViewTimeout: AdaWebHostError {
            .webViewTimeout
        }
    }

    var hasError = false
    public var handle = ""
    public var domain = ""
    public var cluster = ""
    public var language = ""

    /// Style overrides for the Legacy runtime: a raw CSS string passed to
    /// `adaEmbed.start`. The Messaging runtime ignores this setting and logs a
    /// notice. A JSON object value is still sent as the `styles` query param on
    /// the `sdk/webview.html` URL, and any other shape is dropped with a debug
    /// log. Read during init — set this at init.
    public var styles = ""
    /// Appearance overrides for Messaging only, as a JSON object string.
    /// See the web SDK branding reference for the field list.
    /// Read during init. Set this at init.
    public var branding = ""
    public var greeting = ""
    public var deviceToken = ""
    public var webViewTimeout = 30.0

    /// Metafields can be passed in during init; use `setMetaFields()` and `setSensitiveMetafields()`
    /// to send values in at runtime
    var metafields: [String: Any] = [:]
    var voiceCapture = AdaVoiceCapture()
    var visibilityTimerSubscription: AnyCancellable?
    var messagingMicrophoneOrigins: Set<String>?
    var hostAllowsChatVisibility = true
    var lastChatVisibility: Bool?
    var visibilityGeneration: UInt64 = 0
    var sensitiveMetafields: [String: Any] = [:]

    public var openWebLinksInSafari = false
    public var appScheme = ""

    public var webViewLoadingErrorCallback: ((Error) -> Void)?
    public var zdChatterAuthCallback: ((@escaping (_ token: String) -> Void) -> Void)?
    public var eventCallbacks: [String: (_ event: [String: Any]) -> Void]?

    /// Multi-subscriber per-event-name callbacks registered through
    /// ``addEventCallback(_:callback:)``. Lives alongside the single-closure
    /// ``eventCallbacks`` dictionary, which keeps its one-closure-per-key
    /// semantics for source compatibility.
    var eventCallbackSubscriptions: [String: [(token: ObjectIdentifier, callback: (_ event: [String: Any]) -> Void)]] =
        [:]

    /// Raw sinks registered through ``addSdkEventCallback(_:)`` — every SDK
    /// event as (key, JSON-encoded data), mirroring Android's `addSdkEventCallback`.
    var sdkEventCallbackSubscriptions: [(token: ObjectIdentifier, callback: (_ key: String, _ data: String?) -> Void)] =
        []

    /// Set modal navigation bar and status bar to grey by default
    public var navigationBarOpaqueBackground = false

    /// Deployment environment. Messaging and localhost Legacy load the remote
    /// `sdk/webview.html` host page from the corresponding Ada CDN. Non-local Legacy
    /// uses the historical `/mobile-sdk-webview/` host page for parity with the older
    /// iOS SDK. Takes precedence over ``cluster`` for host-page resolution.
    ///
    /// Set to ``AdaEnvironment/production`` for production apps, ``AdaEnvironment/preprod(branch:)``
    /// for internal testing, or ``AdaEnvironment/local(port:)`` for local development.
    public var environment: AdaEnvironment?

    /// Selects which web runtime the native WebView should mount.
    public var webSdk: AdaWebSdk = .legacy

    /// Opts this host into the Messaging runtime's programmatic-control API.
    ///
    /// Off by default. While it is off, core rejects `sdk.quickReply.select`,
    /// `sdk.message.send`, `sdk.conversation.get`, `sdk.messages.get`, and
    /// `sdk.composerText.set` with `ProgrammaticControlNotEnabled`.
    ///
    /// Named to match the React Native wrapper and the web SDK's `adaSettings` key. Ignored
    /// on the Legacy runtime, which has no such gate.
    public var enableProgrammaticControl = false

    /// Suppresses the Messaging runtime's default chat UI so the host app can render
    /// its own with native components, driven by ``eventCallbacks`` and
    /// ``sendMessage(_:)``. Sent as the `headless=true` query param on the
    /// `sdk/webview.html` URL, which is built during init — set this at init.
    /// Ignored on the Legacy runtime. Pair with ``launchHeadlessWebSupport(in:)``
    /// to run the WebView without presenting it; that method forces this flag on
    /// (rebuilding the WebView when the host was created without it).
    public var headless = false

    /// Short-lived identity token minted by your backend (`POST /v2/auth/tokens/`)
    /// to authenticate the end user before the session starts. Delivered to the web
    /// runtime through the one-shot `window.__ADA_WEBVIEW_CONFIG__` global injected
    /// at document start — never through the URL, so it stays out of request logs.
    /// The runtime consumes and deletes the global on read. Read during init — set
    /// this at init. Never persisted natively. Ignored on the Legacy runtime.
    public var identityToken: String = ""

    /// Overrides the app frame URL the Messaging runtime mounts. The handle's
    /// Allowed Websites list gates custom apps; add your app's origin in the
    /// Ada dashboard (Channels > Chat). A URL whose origin the list does not
    /// allow is dropped and the default app mounts. Leave blank for the standard app.
    /// Delivered through the one-shot `window.__ADA_WEBVIEW_CONFIG__` global
    /// alongside ``identityToken``. Read during init — set this at init.
    /// Ignored on the Legacy runtime.
    public var appUrl: String = ""

    /// Mark Messaging sessions as test users. Set during init. Defaults to false.
    public var testMode: Bool = false

    /// Skip automatic Messaging greetings, including resets. Set during init. Defaults to false.
    public var skipGreeting: Bool = false

    /// Override the Messaging theme. Set during init. Defaults to the server theme.
    public var theme: AdaChatTheme?

    /// Set the Messaging formatting locale with a BCP 47 tag. Defaults to unset.
    public var locale: String = ""

    /// Allow the standard app if appUrl fails. Messaging only. Defaults to true.
    public var appUrlFallback: Bool = true

    /// Show the Messaging timeout fallback. Set during init. Defaults to true.
    public var showFallbackOnTimeout: Bool = true

    /// Pins the legacy remote host page (`/mobile-sdk-webview/`) to a specific
    /// embed-2 build. Rendered as the `?__ada-embed-version=<sha>` query param
    /// (read by `embed-loader`). Used for PR verification; leave blank for the
    /// stable rollout. Ignored when `webSdk != .legacy` or for the local-legacy
    /// bridge runtime.
    public var embedVersion: String = ""

    /// Pins the legacy remote host page to a specific chat build. Rendered as
    /// the `?__ada-chat-version=<sha>` query param (read by `embed-2`'s
    /// chat-versioning). Used for PR verification; leave blank for the stable
    /// rollout. Ignored when `webSdk != .legacy` or for the local-legacy bridge
    /// runtime.
    public var version: String = ""

    /// Time-bound demo access token for Messaging preprod assets. Applied only
    /// when `environment` is `.preprod` and `webSdk` is `.messaging`.
    public var preprodDemoToken: String = ""

    /// Here's where we do our business
    var webView: WKWebView? {
        didSet { observeVoiceVisibility(replacing: oldValue) }
    }
    var loadWatchdog = AdaLoadWatchdog()
    var scheduleContentRecoveryReset: AdaLoadWatchdog.Schedule = { delayMs, action in
        let work = DispatchWorkItem { MainActor.assumeIsolated { action() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delayMs / 1000, execute: work)
        return { work.cancel() }
    }

    // Cancellation is thread-safe, and deinit is the final access.
    nonisolated(unsafe) var cancelContentRecoveryReset: (() -> Void)?
    var contentProcessRecoveries = 0
    var contentProcessRecoveryPending = false
    var contentProcessRecoveryInFlight = false
    var contentProcessRecoveryFailed = false
    var hasDisplayedPage = false
    var applicationIsActive = UIApplication.shared.applicationState == .active
    var applicationLifecycleCenter: NotificationCenter?
    var initialWebViewRequest: URLRequest?
    var isPreparingEntryRequest = false

    /// The document this mount points the WebView at — `sdk/webview.html` with this run's start
    /// parameters on the bridge runtime, `/mobile-sdk-webview/` on the legacy remote page. It is
    /// the identity every injection and every top-level navigation is judged against, so it is
    /// resolved ONCE per WebView and reused for the load: rebuilding it per comparison would let
    /// a re-serialized `metaFields` query drift from the URL that was actually loaded.
    var entryDocumentUrl: URL?

    /// Identifies the most recent Zendesk chatter-auth request.
    ///
    /// The runtime re-requests on every refresh cycle, so a per-invocation "already
    /// responded" flag only dedupes a double-callback *within* one cycle. A host that
    /// answers a cycle late would otherwise inject that stale token as the answer to the
    /// current request. Only the latest cycle may respond.
    var zdChatterAuthRequestSeq: UInt64 = 0

    /// Key an eye on the network.
    /// `nonisolated(unsafe)` so `deinit` (which is non-isolated) can call
    /// `stopNotifier()`. Safe because teardown is the final access point and
    /// `Reachability` manages its own internal thread safety.
    private nonisolated(unsafe) var reachability: Reachability?

    /// Keep a reference to the OfflineViewController
    var offlineViewController: OfflineViewController?

    /// Retains the hidden zero-sized container created by
    /// ``launchHeadlessWebSupport(in:)`` when the caller supplies no host view,
    /// so the WebView stays alive without any presented UI.
    var headlessContainer: UIView?

    /// The armed `window.__ADA_WEBVIEW_CONFIG__` document-start script, kept so
    /// `disarmWebviewConfigScript()` can remove exactly it — and nothing else —
    /// once the runtime reports ready and the one-shot identity token is spent.
    /// Note this is non-nil even for a token-less config (sensitiveMetaFields /
    /// appUrl / mirror flag) and after the retained-only re-arm, so it does NOT
    /// mean "the identity token is armed" — use `armedIdentityToken` for that.
    var webviewConfigUserScript: WKUserScript?

    /// The identity token actually injected into the current document, or nil when
    /// the armed script carries no token (token-less config, or a spent token). This
    /// is the sole signal that the one-shot token reached a document, kept separate
    /// from `webviewConfigUserScript` because the post-ready retained re-arm leaves
    /// that non-nil without ever re-injecting the token — reading it as "token armed"
    /// would let a fresh, never-delivered token be memoed as consumed.
    var armedIdentityToken: String?

    /// The identity token the runtime consumed (single-use — an exchange attempt
    /// spends it even when it fails downstream). A WebView rebuild re-arms the
    /// document-start config script against a FRESH sessionStorage, so this
    /// native memo — not the in-script consumed-marker guard — is what keeps a
    /// spent token from being replayed into the failed-exchange storage wipe
    /// (mirrors Android's `consumedIdentityToken`).
    var consumedIdentityToken: String?

    /// The live `WKUserContentController` the WebView was created with.
    /// `webView.configuration` returns a copy on access, so mutating
    /// `webView.configuration.userContentController` would not reach the
    /// running WebView — `disarmWebviewConfigScript()` must use this reference.
    var webviewUserContentController: WKUserContentController?

    /// Keep track of whether the host is loaded
    var webHostLoaded = false {
        didSet {
            if webHostLoaded == true {
                if usesLegacyRemoteHostPage {
                    // Legacy path: call adaEmbed.start() once the remote page is ready.
                    initializeWebView()
                }
                let commands = pendingCommands
                pendingCommands.removeAll()
                commands.forEach { $0() }
            }
        }
    }

    /// Keep track of whether we're showing offline view
    var isInOfflineMode = false

    /// Commands queued while the SDK is not yet ready, flushed once sdk.ready fires.
    var pendingCommands = [() -> Void]()

    /// Count of curated bridge requests still in the PRE-dispatch (queued) phase, used to
    /// bound the pre-ready queue at registration (see `performBridgeRequest`). Mutated only on
    /// the main queue. `AdaBridgeHandler.maxPendingBridgeRequests` caps the post-dispatch map.
    var queuedBridgeRequestCount = 0

    /// Bridge handler for state caching and injection-safe command dispatch.
    let bridgeHandler = AdaBridgeHandler()

    /// Messaging and localhost Legacy use the bridge-backed `sdk/webview.html`
    /// runtime. Non-local Legacy keeps using the historical remote
    /// `/mobile-sdk-webview/` host page for parity with the previous iOS SDK.
    var usesBridgeRuntime: Bool {
        guard let environment else { return false }
        if webSdk != .legacy {
            return true
        }
        if case .local = environment {
            return true
        }
        return false
    }

    var usesLegacyRemoteHostPage: Bool {
        !usesBridgeRuntime
    }

    var effectiveLegacyCluster: String {
        let explicitCluster = cluster.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicitCluster.isEmpty {
            return explicitCluster
        }
        return environment?.webviewCluster ?? ""
    }

    /// The reserved metafields the web UI reads to recognize the official iOS host:
    /// `sdkType` (embed-2 derives `device_os` from it and the chat keys native
    /// affordances off it) and the native transcript-download capability. Applied on
    /// init and re-applied on every legacy reset — embed-2 replaces its stored
    /// metaFields with the reset payload's, so a reset that omits them would drop
    /// `sdkType` and a later `setDeviceToken` would derive `device_os` "WEB". The
    /// reserved values win over any caller value.
    static func withReservedMetaFields(_ metaFields: [String: Any]?) -> [String: Any] {
        (metaFields ?? [:]).merging([
            "sdkType": "IOS",
            "sdkSupportsDownloadLink": true,
        ]) { _, reserved in reserved }
    }

    func messagingStartQueryItems() -> [URLQueryItem] {
        guard webSdk == .messaging else { return [] }
        return [
            testMode ? URLQueryItem(name: "testMode", value: "true") : nil,
            skipGreeting ? URLQueryItem(name: "skipGreeting", value: "true") : nil,
            theme.map { URLQueryItem(name: "theme", value: $0.rawValue) },
            locale.isEmpty ? nil : URLQueryItem(name: "locale", value: locale),
            showFallbackOnTimeout ? nil : URLQueryItem(name: "showFallbackOnTimeout", value: "false"),
        ].compactMap(\.self)
    }

    /// Prefer the original overload when a source call uses only its labels.
    @_disfavoredOverload
    public init(
        handle: String,
        cluster: String = "",
        language: String = "",
        domain: String = "",
        styles: String = "",
        branding: String = "",
        greeting: String = "",
        metafields: [String: Any] = [:],
        sensitiveMetafields: [String: Any] = [:],
        openWebLinksInSafari: Bool = false,
        appScheme: String = "",
        zdChatterAuthCallback: ((@escaping (_ token: String) -> Void) -> Void)? = nil,
        webViewLoadingErrorCallback: ((Error) -> Void)? = nil,
        eventCallbacks: [String: (_ event: [String: Any]) -> Void]? = nil,
        webViewTimeout: Double = 30.0,
        deviceToken: String = "",
        navigationBarOpaqueBackground: Bool = false,
        environment: AdaEnvironment? = nil,
        webSdk: AdaWebSdk = .legacy,
        enableProgrammaticControl: Bool = false,
        headless: Bool = false,
        identityToken: String = "",
        appUrl: String = "",
        embedVersion: String = "",
        version: String = "",
        preprodDemoToken: String = "",
        testMode: Bool = false,
        skipGreeting: Bool = false,
        theme: AdaChatTheme? = nil,
        locale: String = "",
        appUrlFallback: Bool = true,
        showFallbackOnTimeout: Bool = true,
    ) {
        self.handle = handle
        self.cluster = cluster
        self.language = language
        self.styles = styles
        self.branding = branding
        self.domain = domain
        self.greeting = greeting
        self.metafields = AdaWebHost.withReservedMetaFields(metafields)
        self.sensitiveMetafields = sensitiveMetafields
        self.openWebLinksInSafari = openWebLinksInSafari
        self.appScheme = appScheme
        self.zdChatterAuthCallback = zdChatterAuthCallback
        self.webViewLoadingErrorCallback = webViewLoadingErrorCallback
        self.eventCallbacks = eventCallbacks
        self.webViewTimeout = webViewTimeout
        hasError = false
        self.deviceToken = deviceToken
        self.navigationBarOpaqueBackground = navigationBarOpaqueBackground
        self.environment = environment
        self.webSdk = webSdk
        self.enableProgrammaticControl = enableProgrammaticControl
        self.headless = headless
        self.identityToken = identityToken
        self.appUrl = appUrl
        self.embedVersion = embedVersion
        self.version = version
        self.preprodDemoToken = preprodDemoToken
        self.testMode = testMode
        self.skipGreeting = skipGreeting
        self.theme = theme
        self.locale = locale
        self.appUrlFallback = appUrlFallback
        self.showFallbackOnTimeout = showFallbackOnTimeout

        reachability = Reachability()
        super.init()
        bridgeHandler.delegate = self

        reachability?.whenReachable = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isInOfflineMode = false
            }
        }

        reachability?.whenUnreachable = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enterOfflineMode()
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(AdaWebHost.keyboardWillHide(notification:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil,
        )

        do {
            try reachability?.startNotifier()
        } catch {
            debugPrint("Unable to start reachability notifier: \(error)")
        }

        setupWebView()
    }

    deinit {
        cancelContentRecoveryReset?()
        NotificationCenter.default.removeObserver(self)
        reachability?.stopNotifier()
    }

    func enterOfflineMode() {
        guard let webView else { return }
        isInOfflineMode = true
        guard webView.superview != nil, offlineViewController?.viewIfLoaded?.superview !== webView,
              let offline = OfflineViewController.create() else { return }
        offlineViewController = offline
        offline.retryBlock = { [weak self] in self?.returnToOnline() }
        pinSubview(offline.view, to: webView)
        reportViewVisibility()
    }

    private func pinSubview(_ subview: UIView, to container: UIView) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(subview)
        NSLayoutConstraint.activate([
            subview.topAnchor.constraint(equalTo: container.topAnchor),
            subview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            subview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }
}

public extension AdaWebHost {
    convenience init(
        handle: String,
        cluster: String = "",
        language: String = "",
        domain: String = "",
        styles: String = "",
        greeting: String = "",
        metafields: [String: Any] = [:],
        sensitiveMetafields: [String: Any] = [:],
        openWebLinksInSafari: Bool = false,
        appScheme: String = "",
        zdChatterAuthCallback: ((@escaping (_ token: String) -> Void) -> Void)? = nil,
        webViewLoadingErrorCallback: ((Error) -> Void)? = nil,
        eventCallbacks: [String: (_ event: [String: Any]) -> Void]? = nil,
        webViewTimeout: Double = 30.0,
        deviceToken: String = "",
        navigationBarOpaqueBackground: Bool = false,
        environment: AdaEnvironment? = nil,
        webSdk: AdaWebSdk = .legacy,
        enableProgrammaticControl: Bool = false,
        headless: Bool = false,
        identityToken: String = "",
        appUrl: String = "",
        embedVersion: String = "",
        version: String = "",
        preprodDemoToken: String = "",
    ) {
        self.init(
            handle: handle,
            cluster: cluster,
            language: language,
            domain: domain,
            styles: styles,
            branding: "",
            greeting: greeting,
            metafields: metafields,
            sensitiveMetafields: sensitiveMetafields,
            openWebLinksInSafari: openWebLinksInSafari,
            appScheme: appScheme,
            zdChatterAuthCallback: zdChatterAuthCallback,
            webViewLoadingErrorCallback: webViewLoadingErrorCallback,
            eventCallbacks: eventCallbacks,
            webViewTimeout: webViewTimeout,
            deviceToken: deviceToken,
            navigationBarOpaqueBackground: navigationBarOpaqueBackground,
            environment: environment,
            webSdk: webSdk,
            enableProgrammaticControl: enableProgrammaticControl,
            headless: headless,
            identityToken: identityToken,
            appUrl: appUrl,
            embedVersion: embedVersion,
            version: version,
            preprodDemoToken: preprodDemoToken,
            testMode: false,
            skipGreeting: false,
            theme: nil,
            locale: "",
            appUrlFallback: true,
            showFallbackOnTimeout: true,
        )
    }
}

// MARK: - Presentation

public extension AdaWebHost {
    /// Provide a view controller to launch web support from
    /// this will present the chat view modally
    func launchModalWebSupport(from viewController: UIViewController) {
        guard let webView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = true
        let webNavController = AdaWebHostViewController.createNavController(with: webView)
        webNavController.modalPresentationStyle = .overFullScreen
        if navigationBarOpaqueBackground {
            webNavController.modalPresentationStyle = .fullScreen
            if #available(iOS 13.0, *) {
                let navBarAppearance = UINavigationBarAppearance()
                navBarAppearance.configureWithOpaqueBackground()
                navBarAppearance.backgroundColor = UIColor(rgb: 0xF3F3F3)
                webNavController.navigationBar.standardAppearance = navBarAppearance
                webNavController.navigationBar.scrollEdgeAppearance = navBarAppearance
            }
        }
        viewController.present(webNavController, animated: true, completion: nil)
    }

    /// Provide a navigation controller to push web support onto the stack
    func launchNavWebSupport(from navController: UINavigationController) {
        guard let webView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = true
        let webController = AdaWebHostViewController.createWebController(with: webView)
        navController.pushViewController(webController, animated: true)
    }

    /// Run the web runtime without presenting any Ada UI.
    ///
    /// Attaches the WebView to `hostView` when one is supplied (keep it hidden or
    /// zero-sized), or to an internal hidden zero-sized container otherwise.
    /// Create the host with `headless: true` so the runtime suppresses its own
    /// chat UI, then drive the conversation natively: subscribe through
    /// ``eventCallbacks`` and send with ``sendMessage(_:)``.
    ///
    /// Lifecycle constraints (see `docs/headless.md`): iOS suspends the WebView's
    /// content process with the app, so there is no background execution; if the
    /// app terminates, the session rehydrates from web persistence on the next
    /// mount; tokens are never persisted natively.
    ///
    /// Messaging runtime only: the Legacy runtime has no headless mode, so the
    /// call traps on it (`precondition`, the Swift equivalent of Android's
    /// throwing `require`) instead of silently mounting the full legacy chat UI
    /// inside a hidden container. Forces ``headless`` on: a host created with
    /// `headless: false` gets its WebView rebuilt so the `headless=true` query
    /// param reaches the runtime (Android parity: `headlessLaunchSettings`
    /// normalizes the flag before the view loads).
    func launchHeadlessWebSupport(in hostView: UIView? = nil) {
        precondition(
            webSdk == .messaging,
            "[AdaWebHost] launchHeadlessWebSupport requires webSdk: .messaging — "
                + "the Legacy runtime has no headless mode.",
        )
        if !headless {
            headless = true
            setupWebView()
        }
        guard let webView else { return }

        let container: UIView
        if let hostView {
            container = hostView
        } else {
            let offscreenContainer = UIView(frame: .zero)
            offscreenContainer.isHidden = true
            headlessContainer = offscreenContainer
            container = offscreenContainer
        }

        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: webView.topAnchor),
            container.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
    }

    /// Provide a view to inject the web support into
    func launchInjectingWebSupport(into view: UIView) {
        guard let webView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: webView.topAnchor),
            view.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
    }
}
