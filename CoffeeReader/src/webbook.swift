// EPUB and plain text, both exposed to the web view as sections plus named resources.
import Compression
import Foundation
import UniformTypeIdentifiers

struct BookError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

struct Heading {
  let title: String
  let level: Int
}

struct WebBook {
  struct Section {
    let path: String
    let size: Int
  }
  struct Resource {
    let data: Data
    let mime: String
  }

  static let scheme = "coffeebook"

  let title: String
  let author: String
  let sections: [Section]
  let contents: [(heading: Heading, url: URL)]
  let resource: (String) -> Resource?

  static func url(path: String) -> URL {
    var parts = URLComponents()
    parts.scheme = scheme
    parts.host = "book"
    parts.path = "/" + path
    return parts.url!
  }

  static func path(of url: URL) -> String { String(url.path.dropFirst()) }

  func progress(at position: Position) -> Double {
    let total = sections.reduce(0) { $0 + $1.size }
    guard total > 0, sections.indices.contains(position.section) else { return 0 }
    let before = sections[..<position.section].reduce(0) { $0 + $1.size }
    return (Double(before) + position.offset * Double(sections[position.section].size)) / Double(total)
  }

  func text(ofSection index: Int) -> String {
    let data = resource(sections[index].path)?.data ?? Data()
    return String(decoding: data, as: UTF8.self)
      .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
  }
}

// MARK: - Plain text

extension WebBook {
  init(text url: URL) throws {
    let data = try Data(contentsOf: url)
    var converted: NSString?
    if let utf8 = String(data: data, encoding: .utf8) {
      converted = utf8 as NSString
    } else {
      _ = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &converted,
                                  usedLossyConversion: nil)
    }
    guard let converted else { throw BookError("The text encoding could not be read.") }
    let escaped = (converted as String)
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
    let html = Data("""
      <!DOCTYPE html><meta charset="utf-8"><body><div style="white-space:pre-wrap">\(escaped)</div>
      """.utf8)
    title = url.deletingPathExtension().lastPathComponent
    author = ""
    sections = [Section(path: "text.html", size: max(html.count, 1))]
    contents = []
    resource = { $0 == "text.html" ? Resource(data: html, mime: "text/html") : nil }
  }
}

// MARK: - EPUB

extension WebBook {
  init(epub url: URL) throws {
    let zip = try ZipArchive(url: url)
    func xml(_ path: String) throws -> XMLDocument {
      try XMLDocument(data: zip.read(path), options: .nodeLoadExternalEntitiesNever)
    }

    guard let packagePath = try xml("META-INF/container.xml").all("rootfile").first?.value("full-path")
    else { throw BookError("The EPUB has no package document.") }
    let package = try xml(packagePath)
    let base = Self.url(path: packagePath)

    var mimes: [String: String] = [:]
    var paths: [String: String] = [:]
    var navigation: String?
    for item in package.all("manifest", "item") {
      guard let id = item.value("id"), let href = item.value("href"),
            let target = Self.resolve(href, base) else { continue }
      let path = Self.path(of: target)
      paths[id] = path
      mimes[path] = item.value("media-type")
      if item.value("properties")?.split(separator: " ").contains("nav") == true { navigation = path }
    }

    sections = package.all("spine", "itemref").compactMap { reference in
      guard let path = reference.value("idref").flatMap({ paths[$0] }), let size = zip.size(of: path)
      else { return nil }
      return Section(path: path, size: max(size, 1))
    }
    guard !sections.isEmpty else { throw BookError("The EPUB has no readable chapters.") }

    // encryption.xml also lists obfuscated fonts, which only cost the book its typeface.
    if zip.size(of: "META-INF/encryption.xml") != nil {
      let encrypted = Set(try xml("META-INF/encryption.xml").all("CipherReference")
        .compactMap { $0.value("URI")?.removingPercentEncoding })
      if sections.contains(where: { encrypted.contains($0.path) }) {
        throw BookError("This book is protected by DRM.")
      }
    }

    title = package.all("metadata", "title").first?.text
      ?? url.deletingPathExtension().lastPathComponent
    author = package.all("metadata", "creator").compactMap(\.text).joined(separator: ", ")

    let ncx = package.all("spine").first?.value("toc").flatMap { paths[$0] }
    let fromNavigation = navigation.flatMap { path in
      (try? xml(path)).map { Self.navigationContents($0, base: Self.url(path: path)) }
    } ?? []
    contents = !fromNavigation.isEmpty ? fromNavigation : ncx.flatMap { path in
      (try? xml(path)).map { Self.ncxContents($0, base: Self.url(path: path)) }
    } ?? []

    resource = { path in
      guard let data = try? zip.read(path) else { return nil }
      let mime = mimes[path]
        ?? UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType
      return Resource(data: data, mime: mime ?? "application/octet-stream")
    }
  }

