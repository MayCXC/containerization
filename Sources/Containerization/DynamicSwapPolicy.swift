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

import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging

import struct ContainerizationOS.Swap

/// Policy governing dynamic quantized hotplug swap areas for a running guest,
/// combining Swapspace's hysteresis state machine and sizing formula with
/// Kata's host-backed hotplug swap attachments and systemd-swap's descending
/// per-quantum swap priorities:
/// https://github.com/Tookmund/Swapspace/blob/master/src/memory.c
/// https://github.com/Tookmund/Swapspace/blob/master/src/state.c
/// https://github.com/Tookmund/Swapspace/blob/master/src/swaps.c
/// https://github.com/kata-containers/kata-containers/blob/main/src/runtime-rs/crates/resource/src/cpu_mem/swap.rs
/// https://github.com/Nefelim4ag/systemd-swap/blob/master/src/systemd-swap.py
///
/// Linux only discards a swap cluster once every page in the 2 MiB cluster is
/// free (`mm/swapfile.c:free_cluster`), and clean `SwapCached` pages retain
/// their swap slots until `vm_swap_full()` reaches 50% of total swap
/// (`mm/memory.c:should_try_to_free_swap`). A single large sparse swap file
/// therefore retains host disk blocks indefinitely after a spike whenever a
/// few `SwapCached` or cold pages remain scattered across clusters. Quantizing
/// swap into hotplugged files lets the controller retire excess quanta via
/// `swapoff`, SCSI removal, and `unlink`, returning host disk allocation to
/// zero once memory pressure subsides.
public struct DynamicSwapPolicy: Sendable, Equatable {
    /// Allocate swap when estimated free percentage falls strictly below this
    /// threshold (`lower_freelimit` in Swapspace, default 20%).
    public var lowerFreeLimit: Int = 20
    /// Target free percentage after adding or retiring swap (`freetarget` in
    /// Swapspace, default 30%).
    public var freeTarget: Int = 30
    /// Retire swap once estimated free percentage exceeds this threshold for a
    /// full cooldown (`upper_freelimit` in Swapspace).
    ///
    /// Ours: set symmetrically around `freeTarget` at 40% instead of
    /// Swapspace's 60% bare-metal default so swap retires completely to zero on
    /// VMs whose steady-state RAM utilization sits between 40% and 68%, while
    /// keeping a 10% deadband above `freeTarget` to prevent thrashing.
    public var upperFreeLimit: Int = 40
    /// Smallest individual swap quantum (`min_swapsize` in Swapspace, 4 MiB).
    public var minSwapSize: UInt64 = 4 * 1024 * 1024
    /// Ceiling on total swap allocated across all active quanta.
    public var maxSwapSize: UInt64
    /// Maximum concurrent swap quanta. Kept below Linux's `MAX_SWAPFILES`
    /// (28 on kernels with `CONFIG_MIGRATION=y` and PTE markers) and the
    /// virtio-scsi logical unit ceiling.
    public var maxQuanta: Int = 24
    /// Hysteresis cooldown between state transitions and retirements
    /// (`cooldown` in Swapspace, default 600 seconds).
    public var cooldown: Duration = .seconds(600)
    /// Polling interval for reading `/proc/meminfo` (1 second, matching
    /// Swapspace's main loop).
    public var sampleInterval: Duration = .seconds(1)
    /// Size alignment for each swap quantum file.
    public var alignment: UInt64 = 1024 * 1024

    public init(maxSwapSize: UInt64) {
        self.maxSwapSize = maxSwapSize
    }

    /// Total memory and swap pool (`MemTotal + SwapTotal`), matching
    /// Swapspace's `space_total`.
    public func spaceTotal(_ info: LinuxMemoryInfo) -> UInt64 {
        info.totalBytes &+ info.swapTotalBytes
    }

    /// Estimated free space across RAM and swap:
    /// `MemAvailable + SwapFree + SwapCached`.
    ///
    /// Linux's `si_mem_available()` excludes `SwapCached` because those pages
    /// are on anonymous LRUs, yet `SwapCached` pages are already resident in
    /// RAM and `swapoff` releases their swap slots without allocating new RAM.
    /// Restoring `SwapCached` matches Swapspace's original fallback formula in
    /// `src/memory.c:592` and prevents `SwapCached` from double-counting and
    /// blocking retirement.
    public func spaceFree(_ info: LinuxMemoryInfo) -> UInt64 {
        info.availableBytes &+ info.swapFreeBytes &+ info.swapCachedBytes
    }

