import Darwin
import Foundation

func socketError() -> POSIXError { POSIXError(.init(rawValue: errno) ?? .EIO) }

func withAddress(_ path: String, operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
  var addr = sockaddr_un()
  let bytes = path.utf8CString
  guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path), !path.utf8.contains(0) else {
    throw POSIXError(.ENAMETOOLONG)
  }
  addr.sun_family = sa_family_t(AF_UNIX)
  addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
  withUnsafeMutableBytes(of: &addr.sun_path) {
    $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
  }
  let length = socklen_t(addr.sun_len)
  let rc = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, length) }
  }
  guard rc == 0 else { throw socketError() }
}

// Descriptor ownership follows this object, including outstanding dispatch callbacks.
final class UnixStream: Sendable {
  let fd: Int32
  init(_ descriptor: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
    guard descriptor >= 0 else { throw socketError() }
    var one: Int32 = 1
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
    else {
      let error = socketError()
      Darwin.close(descriptor)
      throw error
    }
    fd = descriptor
  }
  deinit { Darwin.close(fd) }
  func timeout(_ seconds: TimeInterval) throws {
    guard seconds.isFinite, seconds >= 0, seconds <= Double(Int32.max) else {
      throw POSIXError(.EINVAL)
    }
    var time = timeval(
      tv_sec: Int(seconds), tv_usec: Int32((seconds.truncatingRemainder(dividingBy: 1)) * 1e6))
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
      guard setsockopt(fd, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size)) == 0
      else { throw socketError() }
    }
  }
  func write<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    var data = try encoder.encode(value)
    data.append(10)
    try data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let n = send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw socketError() }
        offset += n
      }
    }
  }
  func read(into buffer: inout Data, blocking: Bool) throws {
    var bytes = [UInt8](repeating: 0, count: 8192)
    while true {
      let n = recv(fd, &bytes, bytes.count, blocking ? 0 : MSG_DONTWAIT)
      if n < 0 && errno == EINTR { continue }
      if n < 0 && !blocking && errno == EAGAIN { return }
      if n < 0 { throw socketError() }
      guard n > 0 else { throw POSIXError(.ECONNRESET) }
      guard buffer.count + n <= 4 * 1024 * 1024 else { throw POSIXError(.EMSGSIZE) }
      buffer.append(contentsOf: bytes.prefix(n))
      return
    }
  }
  func response(buffer: inout Data) throws -> BrokerResponse {
    while true {
      if let frame = try nextFrame(BrokerResponse.self, buffer: &buffer) { return frame }
      try read(into: &buffer, blocking: true)
    }
  }
}

func nextFrame<T: Decodable>(_ type: T.Type, buffer: inout Data) throws -> T? {
  guard let end = buffer.firstIndex(of: 10) else { return nil }
  let decoder = JSONDecoder()
  decoder.dateDecodingStrategy = .iso8601
  let message = try decoder.decode(type, from: buffer[..<end])
  buffer.removeSubrange(...end)
  return message
}

public final class BrokerClient: @unchecked Sendable {
  private let connectStream: @Sendable () throws -> UnixStream
  public init(socketPath: String = MemLanePaths.default.socketPath) {
    connectStream = {
      let stream = try UnixStream()
      try withAddress(socketPath) { Darwin.connect(stream.fd, $0, $1) }
      return stream
    }
  }
  init(connect: @escaping @Sendable () throws -> UnixStream) { connectStream = connect }
  public func isServerAvailable() -> Bool {
    (try? sendOneShot(BrokerRequest(op: "ping"), timeoutSeconds: 1).state) == "pong"
  }
  public func sendOneShot(_ request: BrokerRequest, timeoutSeconds: TimeInterval = 5.0) throws
    -> BrokerResponse
  {
    let stream = try connectStream()
    try stream.timeout(timeoutSeconds)
    try stream.write(request)
    var buffer = Data()
    return try stream.response(buffer: &buffer)
  }
  public func acquireLease(
    jobId: String, label: String, commandKey: String, estimatedMB: Int, holderPid: Int32,
    holderStartSec: Int64, holderStartUsec: Int32, onQueued: (@Sendable (Int) -> Void)? = nil
  ) throws -> BrokerLeaseSession {
    let stream = try connectStream()
    let request = BrokerRequest(
      op: "acquire", jobId: jobId, label: label, commandKey: commandKey, estimatedMB: estimatedMB,
      holderPid: holderPid, holderStartSec: holderStartSec, holderStartUsec: holderStartUsec)
    try stream.write(request)
    var buffer = Data()
    while true {
      let reply = try stream.response(buffer: &buffer)
      guard reply.requestId == request.requestId else { throw POSIXError(.EPROTO) }
      switch reply.state {
      case "granted" where reply.ok: return BrokerLeaseSession(jobId: jobId, stream: stream)
      case "queued": onQueued?(reply.queuePosition ?? 0)
      case "cancelled": throw POSIXError(.ECANCELED)
      default: throw POSIXError(.EPROTO)
      }
    }
  }
}

public final class BrokerLeaseSession: @unchecked Sendable {
  public let jobId: String
  private let lock = NSLock()
  private var stream: UnixStream?
  fileprivate init(jobId: String, stream: UnixStream) {
    self.jobId = jobId
    self.stream = stream
  }
  public func release(peakFootprintBytes: UInt64?) {
    guard
      let socket = lock.withLock({
        let s = stream
        stream = nil
        return s
      })
    else { return }
    do {
      try socket.timeout(5)
      try socket.write(
        BrokerRequest(op: "release", jobId: jobId, peakFootprintBytes: peakFootprintBytes))
      var buffer = Data()
      _ = try socket.response(buffer: &buffer)
    } catch { /* Closing the stream also relinquishes the slot. */  }
  }
  public func close() { lock.withLock { stream = nil } }
}
