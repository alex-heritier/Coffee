// The book collection: private copies of imported files plus one JSON index.
import CryptoKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

struct Position: Codable, Equatable {
  var section = 0
  var offset = 0.0
}

struct Book: Codable, Identifiable {
  enum Format: String, Codable {
    case epub, pdf, text

    init?(_ url: URL) {
      guard let type = UTType(filenameExtension: url.pathExtension) else { return nil }
      if type.conforms(to: .epub) { self = .epub }
      else if type.conforms(to: .pdf) { self = .pdf }
      else if type.conforms(to: .plainText) { self = .text }
      else { return nil }
    }
  }

  let id: String
  let title: String
  let author: String
  let file: String
  let format: Format
  let added: Date
  var lastRead: Date?
  var position = Position()
  var progress = 0.0
}

final class Library {
  private let root: URL
  private(set) var books: [Book] = []
  private var pendingSave: Timer?

  private var index: URL { root.appendingPathComponent("library.json") }

  static var defaultRoot: URL {
    if let path = ProcessInfo.processInfo.environment["COFFEEREADER_HOME"] {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("CoffeeReader", isDirectory: true)
  }

  init(root: URL) throws {
    self.root = root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    guard FileManager.default.fileExists(atPath: index.path) else { return }
    books = try JSONDecoder().decode([Book].self, from: Data(contentsOf: index))
    sort()
  }

  func url(of book: Book) -> URL {
    folder(book.id).appendingPathComponent(book.file)
  }

  /// Copies a file into the library. A file whose contents are already there returns its book.
  func add(_ source: URL) throws -> Book {
    guard let format = Book.Format(source) else {
      throw BookError("CoffeeReader opens EPUB, PDF, and plain text files.")
    }
    let digest = SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe))
    let id = digest.map { String(format: "%02x", $0) }.joined()
    if let existing = books.first(where: { $0.id == id }) { return existing }

    let (title, author) = try Self.describe(source, format)
    let book = Book(id: id, title: title, author: author, file: source.lastPathComponent,
                    format: format, added: Date())
    let files = FileManager.default
    // A folder without an index entry is left over from an interrupted import of the same file.
    if files.fileExists(atPath: folder(id).path) { try files.removeItem(at: folder(id)) }
    try files.createDirectory(at: folder(id), withIntermediateDirectories: true)
    do {
      try files.copyItem(at: source, to: url(of: book))
      books.insert(book, at: 0)
      try save()
    } catch {
      books.removeAll { $0.id == id }
      try? files.removeItem(at: folder(id))
      throw error
    }
    return book
  }

  func remove(_ book: Book) throws {
    if FileManager.default.fileExists(atPath: url(of: book).path) {
      try FileManager.default.trashItem(at: url(of: book), resultingItemURL: nil)
    }
    books.removeAll { $0.id == book.id }
    try save()
    try FileManager.default.removeItem(at: folder(book.id))
  }

  func record(_ position: Position, progress: Double, for id: String) {
    guard let row = books.firstIndex(where: { $0.id == id }) else { return }
    books[row].position = position
    books[row].progress = progress
    books[row].lastRead = Date()
    sort()
    guard pendingSave == nil else { return }
    pendingSave = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
      self?.flush()
    }
  }

  func flush() {
    guard pendingSave != nil else { return }
    do { try save() } catch { NSLog("CoffeeReader: could not save reading position: \(error)") }
  }

  private func save() throws {
    pendingSave?.invalidate()
    pendingSave = nil
    try JSONEncoder().encode(books).write(to: index, options: .atomic)
  }

  private func sort() {
    books.sort { ($0.lastRead ?? $0.added) > ($1.lastRead ?? $1.added) }
  }

  private func folder(_ id: String) -> URL {
    root.appendingPathComponent("Books", isDirectory: true)
      .appendingPathComponent(id, isDirectory: true)
  }

  private static func describe(_ url: URL, _ format: Book.Format) throws -> (String, String) {
    switch format {
    case .epub:
      let book = try WebBook(epub: url)
      return (book.title, book.author)
    case .text:
      let book = try WebBook(text: url)
      return (book.title, book.author)
    case .pdf:
      guard let document = PDFDocument(url: url) else { throw BookError("The PDF is damaged.") }
      func attribute(_ key: PDFDocumentAttribute) -> String {
        (document.documentAttributes?[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      }
      let title = attribute(.titleAttribute)
      return (title.isEmpty ? url.deletingPathExtension().lastPathComponent : title,
              attribute(.authorAttribute))
    }
  }
}
