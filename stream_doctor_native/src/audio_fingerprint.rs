//! Fingerprints of audio symbols `SYMBOL_SAMPLES` long: log band energies of the symbol and its
//! neighbours, with gain and static EQ removed. `Describer` numbers the sender's symbols,
//! `Listener` finds them in the viewer's audio and places each to a fraction of a `FINE_HOP`.

use crate::matcher::{
    DescriptorError, Matcher, Profile, References, mean_and_std, mean_square_difference, median,
};
use crate::tone::SYMBOL_MS;
use spectrum_analyzer::{FrequencyLimit, samples_fft_to_spectrum, windows::hann_window};
use std::{collections::VecDeque, ops::Range};

const SAMPLE_RATE: u32 = 48_000;
const KEPT_SAMPLES: i64 = 10 * SAMPLE_RATE as i64;
const MAX_STAMP_ERROR_NS: u64 = 100_000_000;
const FULL_SCALE: f32 = 32768.0;
const NS_PER_S: f64 = 1e9;
const FFT_SIZE: usize = 1024;
const FINE_HOP: u16 = 240;
const FINE_PER_SYMBOL: usize = 6;
const SYMBOL_SAMPLES: usize = (SAMPLE_RATE * SYMBOL_MS / 1000) as usize;
const _: () = assert!(FINE_HOP as usize * FINE_PER_SYMBOL == SYMBOL_SAMPLES);

/// About -65 dBFS white noise over a four-bin band and `FINE_PER_SYMBOL` fine frames.
const FLOOR: f32 = 1e-3;
const MIN_STD_DB: f32 = 3.0;
const BYTE_STD: f32 = 40.0;
const REFINE_RANGE: i64 = 4;
const REFINE_STEPS: usize = 9;
const MIN_REFERENCE_STD: f64 = 20.0;
const TRACK_LEN: usize = 15;
const HISTORY_FRAMES: i64 = 1024;
const MAX_PENDING: usize = 256;
const SERVO_LAG: usize = 8;
const SERVO_DECISIONS: usize = 9;
const SERVO_THRESHOLD: f64 = 0.5;

const BANDS: usize = 16;
const LOW_HZ: f32 = 300.0;
const HIGH_HZ: f32 = 4000.0;
const CONTEXT: usize = 5;
const ROWS: usize = 2 * CONTEXT + 1;
const DESCRIPTOR_LEN: usize = BANDS * ROWS;
const SYMBOL_FRAMES: i64 = 6;
const CONTEXT_FRAMES: i64 = 30;
const LOOKAHEAD_FRAMES: i64 = 36;
const TRIM_SLACK_FRAMES: i64 = 8;
#[allow(clippy::cast_possible_wrap)]
const _: () = {
    assert!(SYMBOL_FRAMES == FINE_PER_SYMBOL as i64);
    assert!(CONTEXT_FRAMES == (CONTEXT * FINE_PER_SYMBOL) as i64);
    assert!(LOOKAHEAD_FRAMES == ((CONTEXT + 1) * FINE_PER_SYMBOL) as i64);
    assert!(REFINE_STEPS as i64 == 2 * REFINE_RANGE + 1);
};

/// An empty reference store for the descriptors made here.
#[must_use]
pub const fn references() -> References {
    References::with_profile(Profile::audio(DESCRIPTOR_LEN))
}

struct Frames {
    bins: Vec<Range<usize>>,
    samples: Vec<f32>,
    powers: VecDeque<f32>,
    first: i64,
    count: i64,
}

impl Default for Frames {
    fn default() -> Self {
        Self {
            bins: band_bins(BANDS, LOW_HZ, HIGH_HZ, FFT_SIZE),
            samples: Vec::new(),
            powers: VecDeque::new(),
            first: 0,
            count: 0,
        }
    }
}