  private static func resolve(_ href: String, _ base: URL) -> URL? {
    let url = URL(string: href, relativeTo: base)
      ?? href.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        .flatMap { URL(string: $0, relativeTo: base) }
    return url?.absoluteURL
  }

  private static func navigationContents(_ document: XMLDocument, base: URL) -> [(heading: Heading, url: URL)] {
    let navs = document.all("nav")
    guard let nav = navs.first(where: { $0.value("type") == "toc" }) ?? navs.first else { return [] }
    return nav.all("a").compactMap { link in
      guard let title = link.text, let url = link.value("href").flatMap({ resolve($0, base) })
      else { return nil }
      return (Heading(title: title, level: max(link.depth("ol") - 1, 0)), url)
    }
  }

  private static func ncxContents(_ document: XMLDocument, base: URL) -> [(heading: Heading, url: URL)] {
    document.all("navPoint").compactMap { point in
      guard let title = point.all("navLabel").first?.text,
            let url = point.all("content").first?.value("src").flatMap({ resolve($0, base) })
      else { return nil }
      return (Heading(title: title, level: point.depth("navPoint")), url)
    }
  }
}

// EPUB files mix namespace prefixes freely, so lookups go by local name.
private extension XMLNode {
  func all(_ names: String...) -> [XMLElement] {
    let path = names.map { "*[local-name()='\($0)']" }.joined(separator: "/")
    return ((try? nodes(forXPath: ".//" + path)) ?? []).compactMap { $0 as? XMLElement }
  }

  var text: String? {
    let words = (stringValue ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return words.isEmpty ? nil : words
  }

  func depth(_ name: String) -> Int {
    sequence(first: self, next: \.parent).dropFirst().filter { $0.localName == name }.count
  }
}

private extension XMLElement {
  func value(_ name: String) -> String? {
    attributes?.first { $0.localName == name }?.stringValue
  }
}

// MARK: - ZIP

struct ZipArchive {
  private struct Entry {
    let method: Int
    let compressed: Int
    let size: Int
    let header: Int
  }

  private static let sizeLimit = 256 << 20
  private let data: Data
  private var entries: [String: Entry] = [:]

  init(url: URL) throws {
    data = try Data(contentsOf: url, options: .mappedIfSafe)
    let damaged = BookError("The EPUB archive is damaged.")
    let earliest = max(0, data.count - 65_557)
    guard data.count >= 22,
          let end = stride(from: data.count - 22, through: earliest, by: -1)
            .first(where: { integer($0, 4) == 0x0605_4b50 }),
          let count = integer(end + 10, 2), var cursor = integer(end + 16, 4)
    else { throw damaged }

    for _ in 0..<count {
      guard integer(cursor, 4) == 0x0201_4b50,
            let flags = integer(cursor + 8, 2), let method = integer(cursor + 10, 2),
            let compressed = integer(cursor + 20, 4), let size = integer(cursor + 24, 4),
            let nameLength = integer(cursor + 28, 2), let extraLength = integer(cursor + 30, 2),
            let commentLength = integer(cursor + 32, 2), let header = integer(cursor + 42, 4),
            let name = slice(cursor + 46, nameLength)
      else { throw damaged }
      if flags & 1 == 0 {
        entries[String(decoding: name, as: UTF8.self)] =
          Entry(method: method, compressed: compressed, size: size, header: header)
      }
      cursor += 46 + nameLength + extraLength + commentLength
    }
  }

  func size(of path: String) -> Int? { entries[path]?.size }

  func read(_ path: String) throws -> Data {
    guard let entry = entries[path] else { throw BookError("The EPUB is missing \(path).") }
    guard entry.size <= Self.sizeLimit, integer(entry.header, 4) == 0x0403_4b50,
          let nameLength = integer(entry.header + 26, 2),
          let extraLength = integer(entry.header + 28, 2),
          let body = slice(entry.header + 30 + nameLength + extraLength, entry.compressed)
    else { throw BookError("The EPUB archive is damaged.") }

    switch entry.method {
    case 0:
      return body
    case 8 where entry.size == 0:
      return Data()
    case 8:
      var output = Data(count: entry.size)
      let written = output.withUnsafeMutableBytes { target in
        body.withUnsafeBytes { source in
          compression_decode_buffer(
            target.bindMemory(to: UInt8.self).baseAddress!, entry.size,
            source.bindMemory(to: UInt8.self).baseAddress!, body.count, nil, COMPRESSION_ZLIB)
        }
      }
      guard written == entry.size else { throw BookError("The EPUB archive is damaged.") }
      return output
    default:
      throw BookError("The EPUB uses an unsupported compression method.")
    }
  }

  private func slice(_ offset: Int, _ length: Int) -> Data? {
    guard offset >= 0, length >= 0, offset + length <= data.count else { return nil }
    return data.subdata(in: offset..<offset + length)
  }

  private func integer(_ offset: Int, _ bytes: Int) -> Int? {
    guard offset >= 0, offset + bytes <= data.count else { return nil }
    return (0..<bytes).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) }
  }
}
