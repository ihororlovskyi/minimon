import XCTest
@testable import minimon

final class MetricsSamplerTests: XCTestCase {
  func test_emitsSnapshotsAtConfiguredInterval() async throws {
    let cpu = ScriptedReader(values: [0.10, 0.20, 0.30])
    let gpu = MockGPUReader(samples: { 0.50 })
    let ram = MockReader(value: 0.60)
    let sampler = MetricsSampler(cpu: cpu, gpu: gpu, ram: ram, initialInterval: 1)

    let task = Task { try await sampler.start() }

    var received: [Snapshot] = []
    for await snap in sampler.snapshots.prefix(2) {
      received.append(snap)
    }
    task.cancel()

    XCTAssertEqual(received.count, 2)
    XCTAssertEqual(try XCTUnwrap(received[0].cpu), 0.10, accuracy: 0.0001)
    XCTAssertEqual(try XCTUnwrap(received[0].gpu), 0.50, accuracy: 0.0001)
    XCTAssertEqual(try XCTUnwrap(received[0].ram), 0.60, accuracy: 0.0001)
  }

  func test_setIntervalReschedulesQuickly() async throws {
    let cpu = ScriptedReader(values: [0, 0])
    let gpu = MockGPUReader(samples: { 0.0 })
    let ram = MockReader(value: 0.0)
    let sampler = MetricsSampler(cpu: cpu, gpu: gpu, ram: ram, initialInterval: 2)
    let task = Task { try await sampler.start() }

    var iter = sampler.snapshots.makeAsyncIterator()
    _ = await iter.next() // first snapshot fires immediately on start; consume it.

    // Sampler is now sleeping for 2 s. Reduce to 1 s; next snapshot must arrive within ~1.5 s.
    let start = Date()
    await sampler.setInterval(1)
    _ = await iter.next()
    let elapsed = Date().timeIntervalSince(start)

    task.cancel()
    XCTAssertLessThan(elapsed, 1.5)
  }
}

extension MetricsSamplerTests {
  func test_pausedSamplerReadsNothingUntilResumed() async throws {
    let cpu = ScriptedReader(values: [0.1, 0.2])
    let sampler = MetricsSampler(cpu: cpu, gpu: MockGPUReader(samples: { 0.3 }), ram: MockReader(value: 0),
                                 initialInterval: 0.5, isPaused: true)
    let task = Task { try await sampler.start() }
    try await Task.sleep(for: .milliseconds(200))
    let start = Date()
    await sampler.setPaused(false)
    var iter = sampler.snapshots.makeAsyncIterator()
    let first = await iter.next()
    XCTAssertEqual(try XCTUnwrap(first?.gpu), 0.3, accuracy: 0.0001)
    XCTAssertLessThan(Date().timeIntervalSince(start), 0.4)
    await sampler.setPaused(true)
    await sampler.stop()
    task.cancel()
    let rest = await iter.next()
    XCTAssertNil(rest)
  }

  func test_cpuAfterAPauseLeavesOutThePause() async throws {
    // Without a delay the loop may not notice the pause.
    for delay in [0, 100] {
      var ticks = [
        CPUTicks(user: 0, system: 0, idle: 0, nice: 0),
        CPUTicks(user: 10, system: 0, idle: 90, nice: 0),
        // The pause was fully busy.
        CPUTicks(user: 110, system: 0, idle: 90, nice: 0),
        CPUTicks(user: 130, system: 0, idle: 170, nice: 0),
      ]
      let cpu = CPUReader { ticks.isEmpty ? nil : ticks.removeFirst() }
      let sampler = MetricsSampler(cpu: cpu, gpu: MockGPUReader(samples: { 0 }), ram: MockReader(value: 0),
                                   initialInterval: 0.5)
      let task = Task { try await sampler.start() }
      var iter = sampler.snapshots.makeAsyncIterator()
      var received: [Double?] = []
      for _ in 0..<2 { received.append(await iter.next()?.cpu) }
      await sampler.setPaused(true)
      if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
      await sampler.setPaused(false)
      for _ in 0..<2 { received.append(await iter.next()?.cpu) }
      await sampler.stop()
      task.cancel()
      XCTAssertEqual(received, [nil, 0.1, nil, 0.2], "\(delay) ms")
    }
  }
}

// Test doubles.

final class ScriptedReader: CPUReading {
  private var values: [Double]
  init(values: [Double]) { self.values = values }
  func sample() -> CPUUsage? {
    guard !values.isEmpty else { return nil }
    return CPUUsage(total: values.removeFirst(), system: 0)
  }
}

final class MockReader: RAMReading {
  let value: Double
  init(value: Double) { self.value = value }
  func sample() -> Double? { value }
}
