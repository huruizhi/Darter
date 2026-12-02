import AppKit

@MainActor
enum ClipboardImageSource {
  static func read(from pasteboard: NSPasteboard) -> LocalImageSession.ImportSource? {
    let change = pasteboard.changeCount
    let fileURLs =
      pasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    for url in fileURLs {
      if let source = localFile(url) { return source }
    }
    guard pasteboard.changeCount == change else { return nil }

    let rasterTypes = Set(NSBitmapImageRep.imageUnfilteredTypes)
    for item in pasteboard.pasteboardItems ?? [] {
      for type in item.types where rasterTypes.contains(type.rawValue) {
        guard let data = item.data(forType: type), data.count <= LocalImageSession.maximumBytes,
          let bitmap = NSBitmapImageRep(data: data),
          let png = bitmap.representation(using: .png, properties: [:]),
          let source = try? LocalImageSession.bitmapImportSource(png)
        else { continue }
        return source
      }
    }
    return nil
  }

  static func localFile(_ url: URL) -> LocalImageSession.ImportSource? {
    guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()) else { return nil }
    let accessed = url.startAccessingSecurityScopedResource()
    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
    return try? LocalImageSession.fileImportSource(from: url)
  }
}
