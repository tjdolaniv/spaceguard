import XCTest
@testable import SpaceGuard

final class NtfyTests: XCTestCase {
    private let config = NtfyConfig(server: "https://ntfy.sh", topic: "spaceguard-abc123", token: nil)
    private let alert = Alert(title: "Disk space low: 18 GB left", body: "12 GB can be cleaned.", priority: 4, tags: ["warning"])

    private func json(_ r: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: r.httpBody ?? Data())) as? [String: Any] ?? [:]
    }

    func testRequestIsAJSONPostToTheServerRoot() throws {
        let r = try XCTUnwrap(NtfyClient.request(config, alert))
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.url?.absoluteString, "https://ntfy.sh/")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = json(r)
        XCTAssertEqual(body["topic"] as? String, "spaceguard-abc123")
        XCTAssertEqual(body["title"] as? String, alert.title)
        XCTAssertEqual(body["message"] as? String, alert.body)
        XCTAssertEqual(body["priority"] as? Int, 4)
        XCTAssertEqual(body["tags"] as? [String], ["warning"])
    }

    func testTrailingSlashesOnTheServerAreIgnored() throws {
        var c = config
        c.server = "https://ntfy.example.com//"
        XCTAssertEqual(NtfyClient.request(c, alert)?.url?.absoluteString, "https://ntfy.example.com/")
    }

    func testBearerTokenIsSentOnlyWhenSet() throws {
        XCTAssertNil(try XCTUnwrap(NtfyClient.request(config, alert)).value(forHTTPHeaderField: "Authorization"))
        var c = config
        c.token = ""
        XCTAssertNil(try XCTUnwrap(NtfyClient.request(c, alert)).value(forHTTPHeaderField: "Authorization"))
        c.token = "tk_secret"
        XCTAssertEqual(try XCTUnwrap(NtfyClient.request(c, alert)).value(forHTTPHeaderField: "Authorization"), "Bearer tk_secret")
    }

    func testInvalidConfigsProduceNoRequest() {
        for (server, topic) in [("", "t"), ("ftp://ntfy.sh", "t"), ("not a url", "t"), ("https://ntfy.sh", ""), ("https://ntfy.sh", "has space"), ("https://ntfy.sh", "a/b")] {
            XCTAssertNil(NtfyClient.request(NtfyConfig(server: server, topic: topic, token: nil), alert), "\(server) | \(topic)")
        }
    }

    func testHTTPServerIsAllowedForSelfHosting() {
        XCTAssertNotNil(NtfyClient.request(NtfyConfig(server: "http://nas.local:8080", topic: "t", token: nil), alert))
    }

    func testSendSucceedsOn2xx() async {
        let client = NtfyClient { req in (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
        let result = await client.send(alert, to: config)
        XCTAssertNil(result.failureValue)
        if case .failure = result { XCTFail("expected success") }
    }

    func testSendReportsHTTPErrors() async {
        let client = NtfyClient { req in (Data(), HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!) }
        let result = await client.send(alert, to: config)
        XCTAssertEqual(result.failureValue, .http(403))
    }

    func testSendReportsTransportErrors() async {
        let client = NtfyClient { _ in throw URLError(.notConnectedToInternet) }
        let result = await client.send(alert, to: config)
        guard case .failure(.transport) = result else { return XCTFail("expected a transport failure, got \(result)") }
    }

    func testSendRejectsInvalidConfigWithoutCallingTheNetwork() async {
        let client = NtfyClient { _ in XCTFail("must not be called"); throw URLError(.badURL) }
        let result = await client.send(alert, to: NtfyConfig(server: "", topic: "", token: nil))
        XCTAssertEqual(result.failureValue, .invalidConfig)
    }
}

private extension Result {
    var failureValue: Failure? { if case .failure(let e) = self { return e } else { return nil } }
}