impl Frames {
    fn push(&mut self, samples: &[i16]) {
        self.samples
            .extend(samples.iter().map(|&s| f32::from(s) / FULL_SCALE));
        let mut start = 0;
        while let Some(window) = self.samples.get(start..start + FFT_SIZE) {
            let spectrum = samples_fft_to_spectrum(
                &hann_window(window),
                SAMPLE_RATE,
                FrequencyLimit::All,
                None,
            )
            .expect("window is FFT_SIZE finite samples");
            let power = spectrum.data();
            self.powers.extend(self.bins.iter().map(|bins| {
                power[bins.clone()]
                    .iter()
                    .map(|(_, v)| v.val().powi(2))
                    .sum::<f32>()
            }));
            self.count += 1;
            start += usize::from(FINE_HOP);
        }
        self.samples.drain(..start);
    }

    fn slot(&self, f: i64) -> usize {
        usize::try_from(f - self.first).expect("a frame from `first` on")
    }

    fn trim(&mut self, keep_from: i64) {
        let keep_from = keep_from.min(self.count - HISTORY_FRAMES).max(self.first);
        let drained = self.slot(keep_from) * BANDS;
        self.powers.drain(..drained);
        self.first = keep_from;
    }

    fn row(&self, f: i64) -> Option<[f32; BANDS]> {
        let span = SYMBOL_FRAMES;
        if f < 0 {
            return Some([10.0 * FLOOR.log10(); BANDS]);
        }
        if f < self.first || f + span > self.count {
            return None;
        }
        let mut row = [0.0; BANDS];
        for frame in 0..FINE_PER_SYMBOL {
            let at = (self.slot(f) + frame) * BANDS;
            for (sum, power) in row.iter_mut().zip(self.powers.range(at..)) {
                *sum += power;
            }
        }
        Some(row.map(|sum| 10.0 * (sum + FLOOR).log10()))
    }

    fn touches_silence(&self, f: i64) -> bool {
        let reach = LOOKAHEAD_FRAMES + REFINE_RANGE;
        let floor = 10.0 * FLOOR.log10();
        (f - reach..=f + reach)
            .step_by(FINE_PER_SYMBOL)
            .filter_map(|at| self.row(at))
            .any(|row| row.iter().all(|&v| v <= floor))
    }

    #[allow(clippy::cast_precision_loss)]
    fn descriptor(&self, f: i64) -> Option<[u8; DESCRIPTOR_LEN]> {
        let mut values = [0.0; DESCRIPTOR_LEN];
        let rows = (f - CONTEXT_FRAMES..).step_by(FINE_PER_SYMBOL);
        for (chunk, at) in values.as_chunks_mut::<BANDS>().0.iter_mut().zip(rows) {
            *chunk = self.row(at)?;
        }
        for band in 0..BANDS {
            let mean = (0..ROWS).map(|j| values[j * BANDS + band]).sum::<f32>() / ROWS as f32;
            (0..ROWS).for_each(|j| values[j * BANDS + band] -= mean);
        }
        let std = (values.iter().map(|v| v * v).sum::<f32>() / values.len() as f32).sqrt();
        let scale = BYTE_STD / std.max(MIN_STD_DB);
        Some(values.map(|v| quantised(128.0 + scale * v)))
    }
}

/// Sender side: turns audio into one descriptor per symbol.
#[derive(Default)]
pub struct Describer {
    frames: Frames,
    next: u64,
    anchored: bool,
    skip: usize,
}

impl Describer {
    /// Appends audio and returns `(symbol, descriptor)` for every symbol that became computable.
    /// The first `pts` places the audio: earlier samples are dropped, a later start is padded
    /// with silence.
    pub fn push(&mut self, samples: &[i16], pts: Option<i64>) -> Vec<(u64, Vec<u8>)> {
        let mut out = Vec::new();
        if !self.anchored {
            self.anchored = true;
            if let Some(pts) = pts {
                let shift = rounded(to_f64(pts * i64::from(SAMPLE_RATE)) / NS_PER_S);
                if shift > 0 {
                    let lead_in = usize::try_from(shift).expect("a sample count fits usize");
                    out = self.append(&vec![0; lead_in]);
                } else {
                    self.skip =
                        usize::try_from(shift.unsigned_abs()).expect("a sample count fits usize");
                }
            }
        }
        let skipped = self.skip.min(samples.len());
        self.skip -= skipped;
        out.extend(self.append(&samples[skipped..]));
        out
    }

