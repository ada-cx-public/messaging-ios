//
//  BridgeRequestTests.swift
//  AdaMessagingTests
//
//  Unit tests for the curated request/response bridge (EXP-1225): native issues
//  an `ada.request`, the runtime answers with exactly one `sdk.response`, and the
//  reply is correlated by `requestId` and bound to the requesting document.
//

@testable import AdaMessaging
import Foundation
import Testing
import WebKit

// ---------------------------------------------------------------------------

// MARK: - Helpers

// ---------------------------------------------------------------------------

/// Decodes the JSON command native injected through the `__ADA_BRIDGE_DISPATCH__`
/// template, undoing the template-literal escaping so the command dict is
/// inspectable.
@MainActor
func dispatchedCommand(from script: String) throws -> [String: Any] {
    let openMarker = "window.__ADA_BRIDGE_DISPATCH__(`"
    let closeMarker = "`)}true;"
    let start = try #require(script.range(of: openMarker))
    let end = try #require(script.range(of: closeMarker, range: start.upperBound ..< script.endIndex))
    let escaped = String(script[start.upperBound ..< end.lowerBound])
    let json = escaped
        .replacingOccurrences(of: "\\${", with: "${")
        .replacingOccurrences(of: "\\`", with: "`")
        .replacingOccurrences(of: "\\\\", with: "\\")
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
    return try #require(object as? [String: Any])
}

@MainActor
private func requestId(from webView: ScriptCapturingWebView) throws -> String {
    let script = try #require(webView.capturedScripts.first { $0.contains("ada.request") })
    let command = try dispatchedCommand(from: script)
    return try #require(command["requestId"] as? String)
}

// ---------------------------------------------------------------------------

// MARK: - AdaBridgeHandlerRequestTests

// ---------------------------------------------------------------------------

@MainActor
struct AdaBridgeHandlerRequestTests {
    @MainActor
    private final class Fixture {
        let handler: AdaBridgeHandler
        let webView: ScriptCapturingWebView
        var fireTimeout: (() -> Void)?

        init() {
            handler = AdaBridgeHandler(
                userDefaults: UserDefaults(suiteName: "com.ada.bridge.request.\(UUID().uuidString)")!,
            )
            handler.trustedOrigin = "https://messaging-assets.ada.support"
            handler.trustedDocumentUrl = "https://messaging-assets.ada.support/sdk/webview.html"
            webView = ScriptCapturingWebView()
        }

        /// Captures the timeout fire block instead of scheduling a real timer, so
        /// the timeout path is driven synchronously.
        func captureTimeout() {
            handler.bridgeRequestTimeoutRunner = { [weak self] _, work in
                self?.fireTimeout = work
            }
        }
    }

    @Test
    func `sendBridgeRequest injects an ada.request carrying the method and a string requestId`() throws {
        let fixture = Fixture()

        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { _ in }

        let command = try dispatchedCommand(from: #require(fixture.webView.capturedScripts.first))
        #expect(command["type"] as? String == "ada.request")
        #expect(command["method"] as? String == "getInfo")
        #expect((command["requestId"] as? String)?.isEmpty == false)
    }

    @Test(arguments: [false, true])
    func `triggerPlaybook preserves acceptance and refusal`(refused: Bool) throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(
            method: "triggerPlaybook",
            params: ["playbookId": "507f1f77bcf86cd799439011"],
            to: fixture.webView,
        ) { results.append($0) }
        let command = try dispatchedCommand(from: #require(fixture.webView.capturedScripts.first))
        #expect(command["type"] as? String == "ada.request")
        #expect(command["method"] as? String == "triggerPlaybook")
        let id = try #require(command["requestId"] as? String)
        var reply: [String: Any] = ["type": "sdk.response", "requestId": id, "generation": 1]
        if refused {
            reply["error"] = "triggerPlaybook rejected: playbook_running"
        } else {
            reply["result"] = NSNull()
        }
        fixture.handler.handleBridgeMessage(reply)
        #expect(results.count == 1)
        switch try #require(results.first) {
        case let .failure(reason):
            #expect(refused)
            #expect(reason == "triggerPlaybook rejected: playbook_running")
        case let .success(value):
            #expect(!refused)
            #expect(value == nil)
        case .unsupported:
            Issue.record("expected acceptance or refusal")
        }
    }

