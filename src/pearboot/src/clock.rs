// SPDX-License-Identifier: MIT

//! Clock measurement helpers for the loader.
//!
//! A hypervisor or emulated platform need not expose a usable
//! `MSR_PLATFORM_INFO`/`MSR_FLEX_RATIO` bus ratio, and firmware often reports a
//! fixed `FSBFrequency` that has nothing to do with the TSC. XNU derives every
//! timer conversion from these values, so guessing them makes deadlines expire
//! at the wrong time (a zero bus ratio even divides by zero in `tsc_init`).
//!
//! pearBoot runs while UEFI boot services are still available, so it can
//! measure the TSC against the firmware's microsecond stall service and report
//! the result to XNU through `/efi/platform`. These helpers are the pure part:
//! timing arithmetic and sample filtering, testable on the host.

/// Nominal TSC frequency kept when a measurement is unusable.
pub const TSC_FREQUENCY_MIN: u64 = 100_000_000; // 100 MHz
pub const TSC_FREQUENCY_MAX: u64 = 20_000_000_000; // 20 GHz
/// The local APIC timer counts at most a few GHz on any real part.
pub const APIC_FREQUENCY_MIN: u64 = 1_000_000; // 1 MHz
pub const APIC_FREQUENCY_MAX: u64 = 20_000_000_000; // 20 GHz
/// Accept a measurement within +/-2% of its elapsed-time basis.
pub const TSC_FREQUENCY_TOLERANCE_PERCENT: u64 = 2;

/// Generic hypervisor timing leaf used by VMware-compatible hypervisors.
pub const HYPERVISOR_TIMING_LEAF: u32 = 0x4000_0010;

/// Us per sample; long enough to average out firmware stall granularity.
pub const CLOCK_SAMPLE_US: usize = 10_000;

/// Clocks pearBoot measured and publishes in `/efi/platform`.
///
/// `fsb_hz` stays the firmware-reported front-side bus frequency (the
/// documented `FSBFrequency` property); `bus_hz` is the measured local APIC
/// timer bus clock and `tsc_hz` the measured time-stamp counter rate. They are
/// kept separate because virtual firmware typically reports a nominal FSB that
/// has nothing to do with either, and a zero field means "not measured", in
/// which case the property is omitted.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Clocks {
    pub fsb_hz: u64,
    pub bus_hz: u64,
    pub tsc_hz: u64,
    pub initial_tsc: u64,
}

/// Convert a count delta over a known number of microseconds to Hz.
///
/// Returns `None` when the interval is too short to be meaningful (a stalled
/// or coarse timing service) or the result is outside `[min, max]`.
pub fn frequency(count_delta: u64, elapsed_us: u64, min: u64, max: u64) -> Option<u64> {
    if elapsed_us == 0 || count_delta == 0 {
        return None;
    }
    // count_delta / elapsed_us * 1_000_000, without overflowing on u64.
    let hz = (count_delta as u128)
        .checked_mul(1_000_000)?
        .checked_div(elapsed_us as u128)?;
    if hz < min as u128 || hz > max as u128 {
        return None;
    }
    Some(hz as u64)
}

/// TSC frequency from a tick delta and the stall length it was measured over.
pub fn tsc_frequency(tsc_delta: u64, elapsed_us: u64) -> Option<u64> {
    frequency(tsc_delta, elapsed_us, TSC_FREQUENCY_MIN, TSC_FREQUENCY_MAX)
}

/// APIC timer bus frequency from a down-counter delta and a stall length.
pub fn apic_frequency(count_delta: u64, elapsed_us: u64) -> Option<u64> {
    frequency(count_delta, elapsed_us, APIC_FREQUENCY_MIN, APIC_FREQUENCY_MAX)
}