    fn append(&mut self, samples: &[i16]) -> Vec<(u64, Vec<u8>)> {
        self.frames.push(samples);
        let last = (self.frames.count - LOOKAHEAD_FRAMES).div_euclid(SYMBOL_FRAMES);
        let last_start = last * SYMBOL_FRAMES;
        let mut out = Vec::new();
        while symbol_start(self.next) <= last_start {
            let Some(descriptor) = self.frames.descriptor(symbol_start(self.next)) else {
                break;
            };
            out.push((self.next, descriptor.to_vec()));
            self.next += 1;
        }
        let keep = symbol_start(self.next) - CONTEXT_FRAMES;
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
    /// Nanoseconds, from the nearest `pts` pushed; `None` before any was.
    pub pts: Option<i64>,
}

/// Viewer side: finds which sender symbol each stretch of heard audio is, and where it starts.
#[derive(Default)]
pub struct Listener {
    frames: Frames,
    matcher: Matcher,
    next_f: i64,
    next_tag: i64,
    pending: VecDeque<(i64, i64)>,
    track: Track,
    unplaced: Vec<(u64, f64)>,
    servo: Track,
    steer_from: i64,
    samples_seen: i64,
    anchors: VecDeque<(i64, i64)>,
}

impl Listener {
    /// Appends heard audio and returns the symbols decided by it, in viewer order.
    ///
    /// # Errors
    /// When `references` does not hold descriptors made here.
    pub fn push(
        &mut self,
        references: &References,
        samples: &[i16],
        pts: Option<i64>,
    ) -> Result<Vec<Numbered>, DescriptorError> {
        self.anchor(samples.len(), pts);
        self.frames.push(samples);
        let mut out = Vec::new();
        while self.next_f + LOOKAHEAD_FRAMES <= self.frames.count {
            let f = self.next_f;
            self.next_f += SYMBOL_FRAMES;
            if f < CONTEXT_FRAMES {
                continue;
            }
            let Some(descriptor) = self.frames.descriptor(f) else {
                continue;
            };
            let tag = self.next_tag;
            self.next_tag += 1;
            self.pending.push_back((tag, f));
            if self.pending.len() > MAX_PENDING {
                self.pending.pop_front();
            }
            let decided = self.matcher.observe(references, &descriptor, tag)?;
            out.extend(self.refine(references, &decided));
            self.steer(references);
        }
        let oldest = self.pending.front().map_or(self.next_f, |&(_, f)| f);
        let margin = LOOKAHEAD_FRAMES + SYMBOL_FRAMES + REFINE_RANGE + TRIM_SLACK_FRAMES;
        self.frames.trim(oldest.min(self.next_f) - margin);
        Ok(self.stamp(out))
    }

    /// Decides the symbols still waiting. Call once at the end.
    pub fn finish(&mut self, references: &References) -> Vec<Numbered> {
        let decided = self.matcher.finish(references);
        let mut out = self.refine(references, &decided);
        out.extend(self.flush_unplaced(None));
        self.stamp(out)
    }

    fn anchor(&mut self, samples: usize, pts: Option<i64>) {
        if let Some(pts) = pts
            && self
                .pts_at(to_f64(self.samples_seen))
                .is_none_or(|expected| expected.abs_diff(pts) > MAX_STAMP_ERROR_NS)
        {
            self.anchors.push_back((self.samples_seen, pts));
        }
        self.samples_seen += i64::try_from(samples).expect("a chunk length fits i64");
        while self
            .anchors
            .get(1)
            .is_some_and(|&(first, _)| first <= self.samples_seen - KEPT_SAMPLES)
        {
            self.anchors.pop_front();
        }
    }

    fn pts_at(&self, position: f64) -> Option<i64> {
        let &(first, pts) = self
            .anchors
            .iter()
            .rev()
            .find(|&&(first, _)| to_f64(first) <= position)
            .or(self.anchors.front())?;
        Some(pts + rounded((position - to_f64(first)) * NS_PER_S / f64::from(SAMPLE_RATE)))
    }

