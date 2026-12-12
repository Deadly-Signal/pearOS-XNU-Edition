# Clocks: TSC and APIC bus measurement

XNU derives every time conversion from two frequencies, `tscFreq` and
`busFreq` (`osfmk/i386/tsc.c`). On a bare `mach_kernel` under OVMF/QEMU neither
can be trusted from the usual sources:

| Source used by `tsc_init()` | Why it fails under QEMU/TCG |
| --- | --- |
| `MSR_PLATFORM_INFO` / `MSR_FLEX_RATIO` | Reports a zero bus ratio; the original code then divided by zero. |
| `IA32_PERF_STS` (Penryn) | Not implemented. |
| CPUID leaf `0x15` (SkyLake ART) | Not exposed for the `Haswell` CPU model. |
| Hypervisor leaf `0x40000010` | TCG does not fill in the TSC/bus frequency. |
| `/efi/platform/FSBFrequency` | pearBoot wrote a fixed 100 MHz, which is neither clock. |

The consequence was concrete: with `tscFreq = busFreq = 100 MHz` the boot still
worked, but the local APIC timer issued interrupts on a schedule that did not
match wall time. The first such interrupt landed inside `commpage_populate()`
and hit the (now fixed) read-only commpage window.

## What pearBoot measures

While UEFI boot services exist, pearBoot measures both clocks against the
firmware `Stall()` service, which is specified in microseconds:

- **TSC**: `rdtsc` before and after `Stall(10 ms)`, converted to Hz. Four
  samples are taken and only a pair that agrees within 2% is accepted, so one
  perturbed interval cannot reach the kernel (`src/clock.rs`).
- **APIC bus**: the local APIC timer is a down-counter. pearBoot maps nothing
  extra: the APIC MMIO page is already reachable, so it programs the divide
  configuration to 1, starts the timer with the largest count, stalls, and
  reads the current count. That count delta is the bus rate. The timer is
  stopped again so it cannot expire later.

The results are published in `/efi/platform` next to the documented
`FSBFrequency`:

| Property | Meaning |
| --- | --- |
| `FSBFrequency` | Firmware-reported front-side bus frequency (kept as-is). |
| `BusFrequency` | Measured local APIC timer bus clock (Hz). |
| `TSCFrequency` | Measured time-stamp counter rate (Hz). |
| `InitialTSC` | TSC value at hand-off, for `tsc_at_boot`. |

A property is omitted when its measurement failed, in which case XNU keeps its
own detection path.

## What XNU does with it

`tsc_init()` prefers the measured values:

- both measured: compute `busFCvtt2n`/`busFCvtn2t` and
  `tscFCvtt2n`/`tscFCvtn2t` with the fixed-point helper and return;
- only the bus measured: use it for the LAPIC timer, detect the TSC as before,
  then override `tscFreq` with the measured value if it exists.

The TSC frequency is converted with `((1 << 32) * 1e9) / freq` rather than a bus
ratio. `tscGranularity` is only a reported ratio and is clamped to 1, because on
QEMU the two clocks are unrelated (APIC counts nanoseconds, the TSC runs at
~2.5 GHz) and an integer ratio would make every LAPIC deadline drift.

Measured on QEMU/TCG (`-cpu Haswell`, OVMF 4M):

```
 TSC: Frequency =   2532.649500MHz (measured), bus frequency =   1009.780200MHz, gran = 2
```

Note the APIC bus is ~1 GHz in QEMU, not the 100 MHz `FSBFrequency`, which is
why writing only `FSBFrequency` was not enough.

## Limits

- The APIC measurement needs the LAPIC MMIO page to be reachable. If a platform
  remaps or disables it, `enable_apic()` returns `None` and only the TSC is
  reported.
- `Stall()` accuracy bounds the measurement. Ten-millisecond samples average
  out TCG's coarse clock; the consensus check rejects a bad batch rather than
  publishing a wrong frequency.
- These are measurements, not calibration: a CPU that changes frequency
  (SpeedStep) is not tracked. That does not affect the emulated target, and
  XNU's own `tsc_init()` has the same assumption.
