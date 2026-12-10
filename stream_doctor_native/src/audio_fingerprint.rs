//! Fingerprints of 30 ms audio symbols: log band energies of the symbol and its neighbours,
//! with gain and static EQ removed. `Describer` numbers the sender's symbols, `Listener` finds
//! them in what the viewer hears and says where each starts, to a fraction of a 5 ms fine frame.

use crate::{
    frame_matcher::{FrameMatcher, Profile, References},
    spectrum::{Spectrum, band_bins},
};
use std::{collections::VecDeque, ops::Range};

const SAMPLE_RATE: u32 = 48_000;
const FFT_SIZE: usize = 1024;
const FINE_HOP: usize = 240;
const FINE_PER_SYMBOL: usize = 6;
const SYMBOL_SAMPLES: usize = 1440;
const _: () = assert!(FINE_HOP * FINE_PER_SYMBOL == SYMBOL_SAMPLES);

/// About -65 dBFS white noise over a four-bin band and six fine frames.
const FLOOR: f32 = 1e-3;
const MIN_STD_DB: f32 = 3.0;
const BYTE_STD: f32 = 40.0;
const REFINE_RANGE: i64 = 4;
const MIN_REFERENCE_STD: f64 = 20.0;
const TRACK_LEN: usize = 15;
const HISTORY_FRAMES: i64 = 1024;
const MAX_PENDING: usize = 256;
const SERVO_LAG: usize = 8;
const SERVO_DECISIONS: usize = 9;
const SERVO_THRESHOLD: f64 = 0.5;

#[derive(Clone, Copy, Debug)]
pub struct Params {
    pub bands: usize,
    pub low_hz: f32,
    pub high_hz: f32,
    pub context: usize,
}

impl Default for Params {
    fn default() -> Self {
        Self {
            bands: 16,
            low_hz: 300.0,
            high_hz: 4000.0,
            context: 5,
        }
    }
}

impl Params {
    /// Bytes in one descriptor.
    #[must_use]
    pub fn descriptor_len(&self) -> usize {
        self.bands * (2 * self.context + 1)
    }

    /// An empty reference store for descriptors made with these parameters.
    #[must_use]
    pub fn references(&self) -> References {
        References::with_profile(Profile::audio(self.descriptor_len()))
    }
}

struct Frames {
    bands: usize,
    spectrum: Spectrum,
    bins: Vec<Range<usize>>,
    samples: Vec<f32>,
    samples_start: usize,
    powers: VecDeque<f32>,
    first: i64,
    count: i64,
}

impl Frames {
    fn new(params: &Params) -> Self {
        Self {
            bands: params.bands,
            spectrum: Spectrum::new(FFT_SIZE),
            bins: band_bins(
                params.bands,
                params.low_hz,
                params.high_hz,
                SAMPLE_RATE,
                FFT_SIZE,
            ),
            samples: Vec::new(),
            samples_start: 0,
            powers: VecDeque::new(),
            first: 0,
            count: 0,
        }
    }

    #[allow(clippy::cast_sign_loss, clippy::cast_possible_truncation)]
    fn push(&mut self, samples: &[i16]) {
        self.samples
            .extend(samples.iter().map(|&s| f32::from(s) / 32768.0));
        loop {
            let start = self.count as usize * FINE_HOP - self.samples_start;
            let Some(window) = self.samples.get(start..start + FFT_SIZE) else {
                break;
            };
            let power = self.spectrum.power(window);
            self.powers.extend(
                self.bins
                    .iter()
                    .map(|bins| power[bins.clone()].iter().sum::<f32>()),
            );
            self.count += 1;
        }
        let consumed = self.count as usize * FINE_HOP - self.samples_start;
        self.samples.drain(..consumed);
        self.samples_start += consumed;
    }

    #[allow(clippy::cast_sign_loss, clippy::cast_possible_truncation)]
    fn trim(&mut self, keep_from: i64) {
        let keep_from = keep_from.min(self.count - HISTORY_FRAMES).max(self.first);
        self.powers
            .drain(..(keep_from - self.first) as usize * self.bands);
        self.first = keep_from;
    }

