//! A radix-2 FFT power spectrum of Hann-windowed audio, and log-spaced grouping of its bins
//! into bands.

use std::{f32::consts::PI, ops::Range};

pub struct Spectrum {
    size: usize,
    window: Vec<f32>,
    twiddles: Vec<(f32, f32)>,
    bit_reversed: Vec<usize>,
    re: Vec<f32>,
    im: Vec<f32>,
    power: Vec<f32>,
}

impl Spectrum {
    /// # Panics
    /// When `size` is not a power of two.
    #[must_use]
    #[allow(clippy::cast_precision_loss)]
    pub fn new(size: usize) -> Self {
        assert!(
            size.is_power_of_two(),
            "expected a power of two size, got {size}"
        );

        let window = (0..size)
            .map(|i| 0.5 - 0.5 * (2.0 * PI * i as f32 / size as f32).cos())
            .collect();
        let twiddles = (0..size / 2)
            .map(|k| {
                let angle = -2.0 * std::f64::consts::PI * k as f64 / size as f64;
                (angle.cos() as f32, angle.sin() as f32)
            })
            .collect();
        let bits = size.trailing_zeros();
        let bit_reversed = (0..size)
            .map(|i| {
                if bits == 0 {
                    0
                } else {
                    i.reverse_bits() >> (usize::BITS - bits)
                }
            })
            .collect();

        Self {
            size,
            window,
            twiddles,
            bit_reversed,
            re: vec![0.0; size],
            im: vec![0.0; size],
            power: vec![0.0; size / 2 + 1],
        }
    }

    /// Hann-windowed power of `samples` in bins `0..=size / 2`.
    ///
    /// # Panics
    /// When `samples` is not exactly `size` long.
    pub fn power(&mut self, samples: &[f32]) -> &[f32] {
        assert_eq!(
            samples.len(),
            self.size,
            "expected {} samples, got {}",
            self.size,
            samples.len()
        );

        for (i, &target) in self.bit_reversed.iter().enumerate() {
            self.re[target] = samples[i] * self.window[i];
            self.im[target] = 0.0;
        }

        let mut half = 1;
        while half < self.size {
            let stride = self.size / (2 * half);
            for start in (0..self.size).step_by(2 * half) {
                for k in 0..half {
                    let (wr, wi) = self.twiddles[k * stride];
                    let (a, b) = (start + k, start + k + half);
                    let tr = self.re[b] * wr - self.im[b] * wi;
                    let ti = self.re[b] * wi + self.im[b] * wr;
                    self.re[b] = self.re[a] - tr;
                    self.im[b] = self.im[a] - ti;
                    self.re[a] += tr;
                    self.im[a] += ti;
                }
            }
            half *= 2;
        }

        for (bin, power) in self.power.iter_mut().enumerate() {
            *power = self.re[bin] * self.re[bin] + self.im[bin] * self.im[bin];
        }
        &self.power
    }
}

/// Bin ranges of `bands` log-spaced bands between `low_hz` and `high_hz`.
#[must_use]
#[allow(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss
)]
pub fn band_bins(
    bands: usize,
    low_hz: f32,
    high_hz: f32,
    sample_rate: u32,
    size: usize,
) -> Vec<Range<usize>> {
    let ratio = high_hz / low_hz;
    let to_bin = |hz: f32| (hz * size as f32 / sample_rate as f32).round() as usize;

    let mut start = to_bin(low_hz);
    (1..=bands)
        .map(|i| {
            let edge = to_bin(low_hz * ratio.powf(i as f32 / bands as f32));
            let end = edge.max(start + 1).min(size / 2 + 1);
            let range = start..end;
            start = end;
            range
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pseudo_random(len: usize) -> Vec<f32> {
        let mut state = 12345u32;
        (0..len)
            .map(|_| {
                state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                (state >> 8) as f32 / (1 << 24) as f32 - 0.5
            })
            .collect()
    }

    #[test]
    fn power_matches_naive_dft() {
        let size = 64;
        let samples = pseudo_random(size);
        let mut spectrum = Spectrum::new(size);
        let windowed: Vec<f64> = samples
            .iter()
            .zip(&spectrum.window)
            .map(|(&s, &w)| f64::from(s) * f64::from(w))
            .collect();
        let fast = spectrum.power(&samples).to_vec();

        assert_eq!(fast.len(), size / 2 + 1);
        for (bin, &got) in fast.iter().enumerate() {
            let (mut re, mut im) = (0.0, 0.0);
            for (n, &x) in windowed.iter().enumerate() {
                let angle = -2.0 * std::f64::consts::PI * (bin * n) as f64 / size as f64;
                re += x * angle.cos();
                im += x * angle.sin();
            }
            let expected = re * re + im * im;
            assert!(
                (f64::from(got) - expected).abs() <= 1e-3 * expected.max(1e-3),
                "bin {bin}: got {got}, expected {expected}"
            );
        }
    }

    #[test]
    fn sine_peaks_in_its_bin() {
        let (size, rate, bin) = (1024, 48_000.0, 40);
        let freq = bin as f32 * rate / size as f32;
        let samples: Vec<f32> = (0..size)
            .map(|i| (2.0 * PI * freq * i as f32 / rate).sin())
            .collect();
        let power = Spectrum::new(size).power(&samples).to_vec();

        let peak = power
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.total_cmp(b.1))
            .unwrap()
            .0;
        assert_eq!(peak, bin);
    }

    #[test]
    fn bands_are_contiguous_and_cover_the_range() {
        let bands = band_bins(16, 300.0, 4000.0, 48_000, 1024);

        assert_eq!(bands.len(), 16);
        assert_eq!(bands[0].start, 6);
        assert_eq!(bands[15].end, 85);
        assert!(bands.iter().all(|band| !band.is_empty()));
        assert!(bands.windows(2).all(|pair| pair[0].end == pair[1].start));
    }

    #[test]
    fn bands_stay_non_empty_when_bins_are_scarce() {
        let bands = band_bins(8, 300.0, 400.0, 48_000, 256);

        assert!(bands.iter().all(|band| !band.is_empty()));
        assert!(bands.windows(2).all(|pair| pair[0].end == pair[1].start));
    }

    #[test]
    #[should_panic(expected = "power of two")]
    fn new_rejects_non_power_of_two() {
        let _ = Spectrum::new(100);
    }

    #[test]
    #[should_panic(expected = "expected 64 samples")]
    fn power_rejects_wrong_length() {
        Spectrum::new(64).power(&[0.0; 10]);
    }
}
