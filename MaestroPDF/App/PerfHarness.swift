#if PERF_HARNESS
import AppKit
import os
import QuartzCore

/// Repeatable interaction scenarios for performance measurement. Compiled only into the perf build
/// (`Scripts/perf.sh` sets `PERF_HARNESS`); never part of Debug or Release.
///
/// `--perf <scenario>` runs one scenario a few seconds after launch, writes its frame statistics as
/// JSON to `--perf-out <file>` and quits. Scenarios: scroll, thumbs, zoom, panels (Pages,
/// Comments, Bookmarks, none), panels-text (no Pages), resize, idle (nothing:
/// frame pacing and memory of an open document at rest).
/// Frame intervals come from a display link on the main thread, so a frame the main thread could
/// not serve in time shows as a long interval (a hitch); each hitch is also a "hitch" signpost, to
/// line it up with an Instruments trace. `--perf-dump-layers` prints the large layers SwiftUI draws
/// on the CPU during the first seconds (how the CPU-drawn page cross-fade was found).
/// The app runs with the normal preferences: an opened file joins Recent Files.
@MainActor
final class PerfHarness: NSObject {
    static let log = OSLog(subsystem: "com.macloving.maestropdf", category: .pointsOfInterest)
    private static var current: PerfHarness?

    static func startIfRequested(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--perf"), args.indices.contains(i + 1) else { return }
        let out = args.firstIndex(of: "--perf-out").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        let harness = PerfHarness(model: model, scenario: args[i + 1], out: out)
        current = harness
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            harness.begin()
        }
    }

    private let model: AppModel
    private let scenario: String
    private let out: String?
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var intervals: [Double] = []
    private var expected: Double = 1.0 / 120
    private var duration: Double { scenario == "idle" ? 4 : 10 }
    private var step = 0
    private var nextToggle: CFTimeInterval = 0
    private var baseFrame: NSRect = .zero
    private var signpost = OSSignpostID(log: PerfHarness.log)
    private var cpuAtStart: Double = 0
    private var mainCPUAtStart: Double = 0

    /// CPU seconds this process has used (all threads).
    private static func processCPU() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    /// The process's memory footprint in MB (what Activity Monitor shows as Memory).
    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// CPU seconds the main thread has used.
    private static func mainThreadCPU() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(pthread_mach_thread_np(pthread_self()), thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1e6
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1e6
    }

    private init(model: AppModel, scenario: String, out: String?) {
        self.model = model
        self.scenario = scenario
        self.out = out
    }

    private var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.title == "Maestro PDF" } }

    /// The canvas: the scroll view with the tallest content in the window's widest scroll area.
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let s = view as? NSScrollView { found.append(s) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }

    private var canvas: NSScrollView? {
        guard let content = window?.contentView else { return nil }
        return scrollViews(in: content).max { $0.frame.width * 10 + ($0.documentView?.frame.height ?? 0) / 1e6 < $1.frame.width * 10 + ($1.documentView?.frame.height ?? 0) / 1e6 }
    }

    private var thumbnails: NSScrollView? {
        guard let content = window?.contentView, let canvas else { return nil }
        // The Pages panel: a narrow scroll view right of the canvas.
        return scrollViews(in: content).filter { $0 !== canvas && $0.frame.width < 400 && $0.convert($0.bounds, to: nil).minX > canvas.convert(canvas.bounds, to: nil).midX }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    private func begin() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        if let tab = model.activeTab, scenario != "zoom" { tab.fit = .width }
        if scenario == "thumbs" { model.rightPanel = .pages }
        baseFrame = window?.frame ?? .zero
        Task { @MainActor in
            // Let the opening renders settle.
            try? await Task.sleep(for: .seconds(scenario == "thumbs" ? 2.5 : 1.5))
            if let screen = window?.screen {
                expected = screen.minimumRefreshInterval
                let link = screen.displayLink(target: self, selector: #selector(frame(_:)))
                link.add(to: .main, forMode: .common)
                self.link = link
            }
            os_signpost(.begin, log: Self.log, name: "scenario", signpostID: signpost, "%{public}s", scenario)
        }
    }

    @objc private func frame(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if start == 0 {
            start = now; last = now; nextToggle = now
            cpuAtStart = Self.processCPU(); mainCPUAtStart = Self.mainThreadCPU()
            return
        }
        let dt = now - last
        last = now
        intervals.append(dt)
        if dt > expected * 1.5 {
            // The stalled frame ended now; the trace lines it up with what the main thread did.
            os_signpost(.event, log: Self.log, name: "hitch", "%{public}d", Int(dt * 1_000_000))
        }
        let t = now - start
        drive(t: t, dt: dt, now: now)
        if ProcessInfo.processInfo.arguments.contains("--perf-dump-layers"), t > 0.5, t < 3 {
            for w in NSApp.windows {
                if let root = w.contentView?.superview?.layer ?? w.contentView?.layer { dumpLayers(root, path: "\(w.title)|", t: t) }
            }
        }
        if t >= duration { finish() }
    }

    private func drive(t: Double, dt: Double, now: CFTimeInterval) {
        switch scenario {
        case "scroll", "thumbs":
            guard let view = scenario == "scroll" ? canvas : thumbnails else { return }
            // A steady fling: down for half the time, then back up.
            let speed: CGFloat = scenario == "scroll" ? 3000 : 1500
            let dy = CGFloat(dt) * speed * (t < duration / 2 ? 1 : -1)
            let origin = view.contentView.bounds.origin
            let maxY = max((view.documentView?.frame.height ?? 0) - view.contentView.bounds.height, 0)
            view.contentView.scroll(to: CGPoint(x: origin.x, y: min(max(origin.y + dy, 0), maxY)))
            view.reflectScrolledClipView(view.contentView)
        case "zoom":
            guard now >= nextToggle, let tab = model.activeTab else { return }
            nextToggle = now + 0.25
            step += 1
            tab.fit = .none
            tab.zoom = step % 2 == 0 ? 1.0 : 1.5
        case "panels", "panels-text":
            guard now >= nextToggle else { return }
            nextToggle = now + 0.3
            step += 1
            switch step % 4 {
            case 1: model.rightPanel = scenario == "panels" ? .pages : .comments
            case 2: model.rightPanel = .comments
            case 3: model.rightPanel = .bookmarks
            default: model.rightPanel = nil
            }
        case "resize":
            guard let window else { return }
            // Live-resize-like: the width swings ±200 pt twice a second.
            var frame = baseFrame
            frame.size.width = baseFrame.width - 200 + 200 * CGFloat(sin(t * .pi * 2))
            window.setFrame(frame, display: true)
        default:
            break
        }
    }

    /// Prints the layers SwiftUI draws on the CPU (drawing layers) with their size and ancestry.
    private func dumpLayers(_ layer: CALayer, path: String, t: Double) {
        let name = String(describing: type(of: layer))
        let here = path + "/" + name + (layer.name.map { "(\($0))" } ?? "")
        if name.contains("Drawing") || name.contains("RBLayer"), layer.bounds.width * layer.bounds.height > 20_000 {
            print("LAYER t=\(String(format: "%.2f", t)) \(name) bounds=\(layer.bounds.size) frame=\(layer.frame.origin) hidden=\(layer.isHidden) opacity=\(layer.opacity) sublayers=\(layer.sublayers?.count ?? 0) path=\(here.suffix(300))")
        }
        for sub in layer.sublayers ?? [] { dumpLayers(sub, path: here, t: t) }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        os_signpost(.end, log: Self.log, name: "scenario", signpostID: signpost)
        if scenario == "resize" { window?.setFrame(baseFrame, display: true) }
        let sorted = intervals.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] * 1000 }
        let hitches = intervals.filter { $0 > expected * 1.5 }
        let hitchMs = hitches.reduce(0) { $0 + ($1 - expected) } * 1000
        let total = intervals.reduce(0, +)
        let report: [String: Any] = [
            "scenario": scenario,
            "refreshHz": (1 / expected).rounded(),
            "frames": intervals.count,
            "seconds": total,
            "p50ms": pct(0.5), "p95ms": pct(0.95), "p99ms": pct(0.99), "maxMs": (sorted.last ?? 0) * 1000,
            "hitchFrames": hitches.count,
            "hitchTimeRatioMsPerS": total > 0 ? hitchMs / total : 0,
            "missedFrames": Int((total / expected).rounded()) - intervals.count,
            "appCPUs": Self.processCPU() - cpuAtStart,
            "mainCPUs": Self.mainThreadCPU() - mainCPUAtStart,
            "footprintMB": Self.footprintMB(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
            if let out { try? data.write(to: URL(fileURLWithPath: out)) }
            print(String(decoding: data, as: UTF8.self))
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            exit(0)
        }
    }
}
#endif
