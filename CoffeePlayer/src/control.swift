// Local control socket: newline-delimited JSON over an AF_UNIX stream in Application Support.
// One request per connection. Also provides the `--ctl` client used for polling from scripts.
import Foundation

enum ControlError: Error, CustomStringConvertible {
  case alreadyRunning
  case notSocket(String)
  case pathTooLong
  case bindFailed(Int32)

  var description: String {
    switch self {
    case .alreadyRunning: return "another CoffeePlayer instance owns the control socket"
    case .notSocket(let path): return "\(path) exists and is not a socket"
    case .pathTooLong: return "control socket path is too long"
    case .bindFailed(let code): return "bind failed (errno \(code))"
    }
  }
}

func controlSocketPath() -> String {
  if let override = ProcessInfo.processInfo.environment["COFFEEPLAYER_SOCK"], !override.isEmpty {
    return override
  }
  let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  let dir = base.appendingPathComponent("CoffeePlayer", isDirectory: true)
  try? FileManager.default.createDirectory(
    at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  return dir.appendingPathComponent("control.sock").path
}

private func withUnixAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(path.utf8)
  guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
  withUnsafeMutableBytes(of: &address.sun_path) { destination in
    destination.copyBytes(from: bytes)
    destination[bytes.count] = 0
  }
  return withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
}

private func writeAll(_ data: Data, to fd: Int32) {
  data.withUnsafeBytes { raw in
    guard let base = raw.baseAddress else { return }
    var offset = 0
    while offset < data.count {
      let sent = send(fd, base.advanced(by: offset), data.count - offset, 0)
      if sent > 0 {
        offset += sent
      } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
        usleep(2000)
      } else {
        return
      }
    }
  }
}

final class ControlServer {
  let path: String
  private var listenFD: Int32 = -1
  private var acceptSource: DispatchSourceRead?
  private var readSources: [Int32: DispatchSourceRead] = [:]
  private var buffers: [Int32: Data] = [:]
  private let queue = DispatchQueue(label: "coffeeplayer.control")
  private let handler: ([String: Any]) -> [String: Any]
  private var stopped = false
  // True only once bind() created the socket at `path`. deinit runs even when init throws, so
  // an unowned path must never be unlinked.
  private var ownsPath = false

  init(path: String, handler: @escaping ([String: Any]) -> [String: Any]) throws {
    self.path = path
    self.handler = handler

    var info = stat()
    if lstat(path, &info) == 0 {
      guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw ControlError.notSocket(path) }
      switch ControlClient.probe(path: path) {
      case .alive: throw ControlError.alreadyRunning
      case .refused: unlink(path)
      case .unknown: throw ControlError.alreadyRunning  // don't unlink a possibly live socket
      }
    }

    listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listenFD >= 0 else { throw ControlError.bindFailed(errno) }
    guard let bound = withUnixAddress(path, { bind(listenFD, $0, $1) }) else {
      close(listenFD)
      throw ControlError.pathTooLong
    }
    guard bound == 0 else {
      let code = errno
      close(listenFD)
      throw ControlError.bindFailed(code)
    }
    ownsPath = true
    guard listen(listenFD, 8) == 0 else {
      let code = errno
      close(listenFD)
      unlink(path)
      ownsPath = false
      throw ControlError.bindFailed(code)
    }
    chmod(path, 0o600)

    // The accept loop drains until EAGAIN; a blocking listener would park this serial queue
    // after the first client and stall the read/response work queued behind it.
    let flags = fcntl(listenFD, F_GETFL, 0)
    _ = fcntl(listenFD, F_SETFL, flags | O_NONBLOCK)

