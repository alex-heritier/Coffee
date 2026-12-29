// The reading surfaces: WebKit for EPUB and text, PDFKit for PDF.
import AppKit
import PDFKit
import WebKit

protocol Reader: NSView {
  var contents: [Heading] { get }
  var stepName: String { get }
  var onMove: ((Position, Double) -> Void)? { get set }
  func open(heading index: Int)
  func step(_ delta: Int)
  func zoom(_ change: Zoom)
  func find(_ query: String)
}

enum Zoom { case larger, smaller, reset }

func makeReader(for book: Book, at url: URL) throws -> Reader {
  switch book.format {
  case .epub: return WebReader(try WebBook(epub: url), position: book.position)
  case .text: return WebReader(try WebBook(text: url), position: book.position)
  case .pdf:
    guard let document = PDFDocument(url: url) else { throw BookError("The PDF is damaged.") }
    return PDFReader(document, position: book.position)
  }
}

// MARK: - Web

/// Serves book resources to WebKit. The policy keeps books offline and script free.
private final class BookServer: NSObject, WKURLSchemeHandler {
  private let book: WebBook
  init(_ book: WebBook) { self.book = book }

  func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
    guard let url = task.request.url, let resource = book.resource(WebBook.path(of: url)),
          let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
            "Content-Type": resource.mime,
            "Content-Length": String(resource.data.count),
            "Content-Security-Policy":
              "default-src \(WebBook.scheme): data: 'unsafe-inline'; script-src 'none'",
          ])
    else {
      task.didFailWithError(URLError(.fileDoesNotExist))
      return
    }
    task.didReceive(response)
    task.didReceive(resource.data)
    task.didFinish()
  }

  func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

final class WebReader: NSView, Reader, WKNavigationDelegate, WKScriptMessageHandler {
  private enum Target {
    case offset(Double)
    case fragment(String)
    case match(String, sectionsLeft: Int)
  }

  private enum State {
    case idle
    case loading(WKNavigation, section: Int, Target)
    case ready(section: Int)
  }

  private static let world = WKContentWorld.world(name: "CoffeeReader")
  private static let zoomKey = "textZoom"

  let webView: WKWebView
  private let book: WebBook
  private(set) var position: Position
  private var state = State.idle
  var onMove: ((Position, Double) -> Void)?

  let stepName = "Chapter"
  var contents: [Heading] { book.contents.map(\.heading) }

  init(_ book: WebBook, position: Position) {
    self.book = book
    self.position = book.sections.indices.contains(position.section) ? position : Position()

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = false
    configuration.setURLSchemeHandler(BookServer(book), forURLScheme: WebBook.scheme)
    configuration.userContentController.addUserScript(WKUserScript(
      source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: Self.world))
    webView = WKWebView(frame: .zero, configuration: configuration)
    super.init(frame: .zero)

    configuration.userContentController.add(self, contentWorld: Self.world, name: "reader")
    webView.navigationDelegate = self
    webView.underPageBackgroundColor = .textBackgroundColor
    webView.pageZoom = UserDefaults.standard.object(forKey: Self.zoomKey) as? Double ?? 1
    webView.autoresizingMask = [.width, .height]
    addSubview(webView)
    show(self.position.section, .offset(self.position.offset))
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  // The content controller retains its handler, which would keep a closed book alive.
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil {
      webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }
  }

  func open(heading index: Int) { follow(book.contents[index].url) }

  func step(_ delta: Int) {
    let section = currentSection + delta
    guard book.sections.indices.contains(section) else { return }
    show(section, .offset(0))
  }

  func zoom(_ change: Zoom) {
    switch change {
    case .larger: webView.pageZoom = min(webView.pageZoom + 0.1, 3)
    case .smaller: webView.pageZoom = max(webView.pageZoom - 0.1, 0.5)
    case .reset: webView.pageZoom = 1
    }
    UserDefaults.standard.set(Double(webView.pageZoom), forKey: Self.zoomKey)
  }

  func find(_ query: String) {
    guard case .ready = state else { return }
    find(query, sectionsLeft: book.sections.count)
  }

  // MARK: Navigation

  private var currentSection: Int {
    switch state {
    case .idle: return position.section
    case .loading(_, let section, _), .ready(let section): return section
    }
  }

  private func show(_ section: Int, _ target: Target) {
    let url = WebBook.url(path: book.sections[section].path)
    guard let navigation = webView.load(URLRequest(url: url)) else { return }
    webView.alphaValue = 0
    state = .loading(navigation, section: section, target)
  }

