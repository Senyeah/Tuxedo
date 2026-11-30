# Tuxedo Insights

Tuxedo Insights is a Plasma app in the guest. It shows what the machine, the engine and the host device do, at the level a kernel developer needs.

It has two data sources:

- **The guest kernel**, read directly: `/proc`, `/sys` and the other kernel files.
- **The host**, at `GET http://10.0.2.4/.tux/insights`. The engine serves this page (`host/insights.c`). The guest cannot measure these values itself.

## The host page

`GET /.tux/insights` returns one JSON object. `Content-Type: application/json`.

- Counters only rise, from the start of the machine. The app takes the difference between two reads to get a rate.
- A field marked "now" is a value at the time of the read.
- Times are in milliseconds unless the name says otherwise.
- `v` is the format version. A new field does not change it. A changed or removed field does.
- A field that the host cannot measure is left out, or is `-1` where the text says so.

`GET /.tux/insights?detail=1` also turns on the detailed engine counters for 120 s, and each such read starts the 120 s again. The detailed counters cost the guest some speed. `detail` in the answer says if they are on now.

### Example

```json
{
  "v": 1,
  "uptime_ms": 734512,
  "detail": false,
  "host": {
    "model": "iPhone19,2",
    "os": "27.3",
    "pcores": 2,
    "ecores": 4,
    "thermal": 1,
    "low_power": 0,
    "mem_warnings": 0,
    "cpu_ms": 2912345,
    "pcore_ms": 1203344,
    "stalls": 12,
    "stall_ms": 1840,
    "stall_max_ms": 412,
    "footprint_mb": 4905,
    "avail_mb": 1238,
    "threads": [
      {"tid": 4611, "name": "tux-cpu0", "cpu_ms": 401233, "state": "running", "qos": "ui", "pri": 47},
      {"tid": 4612, "name": "tux-kicker", "cpu_ms": 8123, "state": "waiting", "qos": "default", "pri": 31}
    ]
  },
  "vcpus": [
    {"i": 0, "kind": "big", "capacity": 1024, "qos": "ui", "state": "guest", "el": 0, "host_ms": 401233, "wfi": 120334, "wfi_ms": 280011},
    {"i": 2, "kind": "small", "capacity": 384, "qos": "utility", "state": "idle", "el": 1, "host_ms": 90122, "wfi": 98011, "wfi_ms": 612300}
  ],
  "engine": {
    "jit_used_kb": 412004, "jit_cap_kb": 1572864, "blocks_live": 801234, "blocks_max": 3145728,
    "blocks_run": 9123412345, "translations": 4012345, "flush_smc": 40123, "flush_ic": 120, "flush_full": 5,
    "ijc_resets": 30123, "chained": 3012345, "exceptions": 41234567, "interrupts": 2012345, "tlb_flushes": 3012345, "wfi": 1201234,
    "translate_ms": 81234, "translated_insns": 90123456, "host_words": 301234567,
    "tr_waits": 1234, "tr_wait_ms": 120, "dev_waits": 4012, "dev_wait_ms": 310, "syncs": 90123, "sync_ms": 2201,
    "dispatch": {"chain": 1, "kick": 2, "exception": 3, "irq": 4, "cached": 5, "miss": 6}
  },
  "video": {
    "contexts": 1, "dec_sessions": 1, "enc_sessions": 0,
    "dec_frames": 12034, "enc_frames": 0, "dec_ms": 40123, "enc_ms": 0, "dec_bytes": 301234567, "enc_bytes": 0,
    "messages": 901234, "errors": 0
  },
  "gpu": {
    "accel": true, "renderer": "Apple A20 GPU", "frames": 41234, "requests": 9012345, "busy_ms": 201234, "longest_ms": 812,
    "errors": 0, "fences": 401234, "shader_hits": 3012, "shader_misses": 201
  },
  "disk": {"reads": 401234, "writes": 90123, "read_bytes": 4012345678, "write_bytes": 901234567, "read_ms": 40123, "write_ms": 9012, "flushes": 1201},
  "net": {"tx_frames": 401234, "rx_frames": 901234, "dns_answered": 4012, "dns_unanswered": 12}
}
```

### Fields

`uptime_ms`: the time since the first guest CPU started.

`host`:

