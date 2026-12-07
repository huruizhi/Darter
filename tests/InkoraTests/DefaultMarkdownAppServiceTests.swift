import AppKit
import UniformTypeIdentifiers
import XCTest

@MainActor
final class DefaultMarkdownAppServiceTests: XCTestCase {
  private let applicationURL = URL(fileURLWithPath: "/Applications/Darter.app")

  func testSetsOnlyDistinctMarkdownTypesInLookupOrder() async throws {
    let markdown = try XCTUnwrap(UTType("net.daringfireball.markdown"))
    let dynamic = try XCTUnwrap(UTType("dyn.age80445er2"))
    let otherDynamic = try XCTUnwrap(UTType("dyn.ah62d4rv4ge80445er2"))
    let workspace = MockDefaultApplicationWorkspace()
    var extensions: [String] = []
    let service = DefaultMarkdownAppService(applicationURL: applicationURL, workspace: workspace) {
      ext in
      extensions.append(ext)
      return ext == "mkdn"
        ? [dynamic, otherDynamic, dynamic, .plainText] : [.data, .item, .content, .text, markdown]
    }

    let result = try await service.setAsDefault()

    XCTAssertEqual(extensions, ["md", "markdown", "mdown", "mkd", "mkdn"])
    XCTAssertEqual(workspace.attempts, [markdown, dynamic, otherDynamic])
    XCTAssertEqual(result.succeeded, [markdown, dynamic, otherDynamic])
    XCTAssertTrue(result.failures.isEmpty)
  }

  func testDefaultStateRequiresEveryTypeToUseThisApplicationPath() throws {
    let markdown = try XCTUnwrap(UTType("net.daringfireball.markdown"))
    let dynamic = try XCTUnwrap(UTType("dyn.age80445er2"))
    let workspace = MockDefaultApplicationWorkspace()
    let service = DefaultMarkdownAppService(applicationURL: applicationURL, workspace: workspace) {
      $0 == "mkdn" ? [dynamic] : []
    }
    workspace.defaults[markdown] = URL(fileURLWithPath: "/Applications/../Applications/Darter.app")
    XCTAssertFalse(service.isDefault)
    workspace.defaults[dynamic] = URL(fileURLWithPath: "/tmp/Darter.app")
    XCTAssertFalse(service.isDefault)
    workspace.defaults[dynamic] = applicationURL
    XCTAssertTrue(service.isDefault)
  }

  func testReportsFailuresAndContinuesSettingTheRemainingTypes() async throws {
    let markdown = try XCTUnwrap(UTType("net.daringfireball.markdown"))
    let dynamic = try XCTUnwrap(UTType("dyn.age80445er2"))
    let workspace = MockDefaultApplicationWorkspace()
    let service = DefaultMarkdownAppService(applicationURL: applicationURL, workspace: workspace) {
      $0 == "mkdn" ? [dynamic] : []
    }
    workspace.refused = [markdown]
    let partial = try await service.setAsDefault()
    XCTAssertEqual(workspace.attempts, [markdown, dynamic])
    XCTAssertEqual(partial.succeeded, [dynamic])
    XCTAssertEqual(partial.failures.map(\.type), [markdown])
    XCTAssertEqual(partial.failures.first?.reason, "系统拒绝更改")
    XCTAssertFalse(service.isDefault)

    workspace.refused = [markdown, dynamic]
    let failed = try await service.setAsDefault()
    XCTAssertTrue(failed.succeeded.isEmpty)
    XCTAssertEqual(failed.failures.map(\.type), [markdown, dynamic])
  }

  func testNonApplicationURLIsRejectedBeforeSettingAnyType() async {
    let workspace = MockDefaultApplicationWorkspace()
    let service = DefaultMarkdownAppService(
      applicationURL: URL(fileURLWithPath: "/tmp/xctest"), workspace: workspace)

    XCTAssertFalse(service.isDefault)
    do {
      _ = try await service.setAsDefault()
      XCTFail("测试宿主不可注册为默认应用")
    } catch {
      XCTAssertEqual(error as? DefaultMarkdownAppService.SetupError, .invalidApplicationURL)
      XCTAssertTrue(error.localizedDescription.contains(".app"))
    }
    XCTAssertTrue(workspace.attempts.isEmpty)
  }
}

@MainActor
final class MockDefaultApplicationWorkspace: DefaultApplicationWorkspace {
  var defaults: [UTType: URL] = [:]
  var refused: Set<UTType> = []
  private(set) var attempts: [UTType] = []

  func urlForApplication(toOpen contentType: UTType) -> URL? {
    defaults[contentType]
  }

  func setDefaultApplication(at applicationURL: URL, toOpen contentType: UTType) async throws {
    attempts.append(contentType)
    if refused.contains(contentType) {
      throw NSError(
        domain: "MockDefaultApplicationWorkspace", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "系统拒绝更改"])
    }
    defaults[contentType] = applicationURL
  }
}
