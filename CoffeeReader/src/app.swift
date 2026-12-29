// The window: a list of books beside the open one.
import AppKit
import UniformTypeIdentifiers

private extension NSToolbarItem.Identifier {
  static let add = Self("add")
  static let contents = Self("contents")
  static let find = Self("find")
}

private func identifier(_ name: String) -> NSUserInterfaceItemIdentifier { .init(name) }

final class BookCell: NSTableCellView {
  private let title = NSTextField(labelWithString: "")
  private let detail = NSTextField(labelWithString: "")

  init() {
    super.init(frame: .zero)
    identifier = CoffeeReader.identifier("book")
    title.font = .systemFont(ofSize: 13, weight: .semibold)
    detail.font = .systemFont(ofSize: 11)
    detail.textColor = .secondaryLabelColor
    for label in [title, detail] { label.lineBreakMode = .byTruncatingTail }
    let stack = NSStackView(views: [title, detail])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 3
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("not used") }

  func show(_ book: Book) {
    title.stringValue = book.title
    title.toolTip = book.title
    detail.stringValue = [progressLabel(book), book.author].filter { !$0.isEmpty }.joined(separator: "  ")
  }
}

private func progressLabel(_ book: Book) -> String {
  switch book.progress {
  case ...0: return "New"
  case 0.995...: return "Finished"
  default: return "\(max(1, Int(book.progress * 100)))%"
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
  NSToolbarDelegate, NSMenuDelegate, NSMenuItemValidation {
  private enum Pane {
    case empty
    case reading(Book.ID, Reader)
    case failed(Book.ID)

    var bookID: Book.ID? {
      switch self {
      case .empty: return nil
      case .reading(let id, _), .failed(let id): return id
      }
    }
  }

  private let library: Library
  private var visible: [Book] = []
  private var pane = Pane.empty

  private let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
    backing: .buffered, defer: false)
  private let split = NSSplitViewController()
  private let table = NSTableView()
  private let filter = NSSearchField()
  private let detail = NSView()
  private let findItem = NSSearchToolbarItem(itemIdentifier: .find)
  private let contentsItem = NSMenuToolbarItem(itemIdentifier: .contents)

  init(library: Library) { self.library = library }

  // Files opened from Finder arrive before didFinishLaunching, so the window is ready first.
  func applicationWillFinishLaunching(_ notification: Notification) {
    NSApp.mainMenu = makeMenu()
    buildWindow()
    refresh()
    show(library.books.first?.id)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func applicationWillTerminate(_ notification: Notification) { library.flush() }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  func application(_ application: NSApplication, open urls: [URL]) { add(urls) }

  // MARK: - Library

  private var currentBook: Book? {
    pane.bookID.flatMap { id in library.books.first { $0.id == id } }
  }

  private var reader: Reader? {
    if case .reading(_, let reader) = pane { return reader }
    return nil
  }

  private func add(_ urls: [URL]) {
    var added: Book.ID?
    var failures: [String] = []
    for url in urls {
      do { added = try library.add(url).id }
      catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
    }
    if let added {
      filter.stringValue = ""
      refresh()
      show(added)
    }
    if !failures.isEmpty { warn("Some files could not be added.", failures.joined(separator: "\n")) }
  }

  private func show(_ id: Book.ID?) {
    guard id != pane.bookID else { return }
    detail.subviews.forEach { $0.removeFromSuperview() }
    if let id, let book = library.books.first(where: { $0.id == id }) {
      do {
        let reader = try makeReader(for: book, at: library.url(of: book))
        reader.onMove = { [weak self] position, progress in
          self?.library.record(position, progress: progress, for: id)
          self?.refresh()
        }
        pane = .reading(id, reader)
        fill(detail, with: reader)
      } catch {
        pane = .failed(id)
        placeholder("This book could not be opened.\n\(error.localizedDescription)")
      }
    } else {
      pane = .empty
      placeholder(library.books.isEmpty
        ? "Add an EPUB, PDF, or text file to start reading." : "Choose a book to start reading.",
        button: library.books.isEmpty)
    }
    contentsItem.isEnabled = reader?.contents.isEmpty == false
    refresh()
  }

  private func refresh() {
    let query = filter.stringValue.trimmingCharacters(in: .whitespaces)
    visible = library.books.filter {
      query.isEmpty || $0.title.localizedStandardContains(query) || $0.author.localizedStandardContains(query)
    }
    table.reloadData()
    if let row = visible.firstIndex(where: { $0.id == pane.bookID }) {
      table.selectRowIndexes([row], byExtendingSelection: false)
    }
    window.title = currentBook?.title ?? "CoffeeReader"
    window.subtitle = currentBook.map(progressLabel) ?? ""
  }

  private func warn(_ message: String, _ detail: String) {
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = detail
    alert.runModal()
  }

  // MARK: - List

  func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    let cell = tableView.makeView(withIdentifier: identifier("book"), owner: nil) as? BookCell ?? BookCell()
    cell.show(visible[row])
    return cell
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if visible.indices.contains(table.selectedRow) { show(visible[table.selectedRow].id) }
  }

  func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                 proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
    guard droppedFiles(info).contains(where: { Book.Format($0) != nil }) else { return [] }
    tableView.setDropRow(-1, dropOperation: .on)
    return .copy
  }

  func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                 dropOperation: NSTableView.DropOperation) -> Bool {
    let urls = droppedFiles(info)
    // Import after the drop returns so a failure alert does not block the dragging app.
    DispatchQueue.main.async { self.add(urls) }
    return true
  }

  private func droppedFiles(_ info: NSDraggingInfo) -> [URL] {
    info.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
  }

  // MARK: - Actions

  @objc private func addBooks(_ sender: Any?) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.epub, .pdf, .plainText]
    panel.prompt = "Add"
    if panel.runModal() == .OK { add(panel.urls) }
  }

  @objc private func filterChanged(_ sender: Any?) { refresh() }

  /// The clicked row for the list's context menu, otherwise the open book.
  private func subject(of sender: Any?) -> Book? {
    guard (sender as? NSMenuItem)?.menu === table.menu else { return currentBook }
    return visible.indices.contains(table.clickedRow) ? visible[table.clickedRow] : nil
  }

  @objc private func showInFinder(_ sender: Any?) {
    guard let book = subject(of: sender) else { return }
    NSWorkspace.shared.activateFileViewerSelecting([library.url(of: book)])
  }

  @objc private func deleteBook(_ sender: Any?) {
    guard let book = subject(of: sender) else { return }
    let alert = NSAlert()
    alert.messageText = "Delete “\(book.title)”?"
    alert.informativeText = "CoffeeReader's copy moves to the Trash and your place in it is lost."
    alert.addButton(withTitle: "Delete").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: window) { response in
      guard response == .alertFirstButtonReturn else { return }
      self.remove(book)
    }
  }

  private func remove(_ book: Book) {
    let row = visible.firstIndex { $0.id == book.id } ?? 0
    do { try library.remove(book) }
    catch { warn("The book could not be fully deleted.", error.localizedDescription) }
    refresh()
    guard currentBook == nil else { return }
    show(visible.isEmpty ? nil : visible[min(row, visible.count - 1)].id)
  }

  @objc private func openHeading(_ sender: NSMenuItem) { reader?.open(heading: sender.tag) }
  @objc private func nextSection(_ sender: Any?) { reader?.step(1) }
  @objc private func previousSection(_ sender: Any?) { reader?.step(-1) }
  @objc private func zoomIn(_ sender: Any?) { reader?.zoom(.larger) }
  @objc private func zoomOut(_ sender: Any?) { reader?.zoom(.smaller) }
  @objc private func zoomReset(_ sender: Any?) { reader?.zoom(.reset) }
  @objc private func focusFind(_ sender: Any?) { findItem.beginSearchInteraction() }

  @objc private func findNext(_ sender: Any?) {
    let query = findItem.searchField.stringValue
    if !query.isEmpty { reader?.find(query) }
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(nextSection(_:)): item.title = "Next \(reader?.stepName ?? "Chapter")"
    case #selector(previousSection(_:)): item.title = "Previous \(reader?.stepName ?? "Chapter")"
    // Command-Delete belongs to the text field while one is being edited.
    case #selector(deleteBook(_:)) where window.firstResponder is NSTextView: return false
    case #selector(deleteBook(_:)), #selector(showInFinder(_:)): return subject(of: item) != nil
    case #selector(addBooks(_:)): return true
    default: break
    }
    return reader != nil
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    for (index, heading) in (reader?.contents ?? []).enumerated() {
      let item = menu.addItem(withTitle: heading.title, action: #selector(openHeading(_:)), keyEquivalent: "")
      item.target = self
      item.tag = index
      item.indentationLevel = min(heading.level, 15)
    }
  }

  // MARK: - Layout

  private func buildWindow() {
    table.addTableColumn(NSTableColumn(identifier: identifier("book")))
    table.headerView = nil
    table.style = .sourceList
    table.rowHeight = 50
    table.dataSource = self
    table.delegate = self
    table.registerForDraggedTypes([.fileURL])
    table.setAccessibilityLabel("Books")
    let rowMenu = NSMenu()
    rowMenu.addItem(withTitle: "Show in Finder", action: #selector(showInFinder(_:)), keyEquivalent: "").target = self
    rowMenu.addItem(withTitle: "Delete…", action: #selector(deleteBook(_:)), keyEquivalent: "").target = self
    table.menu = rowMenu

    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    filter.placeholderString = "Filter Books"
    filter.target = self
    filter.action = #selector(filterChanged(_:))

    let sidebar = NSView()
    for view in [filter, scroll] {
      view.translatesAutoresizingMaskIntoConstraints = false
      sidebar.addSubview(view)
    }
    NSLayoutConstraint.activate([
      filter.topAnchor.constraint(equalTo: sidebar.safeAreaLayoutGuide.topAnchor, constant: 6),
      filter.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
      filter.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
      scroll.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: 6),
      scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
    ])

    let sidebarController = NSViewController()
    sidebarController.view = sidebar
    let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
    sidebarItem.minimumThickness = 220
    sidebarItem.maximumThickness = 400
    let detailController = NSViewController()
    detailController.view = detail
    let detailItem = NSSplitViewItem(viewController: detailController)
    detailItem.minimumThickness = 360
    split.addSplitViewItem(sidebarItem)
    split.addSplitViewItem(detailItem)
    placeholder("Add an EPUB, PDF, or text file to start reading.", button: true)

    window.isReleasedWhenClosed = false
    window.contentViewController = split
    window.setContentSize(NSSize(width: 1000, height: 700))
    window.contentMinSize = NSSize(width: 600, height: 400)
    window.backgroundColor = .textBackgroundColor
    findItem.searchField.placeholderString = "Find in Book"
    findItem.searchField.sendsWholeSearchString = true
    findItem.searchField.target = self
    findItem.searchField.action = #selector(findNext(_:))
    configure(contentsItem, "Contents", "list.bullet")
    contentsItem.menu = NSMenu()
    contentsItem.menu.delegate = self
    contentsItem.autovalidates = false
    let toolbar = NSToolbar(identifier: "main")
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    window.toolbar = toolbar
    window.center()
    window.setFrameAutosaveName("main")
    split.splitView.autosaveName = "main"
  }

  private func fill(_ container: NSView, with view: NSView) {
    view.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(view)
    NSLayoutConstraint.activate([
      view.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
      view.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor),
      view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
  }

  private func placeholder(_ text: String, button: Bool = false) {
    detail.subviews.forEach { $0.removeFromSuperview() }
    let label = NSTextField(wrappingLabelWithString: text)
    label.alignment = .center
    label.textColor = .secondaryLabelColor
    label.font = .systemFont(ofSize: 15)
    let stack = NSStackView(views: [label])
    stack.orientation = .vertical
    stack.spacing = 14
    if button {
      stack.addArrangedSubview(NSButton(title: "Add Books…", target: self, action: #selector(addBooks(_:))))
    }
    stack.translatesAutoresizingMaskIntoConstraints = false
    detail.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: detail.safeAreaLayoutGuide.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: detail.centerYAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
    ])
  }

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.toggleSidebar, .add, .sidebarTrackingSeparator, .flexibleSpace, .contents, .find]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
               willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
    switch id {
    case .find:
      return findItem
    case .add:
      let item = NSToolbarItem(itemIdentifier: id)
      configure(item, "Add Books", "plus")
      item.target = self
      item.action = #selector(addBooks(_:))
      return item
    case .contents:
      return contentsItem
    default:
      return nil
    }
  }

  private func configure(_ item: NSToolbarItem, _ label: String, _ symbol: String) {
    item.label = label
    item.toolTip = label
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    item.isBordered = true
  }

  private func makeMenu() -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
      let menu = NSMenu(title: title)
      menu.items = items
      let holder = NSMenuItem()
      holder.submenu = menu
      main.addItem(holder)
      return menu
    }
    func system(_ title: String, _ action: Selector, _ key: String,
                _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = modifiers
      return item
    }
    func own(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
      let item = system(title, action, key)
      item.target = self
      return item
    }

    _ = submenu("CoffeeReader", [
      system("About CoffeeReader", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
      .separator(),
      system("Hide CoffeeReader", #selector(NSApplication.hide(_:)), "h"),
      system("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
      .separator(),
      system("Quit CoffeeReader", #selector(NSApplication.terminate(_:)), "q"),
    ])
    _ = submenu("File", [
      own("Add Books…", #selector(addBooks(_:)), "o"),
      system("Close", #selector(NSWindow.performClose(_:)), "w"),
      .separator(),
      own("Show in Finder", #selector(showInFinder(_:)), ""),
      own("Delete…", #selector(deleteBook(_:)), "\u{8}"),
    ])
    _ = submenu("Edit", [
      system("Undo", Selector(("undo:")), "z"),
      system("Redo", Selector(("redo:")), "z", [.command, .shift]),
      .separator(),
      system("Cut", #selector(NSText.cut(_:)), "x"),
      system("Copy", #selector(NSText.copy(_:)), "c"),
      system("Paste", #selector(NSText.paste(_:)), "v"),
      system("Select All", #selector(NSText.selectAll(_:)), "a"),
      .separator(),
      own("Find in Book", #selector(focusFind(_:)), "f"),
      own("Find Next", #selector(findNext(_:)), "g"),
    ])
    _ = submenu("View", [
      own("Larger", #selector(zoomIn(_:)), "="),
      own("Smaller", #selector(zoomOut(_:)), "-"),
      own("Actual Size", #selector(zoomReset(_:)), "0"),
      .separator(),
      own("Next Chapter", #selector(nextSection(_:)), "]"),
      own("Previous Chapter", #selector(previousSection(_:)), "["),
      .separator(),
      system("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
      system("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
    ])
    NSApp.windowsMenu = submenu("Window", [
      system("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
      system("Zoom", #selector(NSWindow.performZoom(_:)), ""),
    ])
    return main
  }
}

@main
struct CoffeeReaderMain {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    do {
      let delegate = AppDelegate(library: try Library(root: Library.defaultRoot))
      app.delegate = delegate
      // NSApplication.delegate is unowned; keep the object alive for the whole run loop.
      withExtendedLifetime(delegate) { app.run() }
    } catch {
      // Quit rather than start empty, which would overwrite an index that may be recoverable.
      let alert = NSAlert()
      alert.messageText = "The CoffeeReader library could not be opened."
      alert.informativeText = "\(Library.defaultRoot.path)\n\n\(error.localizedDescription)"
      alert.runModal()
      exit(1)
    }
  }
}