  private func follow(_ url: URL) {
    let path = WebBook.path(of: url)
    guard let section = book.sections.firstIndex(where: { $0.path == path }) else { return }
    show(section, url.fragment(percentEncoded: false).map { .fragment($0) } ?? .offset(0))
  }

  func webView(_ webView: WKWebView, didFinish finished: WKNavigation!) {
    guard case .loading(let navigation, let section, let target) = state, navigation === finished
    else { return }
    var arguments: [String: Any] = ["hasNext": section + 1 < book.sections.count,
                                    "offset": 0.0, "fragment": ""]
    switch target {
    case .offset(let offset): arguments["offset"] = offset
    case .fragment(let fragment): arguments["fragment"] = fragment
    case .match: break
    }
    webView.callAsyncJavaScript("return coffee.start(offset, fragment, hasNext)",
                                arguments: arguments, in: nil, in: Self.world) { [weak self] result in
      guard let self, case .loading(let current, _, _) = self.state, current === navigation
      else { return }
      self.state = .ready(section: section)
      self.webView.alphaValue = 1
      self.arrive(at: section, target, landed: try? result.get() as? Double)
    }
  }

  /// `landed` is the resulting scroll fraction, or nil when the section fits on screen.
  private func arrive(at section: Int, _ target: Target, landed: Double?) {
    // Restoring the saved place is not a move, even if layout rounds the fraction.
    if case .offset(position.offset) = target, section == position.section, landed != nil { return }
    let isLast = section == book.sections.count - 1
    move(to: Position(section: section, offset: landed ?? (isLast ? 1 : 0)))
    if case .match(let query, let sectionsLeft) = target { find(query, sectionsLeft: sectionsLeft) }
  }

  private func move(to next: Position) {
    guard next != position else { return }
    position = next
    onMove?(next, book.progress(at: next))
  }

  private func find(_ query: String, sectionsLeft: Int) {
    let configuration = WKFindConfiguration()
    configuration.wraps = false
    webView.find(query, configuration: configuration) { [weak self] result in
      guard let self, case .ready(let section) = self.state, !result.matchFound else { return }
      let count = self.book.sections.count
      for skipped in 0..<sectionsLeft {
        let next = (section + 1 + skipped) % count
        guard self.book.text(ofSection: next).range(of: query, options: .caseInsensitive) != nil
        else { continue }
        self.show(next, .match(query, sectionsLeft: sectionsLeft - skipped - 1))
        return
      }
      NSSound.beep()
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let url = action.request.url else { return decisionHandler(.cancel) }
    let isBook = url.scheme == WebBook.scheme
    switch action.navigationType {
    case .linkActivated:
      decisionHandler(.cancel)
      if isBook { follow(url) }
      else if ["http", "https", "mailto"].contains(url.scheme) { NSWorkspace.shared.open(url) }
    case .other:
      decisionHandler(isBook ? .allow : .cancel)
    default:
      decisionHandler(.cancel)
    }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    show(position.section, .offset(position.offset))
  }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard case .ready(let section) = state else { return }
    if let offset = message.body as? Double {
      move(to: Position(section: section, offset: offset))
    } else if message.body as? String == "next" {
      step(1)
    } else if message.body as? String == "previous", section > 0 {
      show(section - 1, .offset(1))
    }
  }

  // MARK: Page script

