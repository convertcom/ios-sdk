// Tests/ConvertSwiftSDKTests/ConfigFetchServiceRetryTests.swift
//
// CAP-12: `ConfigFetchService.fetchLiveConfig()` makes up to 3 attempts. It retries only a thrown
// transport error or an HTTP status of 500 to 599, and it never caches a 5xx. A status below 500
// and an undecodable 200 body are final after one request. `fetchExperienceConfig` makes one
// attempt. Each failed attempt logs one WARN through the service's existing `warn` helper.
//
// The transport is a sequenced `HTTPClient` actor defined here: it replays a scripted list of
// outcomes (a thrown `URLError` or a status plus body) and counts every request. Once the script
// is exhausted it repeats its last outcome, so a test that scripts one 503 gets a 503 on every
// attempt. The backoff sleeps are real (100 ms then 300 ms), so no test asserts on timing.

import Testing
import Foundation
import ConvertSwiftSDKCore
@testable import ConvertSwiftSDK

/// Replays a scripted sequence of transport outcomes and records every GET.
actor SequencedHTTPClient: HTTPClient {
    /// One scripted outcome of a `get`.
    enum Outcome: Sendable {
        /// `get` throws a `URLError` of this code. The error carries the failing URL in `userInfo`,
        /// as a genuine `URLSession` failure does.
        case failure(URLError.Code)
        /// `get` returns `body` with an `HTTPURLResponse` of `status`.
        case response(status: Int, body: Data)
    }

    private let script: [Outcome]
    /// Every URL the service asked for, in order.
    private(set) var requestedURLs: [URL] = []

    init(script: [Outcome]) {
        self.script = script
    }

    /// The number of GETs the service issued.
    var requestCount: Int { requestedURLs.count }

    func get(url: URL, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        let index = requestedURLs.count
        requestedURLs.append(url)
        guard let outcome = script.indices.contains(index) ? script[index] : script.last else {
            throw URLError(.badServerResponse)
        }
        switch outcome {
        case .failure(let code):
            throw Self.error(code, failingURL: url)
        case .response(let status, let body):
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ) else {
                preconditionFailure("HTTPURLResponse(statusCode:) is non-failing for a valid URL")
            }
            return (body, response)
        }
    }

    func post(url: URL, headers: [String: String], body: Data) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.unsupportedURL)
    }

    /// Builds the `URLError` a failed load surfaces: the failing URL rides in `userInfo`.
    static func error(_ code: URLError.Code, failingURL: URL) -> URLError {
        URLError(
            code,
            userInfo: [
                NSURLErrorFailingURLErrorKey: failingURL,
                NSURLErrorFailingURLStringErrorKey: failingURL.absoluteString
            ]
        )
    }
}

