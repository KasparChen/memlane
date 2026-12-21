import Foundation

public struct PolicyEvaluation: Sendable, Equatable {
  public let usedPercent: Double
  public let effectiveCeilingPercent: Double
  public let resumeThresholdPercent: Double
  public let isAboveCeiling: Bool
  public let isBelowResumeThreshold: Bool
  public let redlineActive: Bool
  public let redlineReasons: [String]
  public let availableTaskBudgetBytes: UInt64
  public init(
    usedPercent: Double, effectiveCeilingPercent: Double, resumeThresholdPercent: Double,
    isAboveCeiling: Bool, isBelowResumeThreshold: Bool, redlineActive: Bool,
    redlineReasons: [String], availableTaskBudgetBytes: UInt64
  ) {
    self.usedPercent = usedPercent
    self.effectiveCeilingPercent = effectiveCeilingPercent
    self.resumeThresholdPercent = resumeThresholdPercent
    self.isAboveCeiling = isAboveCeiling
    self.isBelowResumeThreshold = isBelowResumeThreshold
    self.redlineActive = redlineActive
    self.redlineReasons = redlineReasons
    self.availableTaskBudgetBytes = availableTaskBudgetBytes
  }
}

public enum PolicyEngine {
  public static func isSwapRedline(_ memory: SystemMemoryMetrics, config: MemLaneConfig) -> Bool {
    // macOS 动态按需扩容 swapfile，仅当 Swap 绝对占用已逼近物理内存总量（>= 85%）且当前 swapfile 使用率达红线时触发硬刹车
    let swapHighAbsolute = memory.totalPhysicalBytes > 0
      && Double(memory.swapUsedBytes) >= Double(memory.totalPhysicalBytes) * 0.85
    return swapHighAbsolute && memory.swapUsedPercent >= config.swapRedlinePercent
  }

  public static func evaluate(
    memory: SystemMemoryMetrics, segments: MemorySegmentBreakdown, config: MemLaneConfig
  ) -> PolicyEvaluation {
    let ceiling = config.effectiveCeilingPercent
    let threshold = max(0, ceiling - max(0, config.hysteresisDropPercent))
    var reasons = [String]()
    if memory.diskAvailableGB < config.diskRedlineGB {
      reasons.append("磁盘可用空间不足 \(config.diskRedlineGB) GB")
    }
    if isSwapRedline(memory, config: config) {
      reasons.append("Swap 已用 \(ByteFormatter.format(memory.swapUsedBytes)) 且使用率达 \(Int(config.swapRedlinePercent))% 红线")
    }
    if memory.pressureLevel == .critical { reasons.append("系统内存压力告急") }
    let budget =
      Double(memory.totalPhysicalBytes) * (ceiling / 100) - Double(segments.fixedBytes)
      - Double(segments.pinnedBytes)
    return PolicyEvaluation(
      usedPercent: memory.usedPercent, effectiveCeilingPercent: ceiling,
      resumeThresholdPercent: threshold,
      isAboveCeiling: memory.usedPercent >= ceiling,
      isBelowResumeThreshold: memory.usedPercent < threshold,
      redlineActive: !reasons.isEmpty, redlineReasons: reasons,
      availableTaskBudgetBytes: UInt64(max(0, budget)))
  }
}