/// Validate the generic hypervisor timing leaf, whose TSC and local APIC bus
/// frequencies are expressed in kHz. `max_leaf` must come from CPUID
/// 0x40000000; values from an unsupported leaf are never consumed.
pub fn hypervisor_frequencies(
    max_leaf: u32,
    tsc_khz: u32,
    apic_bus_khz: u32,
) -> Option<(u64, u64)> {
    if max_leaf < HYPERVISOR_TIMING_LEAF {
        return None;
    }

    let tsc_hz = (tsc_khz as u64).checked_mul(1_000)?;
    let apic_bus_hz = (apic_bus_khz as u64).checked_mul(1_000)?;
    if !(TSC_FREQUENCY_MIN..=TSC_FREQUENCY_MAX).contains(&tsc_hz)
        || !(APIC_FREQUENCY_MIN..=APIC_FREQUENCY_MAX).contains(&apic_bus_hz)
    {
        return None;
    }

    Some((tsc_hz, apic_bus_hz))
}

/// True when two measurements of the same clock agree within tolerance.
///
/// Used to reject a first sample that landed in a timer interrupt or was
/// perturbed by the firmware's stall implementation.
pub fn agree(a: u64, b: u64) -> bool {
    if a == 0 || b == 0 {
        return false;
    }
    let (lo, hi) = if a < b { (a, b) } else { (b, a) };
    let delta = hi - lo;
    delta.saturating_mul(100) <= hi.saturating_mul(TSC_FREQUENCY_TOLERANCE_PERCENT)
}

/// Pick the best of several samples: returns an estimate only when at least two
/// independent measurements agree, so a single glitch cannot reach XNU.
///
/// Works on whatever slice the caller collected; no fixed sample cap.
pub fn consensus(samples: &[Option<u64>]) -> Option<u64> {
    for i in 0..samples.len() {
        let Some(a) = samples[i] else { continue };
        for b in samples[i + 1..].iter().flatten() {
            if agree(a, *b) {
                // Average without overflowing on two large values.
                return Some((a / 2) + (*b / 2));
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_tsc_delta_to_hz() {
        // 2 GHz for 10 ms is 20_000_000 ticks.
        assert_eq!(tsc_frequency(20_000_000, 10_000), Some(2_000_000_000));
        // 1 GHz for 1 ms.
        assert_eq!(tsc_frequency(1_000_000, 1_000), Some(1_000_000_000));
    }

    #[test]
    fn rejects_useless_samples() {
        assert_eq!(tsc_frequency(0, 1_000), None);
        assert_eq!(tsc_frequency(1_000, 0), None);
        // Far below the plausible floor.
        assert_eq!(tsc_frequency(10, 10_000), None);
        // Absurdly high.
        assert_eq!(tsc_frequency(u64::MAX / 2, 1), None);
    }

    #[test]
    fn converts_apic_counts() {
        // QEMU's APIC bus counts nanoseconds: 10 ms is 10e6 counts.
        assert_eq!(apic_frequency(10_000_000, 10_000), Some(1_000_000_000));
        // A real 100 MHz APIC bus.
        assert_eq!(apic_frequency(1_000_000, 10_000), Some(100_000_000));
        assert_eq!(apic_frequency(0, 10_000), None);
        assert_eq!(apic_frequency(1, 10_000_000), None);
    }

    #[test]
    fn validates_vmware_compatible_hypervisor_timing_leaf() {
        assert_eq!(
            hypervisor_frequencies(HYPERVISOR_TIMING_LEAF, 0x0024_9f05, 0x0001_6894),
            Some((2_400_005_000, 92_308_000))
        );
        assert_eq!(
            hypervisor_frequencies(HYPERVISOR_TIMING_LEAF - 1, 2_400_005, 92_308),
            None
        );
        assert_eq!(
            hypervisor_frequencies(HYPERVISOR_TIMING_LEAF, 0, 92_308),
            None
        );
        assert_eq!(
            hypervisor_frequencies(HYPERVISOR_TIMING_LEAF, 2_400_005, u32::MAX),
            None
        );
    }

    #[test]
    fn agreement_and_consensus() {
        assert!(agree(1_000_000_000, 1_010_000_000));
        assert!(!agree(1_000_000_000, 2_000_000_000));
        assert!(!agree(0, 1_000_000_000));

        // One glitch plus two agreeing samples still yields an estimate.
        let samples = [Some(500_000_000), Some(1_000_000_000), Some(1_000_000_000)];
        assert_eq!(consensus(&samples), Some(1_000_000_000));

        // A single sample is not enough to trust.
        assert_eq!(consensus(&[Some(1_000_000_000)]), None);
        assert_eq!(consensus(&[]), None);
    }
}