@Suite("ConfigFetchServiceRetry")
final class ConfigFetchServiceRetryTests {
    private static let validConfigJSON = Data(#"{"account_id":"acc-1","project":{"id":"p-1"}}"#.utf8)
    private static let validAccountId = "acc-1"

    /// The unique temp directory holding this test's cache file. Removed in `deinit`.
    private let cacheDir = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    deinit {
        try? FileManager.default.removeItem(at: cacheDir)
    }

    private struct SUT {
        let service: ConfigFetchService
        let httpClient: SequencedHTTPClient
        let fileStore: CoordinatedFileStore
        let cacheURL: URL
        let logger: MockLogger
    }

    private func makeSUT(script: [SequencedHTTPClient.Outcome], debugToken: String? = nil) -> SUT {
        let cacheURL = cacheDir.appendingPathComponent("config-cache.json")
        let httpClient = SequencedHTTPClient(script: script)
        let fileStore = CoordinatedFileStore()
        let logger = MockLogger()
        let service = ConfigFetchService(
            httpClient: httpClient,
            fileStore: fileStore,
            configuration: ConvertConfiguration(sdkKey: "sk_test_abc", debugToken: debugToken),
            logger: logger,
            cacheURL: cacheURL
        )
        return SUT(
            service: service,
            httpClient: httpClient,
            fileStore: fileStore,
            cacheURL: cacheURL,
            logger: logger
        )
    }

    // MARK: - Retried failures

    @Test("a thrown URLError then a 503 are retried and the third attempt's config is returned")
    func urlErrorThen503ThenConfig() async throws {
        let sut = makeSUT(script: [
            .failure(.notConnectedToInternet),
            .response(status: 503, body: Data()),
            .response(status: 200, body: Self.validConfigJSON)
        ])

        let config = await sut.service.fetchLiveConfig()

        let decoded = try #require(config, "the third attempt answered 200 with a config")
        #expect(decoded.accountId == Self.validAccountId)
        #expect(await sut.httpClient.requestCount == 3)
        let entries = sut.logger.entries()
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.level == .warn })
        #expect(entries.allSatisfy { $0.type == "ConfigFetchService" && $0.method == "fetchLiveConfig" })
        #expect(entries.contains { $0.level > .warn } == false)
    }

    @Test("a 503 with a JSON object body on every request returns nil after 3 requests and never caches")
    func persistent503ReturnsNilAndDoesNotCache() async {
        let sut = makeSUT(script: [.response(status: 503, body: Self.validConfigJSON)])

        let config = await sut.service.fetchLiveConfig()

        #expect(config == nil)
        #expect(await sut.httpClient.requestCount == 3)
        #expect(sut.logger.entries().filter { $0.level == .warn }.count == 3)
        await #expect(throws: (any Error).self) {
            _ = try await sut.fileStore.read(from: sut.cacheURL)
        }
    }

    // MARK: - Final outcomes

    @Test("a 404 with a JSON object body is final: one request, the body decoded as before")
    func status404IsFinal() async throws {
        let sut = makeSUT(script: [.response(status: 404, body: Self.validConfigJSON)])

        let config = await sut.service.fetchLiveConfig()

        let decoded = try #require(config, "a status below 500 is handled as today: the body decodes")
        #expect(decoded.accountId == Self.validAccountId)
        #expect(await sut.httpClient.requestCount == 1)
        let onDisk = try await sut.fileStore.read(from: sut.cacheURL)
        #expect(onDisk == Self.validConfigJSON)
    }

    @Test("a 200 with a body that is not valid JSON is final: nil after one request")
    func status200InvalidJSONIsFinal() async {
        let sut = makeSUT(script: [.response(status: 200, body: Data("not json {".utf8))])

        let config = await sut.service.fetchLiveConfig()

        #expect(config == nil)
        #expect(await sut.httpClient.requestCount == 1)
    }

    @Test("fetchExperienceConfig makes one request on a 503 and still ignores the status")
    func experienceConfig503IsSingleRequest() async {
        let sut = makeSUT(script: [.response(status: 503, body: Self.validConfigJSON)])

        let config = await sut.service.fetchExperienceConfig(experienceId: "exp-1")

        #expect(await sut.httpClient.requestCount == 1)
        #expect(config?.accountId == Self.validAccountId)
    }

    // MARK: - Token hygiene

    @Test("no log line holds the debugToken across two failed attempts and a third that succeeds")
    func debugTokenIsNotLogged() async throws {
        let token = "qa-secret-token-xyz"
        let sut = makeSUT(
            script: [
                .failure(.timedOut),
                .response(status: 503, body: Data()),
                .response(status: 200, body: Self.validConfigJSON)
            ],
            debugToken: token
        )

        let config = await sut.service.fetchLiveConfig()

        #expect(config != nil, "the third attempt answered 200 with a config")
        #expect(await sut.httpClient.requestCount == 3)
        // Positive control: the failing request URL carries the token, and so does the raw error
        // text, so an unredacted log line would hold it.
        let requestedURL = try #require(await sut.httpClient.requestedURLs.first)
        #expect(requestedURL.absoluteString.contains(token))
        let rawError = SequencedHTTPClient.error(.timedOut, failingURL: requestedURL)
        #expect(String(describing: rawError).contains(token))
        let entries = sut.logger.entries()
        #expect(entries.isEmpty == false, "the failed attempts must have logged something")
        for entry in entries {
            #expect(entry.message.contains(token) == false)
            #expect(entry.method.contains(token) == false)
            #expect(entry.type.contains(token) == false)
        }
    }
}
