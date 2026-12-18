//! Finds, for each descriptor a viewer received, the index of the descriptor the sender sent. Both
//! sides describe their stream with the same kind of descriptor.
//!
//! The descriptors are normalised, compared by mean squared difference and decoded with a Viterbi
//! search that prefers the next one over a repeated or a dropped one.

use crate::thumbnail;
use std::collections::VecDeque;

const THUMBNAIL_LEN: usize = thumbnail::WIDTH * thumbnail::HEIGHT;
const RING_FRAMES: u64 = 2048;
const START_FRAMES: usize = 30;
const MIN_RUNNER_UP_DISTANCE: u64 = 3;
const WINDOW: usize = 33;
#[allow(clippy::cast_possible_wrap)]
const WINDOW_BEFORE: i64 = WINDOW as i64 / 2;
const LAG_FRAMES: usize = 60;
const MEDIAN_FRAMES: usize = 61;
const OFF_FACTOR: f64 = 4.0;
const JUMP_FACTOR: f64 = 4.0;
const REPEAT_PENALTY: f64 = 4.0;
const DROP_PENALTY: f64 = 0.25;
const PER_MORE_DROPPED_PENALTY: f64 = 0.0625;
const MIN_SCALE_THUMBNAIL: f64 = 1e-6;
const BACKWARD_PENALTY: f64 = 1e6;
const NORMAL_MEAN: f32 = 128.0;
const NORMAL_STD: f32 = 40.0;
const MIN_STD: f32 = 1e-3;

#[derive(Debug, PartialEq)]
pub enum DescriptorError {
    /// The descriptor is not the length the profile asks for.
    WrongLength { expected: usize, got: usize },
}

/// How a kind of descriptor is stored, compared and tracked.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Profile {
    pub(crate) len: usize,
    pub(crate) normalise: bool,
    pub(crate) min_scale: f64,
    /// Cost above which a match counts as off whatever the adaptive scale says.
    pub(crate) lost_cost: f64,
    pub(crate) start_contrast: Option<f64>,
    /// Whether a tracker started on this profile drops the undecided steps from before its last
    /// break.
    pub(crate) forget_before_last_break: bool,
    /// Whether a tracker that stays lost refills its minima from the lost frames.
    pub(crate) refill_minima_when_lost: bool,
    /// Whether a tracker that is lost again after a refused resync is dropped.
    pub(crate) drop_when_lost: bool,
}

impl Profile {
    pub(crate) const THUMBNAIL: Self = Self {
        len: THUMBNAIL_LEN,
        normalise: true,
        min_scale: MIN_SCALE_THUMBNAIL,
        lost_cost: f64::INFINITY,
        start_contrast: None,
        forget_before_last_break: false,
        refill_minima_when_lost: true,
        drop_when_lost: false,
    };

    fn admits(&self, best: f64, second: f64) -> bool {
        self.start_contrast
            .is_none_or(|ratio| second.is_finite() && second >= ratio * best.max(self.min_scale))
    }

    const fn check_len(&self, descriptor: &[u8]) -> Result<(), DescriptorError> {
        if descriptor.len() == self.len {
            Ok(())
        } else {
            Err(DescriptorError::WrongLength {
                expected: self.len,
                got: descriptor.len(),
            })
        }
    }

    fn prepared(&self, descriptor: &[u8]) -> Vec<u8> {
        if self.normalise {
            normalised(descriptor)
        } else {
            descriptor.to_vec()
        }
    }
}

#[derive(Default)]
pub struct Matcher {
    waiting: VecDeque<(i64, Vec<u8>)>,
    tracker: Option<Tracker>,
}

