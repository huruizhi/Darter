import AppKit

/// Both ordinary quit and Sparkle's Apple quit event enter this same barrier.
@MainActor
final class DocumentTerminationReview: NSObject {
  private let gate = TerminationReviewGate()
  private var reviewCompletion: ((Bool) -> Void)?
  var unsavedDocumentsReviewer: ((_ title: String, _ completion: @escaping (Bool) -> Void) -> Void)?
  var inProgress: Bool { gate.inProgress }

  func begin(documents: [NSDocument], completion: @escaping (Bool) -> Void) {
    let inkoraDocuments = documents.compactMap { $0 as? InkoraDocument }
    let preparations: [TerminationReviewGate.Prepare] = inkoraDocuments.map { document in
      { complete in
        document.prepareForClose { error in
          guard error != nil else {
            complete(true)
            return
          }
          document.confirmDiscardAfterSnapshotFailure(for: .quit, completion: complete)
        }
      }
    }
    gate.begin(
      preparations: preparations,
      review: { [self] complete in
        let title = "退出 Darter？"
        if let unsavedDocumentsReviewer {
          unsavedDocumentsReviewer(title, complete)
          return
        }
        reviewCompletion = complete
        NSDocumentController.shared.reviewUnsavedDocuments(
          withAlertTitle: title, cancellable: true, delegate: self,
          didReviewAllSelector: #selector(didReviewDocuments(_:didReviewAll:contextInfo:)),
          contextInfo: nil)
      },
      finishRecovery: {
        for document in inkoraDocuments { document.finishRecoveryForNormalTermination() }
      },
      reply: { allowed in
        for document in inkoraDocuments { document.endTerminationReview() }
        completion(allowed)
      })
  }

  @objc private func didReviewDocuments(
    _ controller: NSDocumentController, didReviewAll: Bool,
    contextInfo: UnsafeMutableRawPointer?
  ) {
    let complete = reviewCompletion
    reviewCompletion = nil
    complete?(didReviewAll)
  }
}
