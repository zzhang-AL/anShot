//
//  IdleMemoryReclaimer.swift
//  AnShotUI
//
//  空闲期堆页回收调度器（P0 内存专项）。
//
//  ── 为什么需要它 ────────────────────────────────────────────
//
//  覆盖层底图、SwiftUI 宿主、标注渲染缓存都会在会话中制造大量短命
//  小对象。这些对象销毁后，malloc 往往把空出来的页留在自己的空闲链里，
//  进程的 `phys_footprint` 因此居高不下（实测空闲态 Malloc Small 59 MB、
//  碎片率 47%）。系统只在内存吃紧时才主动回收，正常使用感知不到，
//  用户看到的却是「anShot 明明没开窗口，却一直占着几十 MB」。
//
//  会话结束、面板销毁之后调用 `schedule()`，防抖一小段时间再统一
//  `malloc_zone_pressure_relief`：既避开「连续关闭多个窗口时反复回收」，
//  也保证不会把仍需复用的工作集页扫掉。
//
//  ── 为什么是防抖而不是立即回收 ──────────────────────────────
//
//  一次会话收尾会连续释放多个窗口/视图树（覆盖层、范围框、控制条…）。
//  每个释放点都立即调用一次压力回收会做大量无用功，而且压力回收本身
//  会打乱 malloc 的分箱局部性。把这一串释放收敛成一次延迟执行，
//  等本轮事件循环上的对象全部销毁后再扫，回收效率最高。
//

import Darwin
import Foundation

/// 防抖空闲堆回收调度器。
///
/// 所有入口都限定在主 actor：UI 对象只在主线程销毁，回收也必须与
/// 「对象已经销毁」发生在同一个串行上下文中，否则可能扫到仍在使用的页。
@MainActor
final class IdleMemoryReclaimer {

    /// 全局共享实例。生产代码统一通过 `shared.schedule()` 触发。
    static let shared = IdleMemoryReclaimer()

    /// 默认防抖延迟（秒）。
    ///
    /// 1.5 秒足够覆盖「关闭会话 → 销毁若干窗口 → 事件循环清空 autorelease」
    /// 这一整串收尾动作，又短到用户感知为「关闭后立刻回落」。
    nonisolated static let defaultDebounceDelay: TimeInterval = 1.5

    /// 本次实例使用的防抖延迟。单测可注入更短的值，避免测试等满 1.5 秒。
    private let debounceDelay: TimeInterval

    /// 等待中的防抖任务。重复调度会取消旧的、只保留最后一次。
    private var pendingTask: Task<Void, Never>?

    /// 已执行的回收次数（单测据此验证防抖只触发一次）。
    private(set) var reclaimCount = 0

    /// 最近一次压力回收向系统归还的字节数（`malloc_zone_pressure_relief` 的返回值）。
    private(set) var lastReclaimedBytes = 0

    /// 最近一次执行回收的时间。
    private(set) var lastReclaimAt: Date?

    init(debounceDelay: TimeInterval = IdleMemoryReclaimer.defaultDebounceDelay) {
        // 负延迟等于「尽快执行」，但不能把 TimeInterval 传进 sleep 的纳秒换算里。
        self.debounceDelay = max(0, debounceDelay)
    }

    /// 是否有等待执行的回收（单测/诊断用）。
    var hasPendingReclaim: Bool { pendingTask != nil }

    /// 以默认防抖延迟安排一次空闲堆回收。
    func schedule() {
        schedule(after: nil)
    }

    /// 安排一次空闲堆回收（在后台 `.utility` 线程扫全部 malloc zone，避免收起面板时阻塞主线程 10–40ms）。
    ///
    /// - Parameter delay: 覆盖本次防抖延迟；传 nil 使用实例默认值。
    ///   重复调用会取消上一次尚未执行的任务，保证连续释放只回收一次。
    func schedule(after delay: TimeInterval?) {
        pendingTask?.cancel()
        let seconds = max(0, delay ?? debounceDelay)
        pendingTask = Task { @MainActor [weak self] in
            if seconds > 0 {
                // 取消是正常路径（后续又有窗口销毁），用 `try?` 吞掉取消错误，
                // 但随后必须再检查一次 `Task.isCancelled` 才能避免误执行。
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            // 在后台 .utility 线程执行线程安全的 malloc_zone_pressure_relief，不堵塞主线程 UI 帧率。
            let reclaimed = await Task.detached(priority: .utility) {
                Self.reliefAllMallocZones()
            }.value
            guard !Task.isCancelled else { return }
            self.pendingTask = nil
            self.recordReclaimResult(reclaimed)
        }
    }

    /// 取消尚未执行的回收（例如新的会话在防抖窗口内又开始创建窗口）。
    func cancelPending() {
        pendingTask?.cancel()
        pendingTask = nil
    }

    /// 立即执行一次回收，并取消等待中的任务（同步入口，供测试与显式即时回收使用）。
    func performReclaimNow() {
        cancelPending()
        performReclaim()
    }

    /// 真正执行 `malloc_zone_pressure_relief`（覆盖默认 zone 与全部可回收子 zone，如 QuartzCore）。
    ///
    /// `goal = 0` 表示「能归还多少归还多少」。返回值是累计归还给系统的字节数，
    /// 记录它便于单测与诊断确认调用确实到达了 libmalloc。
    @discardableResult
    func performReclaim() -> Int {
        let totalReclaimed = Self.reliefAllMallocZones()
        recordReclaimResult(totalReclaimed)
        return totalReclaimed
    }

    private func recordReclaimResult(_ totalReclaimed: Int) {
        reclaimCount += 1
        lastReclaimedBytes = totalReclaimed
        lastReclaimAt = Date()
    }

    /// 线程安全的全区堆页压力释放实现（可安全运行于后台 `.utility` 线程）。
    nonisolated static func reliefAllMallocZones() -> Int {
        var totalReclaimed = malloc_zone_pressure_relief(nil, 0)
        // 遍历本进程全部 malloc zone（含 QuartzCore 等高碎片子 zone）；
        // 注意：task == mach_task_self_ 且 reader == nil 时系统返回内部缓冲区，不得对其 vm_deallocate。
        var zonesPtr: UnsafeMutablePointer<vm_address_t>?
        var zoneCount: UInt32 = 0
        if malloc_get_all_zones(mach_task_self_, nil, &zonesPtr, &zoneCount) == KERN_SUCCESS,
           let zonesPtr,
           zoneCount > 0
        {
            for idx in 0..<Int(zoneCount) {
                let rawAddress = zonesPtr[idx]
                guard rawAddress != 0,
                      let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(rawAddress))
                else { continue }
                totalReclaimed += malloc_zone_pressure_relief(zone, 0)
            }
        }
        return totalReclaimed
    }
}