  private static let script = """
    const coffee = (() => {
      const style = document.createElementNS('http://www.w3.org/1999/xhtml', 'style');
      style.textContent = `
        :root { color-scheme: light dark; font-size: 18px !important; background: Canvas !important; }
        body { box-sizing: border-box; max-width: 38rem; margin: 0 auto !important;
          padding: 3rem 2rem 4rem !important; font: 1rem/1.6 ui-serif, Georgia, serif !important;
          overflow-wrap: break-word; }
        body, body * { color: CanvasText !important; background-color: transparent !important; }
        body :is(p, div, span, li, blockquote, td) { font-family: inherit !important; }
        body a:any-link { color: LinkText !important; }
        img, svg, video { max-width: 100% !important; max-height: 90vh; }
        img { height: auto; object-fit: contain; }
        pre { white-space: pre-wrap; }
        #coffee-next { display: block; margin: 4rem auto 0; padding: .5rem 1.25rem; cursor: pointer;
          font: 500 .8rem system-ui !important; border: 0; border-radius: 99px;
          background-color: color-mix(in srgb, CanvasText 10%, transparent) !important; }`;
      document.documentElement.append(style);

      const send = message => webkit.messageHandlers.reader.postMessage(message);
      const root = () => document.scrollingElement ?? document.documentElement;
      const range = () => Math.max(0, root().scrollHeight - root().clientHeight);
      let top = 0, fraction = 0, timer = null;

      const settle = () => {
        top = root().scrollTop;
        fraction = range() > 0 ? Math.min(1, Math.max(0, top / range())) : 0;
      };
      const place = offset => {
        root().scrollTo({ top: offset * range(), behavior: 'instant' });
        top = root().scrollTop;
        fraction = offset;
      };

      addEventListener('resize', () => place(fraction));
      addEventListener('scroll', () => {
        if (Math.abs(root().scrollTop - top) < 2) return;
        settle();
        timer ??= setTimeout(() => { timer = null; send(fraction); }, 200);
      });
      addEventListener('keydown', event => {
        if (event.metaKey || event.ctrlKey || event.altKey) return;
        const back = event.key === 'ArrowLeft' || event.key === 'PageUp' || (event.key === ' ' && event.shiftKey);
        const forward = event.key === 'ArrowRight' || event.key === 'PageDown' || (event.key === ' ' && !event.shiftKey);
        if (!back && !forward) return;
        event.preventDefault();
        if (forward && root().scrollTop >= range() - 2) send('next');
        else if (back && root().scrollTop <= 2) send('previous');
        else root().scrollBy({ top: (forward ? 0.9 : -0.9) * root().clientHeight, behavior: 'smooth' });
      });

      return {
        start(offset, fragment, hasNext) {
          if (hasNext && document.body) {
            const next = document.createElementNS('http://www.w3.org/1999/xhtml', 'button');
            next.id = 'coffee-next';
            next.textContent = 'Next Chapter';
            next.addEventListener('click', () => send('next'));
            document.body.append(next);
          }
          const anchor = fragment && document.getElementById(fragment);
          if (anchor) { anchor.scrollIntoView({ behavior: 'instant' }); settle(); }
          else place(offset);
          return range() > 0 ? fraction : null;
        }
      };
    })();
    """
}

// MARK: - PDF

final class PDFReader: NSView, Reader {
  private let pdfView = PDFView()
  private let headings: [(heading: Heading, outline: PDFOutline)]
  private var position: Position
  var onMove: ((Position, Double) -> Void)?

  let stepName = "Page"
  var contents: [Heading] { headings.map(\.heading) }

  init(_ document: PDFDocument, position: Position) {
    self.position = position
    headings = document.outlineRoot.map { Self.flatten($0, level: 0) } ?? []
    super.init(frame: .zero)
    pdfView.document = document
    pdfView.autoScales = true
    pdfView.autoresizingMask = [.width, .height]
    addSubview(pdfView)
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  // PDFView only scrolls to a page once it has a size, so restoring waits for the window.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    NotificationCenter.default.removeObserver(self)
    guard window != nil else { return }
    pdfView.frame = bounds
    pdfView.layoutDocumentView()
    if let page = pdfView.document?.page(at: position.section) { pdfView.go(to: page) }
    NotificationCenter.default.addObserver(self, selector: #selector(pageChanged),
                                           name: .PDFViewPageChanged, object: pdfView)
  }

  func open(heading index: Int) {
    let outline = headings[index].outline
    if let destination = outline.destination { pdfView.go(to: destination) }
    else if let action = outline.action { pdfView.perform(action) }
  }

  func step(_ delta: Int) {
    if delta > 0 { pdfView.goToNextPage(nil) } else { pdfView.goToPreviousPage(nil) }
  }

  func zoom(_ change: Zoom) {
    switch change {
    case .larger: pdfView.zoomIn(nil)
    case .smaller: pdfView.zoomOut(nil)
    case .reset: pdfView.autoScales = true
    }
  }

  func find(_ query: String) {
    guard let document = pdfView.document,
          let match = document.findString(query, fromSelection: pdfView.currentSelection,
                                          withOptions: .caseInsensitive)
            ?? document.findString(query, fromSelection: nil, withOptions: .caseInsensitive)
    else { return NSSound.beep() }
    pdfView.setCurrentSelection(match, animate: true)
    pdfView.scrollSelectionToVisible(nil)
  }

  @objc private func pageChanged() {
    guard let document = pdfView.document, let page = pdfView.currentPage else { return }
    let index = document.index(for: page)
    guard index != position.section else { return }
    position = Position(section: index)
    onMove?(position, Double(index + 1) / Double(document.pageCount))
  }

  private static func flatten(_ parent: PDFOutline, level: Int) -> [(heading: Heading, outline: PDFOutline)] {
    (0..<parent.numberOfChildren).compactMap(parent.child(at:)).flatMap { child in
      [(Heading(title: child.label ?? "Untitled", level: level), child)] + flatten(child, level: level + 1)
    }
  }
}
