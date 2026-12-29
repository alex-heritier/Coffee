// End-to-end checks: generated books go through the real library and reading views.
import AppKit
import PDFKit
import WebKit

setvbuf(stdout, nil, _IONBF, 0)
let files = FileManager.default
let scratch = files.temporaryDirectory.appendingPathComponent("CoffeeReaderTest-\(UUID().uuidString)")
try files.createDirectory(at: scratch, withIntermediateDirectories: true)

func finish(_ code: Int32) -> Never {
  try? files.removeItem(at: scratch)
  exit(code)
}

func check(_ condition: Bool, _ name: String) {
  print(condition ? "ok   \(name)" : "FAIL \(name)")
  if !condition { finish(1) }
}

func wait(_ name: String, until condition: () -> Bool) {
  let deadline = Date().addingTimeInterval(8)
  while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
  check(condition(), name)
}

func fails(_ body: () throws -> Void) -> Bool {
  do { try body(); return false } catch { return true }
}

func write(_ text: String, _ path: String) throws {
  let url = scratch.appendingPathComponent(path)
  try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data(text.utf8).write(to: url)
}

func makeEPUB(_ name: String, extra: [String: String] = [:]) throws -> URL {
  let filler = (1...80).map { "<p>Paragraph \($0) of a chapter long enough to scroll.</p>" }.joined()
  func chapter(_ body: String) -> String {
    "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title/></head><body>\(body)</body></html>"
  }
  let parts = [
    "mimetype": "application/epub+zip",
    "META-INF/container.xml": """
      <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
      <rootfile full-path="OEBPS/content.opf"/></rootfiles></container>
      """,
    "OEBPS/content.opf": """
      <package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/">
      <metadata><dc:title>Test  Book</dc:title><dc:creator>A. Writer</dc:creator></metadata>
      <manifest>
      <item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>
      <item id="one" href="text/chapter%20one.xhtml" media-type="application/xhtml+xml"/>
      <item id="two" href="text/two.xhtml" media-type="application/xhtml+xml"/>
      <item id="three" href="text/three.xhtml" media-type="application/xhtml+xml"/>
      </manifest>
      <spine><itemref idref="one"/><itemref idref="missing"/><itemref idref="two"/><itemref idref="three"/></spine>
      </package>
      """,
    "OEBPS/nav.xhtml": """
      <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
      <nav epub:type="toc"><ol><li><a href="text/chapter%20one.xhtml">One</a></li>
      <li><a href="text/two.xhtml">Two</a><ol><li><a href="text/two.xhtml#middle">Middle</a></li></ol></li>
      </ol></nav></body></html>
      """,
    "OEBPS/text/chapter one.xhtml": chapter(
      "<script>document.documentElement.setAttribute('data-ran', 'yes')</script>" + filler),
    "OEBPS/text/two.xhtml": chapter(filler + "<h2 id=\"middle\">Middle</h2>" + filler),
    "OEBPS/text/three.xhtml": chapter("<p>The rare word is xylophone.</p>"),
  ].merging(extra) { $1 }
  for (path, text) in parts { try write(text, "\(name)/\(path)") }
  let zip = Process()
  zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
  zip.arguments = ["-qr", "../\(name).epub", "."]
  zip.currentDirectoryURL = scratch.appendingPathComponent(name)
  try zip.run()
  zip.waitUntilExit()
  return scratch.appendingPathComponent("\(name).epub")
}

func makePDF(pages: Int) -> URL {
  let document = PDFDocument()
  for index in 0..<pages {
    let image = NSImage(size: NSSize(width: 400, height: 600), flipped: false) { rect in
      NSColor.white.setFill()
      rect.fill()
      return true
    }
    document.insert(PDFPage(image: image)!, at: index)
  }
  let url = scratch.appendingPathComponent("paper.pdf")
  document.write(to: url)
  return url
}

let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.isReleasedWhenClosed = false

func present(_ reader: Reader) {
  window.contentView?.subviews.forEach { $0.removeFromSuperview() }
  reader.frame = window.contentView!.bounds
  reader.autoresizingMask = [.width, .height]
  window.contentView!.addSubview(reader)
}

func evaluate(_ reader: WebReader, _ script: String) -> Any? {
  var result: Any??
  reader.webView.evaluateJavaScript(script, in: nil, in: .world(name: "CoffeeReader")) {
    result = .some(try? $0.get())
  }
  wait("evaluate \(script.prefix(40))") { result != nil }
  return result ?? nil
}

// Library

