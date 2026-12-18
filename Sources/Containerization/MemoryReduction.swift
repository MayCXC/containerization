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

/// Guest-side gradual cache and reclaimable slab reduction policy following
/// Microsoft WSL's `RunMemoryReduction` (`memory.reclaim` with `swappiness=0`
/// driven by memory PSI and `workingset_refault_file` adaptive working-set
/// protection):
/// https://github.com/microsoft/WSL/blob/main/src/linux/init/util.cpp
/// https://github.com/microsoft/WSL/pull/41096
/// https://github.com/microsoft/WSL/pull/40778
/// https://github.com/microsoft/WSL/pull/40779
///
/// Linux's `/sys/fs/cgroup/memory.reclaim` with `swappiness=0` invokes both
/// MGLRU file reclaim and `shrink_slab()` across memcg-aware shrinkers
/// (including `dentry`, `ext4_inode_cache`, and `fuse_inode`) without swapping
/// anonymous pages, covering the reclaimable kernel slab that MGLRU's
/// `/sys/kernel/debug/lru_gen` eviction command does not shrink.
public struct MemoryReductionPolicy: Sendable, Equatable {
    /// Interval between samples (`c_pollInterval`).
    public var pollInterval: Duration = .seconds(10)
    /// Per-mille aggregate non-idle CPU busy threshold for an idle interval
    /// (`c_busyThresholdPerMille = 5`, i.e. 0.5%).
    public var busyThresholdPerMille: UInt64 = 5
    /// Reclaim only while `/proc/pressure/memory` `some avg10` is strictly below
    /// this percentage (`c_pressureReclaimMax`).
    public var pressureReclaimMax: Double = 1.0
    /// Raise the working-set floor and back off once `some avg10` reaches or
    /// exceeds this percentage (`c_pressureBackoffMin`).
    public var pressureBackoffMin: Double = 5.0
    /// Raise the working-set floor and back off if `workingset_refault_file`
    /// grows by at least this many pages in one interval (`c_refaultBackoffPages`).
    public var refaultBackoffPages: UInt64 = 10_000
    /// Minimum reclaimable cache and slab retained (`c_floorBaseBytes`).
    public var floorBaseBytes: UInt64 = 128 * 1024 * 1024
    /// Fallback cap on the adaptive floor when total RAM is unavailable
    /// (`c_floorMaxFallbackBytes`).
    public var floorMaxFallbackBytes: UInt64 = 4096 * 1024 * 1024
    /// Numerator and denominator scaling the adaptive floor cap to guest RAM
    /// (`c_floorMaxRamNumerator / c_floorMaxRamDenominator = 3/4`).
    public var floorMaxRamNumerator: UInt64 = 3
    public var floorMaxRamDenominator: UInt64 = 4
    /// Amount the adaptive floor relaxes on each calm tick once the calm streak
    /// is reached (`c_floorDecayBytes`).
    public var floorDecayBytes: UInt64 = 64 * 1024 * 1024
    /// Consecutive calm intervals required before decaying the adaptive floor
    /// (`c_floorDecayAfterCalmTicks = 6`, i.e. 60 seconds at the 10-second poll).
    public var floorDecayAfterCalmTicks: Int = 6
    /// Excess above the floor required before issuing a reclaim write, and
    /// margin added when raising the floor (`c_gradualHysteresisBytes`).
    public var hysteresisBytes: UInt64 = 128 * 1024 * 1024
    /// Maximum bytes reclaimed in one interval while the guest CPU is busy
    /// (`c_gradualStepBusyBytes`). Idle intervals drain the full excess.
    public var busyStepBytes: UInt64 = 256 * 1024 * 1024
    /// Free-memory growth since the last compaction that triggers a new
    /// compaction even without a reclaim (`c_compactFreeGrowthBytes`).
    public var compactFreeGrowthBytes: UInt64 = 256 * 1024 * 1024

    public init() {}

    /// Maximum adaptive floor for a guest with `totalMemoryBytes` of RAM.
    public func floorMaxBytes(totalMemoryBytes: UInt64?) -> UInt64 {
        guard let totalMemoryBytes, totalMemoryBytes > 0, floorMaxRamDenominator > 0 else {
            return max(floorBaseBytes, floorMaxFallbackBytes)
        }
        let scaled =
            (totalMemoryBytes / floorMaxRamDenominator) * floorMaxRamNumerator
            + ((totalMemoryBytes % floorMaxRamDenominator) * floorMaxRamNumerator) / floorMaxRamDenominator
        return max(floorBaseBytes, scaled)
    }