    #[allow(clippy::cast_sign_loss, clippy::cast_possible_truncation)]
    fn row(&self, f: i64, pad_future: bool) -> Option<Vec<f32>> {
        let span = FINE_PER_SYMBOL as i64;
        if f < 0 || (pad_future && f + span > self.count) {
            return Some(vec![10.0 * FLOOR.log10(); self.bands]);
        }
        if f < self.first || f + span > self.count {
            return None;
        }
        let mut row = vec![0.0; self.bands];
        for frame in 0..FINE_PER_SYMBOL {
            let at = ((f - self.first) as usize + frame) * self.bands;
            for (sum, power) in row.iter_mut().zip(self.powers.range(at..)) {
                *sum += power;
            }
        }
        Some(row.iter().map(|sum| 10.0 * (sum + FLOOR).log10()).collect())
    }

    fn touches_silence(&self, f: i64, context: usize) -> bool {
        let span = FINE_PER_SYMBOL as i64;
        let reach = (context as i64 + 1) * span + REFINE_RANGE;
        let floor = 10.0 * FLOOR.log10();
        (f - reach..=f + reach)
            .step_by(FINE_PER_SYMBOL)
            .filter_map(|at| self.row(at, false))
            .any(|row| row.iter().all(|&v| v <= floor))
    }

    #[allow(
        clippy::cast_possible_wrap,
        clippy::cast_precision_loss,
        clippy::cast_sign_loss,
        clippy::cast_possible_truncation
    )]
    fn descriptor(&self, f: i64, context: usize, pad_future: bool) -> Option<Vec<u8>> {
        let rows = 2 * context + 1;
        let mut values = Vec::with_capacity(rows * self.bands);
        for j in 0..rows {
            let at = f + (j as i64 - context as i64) * FINE_PER_SYMBOL as i64;
            values.extend(self.row(at, pad_future)?);
        }
        for band in 0..self.bands {
            let mean = (0..rows)
                .map(|j| values[j * self.bands + band])
                .sum::<f32>()
                / rows as f32;
            (0..rows).for_each(|j| values[j * self.bands + band] -= mean);
        }
        let std = (values.iter().map(|v| v * v).sum::<f32>() / values.len() as f32).sqrt();
        let scale = BYTE_STD / std.max(MIN_STD_DB);
        Some(
            values
                .iter()
                .map(|v| (128.0 + scale * v).clamp(0.0, 255.0).round() as u8)
                .collect(),
        )
    }
}

/// Sender side: turns audio into one descriptor per symbol.
pub struct Describer {
    context: usize,
    frames: Frames,
    next: u64,
}

impl Describer {
    #[must_use]
    pub fn new(params: Params) -> Self {
        Self {
            context: params.context,
            frames: Frames::new(&params),
            next: 0,
        }
    }

    /// Appends audio and returns `(symbol, descriptor)` for every symbol that became computable.
    #[allow(clippy::cast_possible_wrap)]
    pub fn push(&mut self, samples: &[i16]) -> Vec<(u64, Vec<u8>)> {
        self.frames.push(samples);
        let span = (FINE_PER_SYMBOL * (self.context + 1)) as i64;
        self.emit(
            (self.frames.count - span).div_euclid(FINE_PER_SYMBOL as i64),
            false,
        )
    }

    /// Flushes the symbols whose own row is complete, with silence for the missing context.
    #[allow(clippy::cast_possible_wrap)]
    pub fn finish(&mut self) -> Vec<(u64, Vec<u8>)> {
        self.emit(
            self.frames.count.div_euclid(FINE_PER_SYMBOL as i64) - 1,
            true,
        )
    }

    #[allow(clippy::cast_possible_wrap, clippy::cast_sign_loss)]
    fn emit(&mut self, last: i64, pad_future: bool) -> Vec<(u64, Vec<u8>)> {
        let mut out = Vec::new();
        while (self.next as i64) <= last {
            let f = self.next as i64 * FINE_PER_SYMBOL as i64;
            let Some(descriptor) = self.frames.descriptor(f, self.context, pad_future) else {
                break;
            };
            out.push((self.next, descriptor));
            self.next += 1;
        }
        let keep = (self.next as i64 - self.context as i64) * FINE_PER_SYMBOL as i64;
        self.frames.trim(keep);
        out
    }
}

