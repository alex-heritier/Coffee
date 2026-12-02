// Thin Swift shell: AppKit window and AVFoundation playback. Playlist and formatting live in core.cpp.
import AppKit
import AVFoundation
import UniformTypeIdentifiers
import Darwin

private let kW: CGFloat = 420
private let kH: CGFloat = 150
private let kVideoH: CGFloat = 240
private let kPad: CGFloat = 20

private func borrow(_ p: UnsafePointer<CChar>?) -> String {
  p.map { String(cString: $0) } ?? ""
}

private func symbol(_ name: String) -> NSImage? {
  NSImage(systemSymbolName: name, accessibilityDescription: name)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow!
  private var nowPlaying: NSTextField!
  private var time: NSTextField!
  private var slider: NSSlider!
  private var playButton: NSButton!
  private var videoView: NSView!
  private var playerLayer: AVPlayerLayer!
  private var imageView: NSImageView!
  private var player: AVPlayer?
  private var showingImage = false
  private var loadedDuration: Double = 0
  private var endObserver: NSObjectProtocol?
  private var timer: Timer?
  private var keyMonitor: Any?
  private var control: ControlServer?

  func applicationDidFinishLaunching(_ notification: Notification) {
    buildMenu()
    buildWindow()
    addArguments()
    NSApp.activate(ignoringOtherApps: true)
    if cp_playlist_count() > 0 {
      _ = cp_playlist_select(0)
      loadCurrent(autoplay: true)
    } else {
      nowPlaying.stringValue = "Open audio, video, or image files"
    }
    timer = Timer.scheduledTimer(timeInterval: 0.125, target: self, selector: #selector(tick),
                                 userInfo: nil, repeats: true)
    RunLoop.main.add(timer!, forMode: .common)

    // Space toggles playback no matter which control has focus. Skip it while a text field is
    // being edited so typing spaces still works if one is ever added.
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.keyCode == 49,
            event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
        return event
      }
      if self.window.firstResponder is NSTextView { return event }
      self.togglePlay(nil)
      return nil
    }

    do {
      control = try ControlServer(path: controlSocketPath()) { [weak self] request in
        self?.handleControl(request) ?? ["ok": false, "error": "no player"]
      }
    } catch ControlError.alreadyRunning {
      FileHandle.standardError.write(
        "CoffeePlayer: control socket belongs to another instance\n".data(using: .utf8)!)
    } catch {
      FileHandle.standardError.write(
        "CoffeePlayer: control socket unavailable: \(error)\n".data(using: .utf8)!)
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    control?.stop()
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

  // Finder double-click, drag onto the Dock icon, and `open -a CoffeePlayer file` arrive here.
  func application(_ sender: NSApplication, openFiles filenames: [String]) {
    guard !filenames.isEmpty else {
      sender.reply(toOpenOrPrint: .failure)
      return
    }
    let first = Int(cp_playlist_count())
    for path in filenames { enqueue(path) }
    sender.reply(toOpenOrPrint: .success)
    // AppKit can deliver open-documents before applicationDidFinishLaunching; the playlist is
    // already updated and launch will start index 0. Only touch the UI once it exists.
    // `first` is captured before adding: already-queued files are skipped, so counting
    // backwards from the new size would reselect the wrong track.
    guard nowPlaying != nil else { return }
    if first < Int(cp_playlist_count()), cp_playlist_select(Int32(first)) != 0 {
      loadCurrent(autoplay: true)
    }
  }

  // MARK: - Layout

  private func buildMenu() {
    let main = NSMenu()

    let appItem = NSMenuItem()
    main.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit CoffeePlayer", action: #selector(NSApplication.terminate(_:)),
                    keyEquivalent: "q")
    appItem.submenu = appMenu

    let playbackItem = NSMenuItem()
    main.addItem(playbackItem)
    let playback = NSMenu()
    let entries: [(String, Selector, String)] = [
      ("Play/Pause", #selector(togglePlay(_:)), " "),
      ("Next", #selector(next(_:)), "]"),
      ("Previous", #selector(previous(_:)), "["),
      ("Open…", #selector(openFiles(_:)), "o"),
    ]
    for (title, action, key) in entries {
      let item = playback.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.target = self
    }
    playbackItem.submenu = playback
    NSApp.mainMenu = main
  }

  private func buildWindow() {
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: kW, height: kH),
      styleMask: [.titled, .closable, .miniaturizable],
      backing: .buffered, defer: false)
    window.title = "CoffeePlayer"
    window.isReleasedWhenClosed = false
    window.center()

    let view = window.contentView!

    nowPlaying = NSTextField(labelWithString: "")
    nowPlaying.frame = NSRect(x: kPad, y: 112, width: kW - 2 * kPad, height: 20)
    nowPlaying.lineBreakMode = .byTruncatingMiddle
    nowPlaying.font = .systemFont(ofSize: 13, weight: .medium)
    view.addSubview(nowPlaying)

    time = NSTextField(labelWithString: "0:00 / 0:00")
    time.frame = NSRect(x: kPad, y: 88, width: 140, height: 18)
    time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    time.textColor = .secondaryLabelColor
    view.addSubview(time)

    slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: self, action: #selector(seek(_:)))
    slider.frame = NSRect(x: kPad, y: 62, width: kW - 2 * kPad, height: 24)
    slider.isContinuous = true
    view.addSubview(slider)

    playButton = transportButton("play.fill", action: #selector(togglePlay(_:)), label: "Play")
    playButton.frame = NSRect(x: kPad, y: 18, width: 56, height: 32)
    view.addSubview(playButton)

    let previous = transportButton("backward.fill", action: #selector(previous(_:)),
                                   label: "Previous")
    previous.frame = NSRect(x: kPad + 64, y: 18, width: 48, height: 32)
    view.addSubview(previous)

    let next = transportButton("forward.fill", action: #selector(next(_:)), label: "Next")
    next.frame = NSRect(x: kPad + 120, y: 18, width: 48, height: 32)
    view.addSubview(next)

    let open = NSButton(title: "Open…", target: self, action: #selector(openFiles(_:)))
    open.bezelStyle = .rounded
    open.frame = NSRect(x: kW - kPad - 90, y: 18, width: 90, height: 32)
    view.addSubview(open)

    // Media area lives above the transport. The window starts at audio height with the
    // view hidden; showing a video or image grows the window to reveal it.
    let video = NSView(frame: NSRect(x: kPad, y: kH, width: kW - 2 * kPad, height: kVideoH))
    video.wantsLayer = true
    video.layer?.backgroundColor = NSColor.black.cgColor
    let layer = AVPlayerLayer()
    layer.videoGravity = .resizeAspect
    layer.frame = video.bounds
    layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    video.layer?.addSublayer(layer)
    let image = NSImageView(frame: video.bounds)
    image.imageScaling = .scaleProportionallyUpOrDown
    image.autoresizingMask = [.width, .height]
    image.animates = true
    image.isHidden = true
    video.addSubview(image)
    video.isHidden = true
    view.addSubview(video)
    videoView = video
    playerLayer = layer
    imageView = image

    window.makeKeyAndOrderFront(nil)
  }

  private func transportButton(_ name: String, action: Selector, label: String) -> NSButton {
    let button = NSButton(image: symbol(name) ?? NSImage(), target: self, action: action)
    button.bezelStyle = .rounded
    button.imagePosition = .imageOnly
    button.setAccessibilityLabel(label)
    button.toolTip = label
    return button
  }

  // MARK: - Playlist

  private func addArguments() {
    for argument in CommandLine.arguments.dropFirst() {
      let path = (argument as NSString).standardizingPath
      if FileManager.default.fileExists(atPath: path) {
        enqueue(path)
      }
    }
  }

  // Queue a file unless it is already queued. Command-line files also arrive through the
  // open-documents event, so every add path funnels here to avoid duplicates.
  private func enqueue(_ raw: String) {
    let path = (raw as NSString).standardizingPath
    if cp_playlist_contains(path) == 0 {
      cp_playlist_add(path)
    }
  }

  private func setMediaVisible(_ visible: Bool) {
    if videoView.isHidden == !visible { return }
    videoView.isHidden = !visible
    let oldHeight = window.contentView?.frame.size.height ?? kH
    let newHeight = visible ? kH + kVideoH + kPad : kH
    var frame = window.frame
    frame.origin.y -= (newHeight - oldHeight)
    frame.size.height += (newHeight - oldHeight)
    window.setFrame(frame, display: true)
  }

  private func isImagePath(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension
    guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
    return type.conforms(to: .image)
  }

  // Display a still image in the media pane. Images have no duration: they stay
  // on screen until the user steps to another track.
  private func showImage(_ picture: NSImage, path: String) {
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
      self.endObserver = nil
    }
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    loadedDuration = 0
    showingImage = true
    playerLayer.isHidden = true
    imageView.image = picture
    imageView.isHidden = false
    setMediaVisible(true)
    playButton.image = symbol("play.fill")
    time.stringValue = "\(borrow(cp_clock(0))) / \(borrow(cp_clock(0)))"
    slider.doubleValue = 0
    FileHandle.standardError.write("CoffeePlayer: showing \(path)\n".data(using: .utf8)!)
  }

  private func loadCurrent(autoplay: Bool) {
    let path = borrow(cp_playlist_current())
    guard !path.isEmpty else {
      nowPlaying.stringValue = "Open audio, video, or image files"
      return
    }
    let name = borrow(cp_basename(path))
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
      self.endObserver = nil
    }
    // Images skip the AV pipeline and show immediately; anything NSImage cannot
    // read falls through to audio/video probing below.
    if isImagePath(path), let picture = NSImage(contentsOfFile: path) {
      nowPlaying.stringValue = name
      window.title = "CoffeePlayer — \(name)"
      showImage(picture, path: path)
      return
    }
    loadedDuration = 0
    showingImage = false
    imageView.image = nil
    imageView.isHidden = true
    playerLayer.isHidden = false
    let item = AVPlayerItem(url: URL(fileURLWithPath: path))
    if let player {
      player.replaceCurrentItem(with: item)
    } else {
      let fresh = AVPlayer(playerItem: item)
      player = fresh
      playerLayer.player = fresh
    }
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
      self?.itemDidFinish()
    }
    nowPlaying.stringValue = name
    window.title = "CoffeePlayer — \(name)"
    if autoplay { play() }
    updateTime()
    // Track list and duration resolve asynchronously; ignore late results when the
    // selection has already moved on to another item.
    Task { [weak self, weak item] in
      guard let self, let item else { return }
      // Unreadable files throw; treat them like trackless ones so they land in the
      // "Can't play" branch below instead of stalling silently.
      let audio = (try? await item.asset.loadTracks(withMediaType: .audio)) ?? []
      let video = (try? await item.asset.loadTracks(withMediaType: .video)) ?? []
      let duration = (try? await item.asset.load(.duration)) ?? .zero
      await MainActor.run {
        guard self.player?.currentItem === item else { return }
        if audio.isEmpty && video.isEmpty {
          // Extensionless images land here; anything NSImage reads is shown.
          if let picture = NSImage(contentsOfFile: path) {
            self.showImage(picture, path: path)
            return
          }
          self.nowPlaying.stringValue = "Can't play \(name)"
          self.player?.pause()
          self.player = nil
          self.playerLayer.player = nil
          if let observer = self.endObserver {
            NotificationCenter.default.removeObserver(observer)
            self.endObserver = nil
          }
          self.showingImage = false
          self.imageView.image = nil
          self.imageView.isHidden = true
          self.playerLayer.isHidden = false
          self.setMediaVisible(false)
          FileHandle.standardError.write(
            "CoffeePlayer: cannot play \(path): unsupported format\n".data(using: .utf8)!)
          return
        }
        let seconds = duration.seconds
        self.loadedDuration = seconds.isFinite && seconds > 0 ? seconds : 0
        self.setMediaVisible(!video.isEmpty)
        if self.loadedDuration > 0 {
          FileHandle.standardError.write(
            "CoffeePlayer: playing \(path) (\(String(format: "%.1f", self.loadedDuration))s)\n"
              .data(using: .utf8)!)
        }
        self.updateTime()
      }
    }
  }

  private func play() {
    guard player != nil else {
      if cp_playlist_count() > 0 { loadCurrent(autoplay: true) }
      return
    }
    if showingImage { return }
    player?.play()
    playButton.image = symbol("pause.fill")
  }

  @objc private func togglePlay(_ sender: Any?) {
    guard let player else {
      if cp_playlist_count() > 0 { loadCurrent(autoplay: true) }
      return
    }
    if player.rate != 0 {
      player.pause()
      playButton.image = symbol("play.fill")
    } else {
      play()
    }
  }

  @objc private func next(_ sender: Any?) {
    if cp_playlist_next() != 0 { loadCurrent(autoplay: true) }
  }

  @objc private func previous(_ sender: Any?) {
    if cp_playlist_prev() != 0 { loadCurrent(autoplay: true) }
  }

  @objc private func seek(_ sender: Any?) {
    guard let player else { return }
    let duration = currentDuration()
    guard duration > 0 else { return }
    let target = cp_clamp(slider.doubleValue * duration, duration)
    player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    updateTime()
  }

  @objc private func openFiles(_ sender: Any?) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.allowedContentTypes = [.audio, .movie, .video, .image]
    guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
    let first = Int(cp_playlist_count())
    for url in panel.urls { enqueue(url.path) }
    if first < Int(cp_playlist_count()),
       cp_playlist_select(Int32(cp_playlist_count() - 1)) != 0 {
      loadCurrent(autoplay: true)
    }
  }

  // MARK: - Local control socket

  func handleControl(_ request: [String: Any]) -> [String: Any] {
    guard let command = request["cmd"] as? String else {
      return ["ok": false, "error": "missing cmd"]
    }
    switch command {
    case "state":
      break
    case "play":
      if player == nil {
        if cp_playlist_count() > 0 { loadCurrent(autoplay: true) }
      } else {
        play()
      }
    case "pause":
      player?.pause()
      playButton.image = symbol("play.fill")
    case "toggle":
      togglePlay(nil)
    case "next":
      next(nil)
    case "previous", "prev":
      previous(nil)
    case "seek":
      guard let seconds = request["seconds"] as? Double, let player,
            currentDuration() > 0 else {
        return ["ok": false, "error": "seek needs seconds and a loaded track"]
      }
      player.seek(to: CMTime(seconds: cp_clamp(seconds, currentDuration()),
                             preferredTimescale: 600))
      updateTime()
    case "open":
      guard let paths = request["paths"] as? [String], !paths.isEmpty else {
        return ["ok": false, "error": "open needs paths"]
      }
      let first = Int(cp_playlist_count())
      for path in paths { enqueue(path) }
      if first < Int(cp_playlist_count()), cp_playlist_select(Int32(first)) != 0 {
        loadCurrent(autoplay: true)
      }
    default:
      return ["ok": false, "error": "unknown command: \(command)"]
    }
    return ["ok": true, "state": stateSnapshot()]
  }

  private func stateSnapshot() -> [String: Any] {
    let duration = currentDuration()
    let position = currentTime()
    return [
      "file": borrow(cp_playlist_current()),
      "index": Int(cp_playlist_index()),
      "count": Int(cp_playlist_count()),
      "playing": (player?.rate ?? 0) != 0,
      "position": position.isFinite ? position : 0,
      "duration": duration.isFinite ? duration : 0,
    ]
  }

  // MARK: - Playback state

  private func currentDuration() -> Double { loadedDuration }

  private func currentTime() -> Double {
    let seconds = player?.currentTime().seconds ?? 0
    return seconds.isFinite && seconds >= 0 ? seconds : 0
  }

  @objc private func tick(_ sender: Any?) { updateTime() }

  private func updateTime() {
    guard player != nil else { return }
    let duration = currentDuration()
    let current = currentTime()
    time.stringValue = "\(borrow(cp_clock(current))) / \(borrow(cp_clock(duration)))"
    if duration > 0 { slider.doubleValue = current / duration }
    if player?.rate != 0 { playButton.image = symbol("pause.fill") }
  }

  private func itemDidFinish() {
    if cp_playlist_advance() != 0 {
      loadCurrent(autoplay: true)
    } else {
      player?.seek(to: .zero)
      updateTime()
      playButton.image = symbol("play.fill")
    }
  }
}

@main
struct CoffeePlayerMain {
  static func main() {
    let arguments = CommandLine.arguments
    if let flag = arguments.firstIndex(of: "--ctl") {
      exit(runControlClient(Array(arguments.dropFirst(flag + 1)), path: controlSocketPath()))
    }
    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    app.delegate = delegate
    // NSApplication.delegate is unowned; keep the object alive for the whole run loop.
    withExtendedLifetime(delegate) { app.run() }
  }
}