    fn stamp(&self, mut numbered: Vec<Numbered>) -> Vec<Numbered> {
        for n in &mut numbered {
            n.pts = self.pts_at(n.position);
        }
        numbered
    }

    fn refine(&mut self, references: &References, decided: &[(u64, i64)]) -> Vec<Numbered> {
        let mut out = Vec::new();
        for &(symbol, tag) in decided {
            let Some(f) = self.pending_frame(tag) else {
                continue;
            };
            let sender = symbol_frame(symbol);
            let own = self
                .measure(references, symbol, f)
                .filter(|_| !self.frames.touches_silence(f))
                .map(|(own, _)| own);
            if !self.track.follow(symbol) {
                out.extend(self.flush_unplaced(None));
            } else if let Some(own) = own {
                self.track.push(own);
            }
            let Some(offset) = self.track.median().or(own) else {
                self.unplaced.push((symbol, to_f64(f) - sender));
                continue;
            };
            out.extend(self.flush_unplaced(Some(offset)));
            out.push(Numbered {
                symbol,
                position: (sender + offset) * f64::from(FINE_HOP),
                pts: None,
            });
        }
        out
    }

    fn flush_unplaced(&mut self, offset: Option<f64>) -> Vec<Numbered> {
        self.unplaced
            .drain(..)
            .map(|(symbol, grid)| Numbered {
                symbol,
                position: (symbol_frame(symbol) + offset.unwrap_or(grid)) * f64::from(FINE_HOP),
                pts: None,
            })
            .collect()
    }

    fn pending_frame(&self, tag: i64) -> Option<i64> {
        self.pending
            .iter()
            .find(|(t, _)| *t == tag)
            .map(|&(_, f)| f)
    }

    fn measure(&self, references: &References, symbol: u64, f: i64) -> Option<(f64, f64)> {
        references
            .descriptor(symbol)
            .filter(|reference| mean_and_std(reference).1 >= MIN_REFERENCE_STD)
            .and_then(|reference| self.offset(f, reference))
            .map(|(delta, cost)| (to_f64(f) + delta - symbol_frame(symbol), cost))
    }

    fn offset(&self, f: i64, reference: &[u8]) -> Option<(f64, f64)> {
        let mut costs = [None; REFINE_STEPS];
        for (cost, d) in costs.iter_mut().zip(-REFINE_RANGE..) {
            *cost = self
                .frames
                .descriptor(f + d)
                .map(|descriptor| mean_square_difference(&descriptor, reference));
        }
        let (best, shift, cost) = costs
            .iter()
            .enumerate()
            .zip(-REFINE_RANGE..)
            .filter_map(|((i, cost), d)| Some((i, d, (*cost)?)))
            .min_by(|a, b| a.2.total_cmp(&b.2))?;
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
        Some((to_f64(shift) + fraction, cost))
    }

    fn steer(&mut self, references: &References) {
        let Some((symbol, tag)) = self
            .matcher
            .provisional(SERVO_LAG)
            .filter(|&(_, tag)| tag >= self.steer_from)
        else {
            return;
        };
        let Some(f) = self.pending_frame(tag) else {
            return;
        };
        self.servo.follow(symbol);
        let sender = symbol_frame(symbol);
        let Some((own, _)) = self
            .measure(references, symbol, f)
            .filter(|&(_, cost)| cost <= references.profile().lost_cost)
        else {
            return;
        };
        self.servo.push(own);
        let Some(offset) = self.servo.median() else {
            return;
        };
        let phase = offset - (to_f64(f) - sender);
        if self.servo.len() >= SERVO_DECISIONS && phase.abs() > SERVO_THRESHOLD {
            self.next_f += rounded(phase);
            self.steer_from = self.next_tag;
        }
    }
}

#[derive(Default)]
struct Track {
    offsets: VecDeque<f64>,
    last: Option<u64>,
}

impl Track {
    fn follow(&mut self, symbol: u64) -> bool {
        let followed = self.last.is_some_and(|last| last + 1 == symbol);
        if !followed {
            self.offsets.clear();
        }
        self.last = Some(symbol);
        followed
    }

