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

#if os(Linux)

import Containerization
import Foundation
import LCShim
import Logging

#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Background guest memory reduction loop implementing Microsoft WSL's
/// `RunMemoryReduction` gradual mode (`/sys/fs/cgroup/memory.reclaim` with
/// `swappiness=0`, PSI and refault driven adaptive working-set floor, plus
/// compaction on reclaim or free-memory growth):
/// https://github.com/microsoft/WSL/blob/main/src/linux/init/util.cpp
/// https://github.com/microsoft/WSL/pull/41096
/// https://github.com/microsoft/WSL/pull/40778
/// https://github.com/microsoft/WSL/pull/40779
enum MemoryReducer {
    private static let reclaimPath = "/sys/fs/cgroup/memory.reclaim"
    private static let compactPath = "/proc/sys/vm/compact_memory"

    static func start(policy: MemoryReductionPolicy = .init(), log: Logger) {
        let thread = Thread {
            run(policy: policy, log: log)
        }
        thread.start()
    }

    private static func run(policy: MemoryReductionPolicy, log: Logger) {
        if CZ_set_thread_sched_idle() != 0 {
            log.warning("memory reducer failed to set SCHED_IDLE", metadata: ["errno": "\(errno)"])
        }

        guard access(reclaimPath, W_OK) == 0 else {
            log.warning(
                "memory reducer disabled: cgroup memory.reclaim is not writable",
                metadata: ["path": "\(reclaimPath)", "errno": "\(errno)"]
            )
            return
        }

        var state = MemoryReductionState(policy: policy, totalMemoryBytes: readTotalMemoryBytes())
        let pollSeconds = max(1, UInt32(clamping: policy.pollInterval.components.seconds))
        log.info(
            "started memory reducer",
            metadata: [
                "poll_secs": "\(pollSeconds)",
                "floor_base_bytes": "\(state.floorBytes)",
                "floor_max_bytes": "\(state.floorMaxBytes)",
            ]
        )

        while true {
            sleep(pollSeconds)

            guard let cpu = readCpuBusyIdle() else {
                continue
            }
            let sample = MemoryReductionState.Sample(
                cpuBusy: cpu.busy,
                cpuIdle: cpu.idle,
                reclaimableCacheBytes: readReclaimableCacheBytes(),
                freeMemoryBytes: readFreeMemoryBytes(),
                memoryPressureAvg10: readMemoryPressureAvg10(),
                fileRefaults: readFileRefaults()
            )
            let decision = state.step(sample)

            var reclaimed = false
            if let bytes = decision.reclaimBytes {
                reclaimed = requestReclaim(bytes: bytes, log: log)
                state.recordPostReclaimRefaults(readFileRefaults())
            }

            var memoryOperation = reclaimed
            if reclaimed || decision.shouldCompactOnFreeGrowth {
                let freeBeforeCompact = readFreeMemoryBytes() ?? sample.freeMemoryBytes
                if writeCompactMemory(log: log) {
                    state.recordCompaction(freeMemoryBytes: freeBeforeCompact)
                    memoryOperation = true
                }
            }

            if memoryOperation, let postCpu = readCpuBusyIdle() {
                state.recordPostOperationCpu(busy: postCpu.busy, idle: postCpu.idle)
            }
        }
    }

    private static func readCpuBusyIdle() -> (busy: UInt64, idle: UInt64)? {
        guard let text = try? String(contentsOfFile: "/proc/stat", encoding: .utf8) else {
            return nil
        }
        return MemoryReductionPolicy.parseCpuBusyIdle(stat: text)
    }

    private static func readReclaimableCacheBytes() -> UInt64? {
        guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else {
            return nil
        }
        return MemoryReductionPolicy.parseReclaimableCacheBytes(meminfo: text)
    }

    private static func readMemoryPressureAvg10() -> Double? {
        guard let text = try? String(contentsOfFile: "/proc/pressure/memory", encoding: .utf8) else {
            return nil
        }
        return MemoryReductionPolicy.parseMemoryPressureAvg10(pressure: text)
    }

    private static func readFileRefaults() -> UInt64? {
        guard let text = try? String(contentsOfFile: "/proc/vmstat", encoding: .utf8) else {
            return nil
        }
        return MemoryReductionPolicy.parseFileRefaults(vmstat: text)
    }

    private static func readTotalMemoryBytes() -> UInt64? {
        var info = sysinfo()
        guard sysinfo(&info) == 0 else {
            return nil
        }
        return UInt64(info.totalram) * UInt64(info.mem_unit)
    }

    private static func readFreeMemoryBytes() -> UInt64? {
        var info = sysinfo()
        guard sysinfo(&info) == 0 else {
            return nil
        }
        return UInt64(info.freeram) * UInt64(info.mem_unit)
    }

    private static func requestReclaim(bytes: UInt64, log: Logger) -> Bool {
        let fd = open(reclaimPath, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else {
            log.error("memory reducer open failed", metadata: ["path": "\(reclaimPath)", "errno": "\(errno)"])
            return false
        }
        defer { close(fd) }

        let request = "\(bytes) swappiness=0"
        let written = request.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
        if written == request.utf8.count {
            return true
        }
        // EAGAIN means the kernel reclaimed fewer bytes than requested; treat
        // partial progress as success without logging noise.
        if written < 0 && errno == EAGAIN {
            return true
        }
        log.error(
            "memory reducer write failed",
            metadata: ["path": "\(reclaimPath)", "request": "\(request)", "errno": "\(errno)"]
        )
        return false
    }

    private static func writeCompactMemory(log: Logger) -> Bool {
        let fd = open(compactPath, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else {
            log.error("memory reducer compact open failed", metadata: ["path": "\(compactPath)", "errno": "\(errno)"])
            return false
        }
        defer { close(fd) }

        let payload = "1\n"
        let written = payload.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
        guard written == payload.utf8.count else {
            log.error("memory reducer compact write failed", metadata: ["errno": "\(errno)"])
            return false
        }
        return true
    }
}

#endif