impl Matcher {
    /// A descriptor the viewer received. Returns `(sender index, tag)` pairs decided by this call,
    /// in viewer order: empty while the start is being found or the delay has not passed,
    /// otherwise usually one. While fewer than `START_FRAMES` references exist, only the newest
    /// `START_FRAMES` viewer descriptors are kept and the older ones get no pair.
    ///
    /// # Errors
    /// When `descriptor` is not the profile's `len` bytes.
    pub fn observe(
        &mut self,
        references: &References,
        descriptor: &[u8],
        tag: i64,
    ) -> Result<Vec<(u64, i64)>, DescriptorError> {
        references.profile.check_len(descriptor)?;
        let viewer = references.profile.prepared(descriptor);
        let step = self
            .tracker
            .as_mut()
            .map(|tracker| tracker.step(tag, references, &viewer));
        self.waiting.push_back((tag, viewer));
        if self.waiting.len() > START_FRAMES {
            self.waiting.pop_front();
        }
        Ok(match step {
            Some(step) => {
                let mut decided: Vec<(u64, i64)> = step.into_iter().collect();
                if self.tracker.as_ref().is_some_and(Tracker::is_lost) {
                    decided.extend(self.resync(references));
                }
                decided
            }
            None if self.waiting.len() < START_FRAMES || references.len() < START_FRAMES => {
                Vec::new()
            }
            None => self.start(references),
        })
    }

    /// Decisions for the viewer frames still waiting, in viewer order. Call once at the end.
    pub fn finish(&mut self, references: &References) -> Vec<(u64, i64)> {
        let mut decided =
            if self.tracker.is_none() && !self.waiting.is_empty() && references.len() > 0 {
                self.start(references)
            } else {
                Vec::new()
            };
        if let Some(tracker) = self.tracker.as_mut() {
            decided.extend(tracker.drain(0));
        }
        decided
    }

    fn start(&mut self, references: &References) -> Vec<(u64, i64)> {
        let (offset, best, second) = references.find_offset(&self.waiting);
        if !references.profile.admits(best, second) {
            return Vec::new();
        }
        let decided = self.track_from(offset, references);
        if references.profile.forget_before_last_break
            && let Some(tracker) = self.tracker.as_mut()
        {
            tracker.forget_before_last_break();
        }
        decided
    }

    fn track_from(&mut self, offset: u64, references: &References) -> Vec<(u64, i64)> {
        let mut tracker = Tracker::new(offset);
        let decided = self
            .waiting
            .iter()
            .filter_map(|(tag, viewer)| tracker.step(*tag, references, viewer))
            .collect();
        self.tracker = Some(tracker);
        decided
    }

    #[allow(clippy::cast_precision_loss)]
    fn resync(&mut self, references: &References) -> Vec<(u64, i64)> {
        let mut old = self.tracker.take().expect("a lost tracker");
        let (offset, cost, second) = references.find_offset(&self.waiting);
        let off_mean = old.off.iter().sum::<f64>() / old.off.len() as f64;
        if cost * JUMP_FACTOR < off_mean && references.profile.admits(cost, second) {
            let mut decided = old.drain(START_FRAMES);
            decided.extend(self.track_from(offset, references));
            decided
        } else {
            if references.profile.drop_when_lost && old.refused {
                return Vec::new();
            }
            old.refused = true;
            let off = std::mem::take(&mut old.off);
            if references.profile.refill_minima_when_lost {
                old.minima = off.into();
            }
            self.tracker = Some(old);
            Vec::new()
        }
    }
}

#[allow(clippy::cast_precision_loss)]
pub(crate) fn mean_and_std(bytes: &[u8]) -> (f64, f64) {
    let count = bytes.len() as f64;
    let mean = bytes.iter().map(|&byte| f64::from(byte)).sum::<f64>() / count;
    let variance = bytes
        .iter()
        .map(|&byte| (f64::from(byte) - mean).powi(2))
        .sum::<f64>()
        / count;
    (mean, variance.sqrt())
}

#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn normalised(thumbnail: &[u8]) -> Vec<u8> {
    let (mean, std) = mean_and_std(thumbnail);
    let (mean, std) = (mean as f32, (std as f32).max(MIN_STD));
    thumbnail
        .iter()
        .map(|&luma| {
            ((f32::from(luma) - mean) / std * NORMAL_STD + NORMAL_MEAN)
                .clamp(0.0, 255.0)
                .round() as u8
        })
        .collect()
}

fn slot(index: u64) -> usize {
    usize::try_from(index % RING_FRAMES).expect("a slot below RING_FRAMES")
}