    fn push(&mut self, offset: f64) {
        self.offsets.push_back(offset);
        if self.offsets.len() > TRACK_LEN {
            self.offsets.pop_front();
        }
    }

    fn median(&self) -> Option<f64> {
        (!self.offsets.is_empty()).then(|| median(&self.offsets))
    }

    fn len(&self) -> usize {
        self.offsets.len()
    }
}

/// Bin ranges of `bands` log-spaced bands between `low_hz` and `high_hz`.
#[allow(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss
)]
fn band_bins(bands: usize, low_hz: f32, high_hz: f32, size: usize) -> Vec<Range<usize>> {
    let ratio = high_hz / low_hz;
    let to_bin = |hz: f32| (hz * size as f32 / SAMPLE_RATE as f32).round() as usize;

    let mut start = to_bin(low_hz);
    (1..=bands)
        .map(|i| {
            let end = to_bin(low_hz * ratio.powf(i as f32 / bands as f32)).max(start + 1);
            let range = start..end;
            start = end;
            range
        })
        .collect()
}

fn symbol_start(symbol: u64) -> i64 {
    i64::try_from(symbol).expect("a symbol number fits i64") * SYMBOL_FRAMES
}

fn symbol_frame(symbol: u64) -> f64 {
    to_f64(symbol_start(symbol))
}

#[allow(clippy::cast_precision_loss)]
const fn to_f64(n: i64) -> f64 {
    n as f64
}

#[allow(clippy::cast_possible_truncation)]
fn rounded(x: f64) -> i64 {
    x.round() as i64
}

