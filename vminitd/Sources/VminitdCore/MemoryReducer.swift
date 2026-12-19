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

/// Background guest container memory reduction loop implementing gradual
/// `swappiness=0` proactive reclaim (`/sys/fs/cgroup/container/memory.reclaim`)
/// guarded by container-scoped PSI and `workingset_refault_file` adaptive
/// working-set protection, following Microsoft WSL's `RunMemoryReduction`:
/// https://github.com/microsoft/WSL/blob/main/src/linux/init/util.cpp
/// https://github.com/microsoft/WSL/pull/41096
/// https://github.com/microsoft/WSL/pull/40778
/// https://github.com/microsoft/WSL/pull/40779
///
/// Targeting `/sys/fs/cgroup/container` keeps container cold page cache and
/// memcg-aware `SReclaimable` slab (`dentry`, `ext4_inode_cache`, `fuse_inode`)
/// bounded without reclaiming the root or `/vminitd` cgroups or letting
/// non-container page faults trip the refault brake. Free-memory compaction is
/// owned exclusively by Kata's `mem-agent` at the host page order.
enum MemoryReducer {
    private static let rootReclaimPath = "/sys/fs/cgroup/memory.reclaim"
    private static let containerReclaimPath = "/sys/fs/cgroup/container/memory.reclaim"
    private static let containerMemoryStatPath = "/sys/fs/cgroup/container/memory.stat"
    private static let containerPressurePath = "/sys/fs/cgroup/container/memory.pressure"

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

        // Verify kernel support for cgroup v2 memory.reclaim once at startup;
        // `/sys/fs/cgroup/container` is created when the first container starts.
        guard access(rootReclaimPath, W_OK) == 0 else {
            log.warning(
                "memory reducer disabled: cgroup memory.reclaim is not writable",
                metadata: ["path": "\(rootReclaimPath)", "errno": "\(errno)"]
            )
            return
        }

        var state = MemoryReductionState(policy: policy, totalMemoryBytes: readTotalMemoryBytes())
        let pollSeconds = max(1, UInt32(clamping: policy.pollInterval.components.seconds))
        log.info(
            "started memory reducer",
            metadata: [
                "target": "\(containerReclaimPath)",
                "poll_secs": "\(pollSeconds)",
                "floor_base_bytes": "\(state.floorBytes)",
                "floor_max_bytes": "\(state.floorMaxBytes)",
            ]
        )

        while true {
            sleep(pollSeconds)

            guard access(containerReclaimPath, W_OK) == 0 else {
                continue
            }
            guard let cpu = readCpuBusyIdle() else {
                continue
            }
            let stat = readContainerMemoryStat()
            let sample = MemoryReductionState.Sample(
                cpuBusy: cpu.busy,
                cpuIdle: cpu.idle,
                reclaimableCacheBytes: stat?.reclaimableCacheBytes,
                memoryPressureAvg10: readContainerMemoryPressureAvg10(),
                fileRefaults: stat?.fileRefaults
            )
            let decision = state.step(sample)

            if let bytes = decision.reclaimBytes {
                if requestReclaim(bytes: bytes, log: log) {
                    state.recordPostReclaimRefaults(readContainerMemoryStat()?.fileRefaults)
                    if let postCpu = readCpuBusyIdle() {
                        state.recordPostOperationCpu(busy: postCpu.busy, idle: postCpu.idle)
                    }
                }
            }
        }
    }

    private static func readCpuBusyIdle() -> (busy: UInt64, idle: UInt64)? {
        guard let text = PosixFile.readUTF8(path: "/proc/stat") else {
            return nil
        }
        return MemoryReductionPolicy.parseCpuBusyIdle(stat: text)
    }

    private static func readContainerMemoryStat() -> (reclaimableCacheBytes: UInt64, fileRefaults: UInt64)? {
        guard let text = PosixFile.readUTF8(path: containerMemoryStatPath) else {
            return nil
        }
        return MemoryReductionPolicy.parseContainerMemoryStat(text)
    }

    private static func readContainerMemoryPressureAvg10() -> Double? {
        guard let text = PosixFile.readUTF8(path: containerPressurePath) else {
            return nil
        }
        return MemoryReductionPolicy.parseMemoryPressureAvg10(pressure: text)
    }

    private static func readTotalMemoryBytes() -> UInt64? {
        var info = sysinfo()
        guard sysinfo(&info) == 0 else {
            return nil
        }
        return UInt64(info.totalram) * UInt64(info.mem_unit)
    }

    private static func requestReclaim(bytes: UInt64, log: Logger) -> Bool {
        let fd = open(containerReclaimPath, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno != ENOENT {
                log.error("memory reducer open failed", metadata: ["path": "\(containerReclaimPath)", "errno": "\(errno)"])
            }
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
            metadata: ["path": "\(containerReclaimPath)", "request": "\(request)", "errno": "\(errno)"]
        )
        return false
    }
}

#endif