/// A sender symbol found in the viewer audio.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Numbered {
    pub symbol: u64,
    /// Viewer sample index, counted from the first sample pushed, where the symbol starts.
    pub position: f64,
}

/// Viewer side: finds which sender symbol each stretch of heard audio is, and where it starts.
pub struct Listener {
    context: usize,
    frames: Frames,
    matcher: FrameMatcher,
    next_f: i64,
    next_tag: i64,
    pending: VecDeque<(i64, i64)>,
    track: VecDeque<f64>,
    last_symbol: Option<u64>,
    unplaced: Vec<(u64, f64)>,
    servo_track: VecDeque<f64>,
    servo_last: Option<u64>,
    shift_tag: i64,
}

impl Listener {
    #[must_use]
    pub fn new(params: Params) -> Self {
        Self {
            context: params.context,
            frames: Frames::new(&params),
            matcher: FrameMatcher::default(),
            next_f: 0,
            next_tag: 0,
            pending: VecDeque::new(),
            track: VecDeque::new(),
            last_symbol: None,
            unplaced: Vec::new(),
            servo_track: VecDeque::new(),
            servo_last: None,
            shift_tag: -1,
        }
    }

    /// Appends heard audio and returns the symbols decided by it, in viewer order.
    #[allow(clippy::cast_possible_wrap)]
    pub fn push(&mut self, references: &References, samples: &[i16]) -> Vec<Numbered> {
        self.frames.push(samples);
        let span = ((self.context + 1) * FINE_PER_SYMBOL) as i64;
        let mut out = Vec::new();
        while self.next_f + span <= self.frames.count {
            let f = self.next_f;
            self.next_f += FINE_PER_SYMBOL as i64;
            if f < (self.context * FINE_PER_SYMBOL) as i64 {
                continue;
            }
            let Some(descriptor) = self.frames.descriptor(f, self.context, false) else {
                continue;
            };
            let tag = self.next_tag;
            self.next_tag += 1;
            self.pending.push_back((tag, f));
            if self.pending.len() > MAX_PENDING {
                self.pending.pop_front();
            }
            let decided = self.matcher.observe(references, &descriptor, tag);
            out.extend(self.refine(references, &decided));
            self.steer(references);
        }
        let oldest = self.pending.front().map_or(self.next_f, |&(_, f)| f);
        let margin = span + (FINE_PER_SYMBOL as i64) + REFINE_RANGE + 8;
        self.frames.trim(oldest.min(self.next_f) - margin);
        out
    }

    /// Decides the symbols still waiting. Call once at the end.
    pub fn finish(&mut self, references: &References) -> Vec<Numbered> {
        let decided = self.matcher.finish(references);
        let mut out = self.refine(references, &decided);
        out.extend(self.flush_unplaced(None));
        out
    }

    #[allow(clippy::cast_precision_loss)]
    fn refine(&mut self, references: &References, decided: &[(i64, u64)]) -> Vec<Numbered> {
        let mut out = Vec::new();
        for &(tag, symbol) in decided {
            let Some(&(_, f)) = self.pending.iter().find(|(t, _)| *t == tag) else {
                continue;
            };
            let sender = (symbol as usize * FINE_PER_SYMBOL) as f64;
            let confident = references
                .descriptor(symbol)
                .filter(|reference| std_dev(reference) >= MIN_REFERENCE_STD)
                .filter(|_| !self.frames.touches_silence(f, self.context))
                .and_then(|reference| self.offset(f, reference));
            let own = confident.map(|(delta, _)| f as f64 + delta - sender);
            if self.last_symbol.is_none_or(|last| last + 1 != symbol) {
                self.track.clear();
                out.extend(self.flush_unplaced(None));
            } else if let Some(own) = own {
                self.track.push_back(own);
                if self.track.len() > TRACK_LEN {
                    self.track.pop_front();
                }
            }
            self.last_symbol = Some(symbol);
            let Some(offset) = median(&self.track).or(own) else {
                self.unplaced.push((symbol, f as f64 - sender));
                continue;
            };
            out.extend(self.flush_unplaced(Some(offset)));
            out.push(Numbered {
                symbol,
                position: (sender + offset) * FINE_HOP as f64,
            });
        }
        out
    }