#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn quantised(v: f32) -> u8 {
    v.clamp(0.0, 255.0).round() as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bands_are_contiguous_and_cover_the_range() {
        let bands = band_bins(BANDS, LOW_HZ, HIGH_HZ, FFT_SIZE);

        assert_eq!(bands.len(), BANDS);
        assert_eq!(bands[0].start, 6);
        assert_eq!(bands[BANDS - 1].end, 85);
        assert!(bands.iter().all(|band| !band.is_empty()));
        assert!(bands.windows(2).all(|pair| pair[0].end == pair[1].start));
    }

    #[test]
    fn bands_stay_non_empty_when_bins_are_scarce() {
        let bands = band_bins(8, 300.0, 400.0, 256);

        assert!(bands.iter().all(|band| !band.is_empty()));
        assert!(bands.windows(2).all(|pair| pair[0].end == pair[1].start));
    }

    const RATE: usize = SAMPLE_RATE as usize;
    const SYMBOL: u64 = SYMBOL_SAMPLES as u64;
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

    fn describe(sender: &[i16]) -> References {
        let mut describer = Describer::default();
        let mut references = references();
        for (k, descriptor) in sender.chunks(1024).flat_map(|c| describer.push(c, None)) {
            references.insert(k, &descriptor).unwrap();
        }
        references
    }

    fn listen(references: &References, viewer: &[i16]) -> Vec<Numbered> {
        let mut listener = Listener::default();
        let mut out: Vec<Numbered> = viewer
            .chunks(1024)
            .flat_map(|c| listener.push(references, c, None).unwrap())
            .collect();
        out.extend(listener.finish(references));
        out
    }

    fn run(sender: &[i16], viewer: &[i16]) -> Vec<Numbered> {
        listen(&describe(sender), viewer)
    }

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
        assert_positions(&found, |k| Some((k * SYMBOL) as f64));
        assert!(consecutive(&found));
        assert!(found.len() * 10 >= SYMBOLS * 9);
        assert!(max_abs(&errors(&found, |k| Some((k * SYMBOL) as f64))) <= TOLERANCE);
    }

    fn delayed(delay: usize) {
        let sender = syllabic_noise(LONG, 2);
        let found = run(&sender, &heard(&sender, delay));
        assert!(consecutive(&found));
        assert_positions(&found, |k| Some((k * SYMBOL) as f64 + delay as f64));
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
    fn a_viewer_delayed_by_half_a_symbol_starts_numbering_early() {
        let sender = syllabic_noise(LONG, 9);
        let found = run(&sender, &heard(&sender, 720));
        assert!(found.first().is_some_and(|n| n.symbol < 10));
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
        assert!(before.abs_diff((cut_at / SYMBOL_SAMPLES) as u64) <= 5);
        assert_positions(&found, |k| {
            let start = (k * SYMBOL) as usize;
            if start + RATE < cut_at {
                Some(start as f64)
            } else if start > cut_at + cut_len + RATE {
                Some((start - cut_len) as f64)
            } else {
                None
            }
        });
        let errs = errors(&found, |k| {
            let start = (k * SYMBOL) as usize;
            if start + SYMBOL_SAMPLES <= cut_at {
                Some(start as f64)
            } else if start >= cut_at + cut_len {
                Some((start - cut_len) as f64)
            } else {
                None
            }
        });
        assert!(max_abs(&errs) <= HARD_LIMIT);
    }

    #[test]
    fn a_listener_started_mid_signal_with_references_far_ahead_locks_on_the_right_symbols() {
        let start = 6 * RATE;
        let sender = syllabic_noise(LONG, 8);
        let viewer = heard(&sender, 0)[start..].to_vec();
        let found = run(&sender, &viewer);
        assert_positions(&found, |k| {
            (k * SYMBOL >= start as u64).then(|| (k * SYMBOL - start as u64) as f64)
        });
        assert!(consecutive(&found));
        assert!(
            found
                .first()
                .is_some_and(|n| n.symbol.abs_diff((start / SYMBOL_SAMPLES) as u64) <= 40)
        );
        assert!(found.len() * 10 >= (SYMBOLS - start / SYMBOL_SAMPLES) * 9);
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
        assert_positions(&later, |k| Some((k * SYMBOL + repeat as u64) as f64));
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
            (k * SYMBOL > (12 * RATE) as u64).then_some((k * SYMBOL) as f64)
        });
    }

    #[test]
    fn a_listener_given_references_of_another_kind_is_refused() {
        let result =
            Listener::default().push(&References::default(), &syllabic_noise(RATE, 1), None);
        assert!(matches!(
            result,
            Err(DescriptorError::WrongLength {
                got: DESCRIPTOR_LEN,
                ..
            })
        ));
    }

    #[test]
    fn a_silent_viewer_emits_nothing() {
        let sender = syllabic_noise(LONG, 6);
        let found = run(&sender, &vec![0; 8 * RATE]);
        assert_eq!(found, Vec::new());
    }

    #[test]
    fn audio_that_is_not_in_the_references_is_not_numbered() {
        let references = describe(&syllabic_noise(61 * RATE, 13));
        for seed in [99, 100, 101] {
            let found = listen(&references, &heard(&syllabic_noise(60 * RATE, seed), 0));
            assert_eq!(found, Vec::new(), "seed {seed}");
        }
    }

    #[test]
    fn a_viewer_further_behind_than_the_references_reach_is_not_numbered() {
        let sender = syllabic_noise(90 * RATE, 13);
        let viewer = heard(&sender, 0);
        let lag = 70 * RATE;
        let mut describer = Describer::default();
        let mut references = references();
        let mut listener = Listener::default();
        let mut found = Vec::new();
        let mut heard_until = 0;
        for (sent, chunk) in sender.chunks(1024).enumerate() {
            for (k, descriptor) in describer.push(chunk, None) {
                references.insert(k, &descriptor).unwrap();
            }
            while heard_until + 1024 <= (sent * 1024).saturating_sub(lag) {
                let next = &viewer[heard_until..heard_until + 1024];
                found.extend(listener.push(&references, next, None).unwrap());
                heard_until += 1024;
            }
        }
        found.extend(listener.finish(&references));
        assert!(heard_until > 10 * RATE);
        assert_eq!(found, Vec::new());
    }

    fn described(chunk: usize, signal: &[i16]) -> Vec<(u64, Vec<u8>)> {
        described_from(chunk, signal, None)
    }

    fn described_from(chunk: usize, signal: &[i16], pts: Option<i64>) -> Vec<(u64, Vec<u8>)> {
        let mut describer = Describer::default();
        signal
            .chunks(chunk)
            .enumerate()
            .flat_map(|(i, c)| describer.push(c, if i == 0 { pts } else { None }))
            .collect()
    }

    #[test]
    fn describer_numbers_symbols_consecutively_whatever_the_chunking() {
        let signal = syllabic_noise(3 * RATE, 7);
        let whole = described(5000, &signal);
        assert!(
            whole
                .iter()
                .enumerate()
                .all(|(i, (k, d))| { *k == i as u64 && d.len() == DESCRIPTOR_LEN })
        );
        assert_eq!(whole.len(), 94);
        assert_eq!(described(1024, &signal), whole);
        assert_eq!(described(1, &signal), whole);
    }

    #[test]
    fn a_first_pts_of_one_symbol_shifts_the_descriptors_by_one_symbol() {
        let signal = syllabic_noise(2 * RATE, 7);
        let mut padded = vec![0; SYMBOL_SAMPLES];
        padded.extend(&signal);
        let shifted = described_from(1024, &signal, Some(30_000_000));
        assert_eq!(shifted, described(1024, &padded));
        assert_ne!(shifted, described(1024, &signal));
    }

    #[test]
    fn a_negative_first_pts_drops_that_many_leading_samples() {
        let signal = syllabic_noise(2 * RATE, 7);
        let expected = described(1024, &signal[480..]);
        assert_eq!(described_from(1024, &signal, Some(-10_000_000)), expected);
    }

    #[test]
    fn a_negative_start_longer_than_a_chunk_keeps_dropping_across_chunks() {
        let signal = syllabic_noise(2 * RATE, 7);
        let expected = described(1024, &signal[2400..]);
        assert_eq!(described_from(1024, &signal, Some(-50_000_000)), expected);
    }

    #[test]
    fn a_first_push_without_pts_describes_from_the_first_sample() {
        let signal = syllabic_noise(2 * RATE, 7);
        assert_eq!(
            described_from(1024, &signal, None),
            described_from(1024, &signal, Some(0))
        );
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
        assert_positions(&later, |k| Some((k * SYMBOL - cut_len as u64) as f64));
    }

    #[test]
    fn unrelated_audio_does_not_move_the_symbol_grid() {
        let at = 8 * RATE;
        let gap = 2 * RATE;
        let sender = syllabic_noise(LONG, 3);
        let mut viewer = heard(&sender, 0);
        viewer[at..at + gap].copy_from_slice(&syllabic_noise(LONG, 103)[at..at + gap]);
        let references = describe(&sender);
        let mut listener = Listener::default();
        for chunk in viewer.chunks(1024) {
            listener.push(&references, chunk, None).unwrap();
        }
        let unshifted = CONTEXT_FRAMES + SYMBOL_FRAMES * listener.next_tag;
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
            let errs = errors(&found, |k| Some((k * SYMBOL) as f64 + shift as f64));
            assert!(max_abs(&errs) <= TOLERANCE, "{lead_in} ms");
        }
    }

    #[allow(clippy::cast_precision_loss, clippy::cast_possible_truncation)]
    fn with_tone(mut sender: Vec<i16>, at: std::ops::Range<usize>) -> Vec<i16> {
        for i in at {
            let phase = 2.0 * std::f32::consts::PI * 440.0 * i as f32 / RATE as f32;
            sender[i] = (1000.0 * phase.sin()) as i16;
        }
        sender
    }

    #[test]
    fn a_steady_tone_is_crossed_with_consecutive_symbols_and_correct_positions() {
        let sender = with_tone(syllabic_noise(LONG, 5), 8 * RATE..11 * RATE);
        let found = run(&sender, &heard(&sender, 0));
        assert!(consecutive(&found));
        assert_positions(&found, |k| Some((k * SYMBOL) as f64));
    }
}
