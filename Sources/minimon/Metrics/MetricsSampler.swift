import Foundation

actor MetricsSampler {
  static let minimumIntervalSeconds: Double = 0.5

  private let cpu: any CPUReading
  private let gpu: any GPUReading
  private let ram: any RAMReading
  private let memory: @Sendable () -> MemorySample
  private var intervalSeconds: Double
  private let continuation: AsyncStream<Snapshot>.Continuation
  private var sleepTask: Task<Void, Never>?
  private var running = false
  private var isPaused: Bool
  /// The first CPU delta after a pause covers the pause itself.
  private var dropsNextCPUReading = false

  /// Stream of snapshots. Single-subscriber.
  nonisolated let snapshots: AsyncStream<Snapshot>

  init(cpu: any CPUReading, gpu: any GPUReading, ram: any RAMReading, initialInterval: Double, isPaused: Bool = false,
       memory: @escaping @Sendable () -> MemorySample = { MemorySample() }) {
    self.memory = memory
    self.isPaused = isPaused
    self.cpu = cpu
    self.gpu = gpu
    self.ram = ram
    self.intervalSeconds = max(Self.minimumIntervalSeconds, initialInterval)
    let (stream, cont) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
    self.snapshots = stream
    self.continuation = cont
  }

  func start() async throws {
    running = true
    while running {
      if isPaused {
        // `setPaused` ends the sleep.
        await sleepWithCancellation(seconds: 3600)
        continue
      }
      let usage = cpu.sample()
      let snap = Snapshot(cpuUsage: dropsNextCPUReading ? nil : usage, gpu: gpu.sample(), ram: ram.sample(),
                          memory: memory())
      dropsNextCPUReading = false
      continuation.yield(snap)
      await sleepWithCancellation(seconds: intervalSeconds)
    }
  }

  func setPaused(_ paused: Bool) {
    guard paused != isPaused else { return }
    isPaused = paused
    if !paused { dropsNextCPUReading = true }
    sleepTask?.cancel()
  }

  func setInterval(_ seconds: Double) {
    intervalSeconds = max(Self.minimumIntervalSeconds, seconds)
    sleepTask?.cancel()
  }

  func stop() {
    running = false
    sleepTask?.cancel()
    continuation.finish()
  }

  private func sleepWithCancellation(seconds: Double) async {
    let nanos = UInt64(max(Self.minimumIntervalSeconds, seconds) * 1_000_000_000)
    let t = Task<Void, Never> {
      try? await Task.sleep(nanoseconds: nanos)
    }
    sleepTask = t
    _ = await t.value
    sleepTask = nil
  }
}