    #[allow(clippy::cast_precision_loss)]
    fn flush_unplaced(&mut self, offset: Option<f64>) -> Vec<Numbered> {
        self.unplaced
            .drain(..)
            .map(|(symbol, grid)| Numbered {
                symbol,
                position: ((symbol as usize * FINE_PER_SYMBOL) as f64 + offset.unwrap_or(grid))
                    * FINE_HOP as f64,
            })
            .collect()
    }

    #[allow(clippy::cast_precision_loss)]
    fn offset(&self, f: i64, reference: &[u8]) -> Option<(f64, f64)> {
        let costs: Vec<Option<f64>> = (-REFINE_RANGE..=REFINE_RANGE)
            .map(|d| {
                let descriptor = self.frames.descriptor(f + d, self.context, false)?;
                Some(mean_square_difference(&descriptor, reference))
            })
            .collect();
        let (best, cost) = costs
            .iter()
            .enumerate()
            .filter_map(|(i, cost)| Some((i, (*cost)?)))
            .min_by(|a, b| a.1.total_cmp(&b.1))?;
        let (Some(before), Some(after)) = (
            best.checked_sub(1).and_then(|i| costs[i]),
            costs.get(best + 1).copied().flatten(),
        ) else {
            return None;
        };
        let curvature = before - 2.0 * cost + after;
        let fraction = if curvature > 0.0 {
            (0.5 * (before - after) / curvature).clamp(-0.5, 0.5)
        } else {
            0.0
        };
        Some((best as f64 - REFINE_RANGE as f64 + fraction, cost))
    }

    #[allow(clippy::cast_possible_truncation, clippy::cast_precision_loss)]
    fn steer(&mut self, references: &References) {
        let Some((tag, symbol)) = self
            .matcher
            .provisional(SERVO_LAG)
            .filter(|&(tag, _)| tag > self.shift_tag)
        else {
            return;
        };
        let Some(&(_, f)) = self.pending.iter().find(|(t, _)| *t == tag) else {
            return;
        };
        if self.servo_last.is_none_or(|last| last + 1 != symbol) {
            self.servo_track.clear();
        }
        self.servo_last = Some(symbol);
        let sender = (symbol as usize * FINE_PER_SYMBOL) as f64;
        let Some((delta, _)) = references
            .descriptor(symbol)
            .filter(|reference| std_dev(reference) >= MIN_REFERENCE_STD)
            .and_then(|reference| self.offset(f, reference))
            .filter(|&(_, cost)| cost <= references.profile().lost_cost)
        else {
            return;
        };
        self.servo_track.push_back(f as f64 + delta - sender);
        if self.servo_track.len() > TRACK_LEN {
            self.servo_track.pop_front();
        }
        let offset = median(&self.servo_track).unwrap_or(0.0);
        let phase = offset - (f as f64 - sender);
        if self.servo_track.len() >= SERVO_DECISIONS && phase.abs() > SERVO_THRESHOLD {
            self.next_f += phase.round() as i64;
            self.shift_tag = self.next_tag - 1;
        }
    }
}

fn median(values: &VecDeque<f64>) -> Option<f64> {
    let mut sorted: Vec<f64> = values.iter().copied().collect();
    sorted.sort_by(f64::total_cmp);
    sorted.get(sorted.len() / 2).copied()
}

#[allow(clippy::cast_precision_loss)]
fn std_dev(bytes: &[u8]) -> f64 {
    let n = bytes.len() as f64;
    let mean = bytes.iter().map(|&b| f64::from(b)).sum::<f64>() / n;
    (bytes
        .iter()
        .map(|&b| (f64::from(b) - mean).powi(2))
        .sum::<f64>()
        / n)
        .sqrt()
}

