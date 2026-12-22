import Darwin
import Foundation

// Each call owns its codec and descriptor. Readers see one complete generation.
public final class StateStore: @unchecked Sendable {
  public let paths: MemLanePaths
  public init(paths: MemLanePaths = .default) { self.paths = paths }

  private func load<T: Decodable>(_ path: URL, fallback: T) -> T {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode(T.self, from: Data(contentsOf: path))) ?? fallback
  }

  private func save<T: Encodable>(_ value: T, to path: URL) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let data = try encoder.encode(value)
    try paths.ensureDirectories()
    let temp = path.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
      .path
    let fd = open(temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer {
      Darwin.close(fd)
      unlink(temp)
    }
    guard fchmod(fd, 0o600) == 0 else { throw POSIXError(.EACCES) }
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        offset += n
      }
    }
    guard fsync(fd) == 0, rename(temp, path.path) == 0 else {
      throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
  }

  public func loadConfig() -> MemLaneConfig {
    // A user may supply just the protection list before the app has saved its first settings.
    guard let data = try? Data(contentsOf: paths.configFile) else { return MemLaneConfig() }
    let decoder = JSONDecoder()
    if let config = try? decoder.decode(MemLaneConfig.self, from: data) { return config }
    struct Protection: Decodable { let protectedProcessNames: [String] }
    var config = MemLaneConfig()
    config.protectedProcessNames = try? decoder.decode(Protection.self, from: data).protectedProcessNames
    return config
  }
  public func saveConfig(_ value: MemLaneConfig) throws { try save(value, to: paths.configFile) }

  public func loadPins() -> [PinRule] { load(paths.pinsFile, fallback: []) }
  public func savePins(_ value: [PinRule]) throws { try save(value, to: paths.pinsFile) }

  public func loadSuspended() -> [SuspendedProcessRecord] {
    load(paths.suspendedFile, fallback: [])
  }
  public func saveSuspended(_ value: [SuspendedProcessRecord]) throws {
    try save(value, to: paths.suspendedFile)
  }

  public func loadHibernated() -> [HibernatedSessionRecord] {
    load(paths.hibernatedFile, fallback: [])
  }
  public func saveHibernated(_ value: [HibernatedSessionRecord]) throws {
    try save(value, to: paths.hibernatedFile)
  }

  public func loadJobProfiles() -> [String: JobProfileRecord] {
    load(paths.jobProfilesFile, fallback: [:])
  }
  public func saveJobProfiles(_ value: [String: JobProfileRecord]) throws {
    try save(value, to: paths.jobProfilesFile)
  }
}