    /// Aggregate busy and idle CPU jiffies parsed from `/proc/stat`.
    /// Idle counts `idle + iowait`; busy counts `user + nice + system + irq +
    /// softirq + steal`.
    public static func parseCpuBusyIdle(stat: String) -> (busy: UInt64, idle: UInt64)? {
        guard let firstLine = stat.split(separator: "\n").first else {
            return nil
        }
        let fields = firstLine.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 6, fields[0] == "cpu" else {
            return nil
        }
        guard
            let user = UInt64(fields[1]),
            let nice = UInt64(fields[2]),
            let system = UInt64(fields[3]),
            let idle = UInt64(fields[4]),
            let iowait = UInt64(fields[5])
        else {
            return nil
        }
        let irq = fields.count > 6 ? (UInt64(fields[6]) ?? 0) : 0
        let softirq = fields.count > 7 ? (UInt64(fields[7]) ?? 0) : 0
        let steal = fields.count > 8 ? (UInt64(fields[8]) ?? 0) : 0
        return (
            busy: user &+ nice &+ system &+ irq &+ softirq &+ steal,
            idle: idle &+ iowait
        )
    }

    /// Reclaimable file page cache plus reclaimable kernel slab from
    /// `/proc/meminfo`: `Active(file) + Inactive(file) + SReclaimable`, in bytes.
    public static func parseReclaimableCacheBytes(meminfo: String) -> UInt64? {
        let fields = LinuxMemoryInfo.fields(meminfo: meminfo)
        guard
            let activeFile = fields["Active(file)"],
            let inactiveFile = fields["Inactive(file)"],
            let sReclaimable = fields["SReclaimable"]
        else {
            return nil
        }
        return activeFile &+ inactiveFile &+ sReclaimable
    }

    /// Parse `some avg10` from `/proc/pressure/memory`.
    public static func parseMemoryPressureAvg10(pressure: String) -> Double? {
        guard let firstLine = pressure.split(separator: "\n").first else {
            return nil
        }
        for token in firstLine.split(whereSeparator: \.isWhitespace) {
            if token.hasPrefix("avg10=") {
                return Double(token.dropFirst("avg10=".count))
            }
        }
        return nil
    }

    /// Parse cumulative `workingset_refault_file` pages from `/proc/vmstat`.
    public static func parseFileRefaults(vmstat: String) -> UInt64? {
        for line in vmstat.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 2, fields[0] == "workingset_refault_file" {
                return UInt64(fields[1])
            }
        }
        return nil
    }
}