    @Test
    func `params ride the request`() throws {
        let fixture = Fixture()

        fixture.handler.sendBridgeRequest(
            method: "triggerAnswer",
            params: ["answerId": "answer-42"],
            to: fixture.webView,
        ) { _ in }

        let command = try dispatchedCommand(from: #require(fixture.webView.capturedScripts.first))
        let params = try #require(command["params"] as? [String: Any])
        #expect(params["answerId"] as? String == "answer-42")
    }

    @Test
    func `a matching response settles the completion with the result`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage([
            "type": "sdk.response",
            "requestId": id,
            "generation": 1,
            "result": ["isChatOpen": true],
        ])

        #expect(results.count == 1)
        guard case let .success(value) = try #require(results.first) else {
            Issue.record("expected success")
            return
        }
        #expect((value as? [String: Any])?["isChatOpen"] as? Bool == true)
    }

    @Test
    func `an unsupported reply settles unsupported`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler
            .sendBridgeRequest(method: "getMessages", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "unsupported": true])

        guard case .unsupported = try #require(results.first) else {
            Issue.record("expected unsupported")
            return
        }
    }

    @Test
    func `an error reply settles failure`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "triggerAnswer", params: ["answerId": "x"], to: fixture.webView) {
            results.append($0)
        }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage([
            "type": "sdk.response",
            "requestId": id,
            "error": "boom",
        ])

        guard case let .failure(message) = try #require(results.first) else {
            Issue.record("expected failure")
            return
        }
        #expect(message == "boom")
    }

    @Test
    func `a null result settles success with nil`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "open", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "result": NSNull()])

        guard case let .success(value) = try #require(results.first) else {
            Issue.record("expected success")
            return
        }
        #expect(value == nil)
    }

    @Test
    func `a response with no outcome settles as a malformed failure`() throws {
        // None of result/error/unsupported. A success always carries an explicit `result`
        // key (`result: null` for a void resolve), so a no-outcome envelope is malformed and
        // must reject rather than resolve a fabricated nil.
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler
            .sendBridgeRequest(method: "getConversation", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "generation": 1])

        guard case let .failure(message) = try #require(results.first) else {
            Issue.record("expected failure")
            return
        }
        #expect(message == "Malformed bridge response")
    }

    /// The value-keyed reject arms: a non-string `error` (`as? String` nil) or a coerced-string
    /// `unsupported` (`as? Bool == true` false) is not an outcome, so with no `result` key both
    /// fall through to the malformed reject. Pins the `as? String` / `as? Bool` keying that makes
    /// the three platforms agree; a presence-keyed rewrite (`keys.contains("error")`) would pass
    /// the other iOS cases but diverge from Android and RN here.
    @Test
    func `a non-string error with no result settles as a malformed failure`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler
            .sendBridgeRequest(method: "getConversation", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "error": NSNull()])

        guard case let .failure(message) = try #require(results.first) else {
            Issue.record("expected failure")
            return
        }
        #expect(message == "Malformed bridge response")
    }

    @Test
    func `a coerced-string unsupported with no result settles as a malformed failure`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler
            .sendBridgeRequest(method: "getConversation", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "unsupported": "true"])

        guard case let .failure(message) = try #require(results.first) else {
            Issue.record("expected failure")
            return
        }
        #expect(message == "Malformed bridge response")
    }

    /// Outcome precedence: a non-string `error` or a coerced-string `unsupported` that also
    /// carries a `result` settles success (the result branch), because the error/unsupported
    /// branches key on the value type. Pins the same precedence Android and RN pin behaviorally.
    @Test
    func `a non-string error alongside a result settles success`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage([
            "type": "sdk.response",
            "requestId": id,
            "error": NSNull(),
            "result": "ok",
        ])

        guard case let .success(value) = try #require(results.first) else {
            Issue.record("expected success")
            return
        }
        #expect(value as? String == "ok")
    }

    @Test
    func `a coerced-string unsupported alongside a result settles success`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage([
            "type": "sdk.response",
            "requestId": id,
            "unsupported": "true",
            "result": "ok",
        ])

        guard case let .success(value) = try #require(results.first) else {
            Issue.record("expected success")
            return
        }
        #expect(value as? String == "ok")
    }

    /// A reply whose `requestId` matches nothing outstanding must not invent a
    /// callback or crash — the request registry is the only thing that can settle
    /// a caller.
    @Test
    func `a reply with an unknown request id is dropped`() {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": "not-a-real-id", "result": 1])

        #expect(results.isEmpty)
    }

    /// The reply is bound to the document the request was accepted into. A reply
    /// arriving after a same-origin document replaced the frame redeems a
    /// different ticket, so it is not delivered as this request's answer.
    @Test
    func `a reply after the document changed settles failure`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.webView.documentUrl = URL(string: "https://messaging-assets.ada.support/sdk/webview.html?handle=other")
        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "result": ["a": 1]])

        guard case .failure = try #require(results.first) else {
            Issue.record("expected failure for a departed document")
            return
        }
    }

    @Test
    func `sendBridgeRequest with no live runtime document settles failure at once`() throws {
        let fixture = Fixture()
        fixture.webView.documentUrl = URL(string: "https://attacker.example/sdk/webview.html")
        var results: [AdaBridgeRequestResult] = []

        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }

        #expect(fixture.webView.capturedScripts.isEmpty)
        guard case .failure = try #require(results.first) else {
            Issue.record("expected failure with no live document")
            return
        }
    }

    @Test
    func `triggerPlaybook timeout exceeds the web runtime budget`() throws {
        let fixture = Fixture()
        var timeout: TimeInterval?
        fixture.handler.bridgeRequestTimeoutRunner = { delay, _ in timeout = delay }

        fixture.handler.sendBridgeRequest(method: "triggerPlaybook", params: nil, to: fixture.webView) { _ in }

        #expect(try #require(timeout) > 120)
        #expect(timeout == 125)
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { _ in }
        #expect(timeout == 35)
    }

    @Test
    func `the native timeout settles failure and a late reply is then dropped`() throws {
        let fixture = Fixture()
        fixture.captureTimeout()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        // Bind before calling: `try #require(...)()` (invoking the unwrapped value
        // inline) crashes swift-frontend's type checker (Xcode 26.6).
        let fireTimeout = try #require(fixture.fireTimeout)
        fireTimeout()
        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "result": 1])

        #expect(results.count == 1)
        guard case .failure = try #require(results.first) else {
            Issue.record("expected failure from the timeout")
            return
        }
    }

    @Test
    func `cancelPendingBridgeRequests settles every outstanding request as failure`() throws {
        let fixture = Fixture()
        var firstResults: [AdaBridgeRequestResult] = []
        var secondResults: [AdaBridgeRequestResult] = []
        fixture.handler
            .sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { firstResults.append($0) }
        fixture.handler
            .sendBridgeRequest(method: "isOpen", params: nil, to: fixture.webView) { secondResults.append($0) }

        fixture.handler.cancelPendingBridgeRequests()

        guard case .failure = try #require(firstResults.first) else {
            Issue.record("expected failure")
            return
        }
        guard case .failure = try #require(secondResults.first) else {
            Issue.record("expected failure")
            return
        }
    }

    /// The runtime posts exactly one `sdk.response`, but a duplicate must not
    /// settle a caller twice.
    @Test
    func `a duplicate reply is ignored`() throws {
        let fixture = Fixture()
        var results: [AdaBridgeRequestResult] = []
        fixture.handler.sendBridgeRequest(method: "getInfo", params: nil, to: fixture.webView) { results.append($0) }
        let id = try requestId(from: fixture.webView)

        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "result": 1])
        fixture.handler.handleBridgeMessage(["type": "sdk.response", "requestId": id, "result": 2])

        #expect(results.count == 1)
    }
}