let root = scratch.appendingPathComponent("Library")
let library = try Library(root: root)
let epub = try makeEPUB("novel")
let book = try library.add(epub)
check(book.title == "Test Book" && book.author == "A. Writer", "EPUB metadata")
check(try library.add(epub).id == book.id && library.books.count == 1, "same file is added once")
let locked = try makeEPUB("locked", extra: ["META-INF/encryption.xml": """
  <encryption><EncryptedData><CipherData><CipherReference URI="OEBPS/text/two.xhtml"/></CipherData>
  </EncryptedData></encryption>
  """])
check(fails { _ = try library.add(locked) }, "DRM is refused")
let truncated = scratch.appendingPathComponent("truncated.epub")
try Data(contentsOf: epub).dropLast(400).write(to: truncated)
check(fails { _ = try library.add(truncated) }, "truncated EPUB is refused")
check(library.books.count == 1, "refused files leave no entry")

library.record(Position(section: 1, offset: 0.5), progress: 0.4, for: book.id)
library.flush()
let reloaded = try Library(root: root)
check(reloaded.books.first?.position == Position(section: 1, offset: 0.5), "position survives relaunch")

let brokenRoot = scratch.appendingPathComponent("Broken")
try write("not json", "Broken/library.json")
check(fails { _ = try Library(root: brokenRoot) }, "damaged index is reported")
check(try String(contentsOf: brokenRoot.appendingPathComponent("library.json"), encoding: .utf8) == "not json",
      "damaged index is preserved")

// Web reader

let reader = try makeReader(for: reloaded.books[0], at: reloaded.url(of: book)) as! WebReader
var moves: [(position: Position, progress: Double)] = []
reader.onMove = { moves.append(($0, $1)) }
present(reader)
wait("saved chapter is shown") { reader.webView.alphaValue == 1 }
let restored = evaluate(reader, "document.scrollingElement.scrollTop / (document.scrollingElement.scrollHeight - document.scrollingElement.clientHeight)") as? Double ?? 0
check(abs(restored - 0.5) < 0.01, "saved offset is restored")
check(moves.isEmpty, "opening a book does not count as reading")

window.setContentSize(NSSize(width: 450, height: 500))
RunLoop.main.run(until: Date().addingTimeInterval(0.5))
let resized = evaluate(reader, "document.scrollingElement.scrollTop / (document.scrollingElement.scrollHeight - document.scrollingElement.clientHeight)") as? Double ?? 0
check(abs(resized - 0.5) < 0.01, "resizing keeps the place")

_ = evaluate(reader, "document.scrollingElement.scrollTo(0, 100); 1")
wait("scrolling is reported") { moves.last.map { $0.position.section == 1 && $0.position.offset < 0.5 } ?? false }

check(reader.contents.map(\.title) == ["One", "Two", "Middle"] && reader.contents.map(\.level) == [0, 0, 1],
      "contents")
reader.open(heading: 2)
wait("heading opens at its anchor") { abs(reader.position.offset - 0.5) < 0.1 && reader.position.section == 1 }
reader.open(heading: 0)
wait("escaped chapter path opens") { reader.position == Position() }
check(evaluate(reader, "document.documentElement.getAttribute('data-ran') ?? 'no'") as? String == "no",
      "book scripts do not run")

_ = evaluate(reader, "document.getElementById('coffee-next').click(); 1")
wait("next chapter button") { reader.position.section == 1 && reader.webView.alphaValue == 1 }
reader.find("XYLOPHONE")
wait("find crosses chapters") { evaluate(reader, "getSelection().toString()") as? String == "xylophone" }
check(moves.last?.position.section == 2, "find updates the place")
reader.open(heading: 1)
wait("back to chapter two") { reader.position.section == 1 && reader.webView.alphaValue == 1 }
reader.step(1)
wait("last chapter finishes the book") { moves.last?.progress == 1 }

// Text

let latin = scratch.appendingPathComponent("latin.txt")
try "caf\u{e9} <b>& co".data(using: .isoLatin1)!.write(to: latin)
let text = try library.add(latin)
let textReader = try makeReader(for: text, at: library.url(of: text)) as! WebReader
present(textReader)
wait("text is shown") { textReader.webView.alphaValue == 1 }
check(evaluate(textReader, "document.body.innerText.trim()") as? String == "caf\u{e9} <b>& co",
      "text keeps accents and markup characters")

// PDF

var paper = try library.add(makePDF(pages: 5))
paper.position = Position(section: 3)
let pdfReader = try makeReader(for: paper, at: library.url(of: paper))
var pages: [Int] = []
pdfReader.onMove = { position, _ in pages.append(position.section) }
present(pdfReader)
RunLoop.main.run(until: Date().addingTimeInterval(0.3))
check(pages.isEmpty, "PDF opens on its saved page")
pdfReader.step(-1)
wait("PDF page turn is reported") { pages.last == 2 }

finish(0)