    /// Integer percentage of free pool space (`pct_free` in Swapspace).
    public func percentFree(_ info: LinuxMemoryInfo) -> Int {
        let total = spaceTotal(info)
        let denom = total / 100
        guard denom > 0 else {
            return 0
        }
        return Int(min(100, spaceFree(info) / denom))
    }

    /// Signed byte delta `x` satisfying `(free + x) / (total + x) = freeTarget / 100`,
    /// matching Swapspace's `ideal_swapsize`:
    /// positive requests additional swap; negative reports surplus swap that
    /// can be retired while leaving at least `freeTarget`% free.
    public func idealSwapDelta(total: UInt64, free: UInt64) -> Int64 {
        guard freeTarget > 0, freeTarget < 100 else {
            return 0
        }
        // Scale by 100 before multiplying to avoid 64-bit overflow, as
        // Swapspace does in src/memory.c:659.
        let freeScaled = Int64(clamping: free / 100)
        let totalScaled = Int64(clamping: (total &+ 50) / 100)
        let numerator = Int64(freeTarget) * totalScaled - 100 * freeScaled
        let denominator = Int64(100 - freeTarget)
        // Multiply quotient by 100 to recover bytes; carry remainder term too.
        let quotient = numerator / denominator
        let remainder = numerator % denominator
        return quotient * 100 + (remainder * 100) / denominator
    }

    /// Memory and swap usage of a single container whose cgroup `memory.max`
    /// is smaller than the VM's RAM while its `memory.swap.max` permits swap.
    public struct ContainerMemorySample: Sendable, Equatable {
        public var memoryLimitBytes: UInt64
        public var memoryUsageBytes: UInt64
        public var inactiveFileBytes: UInt64
        public var swapUsageBytes: UInt64
        public var swapLimitBytes: UInt64

        public init(
            memoryLimitBytes: UInt64,
            memoryUsageBytes: UInt64,
            inactiveFileBytes: UInt64,
            swapUsageBytes: UInt64,
            swapLimitBytes: UInt64
        ) {
            self.memoryLimitBytes = memoryLimitBytes
            self.memoryUsageBytes = memoryUsageBytes
            self.inactiveFileBytes = inactiveFileBytes
            self.swapUsageBytes = swapUsageBytes
            self.swapLimitBytes = swapLimitBytes
        }
    }

    /// Signed byte adjustment requested by `info`, or 0 while within the
    /// `[lowerFreeLimit, upperFreeLimit]` band (`memory_target` in Swapspace).
    public func memoryTarget(_ info: LinuxMemoryInfo) -> Int64 {
        let pct = percentFree(info)
        if pct < lowerFreeLimit || pct > upperFreeLimit {
            return idealSwapDelta(total: spaceTotal(info), free: spaceFree(info))
        }
        return 0
    }

    /// Signed byte adjustment requested by one constrained container using the
    /// same Swapspace `percentFree` and `idealSwapDelta` thresholds against the
    /// container's own `memory.max` and `memory.swap.max` pool, or nil when the
    /// container is not constrained below VM RAM or cannot use swap.
    public func containerMemoryTarget(
        _ sample: ContainerMemorySample,
        vmMemoryTotalBytes: UInt64,
        vmSwapTotalBytes: UInt64
    ) -> Int64? {
        guard
            sample.memoryLimitBytes > 0,
            sample.memoryLimitBytes < vmMemoryTotalBytes,
            sample.swapLimitBytes > 0
        else {
            return nil
        }

        let workingSet =
            sample.memoryUsageBytes > sample.inactiveFileBytes
            ? sample.memoryUsageBytes - sample.inactiveFileBytes
            : 0
        let ramFree =
            sample.memoryLimitBytes > workingSet
            ? sample.memoryLimitBytes - workingSet
            : 0
        let swapPool =
            sample.swapLimitBytes == UInt64.max
            ? vmSwapTotalBytes
            : min(sample.swapLimitBytes, vmSwapTotalBytes)
        let swapFree =
            swapPool > sample.swapUsageBytes
            ? swapPool - sample.swapUsageBytes
            : 0
        let total = sample.memoryLimitBytes &+ swapPool
        let free = ramFree &+ swapFree
        let denom = total / 100
        let pct = denom > 0 ? Int(min(100, free / denom)) : 0

        if pct < lowerFreeLimit {
            let delta = idealSwapDelta(total: total, free: free)
            guard delta > 0 else {
                return 0
            }
            if sample.swapLimitBytes == UInt64.max {
                return delta
            }
            let remainingBudget =
                sample.swapLimitBytes > swapPool
                ? sample.swapLimitBytes - swapPool
                : 0
            return min(delta, Int64(clamping: remainingBudget))
        }
        if pct > upperFreeLimit {
            return idealSwapDelta(total: total, free: free)
        }
        return 0
    }

