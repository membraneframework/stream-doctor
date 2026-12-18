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
