//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerizationOS
import Foundation
import Synchronization
import Testing

@testable import Containerization

struct DynamicSwapPolicyTests {
    private let mib: UInt64 = 1024 * 1024
    private let gib: UInt64 = 1024 * 1024 * 1024

    @Test func parsesSwapFieldsInLinuxMemoryInfoAndPriorityOption() throws {
        let meminfo = """
            MemTotal:       12582912 kB
            MemFree:         1048576 kB
            MemAvailable:    5242880 kB
            SwapCached:      1048576 kB
            SwapTotal:       2097152 kB
            SwapFree:        1048576 kB
            Committed_AS:    4194304 kB
            """
        let info = try LinuxMemoryInfo(meminfo: meminfo)
        #expect(info.swapTotalBytes == 2 * gib)
        #expect(info.swapFreeBytes == 1 * gib)
        #expect(info.swapCachedBytes == 1 * gib)

        #expect(Swap.priority(fromOptions: ["pri=32767"]) == 32767)
        #expect(Swap.priority(fromOptions: ["foo", "pri=100"]) == 100)
        #expect(Swap.priority(fromOptions: ["pri=-1"]) == nil)
        #expect(Swap.priority(fromOptions: []) == nil)
    }

    @Test func idealSwapDeltaMatchesAlgebraicFreeTarget() {
        let policy = DynamicSwapPolicy(maxSwapSize: 24 * gib)
        // 12 GiB RAM, 2.4 GiB free (20%), target 30%:
        // x = (0.30 * 12 - 2.4) / 0.70 = 1.714285... GiB
        let grow = policy.idealSwapDelta(total: 12 * gib, free: (24 * gib) / 10)
        let expectedGrow = Int64((12 * gib) / 7)
        #expect(abs(grow - expectedGrow) < 1024)

        // 12 GiB RAM + 2 GiB swap = 14 GiB total, 7 GiB free (50%), target 30%:
        // x = (0.30 * 14 - 7.0) / 0.70 = -4.0 GiB
        let shrink = policy.idealSwapDelta(total: 14 * gib, free: 7 * gib)
        let expectedShrink = -Int64(4 * gib)
        #expect(abs(shrink - expectedShrink) < 1024)
    }

    @Test func growsWithDescendingPriorityAndRetiresToZeroWithSwapCached() {
        var policy = DynamicSwapPolicy(maxSwapSize: 24 * gib)
        policy.cooldown = .seconds(10)
        var state = DynamicSwapState(policy: policy)
        let t0 = ContinuousClock.now

        // Steady state at 7 GiB used of 12 GiB (5 GiB available = 41%): no swap needed.
        let steady = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 4 * gib, availableBytes: 5 * gib,
            committedBytes: 4 * gib, balloonBytes: nil
        )
        #expect(state.step(info: steady, at: t0) == .none)