    /// Combined swap adjustment across the VM pool and any constrained
    /// containers. Taking the maximum across pools allocates for the largest
    /// positive demand, holds steady if any pool is in its deadband, and
    /// retires only up to the smallest surplus across every pool so swapoff
    /// never shrinks swap below what a constrained container still needs.
    public func memoryTarget(_ info: LinuxMemoryInfo, containers: [ContainerMemorySample]) -> Int64 {
        var target = memoryTarget(info)
        for sample in containers {
            if let containerTarget = containerMemoryTarget(
                sample,
                vmMemoryTotalBytes: info.totalBytes,
                vmSwapTotalBytes: info.swapTotalBytes
            ) {
                target = max(target, containerTarget)
            }
        }
        return target
    }

    /// Linux `SWAP_FLAG_PREFER` priority for `slot`, descending from
    /// `SWAP_FLAG_PRIO_MASK` (32767) so the kernel packs swapped pages into
    /// lower-numbered slots first, leaving higher-numbered slots empty or
    /// lightly used for low-cost retirement.
    public static func priority(forSlot slot: Int) -> Int32 {
        Int32(max(0, 32767 - slot))
    }

    func alignUp(_ value: UInt64) -> UInt64 {
        guard alignment > 1 else {
            return value
        }
        let remainder = value % alignment
        if remainder == 0 {
            return value
        }
        let added = value.addingReportingOverflow(alignment - remainder)
        return added.overflow ? value : added.partialValue
    }
}

/// Configuration attaching dynamic quantized swap management to a `LinuxPod`.
public struct DynamicSwapConfiguration: Sendable, Equatable {
    /// Host directory where sparse `swap-<slot>.raw` quantum files are created
    /// and unlinked as swap grows and shrinks.
    public var directory: URL
    /// Sizing, hysteresis, and threshold policy.
    public var policy: DynamicSwapPolicy

    public init(directory: URL, policy: DynamicSwapPolicy) {
        self.directory = directory
        self.policy = policy
    }
}

/// Pure state machine translating Swapspace's `src/state.c` and `src/swaps.c`
/// transitions for deterministic unit testing and controller execution.
public struct DynamicSwapState: Sendable, Equatable {
    /// Allocation policy phase (`enum State` in Swapspace `src/state.c`).
    public enum Phase: String, Sendable, Equatable {
        /// An allocation failed (for example, host disk full); inhibit further
        /// allocations until the cooldown elapses while still retiring surplus.
        case diet
        /// Recently allocated a swap quantum; wait out the cooldown before
        /// considering retirement.
        case hungry
        /// Neutral steady state.
        case steady
        /// Surplus swap observed; waiting out the cooldown before retiring a
        /// quantum.
        case overfed
    }

    public struct Quantum: Sendable, Equatable {
        public let slot: Int
        public let sizeBytes: UInt64
        public let priority: Int32

        public init(slot: Int, sizeBytes: UInt64, priority: Int32) {
            self.slot = slot
            self.sizeBytes = sizeBytes
            self.priority = priority
        }
    }

    public enum Action: Sendable, Equatable {
        case none
        case allocate(Quantum)
        case retire(Quantum)
    }

    public let policy: DynamicSwapPolicy
    public private(set) var phase: Phase = .steady
    public private(set) var quanta: [Quantum] = []
    private var stateDeadline: ContinuousClock.Instant?

