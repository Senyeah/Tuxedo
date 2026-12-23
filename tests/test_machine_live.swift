// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct MachineLiveTests {
    nonisolated(unsafe) static var failures = 0
    static func check(_ what: String, _ ok: Bool) { if !ok { failures += 1; print("FAIL: \(what)") } }

    static func main() {
        let a = VitalsSample(at: 10, cpuMS: 1000, guestMS: [100, 100, 0], framesIn: 10, framesOut: 5, usedMB: 4000, freeMB: 1000)
        let b = VitalsSample(at: 12, cpuMS: 3000, guestMS: [1100, 600, 0], framesIn: 210, framesOut: 5, usedMB: 4100, freeMB: 900)
        let v = Vitals.between(a, b, heat: 1)
        check("one whole core is 100", v?.cpuPercent == 100)
        check("each core's load", v?.cores == [0.5, 0.25, 0])
        check("packets for each second", v?.packetsInPerSecond == 100 && v?.packetsOutPerSecond == 0)
        check("limit is used and free", v?.limitMB == 5000 && v?.heat == 1)
        check("no time passed", Vitals.between(a, a, heat: 0) == nil)
        check("a new machine counts from 0", Vitals.between(b, a, heat: 0) == nil)
        let grown = VitalsSample(at: 11, cpuMS: 1100, guestMS: [100, 100, 0, 500], framesIn: 10, framesOut: 5, usedMB: 1, freeMB: 0)
        check("a CPU that came later", Vitals.between(a, grown, heat: 0)?.cores.last == 0.5)
        check("unknown room has no limit", Vitals.between(a, grown, heat: 0)?.limitMB == nil)

        check("core kinds", CoreKinds.text(1) == "1 performance" && CoreKinds.text(2) == "2 performance" && CoreKinds.text(4) == "2 performance, 2 efficiency")

        var m = VirtualMachine(name: "A", ramMB: 4096, diskBytes: 1)
        let started = m
        check("nothing waits", PendingChanges.between(started: started, now: m, fallbackCpus: 4).isEmpty)
        m.cpus = 4
        check("the fallback count is no change", PendingChanges.between(started: started, now: m, fallbackCpus: 4).isEmpty)
        m.cpus = 6; m.ramMB = 8192
        check("memory and processors wait", PendingChanges.between(started: started, now: m, fallbackCpus: 4).items == [.memory, .processors])
        m = started; m.video = true
        check("decoding without graphics changes nothing", PendingChanges.between(started: started, now: m, fallbackCpus: 4).isEmpty)
        m.accel = true
        check("graphics brings decoding", PendingChanges.between(started: started, now: m, fallbackCpus: 4).items == [.graphics, .videoDecoding])
        m = started; m.name = "B"; m.touchInput = true; m.textScale = 3
        check("settings that apply at once do not wait", PendingChanges.between(started: started, now: m, fallbackCpus: 4).isEmpty)

        check("little room is memory", LastRun.closedCause(usedMB: 7600, freeMB: 100) == .memory)
        check("room left is a closed app", LastRun.closedCause(usedMB: 4000, freeMB: 4000) == .tuxedoClosed)
        check("unknown room is a closed app", LastRun.closedCause(usedMB: 4000, freeMB: 0) == .tuxedoClosed)

        let d = UserDefaults(suiteName: "tux.test.live")!
        d.removePersistentDomain(forName: "tux.test.live")
        check("no record", LiveRecord.read(d) == nil)
        let r = LiveRecord(machine: UUID(), started: Date(timeIntervalSince1970: 100), seen: Date(timeIntervalSince1970: 400), usedMB: 10, freeMB: 20, heat: 2)
        LiveRecord.write(r, d)
        check("a record comes back", LiveRecord.read(d) == r && r.lastRun.seconds == 300 && r.lastRun.heat == 2)
        LiveRecord.write(nil, d)
        check("a clean end leaves none", LiveRecord.read(d) == nil)

        check("text scale", TextScale.clamped(nil) == 2 && TextScale.clamped(2.4) == 2.5 && TextScale.clamped(9) == 3 && TextScale.clamped(.nan) == 2)
        let odd = try? JSONDecoder().decode(LastRun.self, from: Data(#"{"cause":"later","started":1,"ended":2,"usedMB":1,"freeMB":1,"heat":0}"#.utf8))
        check("a cause from a newer Tuxedo", odd?.cause == .engine)
        check("leaving keeps running for an unknown value", (try? JSONDecoder().decode([OnClose].self, from: Data(#"["hibernate"]"#.utf8))) == [.keepRunning])

        if failures > 0 { exit(1) }
        print("machine live: ok")
    }
}
