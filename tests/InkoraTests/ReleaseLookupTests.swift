import XCTest

private final class ReleaseURLProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var fixture: [String: Data] = [:]
  static func configure(_ responses: [String: Data]) {
    lock.lock()
    defer { lock.unlock() }
    fixture = responses
  }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.lock.lock()
    let data = Self.fixture[request.url!.absoluteString]
    Self.lock.unlock()
    guard let data else {
      client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      return
    }
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!, statusCode: 200,
        httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class ReleaseLookupTests: XCTestCase {
  private func historicalProvenance(_ beta: Int) throws -> Data {
    let path = "Fixtures/beta\(beta)-public-provenance.json"
    let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent(path)
    let repository = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appendingPathComponent("tests/InkoraTests/" + path)
    return try Data(
      contentsOf: FileManager.default.fileExists(atPath: local.path) ? local : repository)
  }

  private var historicalURLs: Set<String> {
    Set(
      ["zip", "dmg"].map {
        "https://github.com/huruizhi/Inkora/releases/download/v0.1.0-beta.1/Inkora-0.1.0-beta.1-unsigned-universal.\($0)"
      })
  }

  func testHistoricalBeta1RejectsChangedBytesChannelAndMissingAssets() throws {
    let original = try historicalProvenance(1)
    XCTAssertEqual(
      try ReleaseLookup.build(
        metadata: original, tag: "v0.1.0-beta.1",
        prerelease: true, assetURLs: historicalURLs), 3)
    for bytes in [original + Data(" ".utf8), Data("{}".utf8)] {
      XCTAssertThrowsError(
        try ReleaseLookup.build(
          metadata: bytes, tag: "v0.1.0-beta.1",
          prerelease: true, assetURLs: historicalURLs))
    }
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: original, tag: "v0.1.0-beta.1",
        prerelease: false, assetURLs: historicalURLs))
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: original, tag: "v0.1.0-beta.1",
        prerelease: true, assetURLs: []))
  }

  func testNewBuildThenActualHistoricalBeta1ThroughPublicLookup() async throws {
    let tag = "v0.1.0-beta.3"
    let base = "https://github.com/huruizhi/Darter/releases/download/"
    let beta1Base = "https://github.com/huruizhi/Inkora/releases/download/v0.1.0-beta.1/"
    let zip = base + tag + "/Darter.zip"
    let manifest: [String: Any] = [
      "schema": "darter.release.v1", "bundleIdentifier": "com.huruizhi.Darter",
      "buildVersion": "5", "marketingVersion": "0.1.0", "channel": "beta", "tag": tag,
      "sourceCommit": String(repeating: "a", count: 40),
      "assets": [
        [
          "name": "Darter.zip", "url": zip, "byteLength": 123,
          "sha256": String(repeating: "b", count: 64),
        ]
      ],
    ]
    let modernRelease = release(tag: tag, repository: "Darter", assetNames: ["Darter.zip"])
    let beta1Release = release(tag: "v0.1.0-beta.1", repository: "Inkora", assetNames: betaNames(1))
    let result = try await latest(
      [modernRelease, beta1Release],
      manifests: [
        base + tag + "/PROVENANCE.json": try JSONSerialization.data(withJSONObject: manifest),
        beta1Base + "PROVENANCE.json": try historicalProvenance(1),
      ])
    XCTAssertEqual(result?.build, 5)
    XCTAssertEqual(
      result?.page.absoluteString, "https://github.com/huruizhi/Darter/releases/tag/" + tag)
  }

  func testActualPublishedBeta1AndBeta2ThroughOfficialRepositoryAliases() async throws {
    for repository in ["Darter", "Inkora"] {
      let root = "https://github.com/huruizhi/\(repository)/releases"
      let beta1 = release(tag: "v0.1.0-beta.1", repository: repository, assetNames: betaNames(1))
      let beta2 = release(tag: "v0.1.0-beta.2", repository: repository, assetNames: betaNames(2))
      let manifests = [
        root + "/download/v0.1.0-beta.1/PROVENANCE.json": try historicalProvenance(1),
        root + "/download/v0.1.0-beta.2/PROVENANCE.json": try historicalProvenance(2),
      ]
      let alone = try await latest([beta1], manifests: manifests)
      XCTAssertEqual(alone?.build, 3)
      XCTAssertEqual(alone?.page.absoluteString, root + "/tag/v0.1.0-beta.1")
      let together = try await latest([beta2, beta1], manifests: manifests)
      XCTAssertEqual(together?.build, 5)
      XCTAssertEqual(together?.page.absoluteString, root + "/tag/v0.1.0-beta.2")
    }
  }

  func testHistoricalBeta2RejectsChangedManifestAndMismatchedAssetName() async throws {
    let tag = "v0.1.0-beta.2"
    let root = "https://github.com/huruizhi/Darter/releases/download/\(tag)/"
    let names = betaNames(2)
    let original = try historicalProvenance(2)
    let beta2 = release(tag: tag, repository: "Darter", assetNames: names)
    do {
      _ = try await latest(
        [beta2], manifests: [root + "PROVENANCE.json": original + Data(" ".utf8)])
      XCTFail("Modified historical bytes must fail")
    } catch ReleaseLookupError.unverifiable {}

    var mismatched = beta2
    mismatched["assets"] = [
      ["name": "PROVENANCE.json", "browser_download_url": root + "PROVENANCE.json"],
      ["name": names[0], "browser_download_url": root + names[0]],
      ["name": "unrelated.dmg", "browser_download_url": root + names[1]],
    ]
    do {
      _ = try await latest([mismatched], manifests: [root + "PROVENANCE.json": original])
      XCTFail("The catalog asset name must match its download URL")
    } catch ReleaseLookupError.unverifiable {}
  }

  func testLookupRejectsUnofficialReleasePagesAndProvenancePaths() async throws {
    let tag = "v0.1.0-beta.2"
    let original = try historicalProvenance(2)
    let beta2 = release(tag: tag, repository: "Inkora", assetNames: betaNames(2))
    var wrongPage = beta2
    wrongPage["html_url"] = "https://github.com/other/Inkora/releases/tag/\(tag)"
    var wrongProvenance = beta2
    let download = "https://github.com/huruizhi/Inkora/releases/download/\(tag)/"
    let wrongURL = download + "PROVENANCE.json?x=1"
    wrongProvenance["assets"] =
      [["name": "PROVENANCE.json", "browser_download_url": wrongURL]]
      + betaNames(2).map { ["name": $0, "browser_download_url": download + $0] }
    let futureOld = release(tag: "v0.1.0-beta.3", repository: "Inkora", assetNames: ["Darter.zip"])
    for invalid in [wrongPage, wrongProvenance, futureOld] {
      do {
        _ = try await latest(
          [invalid],
          manifests: [
            download + "PROVENANCE.json": original,
            wrongURL: original,
          ])
        XCTFail("Untrusted release path must fail")
      } catch ReleaseLookupError.unverifiable {}
    }
  }

  private func betaNames(_ beta: Int) -> [String] {
    ["zip", "dmg"].map { "Inkora-0.1.0-beta.\(beta)-unsigned-universal.\($0)" }
  }

  private func release(tag: String, repository: String, assetNames: [String]) -> [String: Any] {
    let root = "https://github.com/huruizhi/\(repository)/releases"
    return [
      "tag_name": tag, "draft": false, "prerelease": true,
      "html_url": root + "/tag/" + tag,
      "assets": (["PROVENANCE.json"] + assetNames).map {
        ["name": $0, "browser_download_url": root + "/download/" + tag + "/" + $0]
      },
    ]
  }

  private func latest(_ releases: [[String: Any]], manifests: [String: Data]) async throws
    -> ReleaseInformation?
  {
    var responses = manifests
    responses["https://api.github.com/repos/huruizhi/Darter/releases?per_page=10"] =
      try JSONSerialization.data(withJSONObject: releases)
    ReleaseURLProtocol.configure(responses)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ReleaseURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    return try await ReleaseLookup(session: session).latest(channel: .beta)
  }

  private func metadata(build: String = "3") throws -> Data {
    let versions = ["CFBundleIdentifier": "com.huruizhi.Inkora", "CFBundleVersion": build]
    return try JSONSerialization.data(withJSONObject: [
      "checks": ["export": ["versions": versions], "zip": ["versions": versions]]
    ])
  }
  func testLegacyRequiresMatchingPositiveNumericBuild() throws {
    XCTAssertEqual(
      try ReleaseLookup.build(metadata: metadata(), tag: "v0.1.0-beta.3", prerelease: true), 3)
    for invalid in ["0", "-1", "4.0", " 4", "9223372036854775808", "latest"] {
      XCTAssertThrowsError(
        try ReleaseLookup.build(metadata: metadata(build: invalid), tag: "v1", prerelease: true))
    }
    XCTAssertThrowsError(
      try ReleaseLookup.build(metadata: Data("{}".utf8), tag: "v1", prerelease: true))
  }
  func testLegacyRejectsPresentInvalidSchema() throws {
    let legacy = try JSONSerialization.jsonObject(with: metadata()) as! [String: Any]
    for schema: Any in [42, NSNull(), false, [], [:], "", "unknown", "darter.release.v1"] {
      var info = legacy
      info["schema"] = schema
      XCTAssertThrowsError(
        try ReleaseLookup.build(
          metadata: JSONSerialization.data(withJSONObject: info), tag: "v0.1.0-beta.3",
          prerelease: true), "Present schema must never fall back: \(schema)")
    }
  }

  func testLegacyRejectsConflictingOrMistypedSemanticAliases() throws {
    let versions = [
      "CFBundleIdentifier": "com.huruizhi.Inkora", "CFBundleVersion": "3",
      "CFBundleShortVersionString": "0.1.0",
    ]
    let legacy: [String: Any] = [
      "checks": ["export": ["versions": versions], "zip": ["versions": versions]]
    ]
    let aliases = [
      "bundleIdentifier": "com.huruizhi.Inkora", "CFBundleIdentifier": "com.huruizhi.Inkora",
      "buildVersion": "3", "build": "3", "CFBundleVersion": "3",
      "marketingVersion": "0.1.0", "version": "0.1.0", "CFBundleShortVersionString": "0.1.0",
      "tag": "v0.1.0-beta.3", "releaseTag": "v0.1.0-beta.3", "tag_name": "v0.1.0-beta.3",
      "channel": "beta",
    ]
    for (key, matching) in aliases {
      var info = legacy
      info[key] = matching
      XCTAssertEqual(
        try ReleaseLookup.build(
          metadata: JSONSerialization.data(withJSONObject: info),
          tag: "v0.1.0-beta.3", prerelease: true), 3)
      for invalid: Any in ["conflict", 42, NSNull()] {
        info[key] = invalid
        XCTAssertThrowsError(
          try ReleaseLookup.build(
            metadata: JSONSerialization.data(withJSONObject: info),
            tag: "v0.1.0-beta.3", prerelease: true), "Alias \(key) must reject \(invalid)")
      }
    }
    var contradictory = legacy
    contradictory["bundleIdentifier"] = "other.app"
    contradictory["buildVersion"] = "999"
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: JSONSerialization.data(withJSONObject: contradictory),
        tag: "v0.1.0-beta.3", prerelease: true))
    var badRelease = legacy
    badRelease["version"] = "0.1.0"
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: JSONSerialization.data(withJSONObject: badRelease),
        tag: "v9.0.0-beta.1", prerelease: true))
  }

  func testLegacyPrereleaseAliasesRequireActualMatchingBooleans() throws {
    let legacy = try JSONSerialization.jsonObject(with: metadata()) as! [String: Any]
    for key in ["prerelease", "isPrerelease"] {
      var matching = legacy
      matching[key] = true
      XCTAssertEqual(
        try ReleaseLookup.build(
          metadata: JSONSerialization.data(withJSONObject: matching),
          tag: "v0.1.0-beta.3", prerelease: true), 3)
      for invalid: Any in [false, 1, "true", NSNull()] {
        matching[key] = invalid
        XCTAssertThrowsError(
          try ReleaseLookup.build(
            metadata: JSONSerialization.data(withJSONObject: matching),
            tag: "v0.1.0-beta.3", prerelease: true))
      }
    }
    var missingMarketing = legacy
    missingMarketing["version"] = "0.1.0"
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: JSONSerialization.data(withJSONObject: missingMarketing),
        tag: "v0.1.0-beta.3", prerelease: true), "Do not invent a missing checks marketing version")
    let withoutChecks: [String: Any] = [
      "build": "3", "version": "0.1.0", "releaseTag": "v0.1.0-beta.3",
    ]
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: JSONSerialization.data(withJSONObject: withoutChecks),
        tag: "v0.1.0-beta.3", prerelease: true))
  }

  func testLegacyRejectsMalformedAdditionalCheckVersions() throws {
    let versions = ["CFBundleIdentifier": "com.huruizhi.Inkora", "CFBundleVersion": "3"]
    for invalid: Any in [
      42, NSNull(), [], ["CFBundleVersion": 3],
      ["CFBundleIdentifier": "other.app", "CFBundleVersion": "3"],
    ] {
      let info: [String: Any] = [
        "checks": [
          "export": ["versions": versions],
          "zip": ["versions": versions], "archive": ["versions": invalid],
        ]
      ]
      XCTAssertThrowsError(
        try ReleaseLookup.build(
          metadata: JSONSerialization.data(withJSONObject: info),
          tag: "v0.1.0-beta.3", prerelease: true))
    }
  }

  func testPublicManifestBindsReleaseAssetAndRejectsConflict() throws {
    let tag = "v0.1.0-beta.3"
    let url = "https://github.com/huruizhi/Darter/releases/download/\(tag)/Darter.zip"
    var info: [String: Any] = [
      "schema": "darter.release.v1", "bundleIdentifier": "com.huruizhi.Darter",
      "buildVersion": "10", "marketingVersion": "0.1.0", "channel": "beta", "tag": tag,
      "sourceCommit": String(repeating: "a", count: 40),
      "assets": [
        [
          "name": "Darter.zip", "url": url, "byteLength": 123,
          "sha256": String(repeating: "b", count: 64),
        ]
      ],
    ]
    let valid = try JSONSerialization.data(withJSONObject: info)
    XCTAssertEqual(
      try ReleaseLookup.build(metadata: valid, tag: tag, prerelease: true, assetURLs: [url]), 10)
    for (schema, bundleIdentifier) in [
      ("darter.release.v1", "com.huruizhi.Inkora"),
      ("inkora.release.v1", "com.huruizhi.Darter"),
    ] {
      var mismatched = info
      mismatched["schema"] = schema
      mismatched["bundleIdentifier"] = bundleIdentifier
      let metadata = try JSONSerialization.data(withJSONObject: mismatched)
      XCTAssertThrowsError(
        try ReleaseLookup.build(metadata: metadata, tag: tag, prerelease: true, assetURLs: [url]),
        "\(schema) must reject \(bundleIdentifier)"
      ) { error in
        guard case ReleaseLookupError.unverifiable = error else {
          return XCTFail("Expected unverifiable, got \(error)")
        }
      }
    }
    XCTAssertThrowsError(
      try ReleaseLookup.build(metadata: valid, tag: tag, prerelease: true, assetURLs: []))
    let obsoleteURL = "https://github.com/huruizhi/Inkora/releases/download/\(tag)/Darter.zip"
    var obsolete = info
    obsolete["assets"] = [
      [
        "name": "Darter.zip", "url": obsoleteURL, "byteLength": 123,
        "sha256": String(repeating: "b", count: 64),
      ]
    ]
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: JSONSerialization.data(withJSONObject: obsolete), tag: tag, prerelease: true,
        assetURLs: [obsoleteURL]))
    info["channel"] = "stable"
    XCTAssertThrowsError(
      try ReleaseLookup.build(
        metadata: JSONSerialization.data(withJSONObject: info), tag: tag, prerelease: true,
        assetURLs: [url]))
    let duplicate = Data("{\"schema\":\"darter.release.v1\",\"schema\":\"other\"}".utf8)
    XCTAssertThrowsError(try ReleaseLookup.build(metadata: duplicate, tag: tag, prerelease: true))
  }

  func testReadOnlyLookupUsesProvenanceInsteadOfTagVersion() async throws {
    let page = "https://github.com/huruizhi/Darter/releases/tag/v999.0.0-beta.1"
    let asset =
      "https://github.com/huruizhi/Darter/releases/download/v999.0.0-beta.1/PROVENANCE.json"
    let releases: [[String: Any]] = [
      [
        "tag_name": "v999.0.0-beta.1", "draft": false,
        "prerelease": true, "html_url": page,
        "assets": [["name": "PROVENANCE.json", "browser_download_url": asset]],
      ]
    ]
    ReleaseURLProtocol.configure([
      ReleaseLookup.endpoint.absoluteString: try JSONSerialization.data(withJSONObject: releases),
      asset: try metadata(),
    ])
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ReleaseURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let lookup = ReleaseLookup(session: session)
    let beta = try await lookup.latest(channel: .beta)
    XCTAssertEqual(beta?.build, 3)  // Current build 4 must not see this old release as newer.
    let stable = try await lookup.latest(channel: .stable)
    XCTAssertNil(stable)
    ReleaseURLProtocol.configure([:])
    do {
      _ = try await lookup.latest(channel: .beta)
      XCTFail("offline must throw")
    } catch {}
  }
}
