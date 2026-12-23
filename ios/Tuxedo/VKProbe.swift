// SPDX-License-Identifier: GPL-2.0-or-later
#if TUX_VKPROBE
import UIKit

/// The Vulkan probe (tools/gfx/venus): starts the host's Vulkan drivers with no guest and writes what they can do to the log.
/// Only in a build with TUX_VKPROBE=1, and only when the environment has TUX_VKPROBE=moltenvk, kosmickrisp or both.
enum VKProbe {
    private typealias Line = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias Run = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>, Line) -> Int32

    static func startIfAsked() {
        guard let which = ProcessInfo.processInfo.environment["TUX_VKPROBE"], !which.isEmpty else { return }
        let t = Thread { run(which) }
        t.name = "vkprobe" // not "tux.…": that form is for settings keys
        t.stackSize = 8 << 20 // the shader compilers recurse deeply
        t.start()
    }

    private static func say(_ s: String) {
        TuxLog.log("vkprobe", s)
        TuxLog.flushNow()
    }

    private static func run(_ which: String) {
        // iOS stops GPU work of an app that is not in front.
        var active = false
        for _ in 0..<60 where !active {
            usleep(500_000)
            active = DispatchQueue.main.sync { UIApplication.shared.applicationState == .active }
        }
        say("vkprobe: asked for \(which); the app is \(active ? "active" : "NOT active after 30 s: expect GPU errors")")
        TuxLog.logFootprint("vkprobe-start")
        let dir = Bundle.main.privateFrameworksPath ?? ""
        let path = { (name: String) in "\(dir)/\(name).framework/\(name)" }
        guard let lib = dlopen(path("VkProbe"), RTLD_NOW | RTLD_LOCAL), let f = dlsym(lib, "tux_vkprobe_run") else {
            say("vkprobe: RESULT: nothing ran: VkProbe did not load: \(String(cString: dlerror()))")
            return
        }
        let failed = unsafeBitCast(f, to: Run.self)(which, path("MoltenVK"), path("KosmicKrisp")) { line in
            if let line { VKProbe.say(String(cString: line)) }
        }
        TuxLog.logFootprint("vkprobe-end")
        say("vkprobe: finished, \(failed) failed")
    }
}
#endif