// ---------------------------------------------------------------------------

// MARK: - AdaWebHostBridgeRequestTests

// ---------------------------------------------------------------------------

@MainActor
struct AdaWebHostBridgeRequestTests {
    private static func messagingHost() -> (AdaWebHost, ScriptCapturingWebView) {
        let host = AdaWebHost(handle: "ada-example", environment: .production, webSdk: .messaging)
        let webView = ScriptCapturingWebView.mounted(on: host)
        return (host, webView)
    }

    @Test
    func `getInfo queues until ready then dispatches an ada.request`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = false

        host.getInfo { _ in }
        #expect(webView.capturedScripts.isEmpty)

        host.webHostLoaded = true

        let command =
            try dispatchedCommand(from: #require(webView.capturedScripts.first { $0.contains("ada.request") }))
        #expect(command["method"] as? String == "getInfo")
    }

    @Test
    func `open dispatches an ada.request with the open method`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = true

        host.open()

        let command =
            try dispatchedCommand(from: #require(webView.capturedScripts.first { $0.contains("ada.request") }))
        #expect(command["method"] as? String == "open")
    }

    @Test
    func `setTheme sends the theme param`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = true

        host.setTheme(.dark)

        let command =
            try dispatchedCommand(from: #require(webView.capturedScripts.first { $0.contains("ada.request") }))
        #expect(command["method"] as? String == "setTheme")
        #expect((command["params"] as? [String: Any])?["theme"] as? String == "dark")
    }