#[allow(clippy::cast_precision_loss)]
pub(crate) fn mean_square_difference(a: &[u8], b: &[u8]) -> f64 {
    let sum: u64 = a
        .iter()
        .zip(b)
        .map(|(a, b)| u64::from(a.abs_diff(*b)).pow(2))
        .sum();
    sum as f64 / a.len() as f64
}

/// The most recent `RING_FRAMES` sender descriptors, prepared.
pub struct References {
    frames: Vec<u8>,
    end: u64,
    profile: Profile,
}

impl Default for References {
    fn default() -> Self {
        Self::with_profile(Profile::THUMBNAIL)
    }
}

impl References {
    #[must_use]
    pub(crate) const fn with_profile(profile: Profile) -> Self {
        Self {
            frames: Vec::new(),
            end: 0,
            profile,
        }
    }

    /// A descriptor the sender sent. Indices are consecutive, starting at 0.
    ///
    /// # Errors
    /// When `descriptor` is not the profile's `len` bytes.
    pub fn insert(&mut self, index: u64, descriptor: &[u8]) -> Result<(), DescriptorError> {
        let len = self.profile.len;
        self.profile.check_len(descriptor)?;
        let slot = slot(index);
        if self.frames.len() < (slot + 1) * len {
            self.frames.resize((slot + 1) * len, 0);
        }
        self.frames[slot * len..(slot + 1) * len]
            .copy_from_slice(&self.profile.prepared(descriptor));
        self.end = index + 1;
        Ok(())
    }

    fn get(&self, index: u64) -> &[u8] {
        let slot = slot(index);
        let len = self.profile.len;
        &self.frames[slot * len..(slot + 1) * len]
    }

    const fn range(&self) -> (u64, u64) {
        (self.end.saturating_sub(RING_FRAMES), self.end)
    }

    fn len(&self) -> usize {
        let (first, end) = self.range();
        usize::try_from(end - first).expect("at most RING_FRAMES")
    }

    fn contains(&self, index: u64) -> bool {
        let (first, end) = self.range();
        (first..end).contains(&index)
    }

    /// The sender index the first viewer frame is most likely to have, taking as many viewer
    /// frames as there are references as consecutive, the mean cost per frame there, and the best
    /// mean cost at least `MIN_RUNNER_UP_DISTANCE` offsets away, infinite when there is none.
    #[allow(clippy::cast_precision_loss)]
    fn find_offset(&self, waiting: &VecDeque<(i64, Vec<u8>)>) -> (u64, f64, f64) {
        let block = waiting.len().min(self.len());
        let (first, end) = self.range();
        let totals: Vec<f64> = (first..=end - block as u64)
            .map(|offset| {
                waiting
                    .iter()
                    .take(block)
                    .zip(offset..)
                    .map(|((_, viewer), index)| mean_square_difference(self.get(index), viewer))
                    .sum()
            })
            .collect();
        let (offset, total) = (first..)
            .zip(totals.iter().copied())
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .expect("a candidate offset");
        let second = (first..)
            .zip(&totals)
            .filter(|&(other, _)| other.abs_diff(offset) >= MIN_RUNNER_UP_DISTANCE)
            .map(|(_, &total)| total)
            .fold(f64::INFINITY, f64::min);
        (offset, total / block as f64, second / block as f64)
    }
}

struct Step {
    tag: i64,
    base: i64,
    back: [u8; WINDOW],
}

/// Viterbi over the `WINDOW` sender frames around the one expected next, decided `LAG_FRAMES`
/// late.
struct Tracker {
    next_base: i64,
    previous: Option<(i64, [f64; WINDOW])>,
    steps: VecDeque<Step>,
    minima: VecDeque<f64>,
    off: Vec<f64>,
    refused: bool,
}

impl Tracker {
    const fn new(start: u64) -> Self {
        Self {
            next_base: start.cast_signed() - WINDOW_BEFORE,
            previous: None,
            steps: VecDeque::new(),
            minima: VecDeque::new(),
            off: Vec::new(),
            refused: false,
        }
    }

    const fn is_lost(&self) -> bool {
        self.off.len() >= START_FRAMES
    }

