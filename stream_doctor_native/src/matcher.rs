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
const LOST_COST_AUDIO: f64 = 400.0;
const START_CONTRAST_AUDIO: f64 = 2.0;
const MIN_SCALE_AUDIO: f64 = 40.0;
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

    #[must_use]
    pub(crate) const fn audio(len: usize) -> Self {
        Self {
            len,
            normalise: false,
            min_scale: MIN_SCALE_AUDIO,
            lost_cost: LOST_COST_AUDIO,
            start_contrast: Some(START_CONTRAST_AUDIO),
            forget_before_last_break: true,
            refill_minima_when_lost: false,
            drop_when_lost: true,
        }
    }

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

    /// The pair for the frame `lag` steps before the newest, read off the current best path.
    #[must_use]
    pub fn provisional(&self, lag: usize) -> Option<(u64, i64)> {
        self.tracker.as_ref()?.provisional(lag)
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

    #[must_use]
    pub(crate) const fn profile(&self) -> Profile {
        self.profile
    }

    pub(crate) fn descriptor(&self, index: u64) -> Option<&[u8]> {
        self.contains(index).then(|| self.get(index))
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

    fn provisional(&self, lag: usize) -> Option<(u64, i64)> {
        let (_, delta) = self.previous.as_ref()?;
        let step = self.steps.get(self.steps.len().checked_sub(lag + 1)?)?;
        let state = self
            .steps
            .iter()
            .rev()
            .take(lag)
            .fold(argmin(delta), |state, step| step.back[usize::from(state)]);
        Some((u64::try_from(step.base + i64::from(state)).ok()?, step.tag))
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

#[cfg(test)]
mod tests {
    use super::*;

    fn picture(index: u64) -> Vec<u8> {
        let mut state = index.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
        (0..THUMBNAIL_LEN)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                (state >> 32) as u8
            })
            .collect()
    }

    fn noisy(index: u64) -> Vec<u8> {
        picture(index)
            .into_iter()
            .enumerate()
            .map(|(i, luma)| luma.saturating_add_signed(((i * 31 + index as usize) % 7) as i8 - 3))
            .collect()
    }

    fn references(count: u64) -> References {
        references_of(count, picture)
    }

    fn references_of(count: u64, picture: impl Fn(u64) -> Vec<u8>) -> References {
        let mut references = References::default();
        for index in 0..count {
            references.insert(index, &picture(index)).unwrap();
        }
        references
    }

    fn observe_all(
        matcher: &mut Matcher,
        references: &References,
        first_tag: i64,
        descriptors: impl IntoIterator<Item = Vec<u8>>,
    ) -> Vec<(u64, i64)> {
        descriptors
            .into_iter()
            .zip(first_tag..)
            .flat_map(|(descriptor, tag)| matcher.observe(references, &descriptor, tag).unwrap())
            .collect()
    }

    fn decode(references: &References, viewer: &[u64]) -> Vec<u64> {
        decode_with(references, viewer, noisy)
    }

    fn decode_with(
        references: &References,
        viewer: &[u64],
        picture: impl Fn(u64) -> Vec<u8>,
    ) -> Vec<u64> {
        let mut matcher = Matcher::default();
        let descriptors = viewer.iter().map(|&index| picture(index));
        let mut decided = observe_all(&mut matcher, references, 0, descriptors);
        decided.extend(matcher.finish(references));
        let numbers: Vec<i64> = decided.iter().map(|&(_, frame)| frame).collect();
        assert_eq!(numbers, (0..viewer.len() as i64).collect::<Vec<_>>());
        decided.into_iter().map(|(index, _)| index).collect()
    }

    #[test]
    fn a_dropped_viewer_frame_shows_as_a_step_of_two() {
        let viewer: Vec<u64> = (0..150).filter(|&index| index != 70).collect();
        assert_eq!(decode(&references(200), &viewer), viewer);
    }

    #[test]
    fn a_repeated_viewer_frame_shows_as_a_step_of_zero() {
        let mut viewer: Vec<u64> = (0..150).collect();
        viewer.insert(70, 70);
        assert_eq!(decode(&references(200), &viewer), viewer);
    }

    #[test]
    fn the_start_is_found_when_the_viewer_begins_in_the_middle() {
        let viewer: Vec<u64> = (100..250).collect();
        assert_eq!(decode(&references(300), &viewer), viewer);
    }

    #[test]
    fn the_start_is_found_after_the_ring_wraps() {
        let viewer: Vec<u64> = (2500..2900).collect();
        assert_eq!(decode(&references(3000), &viewer), viewer);
    }

    #[test]
    fn a_viewer_with_no_references_yields_nothing() {
        let references = References::default();
        let mut matcher = Matcher::default();
        let mut decided = observe_all(&mut matcher, &references, 0, (0..100).map(noisy));
        decided.extend(matcher.finish(&references));
        assert_eq!(decided, vec![]);
    }

    #[test]
    fn frames_seen_before_the_references_are_absent_from_the_pairs() {
        let mut references = References::default();
        let mut matcher = Matcher::default();
        let mut decided = observe_all(&mut matcher, &references, 0, (0..50).map(noisy));
        for index in 0..200 {
            references.insert(index, &picture(index)).unwrap();
        }
        let late = (50..150).map(noisy);
        decided.extend(observe_all(&mut matcher, &references, 50, late));
        decided.extend(matcher.finish(&references));

        let expected: Vec<(u64, i64)> = (21..150).map(|index| (index as u64, index)).collect();
        assert_eq!(decided, expected);
    }

    #[test]
    fn every_observed_frame_gets_one_decision_after_finish() {
        for count in [1, 20, 30, 61, 100] {
            let viewer: Vec<u64> = (0..count).collect();
            let decided = decode(&references(200), &viewer);
            assert_eq!(decided.len(), viewer.len(), "{count} frames");
        }
    }

    #[test]
    fn decisions_come_sixty_frames_late() {
        let references = references(200);
        let mut matcher = Matcher::default();
        let early = observe_all(&mut matcher, &references, 0, (0..60).map(noisy));
        let late = observe_all(&mut matcher, &references, 60, (60..65).map(noisy));
        assert_eq!((early.len(), late.len()), (0, 5));
    }

    fn descents(indices: &[u64]) -> usize {
        indices.windows(2).filter(|pair| pair[1] < pair[0]).count()
    }

    fn wrong(decided: &[u64], viewer: &[u64]) -> usize {
        decided.iter().zip(viewer).filter(|(a, b)| a != b).count()
    }

    fn jumping(before: std::ops::Range<u64>, after: std::ops::Range<u64>) -> Vec<u64> {
        before.chain(after).collect()
    }

    fn assert_followed(viewer: &[u64], reference_count: u64, expected_descents: usize) {
        let decided = decode(&references(reference_count), viewer);
        assert!(wrong(&decided, viewer) <= 30, "{}", wrong(&decided, viewer));
        assert_eq!(descents(&decided), expected_descents);
    }

    #[test]
    fn a_jump_back_by_a_hundred_frames_is_followed() {
        assert_followed(&jumping(0..300, 200..400), 500, 1);
    }

    #[test]
    fn a_jump_forward_by_a_hundred_frames_is_followed() {
        assert_followed(&jumping(0..300, 400..600), 700, 0);
    }

    #[test]
    fn a_jump_back_by_five_frames_is_followed() {
        assert_followed(&jumping(0..200, 195..400), 500, 1);
    }

    #[test]
    fn a_clean_long_stream_never_resyncs() {
        let viewer: Vec<u64> = (0..1000).collect();
        assert_eq!(decode(&references(1100), &viewer), viewer);
    }

    fn with_drops_and_repeats() -> Vec<u64> {
        let mut viewer: Vec<u64> = (0..600).filter(|index| index % 97 != 50).collect();
        for position in [450, 300, 150] {
            viewer.insert(position, viewer[position]);
        }
        viewer
    }

    #[test]
    fn single_drops_and_repeats_never_resync() {
        let viewer = with_drops_and_repeats();
        assert_eq!(decode(&references(700), &viewer), viewer);
    }

    #[test]
    fn still_content_gets_a_pair_per_frame_without_a_descent() {
        let mut references = References::default();
        for index in 0..400 {
            references.insert(index, &picture(0)).unwrap();
        }
        let decided = decode(&references, &[0; 300]);
        assert_eq!(descents(&decided), 0);
    }

    #[test]
    fn content_missing_from_the_references_gets_a_pair_per_frame() {
        let viewer = jumping(0..200, 1000..1200);
        let decided = decode(&references(500), &viewer);
        assert_eq!(decided.len(), viewer.len());
    }

    fn hash(mut x: u64) -> u64 {
        x ^= x >> 33;
        x = x.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
        x ^= x >> 33;
        x = x.wrapping_mul(0xC4CE_B9FE_1A85_EC53);
        x ^ (x >> 33)
    }

    fn texture(x: f64, y: f64) -> f64 {
        let smooth = |t: f64| t * t * (3.0 - 2.0 * t);
        [(16.0, 0.6), (6.0, 0.3), (2.5, 0.1)]
            .into_iter()
            .enumerate()
            .map(|(octave, (cell, weight))| {
                let (gx, gy) = (x / cell, y / cell);
                let (ix, iy) = (gx.floor(), gy.floor());
                let (fx, fy) = (smooth(gx - ix), smooth(gy - iy));
                let corner = |dx: f64, dy: f64| {
                    let lattice = (((ix + dx) as i64 as u64) << 28) ^ ((iy + dy) as i64 as u64);
                    (hash(((octave as u64) << 56) ^ lattice) % 256) as f64
                };
                let top = corner(0.0, 0.0) + (corner(1.0, 0.0) - corner(0.0, 0.0)) * fx;
                let bottom = corner(0.0, 1.0) + (corner(1.0, 1.0) - corner(0.0, 1.0)) * fx;
                weight * (top + (bottom - top) * fy)
            })
            .sum()
    }

    fn textured(index: u64, pan: f64, amplitude: f64) -> Vec<u8> {
        (0..THUMBNAIL_LEN)
            .map(|pixel| {
                let (x, y) = (
                    (pixel % thumbnail::WIDTH) as f64,
                    (pixel / thumbnail::WIDTH) as f64,
                );
                let seed = index.wrapping_mul(1_000_003) ^ ((pixel as u64) << 20);
                let noise = (hash(seed) % 2001) as f64 / 1000.0 * amplitude - amplitude;
                (texture(x + pan * index as f64, y) + noise)
                    .clamp(0.0, 255.0)
                    .round() as u8
            })
            .collect()
    }

    fn with_repeats(mut viewer: Vec<u64>, every: usize, offset: usize) -> Vec<u64> {
        for position in (offset..viewer.len()).step_by(every).rev() {
            viewer.insert(position, viewer[position]);
        }
        viewer
    }

    fn events(indices: &[u64]) -> (u64, usize, usize) {
        let missing = indices
            .windows(2)
            .filter(|pair| pair[1] > pair[0])
            .map(|pair| pair[1] - pair[0] - 1)
            .sum();
        let repeats = indices.windows(2).filter(|pair| pair[1] == pair[0]).count();
        (missing, repeats, descents(indices))
    }

    #[test]
    fn a_textured_still_seen_through_noise_gives_consecutive_indices() {
        let references = references_of(400, |_| textured(0, 0.0, 0.0));
        let viewer: Vec<u64> = (0..300).collect();
        let decided = decode_with(&references, &viewer, |index| textured(index, 0.0, 3.0));
        assert!(decided.windows(2).all(|pair| pair[1] == pair[0] + 1));
    }

    #[test]
    fn repeats_on_a_slow_pan_are_counted_exactly() {
        let references = references_of(1200, |index| textured(index, 0.1, 0.0));
        let viewer = with_repeats((150..1050).collect(), 97, 50);
        let decided = decode_with(&references, &viewer, |index| textured(index, 0.1, 3.0));
        assert_eq!(events(&decided), (0, 9, 0));
    }

    #[test]
    fn a_viewer_identical_to_the_sender_is_decoded_exactly() {
        let references = references_of(700, |index| textured(index, 0.25, 0.0));
        let viewer = with_drops_and_repeats();
        let decided = decode_with(&references, &viewer, |index| textured(index, 0.25, 0.0));
        assert_eq!(decided, viewer);
    }

    #[test]
    fn drops_repeats_and_a_jump_on_a_pan_are_counted_exactly() {
        let references = references_of(1700, |index| textured(index, 0.25, 0.0));
        let played: Vec<u64> = (150..1350)
            .filter(|index| (index - 150) % 131 != 60 && !(500..510).contains(index))
            .collect();
        let mut played = with_repeats(played, 173, 80);
        let frozen = played.iter().position(|&index| index == 1000).unwrap();
        played.splice(frozen..frozen, [1000; 5]);
        let viewer = [played, (1195..1500).collect()].concat();
        let decided = decode_with(&references, &viewer, |index| textured(index, 0.25, 2.0));
        assert_eq!(events(&decided), events(&viewer));
    }

    #[test]
    fn a_thumbnail_of_another_size_is_refused_as_a_reference_and_from_the_viewer() {
        let wrong_length = DescriptorError::WrongLength {
            expected: THUMBNAIL_LEN,
            got: 10,
        };
        let mut references = References::default();
        assert_eq!(references.insert(0, &[0; 10]).as_ref(), Err(&wrong_length));
        let observed = Matcher::default().observe(&references, &[0; 10], 0);
        assert_eq!(observed, Err(wrong_length));
    }

    mod audio {
        use super::*;

        fn descriptor(index: u64) -> Vec<u8> {
            picture(index)[..64].to_vec()
        }

        fn audio_references(descriptors: &[Vec<u8>]) -> References {
            let mut references = References::with_profile(Profile::audio(64));
            for (index, descriptor) in descriptors.iter().enumerate() {
                references.insert(index as u64, descriptor).unwrap();
            }
            references
        }

        fn decode_audio(references: &References, viewer: &[Vec<u8>]) -> Vec<(u64, i64)> {
            let mut matcher = Matcher::default();
            let mut decided = observe_all(&mut matcher, references, 0, viewer.iter().cloned());
            decided.extend(matcher.finish(references));
            decided
        }

        fn distinct(indices: impl Iterator<Item = u64>) -> Vec<Vec<u8>> {
            indices.map(descriptor).collect()
        }

        #[test]
        fn flat_references_never_start() {
            let flat = vec![vec![128; 64]; 200];
            assert_eq!(decode_audio(&audio_references(&flat), &flat), vec![]);
        }

        #[test]
        fn descriptor_is_available_only_inside_the_ring() {
            let references = audio_references(&distinct(0..10));
            assert_eq!(references.descriptor(3), Some(&descriptor(3)[..]));
            assert_eq!(references.descriptor(10), None);
        }

        fn unrelated(count: u64) -> Vec<Vec<u8>> {
            distinct(50_000..50_000 + count)
        }

        fn indices(decided: Vec<(u64, i64)>) -> Vec<u64> {
            decided.into_iter().map(|(index, _)| index).collect()
        }

        #[test]
        fn a_repeat_with_references_far_ahead_is_followed() {
            let references = audio_references(&distinct(0..700));
            let viewer: Vec<Vec<u8>> = distinct(0..300)
                .into_iter()
                .chain(unrelated(11))
                .chain(distinct(295..500))
                .collect();
            let decided = indices(decode_audio(&references, &viewer));
            assert_eq!(decided.len(), viewer.len());
            let tail = viewer.len() - 100;
            assert_eq!(decided[tail..], (400..500).collect::<Vec<_>>()[..]);
        }

        #[test]
        fn junk_before_the_content_with_references_far_ahead_is_recovered() {
            let references = audio_references(&distinct(0..700));
            let viewer: Vec<Vec<u8>> = unrelated(5).into_iter().chain(distinct(100..400)).collect();
            let decided = indices(decode_audio(&references, &viewer));
            assert_eq!(decided.len(), viewer.len());
            let tail = viewer.len() - 100;
            assert_eq!(decided[tail..], (300..400).collect::<Vec<_>>()[..]);
        }

        #[test]
        fn content_followed_by_unrelated_frames_stops_getting_pairs() {
            let references = audio_references(&distinct(0..700));
            let viewer: Vec<Vec<u8>> = distinct(0..200).into_iter().chain(unrelated(300)).collect();
            let decided = decode_audio(&references, &viewer);
            assert!(decided.iter().all(|&(_, tag)| tag < 200));
            assert_eq!(decided.len(), 200);
        }

        #[test]
        fn a_single_candidate_offset_never_starts() {
            let references = audio_references(&distinct(0..30));
            assert_eq!(decode_audio(&references, &distinct(0..30)), vec![]);
        }

        #[test]
        fn provisional_pairs_come_long_before_the_decisions() {
            let references = audio_references(&distinct(0..300));
            let mut matcher = Matcher::default();
            let decided = observe_all(&mut matcher, &references, 0, distinct(100..140));
            assert_eq!(decided, vec![]);
            assert_eq!(matcher.provisional(8), Some((131, 31)));
            assert_eq!(matcher.provisional(40), None);
        }

        fn flat_between_distinct(first_flat: Vec<u8>, second_flat: Vec<u8>) -> Vec<Vec<u8>> {
            distinct(0..50)
                .into_iter()
                .chain(vec![first_flat; 30])
                .chain(distinct(100..150))
                .chain(vec![second_flat; 30])
                .collect()
        }

        #[test]
        fn a_flat_block_does_not_start_when_another_flat_stretch_exists() {
            let mut slightly_off = vec![128; 64];
            slightly_off[0] = 129;
            let references = audio_references(&flat_between_distinct(vec![128; 64], slightly_off));
            assert_eq!(decode_audio(&references, &vec![vec![128; 64]; 30]), vec![]);
        }

        #[test]
        fn a_flat_block_does_not_resync_onto_a_pause() {
            let mut slightly_off = vec![128; 64];
            slightly_off[0] = 129;
            let stream: Vec<Vec<u8>> = distinct(200..400)
                .into_iter()
                .chain(flat_between_distinct(vec![128; 64], slightly_off))
                .collect();
            let references = audio_references(&stream);
            let viewer: Vec<Vec<u8>> = distinct(200..300)
                .into_iter()
                .chain(vec![vec![128; 64]; 60])
                .collect();
            let indices = indices(decode_audio(&references, &viewer));
            assert!(indices[100..].iter().all(|&index| index < 200));
        }

        #[test]
        fn a_stall_in_the_first_block_leaves_earlier_frames_without_a_pair() {
            let references = audio_references(&distinct(0..300));
            let viewer: Vec<Vec<u8>> = distinct(100..116)
                .into_iter()
                .chain(distinct(115..250))
                .collect();
            let indices = indices(decode_audio(&references, &viewer));
            assert!(indices.windows(2).all(|pair| pair[1] == pair[0] + 1));
            assert_eq!(indices.last(), Some(&249));
        }

        fn mid_range(index: u64) -> Vec<u8> {
            descriptor(index)
                .into_iter()
                .map(|byte| 32 + byte % 192)
                .collect()
        }

        fn off_by(descriptor: Vec<u8>, step: u8) -> Vec<u8> {
            descriptor
                .into_iter()
                .enumerate()
                .map(|(i, byte)| if i % 2 == 0 { byte + step } else { byte - step })
                .collect()
        }

        #[test]
        fn a_jump_back_is_followed_while_the_old_place_still_half_matches() {
            let references = audio_references(&(0..700).map(mid_range).collect::<Vec<_>>());
            let viewer: Vec<Vec<u8>> = (0..300)
                .map(|index| off_by(mid_range(index), 11))
                .chain((0..300).map(|n| {
                    if n % 10 == 5 {
                        off_by(mid_range(300 + n), 21)
                    } else {
                        off_by(mid_range(100 + n), 11)
                    }
                }))
                .collect();
            let decided = indices(decode_audio(&references, &viewer));
            let tail = viewer.len() - 100;
            assert_eq!(decided[tail..], (300..400).collect::<Vec<_>>()[..]);
        }
    }
}
