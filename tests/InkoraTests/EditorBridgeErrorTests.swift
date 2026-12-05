import XCTest

final class EditorBridgeErrorTests: XCTestCase {
  func testLocalizedDescriptionsUseChineseAndRetainTheUnderlyingReason() {
    let cases: [(EditorBridgeError, String)] = [
      (.editorUnavailable, "编辑器当前不可用，无法保存此文档。"),
      (.editorNotReady, "编辑器仍在加载，请稍后重试。"),
      (.invalidMessage, "收到无效的编辑器桥接消息。"),
      (.javaScriptEvaluation("命令无法执行"), "执行编辑器命令失败：命令无法执行"),
      (.protocolMismatch, "编辑器的桥接协议版本不兼容。"),
      (.remote(.commandRejected, .notify, "当前操作未生效"), "编辑器操作未完成：当前操作未生效"),
      (.requestTimedOut, "等待编辑器响应超时，请重试。"),
      (.staleRevision, "编辑器返回的文档版本与预期不符，请重试。"),
    ]
    for (error, expected) in cases {
      XCTAssertEqual(error.localizedDescription, expected)
    }
  }
}