    public init(policy: DynamicSwapPolicy) {
        self.policy = policy
    }

    public var totalAllocatedBytes: UInt64 {
        quanta.reduce(0) { $0 &+ $1.sizeBytes }
    }

    /// Evaluate `info` (and any constrained container memory samples) at `now`
    /// and return the next action, if any.
    public mutating func step(
        info: LinuxMemoryInfo,
        containers: [DynamicSwapPolicy.ContainerMemorySample] = [],
        at now: ContinuousClock.Instant
    ) -> Action {
        let req = policy.memoryTarget(info, containers: containers)
        let timedOut = stateDeadline.map { now >= $0 } ?? false

        if req > 0 && phase != .diet {
            if let next = planAllocation(requestedBytes: UInt64(req)) {
                return .allocate(next)
            }
            return .none
        }

        if timedOut {
            let previousPhase = phase
            transition(to: .steady, at: now)
            if previousPhase == .overfed, req < 0, let victim = findRetirable(surplusBytes: UInt64(-req)) {
                return .retire(victim)
            }
            return .none
        }

        switch phase {
        case .diet:
            if req < 0, let victim = findRetirable(surplusBytes: UInt64(-req)) {
                return .retire(victim)
            }
        case .hungry:
            break
        case .steady:
            if req < 0, findRetirable(surplusBytes: UInt64(-req)) != nil {
                transition(to: .overfed, at: now)
            }
        case .overfed:
            if req >= 0 || findRetirable(surplusBytes: UInt64(-req)) == nil {
                transition(to: .steady, at: now)
            }
        }
        return .none
    }

    /// Record a successfully hotplugged and enabled swap quantum.
    public mutating func recordAllocated(_ quantum: Quantum, at now: ContinuousClock.Instant) {
        quanta.append(quantum)
        transition(to: .hungry, at: now)
    }

    /// Record a failed swap allocation, entering `.diet` for one cooldown.
    public mutating func recordAllocationFailed(at now: ContinuousClock.Instant) {
        transition(to: .diet, at: now)
    }

    /// Record a successfully retired swap quantum.
    public mutating func recordRetired(slot: Int, at now: ContinuousClock.Instant) {
        quanta.removeAll { $0.slot == slot }
        if phase != .diet {
            transition(to: .steady, at: now)
        }
    }

    /// Record a failed retirement (`swapoff` failed), waiting a cooldown before
    /// trying again.
    public mutating func recordRetirementFailed(at now: ContinuousClock.Instant) {
        if phase != .diet {
            transition(to: .steady, at: now)
        }
    }

    /// Select the victim quantum to retire.
    ///
    /// Under descending `SWAP_FLAG_PREFER` priorities (`32767 - slot`, matching
    /// systemd-swap's LIFO `SwapFc` chunk stack), the kernel packs swapped
    /// pages into lower-numbered slots first, leaving the highest-numbered
    /// slot empty or least populated. Retiring only the highest active slot
    /// once `surplusBytes` covers its size minimizes `swapoff` page-ins, avoids
    /// migrating pages from a populated lower slot into a sparse higher slot,
    /// and keeps active slots contiguous from 0.
    public func findRetirable(surplusBytes: UInt64) -> Quantum? {
        guard let top = quanta.max(by: { $0.slot < $1.slot }), top.sizeBytes <= surplusBytes else {
            return nil
        }
        return top
    }

    private func planAllocation(requestedBytes: UInt64) -> Quantum? {
        let allocated = totalAllocatedBytes
        guard allocated < policy.maxSwapSize else {
            return nil
        }
        let remaining = policy.maxSwapSize - allocated
        guard remaining >= policy.minSwapSize else {
            return nil
        }
        let usedSlots = Set(quanta.map(\.slot))
        guard let slot = (0..<policy.maxQuanta).first(where: { !usedSlots.contains($0) }) else {
            return nil
        }

        let desired: UInt64
        if quanta.count + 1 == policy.maxQuanta {
            // Final available slot: cap only at the remaining budget so the
            // full configured swap ceiling remains reachable.
            desired = remaining
        } else {
            let aligned = policy.alignUp(max(requestedBytes, policy.minSwapSize))
            desired = min(aligned, remaining)
        }
        guard desired >= policy.minSwapSize else {
            return nil
        }
        return Quantum(slot: slot, sizeBytes: desired, priority: DynamicSwapPolicy.priority(forSlot: slot))
    }