| Field | Meaning |
|---|---|
| `model`, `os` | The device model and the OS version of the host. |
| `pcores`, `ecores` | The performance and efficiency cores of the host. Left out where the host does not say. |
| `thermal` | Now. 0 nominal, 1 fair, 2 serious, 3 critical, -1 unknown. |
| `low_power` | Now. 1 when Low Power Mode is on, 0 off, -1 unknown. |
| `mem_warnings` | Memory warnings the app got. |
| `cpu_ms` | CPU time of the whole app process, all threads. |
| `pcore_ms` | The part of `cpu_ms` on performance cores. 0 where the host does not say. |
| `stalls`, `stall_ms`, `stall_max_ms` | A watch thread sleeps 20 ms. Each sleep that ends 50 ms late or more is one stall: the host did not run the app. |
| `footprint_mb` | Now. The memory the host counts against the app. |
| `avail_mb` | Now. The memory the app can still use before the host stops it. -1 where the host does not say. |
| `threads` | Now. Each host thread of the app: `tid`, `name`, `cpu_ms` (counter), `state` (`running`, `waiting`, `stopped`, `uninterruptible`, `halted`), `qos` (the class that its base priority shows), `pri` (the scheduler priority now). |

`qos` is one of `ui`, `init`, `default`, `utility`, `background`, `unspecified`. It is the class of the thread, which is the only hint the host scheduler takes about the core type.

`vcpus`: one object for each guest CPU, in order.

| Field | Meaning |
|---|---|
| `i` | The guest CPU number, as Linux numbers it. |
| `kind`, `capacity` | `big` (1024) or `small` (384), as the device tree tells Linux. |
| `qos` | The class of the host thread that runs this CPU. |
| `state` | Now. `guest` runs guest code, `translate` translates, `helper` runs an engine helper, `sync` waits for other CPUs, `flush` waits at a flush barrier, `idle` sleeps in WFI, `parked` waits for a turn, `off` is powered off by PSCI, `halted` has stopped. |
| `el` | Now. The exception level of the guest code: 0 user, 1 kernel. |
| `host_ms` | CPU time of the host thread of this CPU. |
| `wfi`, `wfi_ms` | WFI sleeps of this CPU, and the time in them. |

`engine`: the translator. All counters, apart from the code region figures (now).

| Field | Meaning |
|---|---|
| `jit_used_kb`, `jit_cap_kb` | Now. The code region in use and its size. |
| `blocks_live`, `blocks_max` | Now. Translated blocks in the cache, and the limit. |
| `blocks_run` | Blocks entered from the dispatcher. |
| `translations` | Blocks translated. |
| `flush_smc`, `flush_ic`, `flush_full` | Translations dropped: code that the guest wrote, an instruction cache flush, a full reset of the cache. |
| `ijc_resets` | Resets of the indirect-branch cache. |
| `chained` | Block exits linked to their target. |
| `exceptions`, `interrupts` | Synchronous exceptions and interrupts taken by the guest. |
| `tlb_flushes`, `wfi` | Guest TLB flushes, WFI exits. |
| `translate_ms`, `translated_insns`, `host_words` | Detailed only. Time spent translating, guest instructions translated, host code words made. |
| `tr_waits`, `tr_wait_ms`, `dev_waits`, `dev_wait_ms` | Detailed only. Waits for the translation lock and the device lock. |
| `syncs`, `sync_ms` | Detailed only. Waits for other CPUs to confirm a TLB change. |
| `dispatch` | Detailed only. Dispatcher entries by cause: `chain` (a link was filled), `kick` (another thread asked the CPU to leave), `exception`, `irq`, `cached` (an indirect branch hit the cache), `miss` (it missed). |

`video`: the host codecs behind VA-API (`tux-va`) and the hvcodec device.

| Field | Meaning |
|---|---|
| `contexts`, `dec_sessions`, `enc_sessions` | Now. Open connections, decode sessions, encode sessions. |
| `dec_frames`, `enc_frames` | Frames decoded and encoded. |
| `dec_ms`, `enc_ms` | Time inside the host decoder and encoder. |
| `dec_bytes`, `enc_bytes` | Compressed bytes into the decoder and out of the encoder. |
| `messages`, `errors` | Requests served and requests refused as bad. |

`gpu`: the display and the 3D renderer. `accel` is false without graphics acceleration, and then only `frames` is there.

| Field | Meaning |
|---|---|
| `renderer` | The GL renderer string of the host. |
| `frames` | Frames shown. |
| `requests`, `errors`, `fences` | 3D requests run, of them refused, and fences. |
| `busy_ms`, `longest_ms` | Time inside 3D requests, and the longest one. A shader compile is one long request. |
| `shader_hits`, `shader_misses` | The shader cache on the host's disk. |

`disk`: the root disk. `reads`, `writes`, `read_bytes`, `write_bytes`, `read_ms`, `write_ms` (time in the host calls), `flushes`.

`net`: `tx_frames`, `rx_frames`, `dns_answered`, `dns_unanswered`.