        // Spike drops MemAvailable to 1.8 GiB (15% < 20%): allocates slot 0 at highest priority 32767.
        let spike1 = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 1 * gib, availableBytes: (18 * gib) / 10,
            committedBytes: 10 * gib, balloonBytes: nil
        )
        guard case .allocate(let q0) = state.step(info: spike1, at: t0.advanced(by: .seconds(1))) else {
            Issue.record("expected first swap quantum allocation")
            return
        }
        #expect(q0.slot == 0)
        #expect(q0.priority == 32767)
        #expect(q0.sizeBytes >= 2 * gib)
        state.recordAllocated(q0, at: t0.advanced(by: .seconds(1)))
        #expect(state.phase == .hungry)

        // Deeper spike allocates slot 1 at lower priority 32766.
        let spike2 = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 512 * mib, availableBytes: 1 * gib,
            committedBytes: 13 * gib, balloonBytes: nil,
            swapTotalBytes: q0.sizeBytes, swapFreeBytes: 512 * mib, swapCachedBytes: 0
        )
        guard case .allocate(let q1) = state.step(info: spike2, at: t0.advanced(by: .seconds(2))) else {
            Issue.record("expected second swap quantum allocation")
            return
        }
        #expect(q1.slot == 1)
        #expect(q1.priority == 32766)
        state.recordAllocated(q1, at: t0.advanced(by: .seconds(2)))

        // Spike subsides back to 7 GiB used (5 GiB available) while 1 GiB of SwapCached
        // stays pinned in swap slots. Must still retire BOTH quanta all the way to 0!
        let totalSwap = q0.sizeBytes + q1.sizeBytes
        let recovered = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 4 * gib, availableBytes: 5 * gib,
            committedBytes: 4 * gib, balloonBytes: nil,
            swapTotalBytes: totalSwap, swapFreeBytes: totalSwap - 1 * gib, swapCachedBytes: 1 * gib
        )
        // Still in hungry cooldown at t+5s.
        #expect(state.step(info: recovered, at: t0.advanced(by: .seconds(5))) == .none)
        // Hungry times out to steady at t+13s.
        #expect(state.step(info: recovered, at: t0.advanced(by: .seconds(13))) == .none)
        #expect(state.phase == .steady)
        // Next tick enters overfed.
        #expect(state.step(info: recovered, at: t0.advanced(by: .seconds(14))) == .none)
        #expect(state.phase == .overfed)
        // After overfed cooldown, retires slot 1 (lowest priority / largest) first!
        guard case .retire(let retired1) = state.step(info: recovered, at: t0.advanced(by: .seconds(25))) else {
            Issue.record("expected first retirement after overfed cooldown")
            return
        }
        #expect(retired1.slot == 1)
        state.recordRetired(slot: retired1.slot, at: t0.advanced(by: .seconds(25)))
        #expect(state.quanta.count == 1)

        // Remaining quantum q0 with SwapCached also retires cleanly to zero swap.
        let recoveredOne = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 4 * gib, availableBytes: 5 * gib,
            committedBytes: 4 * gib, balloonBytes: nil,
            swapTotalBytes: q0.sizeBytes, swapFreeBytes: q0.sizeBytes - 512 * mib, swapCachedBytes: 512 * mib
        )
        #expect(state.step(info: recoveredOne, at: t0.advanced(by: .seconds(26))) == .none)
        #expect(state.phase == .overfed)
        guard case .retire(let retired0) = state.step(info: recoveredOne, at: t0.advanced(by: .seconds(37))) else {
            Issue.record("expected final quantum retirement to zero swap")
            return
        }
        #expect(retired0.slot == 0)
        state.recordRetired(slot: retired0.slot, at: t0.advanced(by: .seconds(37)))
        #expect(state.quanta.isEmpty)
        #expect(state.totalAllocatedBytes == 0)
    }

    @Test func dietInhibitsAllocationButStillRetiresSurplus() {
        var policy = DynamicSwapPolicy(maxSwapSize: 4 * gib)
        policy.cooldown = .seconds(10)
        var state = DynamicSwapState(policy: policy)
        let t0 = ContinuousClock.now

        state.recordAllocated(.init(slot: 0, sizeBytes: 512 * mib, priority: 32767), at: t0)
        state.recordAllocationFailed(at: t0.advanced(by: .seconds(1)))
        #expect(state.phase == .diet)

        // Under pressure while in diet: refuses to allocate.
        let tight = LinuxMemoryInfo(
            totalBytes: 1 * gib, freeBytes: 64 * mib, availableBytes: 64 * mib,
            committedBytes: 1 * gib, balloonBytes: nil,
            swapTotalBytes: 512 * mib, swapFreeBytes: 64 * mib, swapCachedBytes: 0
        )
        #expect(state.step(info: tight, at: t0.advanced(by: .seconds(2))) == .none)

        // Surplus while in diet: retires immediately without leaving diet.
        let surplus = LinuxMemoryInfo(
            totalBytes: 1 * gib, freeBytes: 700 * mib, availableBytes: 700 * mib,
            committedBytes: 200 * mib, balloonBytes: nil,
            swapTotalBytes: 512 * mib, swapFreeBytes: 512 * mib, swapCachedBytes: 0
        )
        guard case .retire(let victim) = state.step(info: surplus, at: t0.advanced(by: .seconds(3))) else {
            Issue.record("expected immediate retirement of surplus during diet")
            return
        }
        #expect(victim.slot == 0)
        state.recordRetired(slot: victim.slot, at: t0.advanced(by: .seconds(3)))
        #expect(state.phase == .diet)
        #expect(state.quanta.isEmpty)
    }

    @Test func retiresStrictlyHighestSlotFirstUnderDescendingPriorities() {
        let policy = DynamicSwapPolicy(maxSwapSize: 4 * gib)
        var state = DynamicSwapState(policy: policy)
        let t0 = ContinuousClock.now

        // Slot 0 (100 MiB, prio 32767), slot 1 (200 MiB, prio 32766), slot 2 (150 MiB, prio 32765).
        state.recordAllocated(.init(slot: 0, sizeBytes: 100 * mib, priority: 32767), at: t0)
        state.recordAllocated(.init(slot: 1, sizeBytes: 200 * mib, priority: 32766), at: t0)
        state.recordAllocated(.init(slot: 2, sizeBytes: 150 * mib, priority: 32765), at: t0)

        // Surplus below slot 2's size must not punch a hole by retiring slot 0.
        #expect(state.findRetirable(surplusBytes: 120 * mib) == nil)
        // Surplus covering all quanta must retire slot 2 (lowest priority), not larger slot 1.
        #expect(state.findRetirable(surplusBytes: 500 * mib)?.slot == 2)
    }

    @Test func controllerCreatesHotplugsRetiresAndUnlinksBackingFiles() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dynamic-swap-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var policy = DynamicSwapPolicy(maxSwapSize: 256 * mib)
        policy.cooldown = .milliseconds(100)
        policy.sampleInterval = .milliseconds(30)
        let controller = DynamicSwapController(configuration: .init(directory: dir, policy: policy))

        let highPressure = Mutex(true)
        let swapTotal = Mutex<UInt64>(0)
        let enabledPriorities = Mutex<[Int32]>([])
        let disabledCount = Mutex(0)
        let releasedOwners = Mutex<[String]>([])

        let task = Task {
            await controller.run(
                memoryInfo: {
                    let tight = highPressure.withLock { $0 }
                    let currentSwap = swapTotal.withLock { $0 }
                    if tight {
                        return LinuxMemoryInfo(
                            totalBytes: 256 * mib, freeBytes: 16 * mib, availableBytes: 16 * mib,
                            committedBytes: 240 * mib, balloonBytes: nil,
                            swapTotalBytes: currentSwap, swapFreeBytes: currentSwap, swapCachedBytes: 0
                        )
                    } else {
                        return LinuxMemoryInfo(
                            totalBytes: 256 * mib, freeBytes: 180 * mib, availableBytes: 180 * mib,
                            committedBytes: 64 * mib, balloonBytes: nil,
                            swapTotalBytes: currentSwap, swapFreeBytes: currentSwap, swapCachedBytes: 0
                        )
                    }
                },
                hotplug: { mount, _ in
                    let attrs = try FileManager.default.attributesOfItem(atPath: mount.source)
                    let size = (attrs[.size] as? UInt64) ?? 0
                    swapTotal.withLock { $0 += size }
                    return AttachedFilesystem(mount: mount, scsiAddress: SCSIAddress(target: 1, lun: 0))
                },
                enableSwap: { _, priority in
                    enabledPriorities.withLock { $0.append(priority) }
                },
                disableSwap: { _ in
                    disabledCount.withLock { $0 += 1 }
                    swapTotal.withLock { $0 = 0 }
                },
                releaseHotplug: { ownerID in
                    releasedOwners.withLock { $0.append(ownerID) }
                }
            )
        }

        // Wait for allocation.
        let allocDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < allocDeadline {
            if await controller.currentReport().allocations >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let afterAlloc = await controller.currentReport()
        #expect(afterAlloc.allocations >= 1)
        #expect(afterAlloc.activeQuanta >= 1)
        #expect(enabledPriorities.withLock { $0.first } == 32767)
        let filesDuringSpike = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(filesDuringSpike.contains("swap-0.raw"))

        // Drop pressure and wait for retirement back to 0 files.
        highPressure.withLock { $0 = false }
        let retireDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < retireDeadline {
            let report = await controller.currentReport()
            if report.retirements >= 1 && report.activeQuanta == 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        task.cancel()
        await task.value

        let afterRetire = await controller.currentReport()
        #expect(afterRetire.activeQuanta == 0)
        #expect(afterRetire.totalSwapBytes == 0)
        #expect(afterRetire.retirements >= 1)
        #expect(disabledCount.withLock { $0 } >= 1)
        #expect(releasedOwners.withLock { $0.contains("swap-0") })
        let filesAfterRetire = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(filesAfterRetire.isEmpty)
    }

    @Test func constrainedContainerTriggersSwapAndBlocksEarlyRetirementUnderAmpleVmRam() {
        var policy = DynamicSwapPolicy(maxSwapSize: 4 * gib)
        policy.cooldown = .seconds(10)
        var state = DynamicSwapState(policy: policy)
        let t0 = ContinuousClock.now

        // VM has 10 GiB free out of 12 GiB (83% free), while a constrained
        // container (128 MiB RAM, 256 MiB swap limit) reaches 110 MiB working set
        // (14% free < 20%): must allocate swap despite ample VM-wide free RAM.
        let vmPlenty = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 9 * gib, availableBytes: 10 * gib,
            committedBytes: 2 * gib, balloonBytes: nil,
            swapTotalBytes: 0, swapFreeBytes: 0, swapCachedBytes: 0
        )
        let tightContainer = DynamicSwapPolicy.ContainerMemorySample(
            memoryLimitBytes: 128 * mib,
            memoryUsageBytes: 118 * mib,
            inactiveFileBytes: 8 * mib,
            swapUsageBytes: 0,
            swapLimitBytes: 256 * mib
        )
        guard case .allocate(let q0) = state.step(info: vmPlenty, containers: [tightContainer], at: t0) else {
            Issue.record("expected swap allocation for constrained container under ample VM RAM")
            return
        }
        #expect(q0.slot == 0)
        #expect(q0.sizeBytes >= 28 * mib)
        #expect(q0.sizeBytes <= 256 * mib)
        state.recordAllocated(q0, at: t0)

        // While the container holds swap and sits in its deadband (22% free),
        // ample VM-wide free RAM must NOT retire the swap quantum.
        let vmWithSwap = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 9 * gib, availableBytes: 10 * gib,
            committedBytes: 2 * gib, balloonBytes: nil,
            swapTotalBytes: q0.sizeBytes, swapFreeBytes: q0.sizeBytes / 2, swapCachedBytes: 0
        )
        let containerUsingSwap = DynamicSwapPolicy.ContainerMemorySample(
            memoryLimitBytes: 128 * mib,
            memoryUsageBytes: 108 * mib,
            inactiveFileBytes: 0,
            swapUsageBytes: q0.sizeBytes / 2,
            swapLimitBytes: 256 * mib
        )
        #expect(state.step(info: vmWithSwap, containers: [containerUsingSwap], at: t0.advanced(by: .seconds(15))) == .none)
        #expect(state.step(info: vmWithSwap, containers: [containerUsingSwap], at: t0.advanced(by: .seconds(30))) == .none)
        #expect(state.phase == .steady)

        // Once the container frees its working set and swap usage drops to 0,
        // swap retires cleanly back to zero quanta.
        let containerRecovered = DynamicSwapPolicy.ContainerMemorySample(
            memoryLimitBytes: 128 * mib,
            memoryUsageBytes: 16 * mib,
            inactiveFileBytes: 0,
            swapUsageBytes: 0,
            swapLimitBytes: 256 * mib
        )
        let vmRecovered = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 10 * gib, availableBytes: 10 * gib,
            committedBytes: 2 * gib, balloonBytes: nil,
            swapTotalBytes: q0.sizeBytes, swapFreeBytes: q0.sizeBytes, swapCachedBytes: 0
        )
        #expect(state.step(info: vmRecovered, containers: [containerRecovered], at: t0.advanced(by: .seconds(31))) == .none)
        #expect(state.phase == .overfed)
        guard case .retire(let retired) = state.step(info: vmRecovered, containers: [containerRecovered], at: t0.advanced(by: .seconds(42))) else {
            Issue.record("expected swap retirement after constrained container recovered")
            return
        }
        #expect(retired.slot == 0)
        state.recordRetired(slot: retired.slot, at: t0.advanced(by: .seconds(42)))
        #expect(state.quanta.isEmpty)
    }

    @Test func zeroSwapLimitContainerNeverTriggersSwap() {
        let policy = DynamicSwapPolicy(maxSwapSize: 4 * gib)
        let vmPlenty = LinuxMemoryInfo(
            totalBytes: 12 * gib, freeBytes: 10 * gib, availableBytes: 10 * gib,
            committedBytes: 2 * gib, balloonBytes: nil
        )
        let noSwapContainer = DynamicSwapPolicy.ContainerMemorySample(
            memoryLimitBytes: 128 * mib,
            memoryUsageBytes: 125 * mib,
            inactiveFileBytes: 0,
            swapUsageBytes: 0,
            swapLimitBytes: 0
        )
        #expect(policy.memoryTarget(vmPlenty, containers: [noSwapContainer]) <= 0)
    }
}