    let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
    source.setEventHandler { [weak self] in self?.acceptConnections() }
    source.setCancelHandler { [fd = listenFD] in close(fd) }
    source.resume()
    acceptSource = source
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    acceptSource?.cancel()
    acceptSource = nil
    for source in readSources.values { source.cancel() }
    readSources.removeAll()
    buffers.removeAll()
    if ownsPath {
      unlink(path)
      ownsPath = false
    }
  }

  deinit { stop() }

  private func acceptConnections() {
    while true {
      let fd = accept(listenFD, nil, nil)
      guard fd >= 0 else { return }
      let flags = fcntl(fd, F_GETFL, 0)
      _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

      let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
      source.setEventHandler { [weak self] in self?.read(fd) }
      source.setCancelHandler { [weak self] in
        close(fd)
        self?.buffers.removeValue(forKey: fd)
      }
      readSources[fd] = source
      buffers[fd] = Data()
      source.resume()
    }
  }

  private func read(_ fd: Int32) {
    var chunk = [UInt8](repeating: 0, count: 4096)
    let count = recv(fd, &chunk, chunk.count, 0)
    guard count > 0 else {
      closeConnection(fd)
      return
    }
    buffers[fd]?.append(contentsOf: chunk[0..<count])
    guard let buffer = buffers[fd], let newline = buffer.firstIndex(of: 0x0A) else { return }
    let line = buffer[..<newline]
    closeConnection(fd)
    respond(to: Data(line), on: fd)
  }

  private func respond(to line: Data, on fd: Int32) {
    var response: [String: Any] = ["ok": false, "error": "invalid request"]
    if let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
      DispatchQueue.main.sync { response = handler(request) }
    }
    var payload = (try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]))
      ?? Data(#"{"ok":false,"error":"encoding failed"}"#.utf8)
    payload.append(0x0A)
    writeAll(payload, to: fd)
  }

  private func closeConnection(_ fd: Int32) {
    readSources[fd]?.cancel()
    readSources.removeValue(forKey: fd)
  }
}

enum ControlClient {
  enum Probe { case alive, refused, unknown }

  static func probe(path: String, timeout: TimeInterval = 1) -> Probe {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return .unknown }
    defer { close(fd) }
    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    guard let connected = withUnixAddress(path, { connect(fd, $0, $1) }) else { return .unknown }
    if connected == 0 { return .alive }
    return (errno == ECONNREFUSED || errno == ENOENT) ? .refused : .unknown
  }

  static func send(_ request: [String: Any], path: String, timeout: TimeInterval = 2) -> [String: Any]? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    guard let connected = withUnixAddress(path, { connect(fd, $0, $1) }), connected == 0 else {
      return nil
    }
    guard var payload = try? JSONSerialization.data(withJSONObject: request) else { return nil }
    payload.append(0x0A)
    writeAll(payload, to: fd)

    var received = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = recv(fd, &chunk, chunk.count, 0)
      if count <= 0 { break }
      received.append(contentsOf: chunk[0..<count])
      if received.contains(0x0A) { break }
    }
    guard let newline = received.firstIndex(of: 0x0A) else { return nil }
    return (try? JSONSerialization.jsonObject(with: received[..<newline])) as? [String: Any]
  }
}

func runControlClient(_ arguments: [String], path: String) -> Int32 {
  guard let command = arguments.first else {
    FileHandle.standardError.write(
      "usage: CoffeePlayer --ctl state|play|pause|toggle|next|previous|seek <seconds>|open <paths...>\n"
        .data(using: .utf8)!)
    return 2
  }
  var request: [String: Any] = ["cmd": command]
  if command == "seek" {
    guard arguments.count > 1, let seconds = Double(arguments[1]) else {
      FileHandle.standardError.write("seek needs seconds\n".data(using: .utf8)!)
      return 2
    }
    request["seconds"] = seconds
  } else if command == "open" {
    request["paths"] = Array(arguments.dropFirst())
  }

  guard let response = ControlClient.send(request, path: path) else {
    FileHandle.standardError.write("CoffeePlayer is not running\n".data(using: .utf8)!)
    return 1
  }
  if let data = try? JSONSerialization.data(
    withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes]),
    let text = String(data: data, encoding: .utf8) {
    print(text)
  }
  return (response["ok"] as? Bool) == true ? 0 : 1
}