    @Test
    func `triggerProactive sends the message key and params`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = true
        host.triggerProactive(messageKey: "promo", params: ["campaign": "spring"])

        let command =
            try dispatchedCommand(from: #require(webView.capturedScripts.first { $0.contains("ada.request") }))
        let params = try #require(command["params"] as? [String: Any])
        #expect(params["messageKey"] as? String == "promo")
        #expect((params["params"] as? [String: Any])?["campaign"] as? String == "spring")
    }

    @Test
    func `releasing a messaging host dismisses its outstanding delivery on the main actor`() async {
        let data = ["campaignKey": "help", "deliveryId": "first-help"]
        var dismissals: [[String: String]] = []
        weak var releasedHost: AdaWebHost?
        autoreleasepool {
            let host = Self.messagingHost().0
            releasedHost = host
            host.addEventCallback("ada:campaigns:dismissed") { event in
                MainActor.assumeIsolated {
                    if let payload = event["data"] as? [String: String] { dismissals.append(payload) }
                }
            }
            host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: data)
        }
        #expect(releasedHost == nil)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(dismissals == [data])
    }

    private let campaign = ["campaignKey": "help", "deliveryId": "first-help"]

    @MainActor
    private final class CampaignHost {
        let host: AdaWebHost
        let webView: ScriptCapturingWebView
        var dismissals: [[String: String]] = []

        init() {
            (host, webView) = AdaWebHostBridgeRequestTests.messagingHost()
            host.webHostLoaded = true
            host.addEventCallback("ada:campaigns:dismissed") { [weak self] event in
                if let payload = event["data"] as? [String: String] { self?.dismissals.append(payload) }
            }
        }
    }

    @Test(arguments: ["commit", "process", "replacement"])
    func `document loss retires the displayed campaign once`(boundary: String) {
        let fixture = CampaignHost()
        let host = fixture.host
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        switch boundary {
        case "process": host.webViewWebContentProcessDidTerminate(fixture.webView)
        case "commit": host.webView(fixture.webView, didCommit: nil)
        default: host.setupWebView()
        }
        #expect(fixture.dismissals == [campaign])
        host.teardownWebView()
        #expect(fixture.dismissals == [campaign])
    }

    @Test
    func `a late shown after a same URL commit leaves the new delivery displayed`() throws {
        let fixture = CampaignHost()
        let host = fixture.host
        func trigger() throws -> Int? {
            host.triggerProactive(messageKey: "help")
            let script = try #require(fixture.webView.capturedScripts.last { $0.contains("ada.request") })
            return try dispatchedCommand(from: script)["campaignGeneration"] as? Int
        }
        func show(_ data: [String: String], generation: Int?) {
            var message: [String: Any] = ["type": "sdk.event", "key": "ada:campaigns:shown", "data": data]
            message["campaignGeneration"] = generation
            host.bridgeHandler.handleBridgeMessage(message)
        }
        let old = try trigger()
        host.webView(fixture.webView, didCommit: nil)
        let current = try trigger()
        let late = ["campaignKey": "help", "deliveryId": "late"]
        var events: [String] = []
        host.addSdkEventCallback { key, _ in events.append(key) }
        show(campaign, generation: current)
        show(late, generation: old)
        #expect(events == ["ada:campaigns:shown"])
        host.teardownWebView()
        #expect(fixture.dismissals == [campaign])
    }

    @Test
    func `accepted engagement consumes the delivery`() throws {
        let fixture = CampaignHost()
        let host = fixture.host
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        var result: AdaBridgeRequestResult?
        host.engageCampaign(deliveryId: "first-help") { result = $0 }
        host.bridgeHandler.handleBridgeMessage([
            "type": "sdk.response", "requestId": try requestId(from: fixture.webView), "result": NSNull(),
        ])
        guard case .success(nil) = try #require(result) else {
            Issue.record("Expected a successful engagement")
            return
        }
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:dismissed", data: campaign)
        host.teardownWebView()
        #expect(fixture.dismissals.isEmpty)
    }

    @Test
    func `rejected engagement keeps the delivery until dismissal`() throws {
        let fixture = CampaignHost()
        let host = fixture.host
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        let error = "No proactive message is pending"
        var result: AdaBridgeRequestResult?
        host.engageCampaign(deliveryId: "first-help") { result = $0 }
        host.bridgeHandler.handleBridgeMessage([
            "type": "sdk.response", "requestId": try requestId(from: fixture.webView), "error": error,
        ])
        guard case let .failure(message) = try #require(result) else {
            Issue.record("Expected engagement to fail")
            return
        }
        #expect(message == error)
        #expect(fixture.dismissals.isEmpty)
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:dismissed", data: campaign)
        host.teardownWebView()
        #expect(fixture.dismissals == [campaign])
    }

    @Test
    func `closing the named delivery forwards one dismissal`() throws {
        let fixture = CampaignHost()
        let host = fixture.host
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        host.closeCampaign(deliveryId: "first-help")
        let script = try #require(fixture.webView.capturedScripts.first { $0.contains("ada.request") })
        let command = try dispatchedCommand(from: script)
        #expect(command["method"] as? String == "closeCampaign")
        #expect(command["params"] as? [String: String] == ["deliveryId": "first-help"])
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:dismissed", data: campaign)
        host.teardownWebView()
        #expect(fixture.dismissals == [campaign])
    }

    @Test
    func `a stale dismissal leaves the current delivery displayed`() {
        let fixture = CampaignHost()
        let host = fixture.host
        let previous = ["campaignKey": "help", "deliveryId": "previous-help"]
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: previous)
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:dismissed", data: previous)
        #expect(fixture.dismissals.isEmpty)
        host.teardownWebView()
        #expect(fixture.dismissals == [campaign])
    }

    @Test
    func `replacing a document without a campaign preserves dismissal for the next delivery`() {
        let fixture = CampaignHost()
        let host = fixture.host
        host.setupWebView()
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        host.teardownWebView()
        #expect(fixture.dismissals == [campaign])
    }

    @Test
    func `teardown inside shown delivers shown before dismissal to later listeners`() {
        let fixture = CampaignHost()
        let host = fixture.host
        host.addSdkEventCallback { [weak host] key, _ in
            if key == "ada:campaigns:shown" { host?.teardownWebView() }
        }
        var observed: [String] = []
        host.addEventCallback { event in
            if let key = event["event_name"] as? String { observed.append(key) }
        }
        host.adaBridge(host.bridgeHandler, didReceiveEvent: "ada:campaigns:shown", data: campaign)
        #expect(observed == ["ada:campaigns:shown", "ada:campaigns:dismissed"])
    }

    @Test(arguments: [nil, "delivery-a"] as [String?])
    func `engageCampaign waits for readiness and completes on the runtime reply`(deliveryId: String?) throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = false
        var result: AdaBridgeRequestResult?
        host.engageCampaign(deliveryId: deliveryId) { result = $0 }
        #expect(webView.capturedScripts.isEmpty)

        host.webHostLoaded = true
        let script = try #require(webView.capturedScripts.first { $0.contains("ada.request") })
        let command = try dispatchedCommand(from: script)
        #expect(command["method"] as? String == "engageCampaign")
        if let deliveryId {
            #expect(command["params"] as? [String: String] == ["deliveryId": deliveryId])
        } else {
            #expect(command["params"] == nil)
        }
        #expect(result == nil)
        host.bridgeHandler.handleBridgeMessage([
            "type": "sdk.response", "requestId": try #require(command["requestId"]), "result": NSNull(),
        ])
        guard case .success(nil) = try #require(result) else {
            Issue.record("Expected a successful engagement")
            return
        }
    }

    @Test
    func `engageCampaign reports unsupported when the runtime does not recognize the method`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = true
        var result: AdaBridgeRequestResult?
        host.engageCampaign { result = $0 }
        host.bridgeHandler.handleBridgeMessage([
            "type": "sdk.response", "requestId": try requestId(from: webView),
            "error": "Unknown bridge method: engageCampaign",
        ])
        guard case .unsupported = try #require(result) else {
            Issue.record("Expected unsupported")
            return
        }
    }

    /// The full host round-trip: a queued read reaches the runtime after ready and
    /// its reply settles the caller's completion.
    @Test
    func `a host read settles once the runtime replies`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = true
        var results: [AdaBridgeRequestResult] = []

        host.getInfo { results.append($0) }
        let id = try requestId(from: webView)
        host.bridgeHandler.handleBridgeMessage([
            "type": "sdk.response",
            "requestId": id,
            "result": ["botName": "Ada"],
        ])

        guard case let .success(value) = try #require(results.first) else {
            Issue.record("expected success")
            return
        }
        #expect((value as? [String: Any])?["botName"] as? String == "Ada")
    }

    /// The legacy remote host page runs embed-2 with no correlated response
    /// channel, so a curated request there answers `unsupported` rather than
    /// injecting a request nothing can reply to.
    @Test
    func `the legacy remote runtime answers curated requests unsupported`() throws {
        let host = AdaWebHost(handle: "ada-example", environment: .production, webSdk: .legacy)
        var results: [AdaBridgeRequestResult] = []

        host.getInfo { results.append($0) }

        guard case .unsupported = try #require(results.first) else {
            Issue.record("expected unsupported on the legacy remote runtime")
            return
        }
    }

    /// The navigation-delegate half of the cross-SDK "settle outstanding requests
    /// when the document is replaced" contract: committing a new main-frame document
    /// fails the request issued into the previous one, so the host callback resolves
    /// immediately instead of stranding for the full 35s timeout. Deleting the
    /// `didCommit` override leaves this failing.
    @Test
    func `committing a new document settles an outstanding request as failure`() throws {
        let (host, webView) = Self.messagingHost()
        host.webHostLoaded = true
        var results: [AdaBridgeRequestResult] = []

        host.getInfo { results.append($0) }
        _ = try requestId(from: webView)
        #expect(results.isEmpty)

        host.webView(webView, didCommit: nil)

        guard case .failure = try #require(results.first) else {
            Issue.record("expected failure once the document was replaced")
            return
        }
    }
}
