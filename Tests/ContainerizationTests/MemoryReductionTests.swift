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

import Foundation
import Testing

@testable import Containerization

struct MemoryReductionTests {
    private let mib: UInt64 = 1024 * 1024

    @Test func parsesProcCounters() throws {
        let stat = """
            cpu  100 200 300 4000 500 10 20 30 0 0
            cpu0 50 100 150 2000 250 5 10 15 0 0
            """
        let cpu = try #require(MemoryReductionPolicy.parseCpuBusyIdle(stat: stat))
        #expect(cpu.busy == 660)
        #expect(cpu.idle == 4500)

        let meminfo = """
            MemTotal:       12369480 kB
            Active(file):     300000 kB
            Inactive(file):   200000 kB
            SReclaimable:     500000 kB
            """
        let reclaimable = try #require(MemoryReductionPolicy.parseReclaimableCacheBytes(meminfo: meminfo))
        #expect(reclaimable == 1_000_000 * 1024)

        let pressure = """
            some avg10=0.42 avg60=0.10 avg300=0.05 total=12345
            full avg10=0.00 avg60=0.00 avg300=0.00 total=0
            """
        #expect(MemoryReductionPolicy.parseMemoryPressureAvg10(pressure: pressure) == 0.42)

        let vmstat = """
            nr_free_pages 1000
            workingset_refault_anon 50
            workingset_refault_file 123456
            """
        #expect(MemoryReductionPolicy.parseFileRefaults(vmstat: vmstat) == 123456)
    }

    @Test func busyCalmReclaimsBoundedStepAndIdleDrainsFullExcess() {
        var state = MemoryReductionState(totalMemoryBytes: 12 * 1024 * mib)
        // Baseline sample.
        let first = state.step(
            .init(
                cpuBusy: 100, cpuIdle: 900,
                reclaimableCacheBytes: 1000 * mib,
                freeMemoryBytes: 1000 * mib,
                memoryPressureAvg10: 0.0,
                fileRefaults: 100
            ))
        #expect(first.reclaimBytes == nil)

        // Busy interval (5% CPU > 0.5% threshold) with low PSI (< 1%):
        // excess = 1000 - 128 = 872 MiB > 128 MiB hysteresis, capped at busyStepBytes (256 MiB).
        let busyDecision = state.step(
            .init(
                cpuBusy: 150, cpuIdle: 1850,
                reclaimableCacheBytes: 1000 * mib,
                freeMemoryBytes: 1000 * mib,
                memoryPressureAvg10: 0.2,
                fileRefaults: 200
            ))
        #expect(busyDecision.reclaimBytes == 256 * mib)

        // Idle interval (0.2% CPU <= 0.5% threshold) with low PSI: drains full excess (872 MiB).
        let idleDecision = state.step(
            .init(
                cpuBusy: 152, cpuIdle: 2848,
                reclaimableCacheBytes: 1000 * mib,
                freeMemoryBytes: 1000 * mib,
                memoryPressureAvg10: 0.0,
                fileRefaults: 200
            ))
        #expect(idleDecision.reclaimBytes == 872 * mib)
    }

    @Test func refaultBrakeAndPressureBackoffRaiseFloorAndCalmDecaysIt() {
        var state = MemoryReductionState(totalMemoryBytes: 4096 * mib)
        _ = state.step(
            .init(
                cpuBusy: 0, cpuIdle: 1000,
                reclaimableCacheBytes: 600 * mib,
                freeMemoryBytes: 500 * mib,
                memoryPressureAvg10: 0.0,
                fileRefaults: 0
            ))

        // Refault spike (>= 10_000 pages): immediately protects current cache + 128 MiB hysteresis.
        let braked = state.step(
            .init(
                cpuBusy: 0, cpuIdle: 2000,
                reclaimableCacheBytes: 600 * mib,
                freeMemoryBytes: 500 * mib,
                memoryPressureAvg10: 0.1,
                fileRefaults: 12_000
            ))
        #expect(braked.reclaimBytes == nil)
        #expect(state.floorBytes == 728 * mib)
        #expect(state.calmStreak == 0)

        // Dead zone (1.0 <= PSI < 5.0): holds floor steady, no reclaim.
        let deadZone = state.step(
            .init(
                cpuBusy: 0, cpuIdle: 3000,
                reclaimableCacheBytes: 1000 * mib,
                freeMemoryBytes: 500 * mib,
                memoryPressureAvg10: 2.5,
                fileRefaults: 12_100
            ))
        #expect(deadZone.reclaimBytes == nil)
        #expect(state.floorBytes == 728 * mib)

        // Six consecutive calm intervals decay floor by 64 MiB.
        for tick in 1...6 {
            _ = state.step(
                .init(
                    cpuBusy: 0, cpuIdle: UInt64(3000 + tick * 1000),
                    reclaimableCacheBytes: 700 * mib,
                    freeMemoryBytes: 500 * mib,
                    memoryPressureAvg10: 0.0,
                    fileRefaults: 12_100
                ))
        }
        #expect(state.floorBytes == (728 - 64) * mib)

        // High PSI (>= 5.0) doubles floor (clamped to 3/4 * 4096 MiB = 3072 MiB).
        let pressureBackoff = state.step(
            .init(
                cpuBusy: 0, cpuIdle: 10_000,
                reclaimableCacheBytes: 2500 * mib,
                freeMemoryBytes: 500 * mib,
                memoryPressureAvg10: 6.0,
                fileRefaults: 12_100
            ))
        #expect(pressureBackoff.reclaimBytes == nil)
        #expect(state.floorBytes == 2628 * mib)
    }

    @Test func psiUnavailableFallsBackToCpuIdleAndFreeGrowthTriggersCompaction() {
        var state = MemoryReductionState(totalMemoryBytes: 2048 * mib)
        _ = state.step(
            .init(
                cpuBusy: 0, cpuIdle: 1000,
                reclaimableCacheBytes: 500 * mib,
                freeMemoryBytes: 200 * mib,
                memoryPressureAvg10: nil,
                fileRefaults: 0
            ))
        state.recordCompaction(freeMemoryBytes: 200 * mib)

        // Busy without PSI: does not reclaim, but > 256 MiB free growth still compacts.
        let busyNoPsi = state.step(
            .init(
                cpuBusy: 100, cpuIdle: 1900,
                reclaimableCacheBytes: 500 * mib,
                freeMemoryBytes: 500 * mib,
                memoryPressureAvg10: nil,
                fileRefaults: 0
            ))
        #expect(busyNoPsi.reclaimBytes == nil)
        #expect(busyNoPsi.shouldCompactOnFreeGrowth == true)

        // Idle without PSI: reclaims full excess (500 - 128 = 372 MiB).
        let idleNoPsi = state.step(
            .init(
                cpuBusy: 101, cpuIdle: 2899,
                reclaimableCacheBytes: 500 * mib,
                freeMemoryBytes: 300 * mib,
                memoryPressureAvg10: nil,
                fileRefaults: 0
            ))
        #expect(idleNoPsi.reclaimBytes == 372 * mib)
    }
}