#[allow(clippy::cast_precision_loss)]
fn mean_square_difference(a: &[u8], b: &[u8]) -> f64 {
    let sum: u64 = a
        .iter()
        .zip(b)
        .map(|(a, b)| u64::from(a.abs_diff(*b)).pow(2))
        .sum();
    sum as f64 / a.len() as f64
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: usize = SAMPLE_RATE as usize;
    const SETTLE_SAMPLES: f64 = RATE as f64;
    const MEDIAN_TOLERANCE: f64 = 24.0;
    const TOLERANCE: f64 = 240.0;
    const TOLERANT_SHARE: f64 = 0.99;
    const HARD_LIMIT: f64 = 480.0;

    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }

        #[allow(clippy::cast_precision_loss)]
        fn unit(&mut self) -> f32 {
            (self.next() >> 40) as f32 / (1u64 << 23) as f32 - 1.0
        }

        #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation)]
        fn between(&mut self, low: usize, high: usize) -> usize {
            low + ((self.unit() + 1.0) / 2.0 * (high - low) as f32) as usize
        }
    }

    #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation)]
    fn syllabic_noise(samples: usize, seed: u64) -> Vec<i16> {
        let mut rng = Rng(seed);
        let mut out: Vec<f32> = Vec::with_capacity(samples + 20_000);
        while out.len() < samples {
            if rng.unit() > 0.8 {
                out.resize(out.len() + rng.between(4800, 19_200), 0.0);
            }
            let len = rng.between(2880, 12_000);
            let amplitude = 0.05 + 0.25 * (rng.unit() + 1.0) / 2.0;
            let pole = 0.9 * rng.unit();
            let tones: Vec<f32> = (0..3)
                .map(|_| rng.between(300, 3500) as f32 * 2.0 * std::f32::consts::PI / RATE as f32)
                .collect();
            let tonal = rng.unit() > 0.0;
            let mut state = 0.0;
            for i in 0..len {
                let noise = rng.unit();
                let value = if tonal {
                    let sines: f32 = tones.iter().map(|w| (w * i as f32).sin()).sum();
                    sines / 3.0 + 0.3 * noise
                } else {
                    state = noise * (1.0 - pole * pole).sqrt() + pole * state;
                    state
                };
                let edge = (i.min(len - i) as f32 / 480.0).min(1.0);
                out.push(value * amplitude * edge);
            }
        }
        out.truncate(samples);
        out.iter().map(|v| (v * 20_000.0) as i16).collect()
    }

    #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation)]
    fn noise(len: usize, std: f32, rng: &mut Rng) -> Vec<f32> {
        (0..len).map(|_| rng.unit() * std * 3f32.sqrt()).collect()
    }

    #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation)]
    fn heard(sender: &[i16], delay: usize) -> Vec<i16> {
        let rms = (sender.iter().map(|&s| f32::from(s).powi(2)).sum::<f32>() / sender.len() as f32)
            .sqrt();
        let std = 0.5 * rms * 10f32.powf(-45.0 / 20.0);
        let mut rng = Rng(0x1234_5678_9abc_def1);
        let mut out: Vec<f32> = noise(delay, std, &mut rng);
        out.extend(sender.iter().map(|&s| f32::from(s) * 0.5));
        let hiss = noise(out.len(), std, &mut rng);
        out.iter().zip(hiss).map(|(s, n)| (s + n) as i16).collect()
    }

    fn describe(params: Params, sender: &[i16]) -> References {
        let mut describer = Describer::new(params);
        let mut references = params.references();
        let mut chunks = sender
            .chunks(1024)
            .map(|c| describer.push(c))
            .collect::<Vec<_>>();
        chunks.push(describer.finish());
        for (k, descriptor) in chunks.into_iter().flatten() {
            references.insert(k, &descriptor);
        }
        references
    }

    fn listen(references: &References, viewer: &[i16]) -> Vec<Numbered> {
        let mut listener = Listener::new(Params::default());
        let mut out: Vec<Numbered> = viewer
            .chunks(1024)
            .flat_map(|c| listener.push(references, c))
            .collect();
        out.extend(listener.finish(references));
        out
    }

    fn run(sender: &[i16], viewer: &[i16]) -> Vec<Numbered> {
        listen(&describe(Params::default(), sender), viewer)
    }

    #[allow(clippy::cast_precision_loss)]
    fn errors(found: &[Numbered], expected: impl Fn(u64) -> Option<f64>) -> Vec<f64> {
        found
            .iter()
            .filter_map(|n| expected(n.symbol).map(|e| n.position - e))
            .collect()
    }

    fn median(values: &[f64]) -> f64 {
        let mut sorted = values.to_vec();
        sorted.sort_by(f64::total_cmp);
        sorted[sorted.len() / 2]
    }

    fn max_abs(values: &[f64]) -> f64 {
        values.iter().fold(0.0, |m, v| m.max(v.abs()))
    }

    fn within(values: &[f64], tolerance: f64) -> f64 {
        values.iter().filter(|v| v.abs() <= tolerance).count() as f64 / values.len() as f64
    }

    fn assert_positions(found: &[Numbered], expected: impl Fn(u64) -> Option<f64>) {
        let settled: Vec<Numbered> = found
            .iter()
            .copied()
            .filter(|n| n.position >= SETTLE_SAMPLES)
            .collect();
        let err = errors(&settled, expected);
        assert!(median(&err).abs() <= MEDIAN_TOLERANCE);
        assert!(within(&err, TOLERANCE) >= TOLERANT_SHARE);
        assert!(max_abs(&err) <= HARD_LIMIT);
    }

    fn consecutive(found: &[Numbered]) -> bool {
        found.windows(2).all(|w| w[1].symbol == w[0].symbol + 1)
    }

    const LONG: usize = 16 * RATE;
    const SYMBOLS: usize = LONG / SYMBOL_SAMPLES;
    #[test]
    fn identity_is_numbered_and_positioned() {
        let sender = syllabic_noise(LONG, 1);
        let found = run(&sender, &heard(&sender, 0));
        assert_positions(&found, |k| Some(k as f64 * 1440.0));
        assert!(consecutive(&found));
        assert!(found.len() * 10 >= SYMBOLS * 9);
    }

    fn delayed(delay: usize) {
        let sender = syllabic_noise(LONG, 2);
        let found = run(&sender, &heard(&sender, delay));
        assert_positions(&found, |k| Some((k * 1440) as f64 + delay as f64));
    }

    #[test]
    fn a_delay_of_7_ms_is_measured() {
        delayed(336);
    }

    #[test]
    fn a_delay_of_13_ms_is_measured() {
        delayed(624);
    }

    #[test]
    fn a_delay_of_137_ms_is_measured() {
        delayed(6577);
    }

    #[test]
    fn a_cut_gives_one_forward_jump_and_correct_positions_on_both_sides() {
        let cut_at = 8 * RATE;
        let cut_len = 14_880;
        let sender = syllabic_noise(LONG, 3);
        let mut viewer = heard(&sender, 0);
        viewer.drain(cut_at..cut_at + cut_len);
        let found = run(&sender, &viewer);
        let jumps: Vec<(u64, u64)> = found
            .windows(2)
            .filter(|w| w[1].symbol != w[0].symbol + 1)
            .map(|w| (w[0].symbol, w[1].symbol))
            .collect();
        assert_eq!(jumps.len(), 1);
        let (before, after) = jumps[0];
        assert!((10..=11).contains(&(after - before)));
        assert!(before.abs_diff((cut_at / 1440) as u64) <= 5);
        assert_positions(&found, |k| {
            let start = (k * 1440) as usize;
            if start + RATE < cut_at {
                Some(start as f64)
            } else if start > cut_at + cut_len + RATE {
                Some((start - cut_len) as f64)
            } else {
                None
            }
        });
    }

    #[test]
    fn a_listener_started_mid_signal_with_references_far_ahead_locks_on_the_right_symbols() {
        let start = 6 * RATE;
        let sender = syllabic_noise(LONG, 8);
        let viewer = heard(&sender, 0)[start..].to_vec();
        let found = run(&sender, &viewer);
        assert_positions(&found, |k| {
            (k * 1440 >= start as u64).then(|| (k * 1440 - start as u64) as f64)
        });
        assert!(consecutive(&found));
        assert!(
            found
                .first()
                .is_some_and(|n| n.symbol.abs_diff((start / 1440) as u64) <= 40)
        );
        assert!(found.len() * 10 >= (SYMBOLS - start / 1440) * 9);
    }

    #[test]
    fn a_repeat_is_followed_by_consecutive_correct_symbols() {
        let at = 12 * RATE;
        let repeat = 6720;
        let sender = syllabic_noise(LONG, 4);
        let mut viewer = heard(&sender, 0);
        let again = viewer[at..at + repeat].to_vec();
        viewer.splice(at..at, again);
        let found = run(&sender, &viewer);
        let later: Vec<Numbered> = found
            .iter()
            .copied()
            .filter(|n| n.position > (at + repeat + 2 * RATE) as f64)
            .collect();
        assert!(consecutive(&later));
        assert_positions(&later, |k| Some((k * 1440 + repeat as u64) as f64));
    }

    #[test]
    fn digital_silence_is_crossed_without_jumps() {
        let mut sender = syllabic_noise(LONG, 5);
        sender[8 * RATE..11 * RATE].fill(0);
        let found = run(&sender, &heard(&sender, 0));
        let steps: Vec<i64> = found
            .windows(2)
            .map(|w| w[1].symbol as i64 - w[0].symbol as i64)
            .collect();
        assert!(steps.iter().all(|s| (0..=2).contains(s)));
        assert_positions(&found, |k| {
            (k * 1440 > (12 * RATE) as u64).then_some((k * 1440) as f64)
        });
    }

    #[test]
    fn a_silent_viewer_emits_nothing() {
        let sender = syllabic_noise(LONG, 6);
        let found = run(&sender, &vec![0; 8 * RATE]);
        assert_eq!(found, Vec::new());
    }

    fn described(chunk: usize, signal: &[i16]) -> Vec<(u64, Vec<u8>)> {
        let mut describer = Describer::new(Params::default());
        let mut out: Vec<_> = signal
            .chunks(chunk)
            .flat_map(|c| describer.push(c))
            .collect();
        out.extend(describer.finish());
        out
    }

    #[test]
    fn describer_numbers_symbols_consecutively_whatever_the_chunking() {
        let signal = syllabic_noise(3 * RATE, 7);
        let whole = described(5000, &signal);
        assert!(whole.iter().enumerate().all(|(i, (k, d))| {
            *k == i as u64 && d.len() == Params::default().descriptor_len()
        }));
        assert_eq!(whole.len(), 99);
        assert_eq!(described(1024, &signal), whole);
        assert_eq!(described(1, &signal), whole);
    }

    #[test]
    fn a_cut_of_a_fractional_number_of_symbols_is_followed_within_1_5_seconds() {
        let cut_at = 8 * RATE;
        let cut_len = 15_240;
        let sender = syllabic_noise(LONG, 4);
        let mut viewer = heard(&sender, 0);
        viewer.drain(cut_at..cut_at + cut_len);
        let later: Vec<Numbered> = run(&sender, &viewer)
            .into_iter()
            .filter(|n| n.position > (cut_at + RATE + RATE / 2) as f64)
            .collect();
        assert!(consecutive(&later));
        assert_positions(&later, |k| Some((k * 1440 - cut_len as u64) as f64));
    }

    #[test]
    #[allow(clippy::cast_possible_wrap)]
    fn unrelated_audio_does_not_move_the_symbol_grid() {
        let at = 8 * RATE;
        let gap = 2 * RATE;
        let sender = syllabic_noise(LONG, 3);
        let mut viewer = heard(&sender, 0);
        viewer[at..at + gap].copy_from_slice(&syllabic_noise(LONG, 103)[at..at + gap]);
        let references = describe(Params::default(), &sender);
        let mut listener = Listener::new(Params::default());
        for chunk in viewer.chunks(1024) {
            listener.push(&references, chunk);
        }
        let unshifted = FINE_PER_SYMBOL as i64 * (listener.context as i64 + listener.next_tag);
        assert_eq!(listener.next_f, unshifted);
    }

    #[test]
    fn a_silent_lead_in_gives_no_repeated_symbol_and_correct_positions() {
        for lead_in in [336, 500, 1000, 2000] {
            let shift = lead_in * RATE / 1000;
            let sender = syllabic_noise(12 * RATE, 21);
            let mut viewer = vec![0; shift];
            viewer.extend(heard(&sender, 0));
            let found = run(&sender, &viewer);
            assert!(consecutive(&found), "{lead_in} ms");
            let errs = errors(&found, |k| Some((k * 1440) as f64 + shift as f64));
            assert!(max_abs(&errs) <= TOLERANCE, "{lead_in} ms");
        }
    }
}