    fn step(&mut self, tag: i64, references: &References, viewer: &[u8]) -> Option<(u64, i64)> {
        let base = self.next_base;
        let mut costs = [f64::INFINITY; WINDOW];
        for (index, cost) in (base..).zip(costs.iter_mut()) {
            if let Some(index) = u64::try_from(index)
                .ok()
                .filter(|&index| references.contains(index))
            {
                *cost = mean_square_difference(references.get(index), viewer);
            }
        }

        let minimum = costs.iter().copied().fold(f64::INFINITY, f64::min);
        if minimum.is_finite() {
            self.minima.push_back(minimum);
        }
        let scale = median(&self.minima).max(references.profile.min_scale);
        let uninformative = minimum > references.profile.lost_cost;
        let mut delta = costs.map(|cost| {
            if !minimum.is_finite() || (uninformative && cost.is_finite()) {
                0.0
            } else {
                (cost - minimum) / scale
            }
        });
        let mut back = [0; WINDOW];
        if let Some((previous_base, previous)) = self.previous {
            for ((to, delta), back) in (base..).zip(delta.iter_mut()).zip(back.iter_mut()) {
                let (best, from) = previous
                    .iter()
                    .zip(previous_base..)
                    .zip(0..)
                    .map(|((previous, from), state)| {
                        (previous + transition_penalty(to - from), state)
                    })
                    .min_by(|a, b| a.0.total_cmp(&b.0))
                    .expect("a window state");
                *delta += best;
                *back = from;
            }
        }

        let preferred = argmin(&delta);
        let cost = costs[usize::from(preferred)];
        if cost.is_finite() && cost > (OFF_FACTOR * scale).min(references.profile.lost_cost) {
            self.off.push(minimum);
        } else {
            self.off.clear();
            self.refused = false;
            if self.minima.len() > MEDIAN_FRAMES {
                self.minima.pop_front();
            }
        }

        self.next_base = base + i64::from(preferred) + 1 - WINDOW_BEFORE;
        self.previous = Some((base, delta));
        self.steps.push_back(Step { tag, base, back });
        (self.steps.len() > LAG_FRAMES).then(|| self.decide())
    }

    fn forget_before_last_break(&mut self) {
        let Some((_, delta)) = self.previous.as_ref() else {
            return;
        };
        let mut state = argmin(delta);
        let mut after = None;
        let mut first = 0;
        for (position, step) in self.steps.iter().enumerate().rev() {
            let index = step.base + i64::from(state);
            if after.is_some_and(|after| after != index + 1) {
                first = position + 1;
                break;
            }
            after = Some(index);
            state = step.back[usize::from(state)];
        }
        self.steps.drain(..first);
    }

    fn drain(&mut self, keep: usize) -> Vec<(u64, i64)> {
        (keep..self.steps.len()).map(|_| self.decide()).collect()
    }

    fn decide(&mut self) -> (u64, i64) {
        let (_, delta) = self.previous.expect("a step before deciding");
        let mut state = argmin(&delta);
        for step in self.steps.iter().skip(1).rev() {
            state = step.back[usize::from(state)];
        }
        let first = self.steps.pop_front().expect("a step to decide");
        (
            u64::try_from(first.base + i64::from(state)).unwrap_or(0),
            first.tag,
        )
    }
}

#[allow(clippy::cast_precision_loss)]
fn transition_penalty(distance: i64) -> f64 {
    match distance {
        1 => 0.0,
        0 => REPEAT_PENALTY,
        2.. => DROP_PENALTY + PER_MORE_DROPPED_PENALTY * (distance - 2) as f64,
        _ => BACKWARD_PENALTY,
    }
}

fn argmin(values: &[f64]) -> u8 {
    (0..)
        .zip(values)
        .min_by(|a, b| a.1.total_cmp(b.1))
        .map_or(0, |(index, _)| index)
}

pub(crate) fn median(values: &VecDeque<f64>) -> f64 {
    let mut sorted: Vec<f64> = values.iter().copied().collect();
    sorted.sort_by(f64::total_cmp);
    match sorted.len() {
        0 => 0.0,
        n if n % 2 == 1 => sorted[n / 2],
        n => f64::midpoint(sorted[n / 2 - 1], sorted[n / 2]),
    }
}