    private mutating func transition(to next: Phase, at now: ContinuousClock.Instant) {
        phase = next
        stateDeadline = now.advanced(by: policy.cooldown)
    }
}

/// Drives dynamic quantized hotplug swap for one running VM.
public actor DynamicSwapController {
    public struct Report: Sendable, Equatable {
        public var allocations: Int
        public var retirements: Int
        public var activeQuanta: Int
        public var totalSwapBytes: UInt64
        public var phase: DynamicSwapState.Phase
        public var lastInfo: LinuxMemoryInfo?

        public init(
            allocations: Int,
            retirements: Int,
            activeQuanta: Int,
            totalSwapBytes: UInt64,
            phase: DynamicSwapState.Phase,
            lastInfo: LinuxMemoryInfo?
        ) {
            self.allocations = allocations
            self.retirements = retirements
            self.activeQuanta = activeQuanta
            self.totalSwapBytes = totalSwapBytes
            self.phase = phase
            self.lastInfo = lastInfo
        }
    }

    private struct AttachedQuantum {
        let quantum: DynamicSwapState.Quantum
        let ownerID: String
        let fileURL: URL
        let attachment: AttachedFilesystem
    }

    private let directory: URL
    private let logger: Logger?
    private var state: DynamicSwapState
    private var attached: [Int: AttachedQuantum] = [:]
    private var allocations = 0
    private var retirements = 0
    private var lastInfo: LinuxMemoryInfo?

    public init(configuration: DynamicSwapConfiguration, logger: Logger? = nil) {
        self.directory = configuration.directory
        self.logger = logger
        self.state = DynamicSwapState(policy: configuration.policy)
    }

    public func currentReport() -> Report {
        Report(
            allocations: allocations,
            retirements: retirements,
            activeQuanta: state.quanta.count,
            totalSwapBytes: state.totalAllocatedBytes,
            phase: state.phase,
            lastInfo: lastInfo
        )
    }

    /// Remove any leftover `swap-*.raw` quantum files from a previous run of
    /// the pod before the controller begins.
    public static func cleanStaleFiles(in directory: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        for name in entries where name.hasPrefix("swap-") && name.hasSuffix(".raw") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Run the swap management loop until the enclosing task is cancelled.
    public func run(
        memoryInfo: @Sendable () async throws -> LinuxMemoryInfo,
        containerMemorySamples: (@Sendable () async throws -> [DynamicSwapPolicy.ContainerMemorySample])? = nil,
        hotplug: @Sendable (Mount, String) async throws -> AttachedFilesystem,
        enableSwap: @Sendable (AttachedFilesystem, Int32) async throws -> Void,
        disableSwap: @Sendable (AttachedFilesystem) async throws -> Void,
        releaseHotplug: @Sendable (String) async throws -> Void
    ) async {
        Self.cleanStaleFiles(in: directory)
        let interval = state.policy.sampleInterval
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: interval)
            } catch {
                break
            }
            guard !Task.isCancelled else {
                break
            }

            let info: LinuxMemoryInfo
            do {
                info = try await memoryInfo()
            } catch {
                if !Task.isCancelled {
                    logger?.debug("dynamic swap failed to read guest memory info", metadata: ["error": "\(error)"])
                }
                continue
            }
            lastInfo = info

            let containers: [DynamicSwapPolicy.ContainerMemorySample]
            if let containerMemorySamples {
                containers = (try? await containerMemorySamples()) ?? []
            } else {
                containers = []
            }

            let now = ContinuousClock.now
            let action = state.step(info: info, containers: containers, at: now)
            switch action {
            case .none:
                break

            case .allocate(let quantum):
                await performAllocate(
                    quantum,
                    at: now,
                    hotplug: hotplug,
                    enableSwap: enableSwap,
                    releaseHotplug: releaseHotplug
                )

            case .retire(let quantum):
                await performRetire(
                    quantum,
                    at: now,
                    disableSwap: disableSwap,
                    releaseHotplug: releaseHotplug
                )
            }
        }
    }

    /// Detach any still-attached swap quanta and delete their backing files
    /// when the pod stops.
    public func cleanup(releaseHotplug: @Sendable (String) async throws -> Void) async {
        let remaining = Array(attached.values)
        attached.removeAll()
        for entry in remaining {
            try? await releaseHotplug(entry.ownerID)
            try? FileManager.default.removeItem(at: entry.fileURL)
        }
        Self.cleanStaleFiles(in: directory)
    }

    private func performAllocate(
        _ quantum: DynamicSwapState.Quantum,
        at now: ContinuousClock.Instant,
        hotplug: @Sendable (Mount, String) async throws -> AttachedFilesystem,
        enableSwap: @Sendable (AttachedFilesystem, Int32) async throws -> Void,
        releaseHotplug: @Sendable (String) async throws -> Void
    ) async {
        let ownerID = "swap-\(quantum.slot)"
        let fileURL = directory.appendingPathComponent("\(ownerID).raw")
        var didHotplug = false
        do {
            try createSparseSwapFile(at: fileURL, size: quantum.sizeBytes)
            let mount = Mount.block(
                format: Swap.mountType,
                source: fileURL.path,
                destination: "",
                options: ["\(Swap.priorityOptionPrefix)\(quantum.priority)"],
                runtimeOptions: ["vzDiskImageSynchronizationMode=none"]
            )
            let attachment = try await hotplug(mount, ownerID)
            didHotplug = true
            try await enableSwap(attachment, quantum.priority)
            attached[quantum.slot] = AttachedQuantum(
                quantum: quantum,
                ownerID: ownerID,
                fileURL: fileURL,
                attachment: attachment
            )
            allocations += 1
            state.recordAllocated(quantum, at: ContinuousClock.now)
            logger?.info(
                "dynamic swap allocated quantum",
                metadata: [
                    "slot": "\(quantum.slot)",
                    "bytes": "\(quantum.sizeBytes)",
                    "priority": "\(quantum.priority)",
                    "total_swap_bytes": "\(state.totalAllocatedBytes)",
                ]
            )
        } catch {
            if didHotplug {
                try? await releaseHotplug(ownerID)
            }
            try? FileManager.default.removeItem(at: fileURL)
            state.recordAllocationFailed(at: now)
            logger?.warning(
                "dynamic swap failed to allocate quantum; entering diet cooldown",
                metadata: [
                    "slot": "\(quantum.slot)",
                    "bytes": "\(quantum.sizeBytes)",
                    "error": "\(error)",
                ]
            )
        }
    }

    private func performRetire(
        _ quantum: DynamicSwapState.Quantum,
        at now: ContinuousClock.Instant,
        disableSwap: @Sendable (AttachedFilesystem) async throws -> Void,
        releaseHotplug: @Sendable (String) async throws -> Void
    ) async {
        guard let entry = attached[quantum.slot] else {
            state.recordRetired(slot: quantum.slot, at: now)
            return
        }
        do {
            try await disableSwap(entry.attachment)
        } catch {
            state.recordRetirementFailed(at: ContinuousClock.now)
            logger?.warning(
                "dynamic swap failed to retire quantum",
                metadata: ["slot": "\(quantum.slot)", "error": "\(error)"]
            )
            return
        }

        attached.removeValue(forKey: quantum.slot)
        do {
            try await releaseHotplug(entry.ownerID)
        } catch {
            logger?.warning(
                "dynamic swap failed to release hotplug after swapoff",
                metadata: ["slot": "\(quantum.slot)", "error": "\(error)"]
            )
        }
        try? FileManager.default.removeItem(at: entry.fileURL)
        retirements += 1
        state.recordRetired(slot: quantum.slot, at: ContinuousClock.now)
        logger?.info(
            "dynamic swap retired quantum",
            metadata: [
                "slot": "\(quantum.slot)",
                "bytes": "\(quantum.sizeBytes)",
                "remaining_swap_bytes": "\(state.totalAllocatedBytes)",
            ]
        )
    }

    private func createSparseSwapFile(at url: URL, size: UInt64) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ContainerizationError(.internalError, message: "failed to create swap quantum at \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
    }
}