/// Pure state machine implementing Microsoft WSL's gradual PSI and refault
/// driven memory reduction and compaction triggers across polling intervals.
public struct MemoryReductionState: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public var cpuBusy: UInt64
        public var cpuIdle: UInt64
        public var reclaimableCacheBytes: UInt64?
        public var freeMemoryBytes: UInt64?
        public var memoryPressureAvg10: Double?
        public var fileRefaults: UInt64?

        public init(
            cpuBusy: UInt64,
            cpuIdle: UInt64,
            reclaimableCacheBytes: UInt64?,
            freeMemoryBytes: UInt64?,
            memoryPressureAvg10: Double?,
            fileRefaults: UInt64?
        ) {
            self.cpuBusy = cpuBusy
            self.cpuIdle = cpuIdle
            self.reclaimableCacheBytes = reclaimableCacheBytes
            self.freeMemoryBytes = freeMemoryBytes
            self.memoryPressureAvg10 = memoryPressureAvg10
            self.fileRefaults = fileRefaults
        }
    }

    public struct Decision: Sendable, Equatable {
        /// Bytes to write to `/sys/fs/cgroup/memory.reclaim` with `swappiness=0`,
        /// or nil when no reclaim should run this tick.
        public var reclaimBytes: UInt64?
        /// Whether compaction should run after this tick (given whether the
        /// reclaim succeeded).
        public var shouldCompactOnFreeGrowth: Bool

        public init(reclaimBytes: UInt64?, shouldCompactOnFreeGrowth: Bool) {
            self.reclaimBytes = reclaimBytes
            self.shouldCompactOnFreeGrowth = shouldCompactOnFreeGrowth
        }
    }

    public let policy: MemoryReductionPolicy
    public private(set) var floorBytes: UInt64
    public let floorMaxBytes: UInt64
    public private(set) var calmStreak: Int = 0
    public private(set) var freeAtLastCompaction: UInt64 = 0

    private var previousCpuBusy: UInt64 = 0
    private var previousCpuIdle: UInt64 = 0
    private var havePreviousSample: Bool = false
    private var previousRefaults: UInt64?

    public init(policy: MemoryReductionPolicy = .init(), totalMemoryBytes: UInt64? = nil) {
        self.policy = policy
        self.floorBytes = policy.floorBaseBytes
        self.floorMaxBytes = policy.floorMaxBytes(totalMemoryBytes: totalMemoryBytes)
    }

    /// Advance the state machine by one polling interval and decide whether to
    /// reclaim cache and slab and whether free-memory growth warrants compaction.
    public mutating func step(_ sample: Sample) -> Decision {
        if !havePreviousSample {
            previousCpuBusy = sample.cpuBusy
            previousCpuIdle = sample.cpuIdle
            havePreviousSample = true
            previousRefaults = sample.fileRefaults
            return Decision(reclaimBytes: nil, shouldCompactOnFreeGrowth: false)
        }

        // Guard against non-monotonic CPU counters by resampling.
        if sample.cpuBusy < previousCpuBusy || sample.cpuIdle < previousCpuIdle {
            previousCpuBusy = sample.cpuBusy
            previousCpuIdle = sample.cpuIdle
            previousRefaults = sample.fileRefaults
            calmStreak = 0
            return Decision(reclaimBytes: nil, shouldCompactOnFreeGrowth: false)
        }

        let busyDelta = sample.cpuBusy - previousCpuBusy
        let idleDelta = sample.cpuIdle - previousCpuIdle
        let totalDelta = busyDelta + idleDelta
        previousCpuBusy = sample.cpuBusy
        previousCpuIdle = sample.cpuIdle

        let intervalIdle =
            (totalDelta == 0)
            || (busyDelta.multipliedReportingOverflow(by: 1000).partialValue
                <= totalDelta.multipliedReportingOverflow(by: policy.busyThresholdPerMille).partialValue)

        let refaultDelta: UInt64
        if let currentRefaults = sample.fileRefaults, let prevRefaults = previousRefaults,
            currentRefaults >= prevRefaults
        {
            refaultDelta = currentRefaults - prevRefaults
        } else {
            refaultDelta = 0
        }
        if let currentRefaults = sample.fileRefaults {
            previousRefaults = currentRefaults
        }

        let refaultBrake = refaultDelta >= policy.refaultBackoffPages
        let cache = sample.reclaimableCacheBytes

        let mayReclaim: Bool
        if let pressure = sample.memoryPressureAvg10 {
            if pressure >= policy.pressureBackoffMin || refaultBrake {
                raiseFloorToProtect(cache: cache)
                mayReclaim = false
            } else if pressure >= policy.pressureReclaimMax {
                calmStreak = 0
                mayReclaim = false
            } else {
                decayFloorAfterCalm()
                mayReclaim = true
            }
        } else {
            // PSI unavailable: gate on CPU idle while keeping the refault brake
            // and calm-interval floor decay.
            if refaultBrake {
                raiseFloorToProtect(cache: cache)
                mayReclaim = false
            } else if intervalIdle {
                decayFloorAfterCalm()
                mayReclaim = true
            } else {
                calmStreak = 0
                mayReclaim = false
            }
        }

        var reclaimBytes: UInt64?
        if mayReclaim, let cache, cache > floorBytes {
            let excess = cache - floorBytes
            if excess > policy.hysteresisBytes {
                reclaimBytes = intervalIdle ? excess : min(excess, policy.busyStepBytes)
            }
        }

        var compactOnFreeGrowth = false
        if let free = sample.freeMemoryBytes {
            if free > freeAtLastCompaction.addingReportingOverflow(policy.compactFreeGrowthBytes).partialValue,
                free >= freeAtLastCompaction,
                free - freeAtLastCompaction > policy.compactFreeGrowthBytes
            {
                compactOnFreeGrowth = true
            }
            if free < freeAtLastCompaction {
                freeAtLastCompaction = free
            }
        }

        return Decision(reclaimBytes: reclaimBytes, shouldCompactOnFreeGrowth: compactOnFreeGrowth)
    }

    /// Update the refault baseline immediately after a reclaim write so the
    /// next interval attributes refaults to that reclaim.
    public mutating func recordPostReclaimRefaults(_ refaults: UInt64?) {
        if let refaults {
            previousRefaults = refaults
        }
    }

    /// Record the free memory level observed after a successful compaction.
    public mutating func recordCompaction(freeMemoryBytes: UInt64?) {
        if let freeMemoryBytes {
            freeAtLastCompaction = freeMemoryBytes
        }
    }

    /// Reset CPU counters after a reclaim or compaction so the memory
    /// operation's own CPU work does not keep the next interval from being idle.
    public mutating func recordPostOperationCpu(busy: UInt64, idle: UInt64) {
        previousCpuBusy = busy
        previousCpuIdle = idle
    }

    private mutating func raiseFloorToProtect(cache: UInt64?) {
        let doubled = floorBytes.multipliedReportingOverflow(by: 2).overflow ? floorMaxBytes : floorBytes * 2
        let protect: UInt64
        if let cache {
            let withMargin = cache.addingReportingOverflow(policy.hysteresisBytes)
            protect = withMargin.overflow ? floorMaxBytes : withMargin.partialValue
        } else {
            protect = doubled
        }
        floorBytes = min(floorMaxBytes, max(doubled, protect))
        calmStreak = 0
    }

    private mutating func decayFloorAfterCalm() {
        calmStreak += 1
        if calmStreak >= policy.floorDecayAfterCalmTicks && floorBytes > policy.floorBaseBytes {
            let decayed = floorBytes > policy.floorDecayBytes ? floorBytes - policy.floorDecayBytes : 0
            floorBytes = max(policy.floorBaseBytes, decayed)
        }
    }
}
