import Foundation
import XCTest
@testable import ReconDaemon

final class HTTPTests: XCTestCase {
    func testParserWaitsForRequestTerminator() {
        let bytes = Data("GET /health HTTP/1.1\r\nHost: localhost\r\n".utf8)
        guard case .needMore = HTTPParser.parse(bytes) else {
            return XCTFail("incomplete header should request more bytes")
        }
    }

    func testParserDecodesMethodPathQueryAndHeaders() {
        let bytes = Data(
            "GET /jobs/abc?since=17 HTTP/1.1\r\nHost: localhost\r\nX-Trace: test\r\n\r\n".utf8
        )
        guard case .request(let request) = HTTPParser.parse(bytes) else {
            return XCTFail("complete request should parse")
        }
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/jobs/abc")
        XCTAssertEqual(request.queryParam("since"), "17")
        XCTAssertEqual(request.header("X-Trace"), "test")
    }

    func testParserWaitsForTheDeclaredBodyLength() {
        let partial = Data(
            "POST /jobs HTTP/1.1\r\nContent-Length: 4\r\n\r\nab".utf8
        )
        guard case .needMore = HTTPParser.parse(partial) else {
            return XCTFail("short body should request more bytes")
        }
        let complete = Data(
            "POST /jobs HTTP/1.1\r\nContent-Length: 4\r\n\r\nabcd".utf8
        )
        guard case .request(let request) = HTTPParser.parse(complete) else {
            return XCTFail("complete body should parse")
        }
        XCTAssertEqual(request.body, Data("abcd".utf8))
    }

    func testParserRejectsOversizedHeadersAndBodies() {
        let header = Data(repeating: 0x61, count: 64 * 1024 + 1)
        guard case .bad("header too large") = HTTPParser.parse(header) else {
            return XCTFail("oversized unterminated header should be rejected")
        }
        let body = Data(
            "POST /jobs HTTP/1.1\r\nContent-Length: \(HTTPParser.maxBody + 1)\r\n\r\n".utf8
        )
        guard case .bad("body too large") = HTTPParser.parse(body) else {
            return XCTFail("oversized body should be rejected")
        }
    }

    func testResponseSerializesStatusHeadersAndBody() {
        let response = HTTPResponse(
            status: 202,
            contentType: "application/json",
            headers: ["X-Test": "yes"],
            body: Data("{}".utf8)
        )
        let serialized = String(data: response.serialized, encoding: .utf8)!
        XCTAssertTrue(serialized.hasPrefix("HTTP/1.1 202 Accepted\r\n"))
        XCTAssertTrue(serialized.contains("Content-Length: 2\r\n"))
        XCTAssertTrue(serialized.contains("X-Test: yes\r\n"))
        XCTAssertTrue(serialized.hasSuffix("\r\n\r\n{}"))
    }

    func testHealthIsOpenWhenBearerAuthenticationIsEnabled() {
        let api = API(manager: JobManager(), token: "secret")
        let response = api.handle(
            HTTPRequest(method: "GET", path: "/health", query: [:], headers: [:], body: Data())
        )
        XCTAssertEqual(response.status, 200)
    }

    func testOtherEndpointsRequireTheConfiguredBearerToken() {
        let api = API(manager: JobManager(), token: "secret")
        let request = HTTPRequest(
            method: "GET",
            path: "/status",
            query: [:],
            headers: [:],
            body: Data()
        )
        XCTAssertEqual(api.handle(request).status, 401)

        var authenticated = request
        authenticated.headers["authorization"] = "Bearer secret"
        XCTAssertEqual(api.handle(authenticated).status, 200)
    }

    func testOptionsRequestAdvertisesCorsMethodsAndHeaders() {
        let api = API(manager: JobManager(), token: "secret")
        let response = api.handle(
            HTTPRequest(method: "OPTIONS", path: "/jobs", query: [:], headers: [:], body: Data())
        )
        XCTAssertEqual(response.status, 204)
        XCTAssertEqual(response.headers["Access-Control-Allow-Methods"], "GET, POST, DELETE, OPTIONS")
        XCTAssertEqual(response.headers["Access-Control-Allow-Headers"], "Authorization, Content-Type")
    }

    func testHttpServerReturnsAResponseToARealLoopbackRequest() async throws {
        let port: UInt16 = 18733
        let api = API(manager: JobManager())
        let server = try HTTPServer(host: "127.0.0.1", port: port, handler: api.handle)
        server.start()
        defer { server.stop() }

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 2
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Bool]
        XCTAssertEqual(json?["ok"], true)
    }
}
