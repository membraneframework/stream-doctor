//! Finds, for each frame a viewer received, the index of the frame the sender sent. Both sides
//! describe their frames with the wide thumbnail.
//!
//! The thumbnails are normalised, compared by mean squared difference and decoded with a Viterbi
//! search that prefers the next frame over a repeated or a dropped one.

use crate::wide_thumbnail::{WIDE_HEIGHT, WIDE_WIDTH};
use std::collections::VecDeque;

const WIDE_LEN: usize = WIDE_WIDTH * WIDE_HEIGHT;
const RING_FRAMES: usize = 4096;
const START_FRAMES: usize = 30;
const WINDOW: usize = 33;
const WINDOW_BEFORE: i64 = 16;
const LAG_FRAMES: usize = 60;
const MEDIAN_FRAMES: usize = 61;
const LOST_FACTOR: f64 = 4.0;
const REPEAT_PENALTY: f64 = 4.0;
const DROP_PENALTY: f64 = 0.25;
const PER_MORE_DROPPED_PENALTY: f64 = 0.0625;
const LOST_COST_AUDIO: f64 = 400.0;
const BACKWARD_PENALTY: f64 = 1e6;
const NORMAL_MEAN: f32 = 128.0;
const NORMAL_STD: f32 = 40.0;
const MIN_STD: f32 = 1e-3;

/// How a kind of descriptor is stored, compared and tracked.
#[derive(Clone, Copy, Debug)]
pub struct Profile {
    pub len: usize,
    pub normalise: bool,
    pub min_scale: f64,
    /// Cost above which a match counts as off whatever the adaptive scale says.
    pub lost_cost: f64,
    pub start_contrast: Option<f64>,
}

impl Profile {
    pub const WIDE: Self = Self {
        len: WIDE_LEN,
        normalise: true,
        min_scale: 1e-6,
        lost_cost: f64::INFINITY,
        start_contrast: None,
    };

    #[must_use]
    pub const fn audio(len: usize) -> Self {
        Self {
            len,
            normalise: false,
            min_scale: 40.0,
            lost_cost: LOST_COST_AUDIO,
            start_contrast: Some(1.5),
        }
    }

    fn admits(&self, best: f64, second: f64) -> bool {
        self.start_contrast
            .is_none_or(|ratio| second >= ratio * best.max(self.min_scale))
    }

    fn assert_len(&self, descriptor: &[u8]) {
        if self.len == WIDE_LEN {
            assert_eq!(
                descriptor.len(),
                WIDE_LEN,
                "expected a {WIDE_WIDTH}x{WIDE_HEIGHT} thumbnail ({WIDE_LEN} bytes), got {} bytes",
                descriptor.len()
            );
        } else {
            assert_eq!(
                descriptor.len(),
                self.len,
                "expected a descriptor of {} bytes, got {} bytes",
                self.len,
                descriptor.len()
            );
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
pub struct FrameMatcher {
    waiting: VecDeque<(i64, Vec<u8>)>,
    tracker: Option<Tracker>,
}

impl FrameMatcher {
    /// A frame the viewer received. Returns `(tag, sender index)` pairs decided by this call, in
    /// viewer order: empty while the start is being found or the delay has not passed, otherwise
    /// usually one. While fewer than 30 references exist, only the newest 30 viewer frames are
    /// kept and the older ones get no pair.
    ///
    /// # Panics
    /// When `wide` is not `WIDE_WIDTH` x `WIDE_HEIGHT` bytes.
    pub fn observe(&mut self, references: &References, wide: &[u8], tag: i64) -> Vec<(i64, u64)> {
        references.profile.assert_len(wide);
        let viewer = references.profile.prepared(wide);
        let step = self
            .tracker
            .as_mut()
            .map(|tracker| tracker.step(tag, references, &viewer));
        self.waiting.push_back((tag, viewer));
        if self.waiting.len() > START_FRAMES {
            self.waiting.pop_front();
        }
        match step {
            Some(step) => {
                let mut decided: Vec<(i64, u64)> = step.into_iter().collect();
                if self.tracker.as_ref().is_some_and(Tracker::is_lost) {
                    decided.extend(self.resync(references));
                }
                decided
            }
            None if self.waiting.len() < START_FRAMES || references.len() < START_FRAMES => {
                Vec::new()
            }
            None => self.start(references),
        }
    }

    /// The pair for the frame `lag` steps before the newest, read off the current best path.
    #[must_use]
    pub fn provisional(&self, lag: usize) -> Option<(i64, u64)> {
        self.tracker.as_ref()?.provisional(lag)
    }

    /// Decisions for the viewer frames still waiting, in viewer order. Call once at the end.
    pub fn finish(&mut self, references: &References) -> Vec<(i64, u64)> {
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

    fn start(&mut self, references: &References) -> Vec<(i64, u64)> {
        let (offset, best, second) = references.find_offset(&self.waiting);
        if !references.profile.admits(best, second) {
            return Vec::new();
        }
        let mut tracker = Tracker::new(offset);
        let decided = tracker.replay(&self.waiting, references);
        if references.profile.start_contrast.is_some() {
            tracker.forget_before_last_break();
        }
        self.tracker = Some(tracker);
        decided
    }

    #[allow(clippy::cast_precision_loss)]
    fn resync(&mut self, references: &References) -> Vec<(i64, u64)> {
        let Some(mut old) = self.tracker.take() else {
            return Vec::new();
        };
        let (offset, cost, second) = references.find_offset(&self.waiting);
        let off_mean = old.off.iter().sum::<f64>() / old.off.len() as f64;
        if cost * LOST_FACTOR < off_mean && references.profile.admits(cost, second) {
            let (mut tracker, mut decided) = old.jump_to(offset);
            decided.extend(tracker.replay(&self.waiting, references));
            self.tracker = Some(tracker);
            decided
        } else {
            let off = std::mem::take(&mut old.off);
            if references.profile.lost_cost.is_infinite() {
                old.minima = off.into();
            }
            self.tracker = Some(old);
            Vec::new()
        }
    }
}

#[allow(
    clippy::cast_possible_truncation,
    clippy::cast_precision_loss,
    clippy::cast_sign_loss
)]
fn normalised(wide: &[u8]) -> Vec<u8> {
    let count = wide.len() as f64;
    let mean = wide.iter().map(|&luma| f64::from(luma)).sum::<f64>() / count;
    let variance = wide
        .iter()
        .map(|&luma| (f64::from(luma) - mean).powi(2))
        .sum::<f64>()
        / count;
    let (mean, std) = (mean as f32, (variance.sqrt() as f32).max(MIN_STD));
    wide.iter()
        .map(|&luma| {
            ((f32::from(luma) - mean) / std * NORMAL_STD + NORMAL_MEAN)
                .clamp(0.0, 255.0)
                .round() as u8
        })
        .collect()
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

/// The most recent `RING_FRAMES` sender frames, normalised.
pub struct References {
    frames: Vec<u8>,
    end: u64,
    profile: Profile,
}

impl Default for References {
    fn default() -> Self {
        Self::with_profile(Profile::WIDE)
    }
}

impl References {
    #[must_use]
    pub fn with_profile(profile: Profile) -> Self {
        Self {
            frames: Vec::new(),
            end: 0,
            profile,
        }
    }

    #[must_use]
    pub fn profile(&self) -> Profile {
        self.profile
    }

    pub(crate) fn descriptor(&self, index: u64) -> Option<&[u8]> {
        i64::try_from(index)
            .ok()
            .filter(|&index| self.contains(index))
            .map(|_| self.get(index))
    }

    /// A frame the sender sent. Indices are consecutive, starting at 0.
    ///
    /// # Panics
    /// When `wide` is not `WIDE_WIDTH` x `WIDE_HEIGHT` bytes.
    pub fn insert(&mut self, index: u64, wide: &[u8]) {
        let len = self.profile.len;
        self.profile.assert_len(wide);
        let slot = index as usize % RING_FRAMES;
        if self.frames.len() < (slot + 1) * len {
            self.frames.resize((slot + 1) * len, 0);
        }
        self.frames[slot * len..(slot + 1) * len].copy_from_slice(&self.profile.prepared(wide));
        self.end = index + 1;
    }

    fn get(&self, index: u64) -> &[u8] {
        let slot = index as usize % RING_FRAMES;
        let len = self.profile.len;
        &self.frames[slot * len..(slot + 1) * len]
    }

    fn range(&self) -> (u64, u64) {
        (self.end.saturating_sub(RING_FRAMES as u64), self.end)
    }

    fn len(&self) -> usize {
        let (first, end) = self.range();
        (end - first) as usize
    }

    fn contains(&self, index: i64) -> bool {
        let (first, end) = self.range();
        u64::try_from(index).is_ok_and(|index| (first..end).contains(&index))
    }

    /// The sender index the first viewer frame is most likely to have, taking as many viewer
    /// frames as there are references as consecutive, the mean cost per frame there, and the best
    /// mean cost at least 3 offsets away.
    #[allow(clippy::cast_precision_loss)]
    fn find_offset(&self, waiting: &VecDeque<(i64, Vec<u8>)>) -> (u64, f64, f64) {
        let block = waiting.len().min(self.len());
        let (first, end) = self.range();
        let mut totals = vec![0.0; (end - first) as usize - block + 1];
        for (position, index) in (first..end).enumerate() {
            let reference = self.get(index);
            for (frame, (_, viewer)) in waiting.iter().take(block).enumerate() {
                if let Some(total) = position
                    .checked_sub(frame)
                    .and_then(|offset| totals.get_mut(offset))
                {
                    *total += mean_square_difference(reference, viewer);
                }
            }
        }
        let (offset, total) = totals
            .iter()
            .copied()
            .enumerate()
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .unwrap_or((0, f64::INFINITY));
        let second = totals
            .iter()
            .enumerate()
            .filter(|(other, _)| other.abs_diff(offset) >= 3)
            .map(|(_, &total)| total)
            .fold(f64::INFINITY, f64::min);
        (
            first + offset as u64,
            total / block as f64,
            second / block as f64,
        )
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
}

impl Tracker {
    fn new(start: u64) -> Self {
        Self {
            next_base: start as i64 - WINDOW_BEFORE,
            previous: None,
            steps: VecDeque::new(),
            minima: VecDeque::new(),
            off: Vec::new(),
        }
    }

    fn scale(&self, min_scale: f64) -> f64 {
        median(&self.minima).max(min_scale)
    }

    fn is_lost(&self) -> bool {
        self.off.len() >= START_FRAMES
    }

    fn replay(
        &mut self,
        frames: &VecDeque<(i64, Vec<u8>)>,
        references: &References,
    ) -> Vec<(i64, u64)> {
        let decided = frames
            .iter()
            .filter_map(|(tag, viewer)| self.step(*tag, references, viewer))
            .collect();
        self.off.clear();
        decided
    }

    /// A tracker at `start` that keeps this one's scale, and the pairs of every step older than
    /// the `START_FRAMES` newest, which are dropped.
    fn jump_to(mut self, start: u64) -> (Self, Vec<(i64, u64)>) {
        let decided = self.drain(START_FRAMES);
        let mut next = Self::new(start);
        next.minima = self.minima;
        (next, decided)
    }

    fn step(&mut self, tag: i64, references: &References, viewer: &[u8]) -> Option<(i64, u64)> {
        let base = self.next_base;
        let mut costs = [f64::INFINITY; WINDOW];
        for (offset, cost) in costs.iter_mut().enumerate() {
            let index = base + offset as i64;
            if references.contains(index) {
                *cost = mean_square_difference(references.get(index as u64), viewer);
            }
        }

        let minimum = costs.iter().copied().fold(f64::INFINITY, f64::min);
        if minimum.is_finite() {
            self.minima.push_back(minimum);
        }
        let scale = self.scale(references.profile.min_scale);
        let uninformative = minimum > references.profile.lost_cost;
        let emission = costs.map(|cost| {
            if !minimum.is_finite() || (uninformative && cost.is_finite()) {
                0.0
            } else {
                (cost - minimum) / scale
            }
        });

        let mut delta = emission;
        let mut back = [0; WINDOW];
        if let Some((previous_base, previous)) = self.previous {
            for (to, delta) in delta.iter_mut().enumerate() {
                let (best, from) = (0..WINDOW)
                    .map(|from| {
                        let distance = (base + to as i64) - (previous_base + from as i64);
                        (previous[from] + transition_penalty(distance), from)
                    })
                    .min_by(|a, b| a.0.total_cmp(&b.0))
                    .expect("a window state");
                *delta += best;
                back[to] = from as u8;
            }
        }

        let preferred = argmin(&delta);
        let cost = costs[preferred];
        if cost.is_finite() && cost > (LOST_FACTOR * scale).min(references.profile.lost_cost) {
            self.off.push(minimum);
            self.minima.pop_back();
        } else {
            self.off.clear();
            if self.minima.len() > MEDIAN_FRAMES {
                self.minima.pop_front();
            }
        }

        self.next_base = base + preferred as i64 + 1 - WINDOW_BEFORE;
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
            let index = step.base + state as i64;
            if after.is_some_and(|after| after != index + 1) {
                first = position + 1;
                break;
            }
            after = Some(index);
            state = usize::from(step.back[state]);
        }
        self.steps.drain(..first);
    }

    fn provisional(&self, lag: usize) -> Option<(i64, u64)> {
        let (_, delta) = self.previous.as_ref()?;
        let step = self.steps.get(self.steps.len().checked_sub(lag + 1)?)?;
        let state = self
            .steps
            .iter()
            .rev()
            .take(lag)
            .fold(argmin(delta), |state, step| usize::from(step.back[state]));
        Some((step.tag, u64::try_from(step.base + state as i64).ok()?))
    }

    fn drain(&mut self, keep: usize) -> Vec<(i64, u64)> {
        let mut decided = Vec::with_capacity(self.steps.len().saturating_sub(keep));
        while self.steps.len() > keep {
            decided.push(self.decide());
        }
        decided
    }

    fn decide(&mut self) -> (i64, u64) {
        let delta = self.previous.map_or([0.0; WINDOW], |(_, delta)| delta);
        let mut state = argmin(&delta);
        for step in self.steps.iter().skip(1).rev() {
            state = usize::from(step.back[state]);
        }
        let first = self.steps.pop_front().expect("a step to decide");
        (
            first.tag,
            u64::try_from(first.base + state as i64).unwrap_or(0),
        )
    }
}

fn transition_penalty(distance: i64) -> f64 {
    match distance {
        1 => 0.0,
        0 => REPEAT_PENALTY,
        2.. => DROP_PENALTY + PER_MORE_DROPPED_PENALTY * (distance - 2) as f64,
        _ => BACKWARD_PENALTY,
    }
}

fn argmin(values: &[f64]) -> usize {
    values
        .iter()
        .enumerate()
        .min_by(|a, b| a.1.total_cmp(b.1))
        .map_or(0, |(index, _)| index)
}

fn median(values: &VecDeque<f64>) -> f64 {
    let mut sorted: Vec<f64> = values.iter().copied().collect();
    sorted.sort_by(f64::total_cmp);
    match sorted.len() {
        0 => 0.0,
        n if n % 2 == 1 => sorted[n / 2],
        n => (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn picture(index: u64) -> Vec<u8> {
        let mut state = index.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
        (0..WIDE_LEN)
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
        let mut references = References::default();
        for index in 0..count {
            references.insert(index, &picture(index));
        }
        references
    }

    fn decode(references: &References, viewer: &[u64]) -> Vec<u64> {
        let mut matcher = FrameMatcher::default();
        let mut decided: Vec<(i64, u64)> = viewer
            .iter()
            .enumerate()
            .flat_map(|(frame, &index)| matcher.observe(references, &noisy(index), frame as i64))
            .collect();
        decided.extend(matcher.finish(references));
        let numbers: Vec<i64> = decided.iter().map(|&(frame, _)| frame).collect();
        assert_eq!(numbers, (0..viewer.len() as i64).collect::<Vec<_>>());
        decided.into_iter().map(|(_, index)| index).collect()
    }

    #[test]
    fn consecutive_frames_give_consecutive_indices() {
        let viewer: Vec<u64> = (0..150).collect();
        assert_eq!(decode(&references(200), &viewer), viewer);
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
    fn a_viewer_with_no_references_yields_nothing() {
        let references = References::default();
        let mut matcher = FrameMatcher::default();
        let mut decided: Vec<(i64, u64)> = (0..100)
            .flat_map(|index| matcher.observe(&references, &noisy(index as u64), index))
            .collect();
        decided.extend(matcher.finish(&references));
        assert_eq!(decided, vec![]);
    }

    #[test]
    fn frames_seen_before_the_references_are_absent_from_the_pairs() {
        let mut references = References::default();
        let mut matcher = FrameMatcher::default();
        let mut decided: Vec<(i64, u64)> = (0..50)
            .flat_map(|index| matcher.observe(&references, &noisy(index as u64), index))
            .collect();
        for index in 0..200 {
            references.insert(index, &picture(index));
        }
        decided.extend(
            (50..150).flat_map(|index| matcher.observe(&references, &noisy(index as u64), index)),
        );
        decided.extend(matcher.finish(&references));

        let expected: Vec<(i64, u64)> = (21..150).map(|index| (index, index as u64)).collect();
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
        let mut matcher = FrameMatcher::default();
        let counts: Vec<usize> = (0..65)
            .map(|index| {
                matcher
                    .observe(&references, &noisy(index as u64), index)
                    .len()
            })
            .collect();
        assert_eq!(counts.iter().take(60).sum::<usize>(), 0);
        assert_eq!(counts.iter().skip(60).sum::<usize>(), 5);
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

    #[test]
    fn single_drops_and_repeats_never_resync() {
        let mut viewer: Vec<u64> = (0..600).filter(|index| index % 97 != 50).collect();
        for position in [450, 300, 150] {
            viewer.insert(position, viewer[position]);
        }
        assert_eq!(decode(&references(700), &viewer), viewer);
    }

    #[test]
    fn still_content_gets_a_pair_per_frame_without_a_descent() {
        let mut references = References::default();
        for index in 0..400 {
            references.insert(index, &picture(0));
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

    #[test]
    #[should_panic(expected = "expected a 128x72 thumbnail")]
    fn a_thumbnail_of_another_size_panics() {
        FrameMatcher::default().observe(&References::default(), &[0; 10], 0);
    }

    fn descriptor(index: u64) -> Vec<u8> {
        let mut state = index.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
        (0..64)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                (state >> 32) as u8
            })
            .collect()
    }

    fn audio_references(descriptors: &[Vec<u8>]) -> References {
        let mut references = References::with_profile(Profile::audio(64));
        for (index, descriptor) in descriptors.iter().enumerate() {
            references.insert(index as u64, descriptor);
        }
        references
    }

    fn decode_audio(references: &References, viewer: &[Vec<u8>]) -> Vec<(i64, u64)> {
        let mut matcher = FrameMatcher::default();
        let mut decided: Vec<(i64, u64)> = viewer
            .iter()
            .enumerate()
            .flat_map(|(frame, descriptor)| matcher.observe(references, descriptor, frame as i64))
            .collect();
        decided.extend(matcher.finish(references));
        decided
    }

    fn distinct(indices: impl Iterator<Item = u64>) -> Vec<Vec<u8>> {
        indices.map(descriptor).collect()
    }

    #[test]
    fn audio_consecutive_descriptors_give_consecutive_indices() {
        let references = audio_references(&distinct(0..300));
        let viewer = distinct(100..250);
        let indices: Vec<u64> = decode_audio(&references, &viewer)
            .into_iter()
            .map(|(_, index)| index)
            .collect();
        assert_eq!(indices, (100..250).collect::<Vec<_>>());
    }

    #[test]
    fn audio_a_dropped_descriptor_shows_as_a_step_of_two() {
        let references = audio_references(&distinct(0..200));
        let kept: Vec<u64> = (0..150).filter(|&index| index != 70).collect();
        let decided = decode_audio(&references, &distinct(kept.iter().copied()));
        let indices: Vec<u64> = decided.into_iter().map(|(_, index)| index).collect();
        assert_eq!(indices, kept);
    }

    #[test]
    fn audio_flat_references_never_start() {
        let flat = vec![vec![128; 64]; 200];
        let references = audio_references(&flat);
        let mut matcher = FrameMatcher::default();
        for (frame, descriptor) in flat.iter().enumerate() {
            assert_eq!(
                matcher.observe(&references, descriptor, frame as i64),
                vec![]
            );
        }
        assert_eq!(matcher.finish(&references), vec![]);
    }

    #[test]
    fn audio_a_flat_stretch_between_distinct_parts_keeps_their_indices_exact() {
        let stream: Vec<Vec<u8>> = distinct(0..200)
            .into_iter()
            .chain(vec![vec![128; 64]; 100])
            .chain(distinct(300..500))
            .collect();
        let decided = decode_audio(&audio_references(&stream), &stream);
        assert_eq!(decided.len(), stream.len());
        let indices: Vec<u64> = decided.into_iter().map(|(_, index)| index).collect();
        assert_eq!(indices[..200], (0..200).collect::<Vec<_>>()[..]);
        assert_eq!(indices[300..], (300..500).collect::<Vec<_>>()[..]);
        assert_eq!(descents(&indices), 0);
    }

    #[test]
    fn audio_descriptor_is_available_only_inside_the_ring() {
        let references = audio_references(&distinct(0..10));
        assert_eq!(references.descriptor(3), Some(&descriptor(3)[..]));
        assert_eq!(references.descriptor(10), None);
    }

    fn unrelated(count: u64) -> Vec<Vec<u8>> {
        distinct(50_000..50_000 + count)
    }

    fn indices(decided: Vec<(i64, u64)>) -> Vec<u64> {
        decided.into_iter().map(|(_, index)| index).collect()
    }

    #[test]
    fn audio_a_repeat_with_references_far_ahead_is_followed() {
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
    fn audio_junk_before_the_content_with_references_far_ahead_is_recovered() {
        let references = audio_references(&distinct(0..700));
        let viewer: Vec<Vec<u8>> = unrelated(5).into_iter().chain(distinct(100..400)).collect();
        let decided = indices(decode_audio(&references, &viewer));
        assert_eq!(decided.len(), viewer.len());
        let tail = viewer.len() - 100;
        assert_eq!(decided[tail..], (300..400).collect::<Vec<_>>()[..]);
    }

    #[test]
    fn audio_a_start_with_a_pause_in_the_first_block_and_references_far_ahead() {
        let stream: Vec<Vec<u8>> = distinct(0..100)
            .into_iter()
            .chain(vec![vec![128; 64]; 15])
            .chain(distinct(115..600))
            .collect();
        let references = audio_references(&stream);
        let viewer = &stream[90..300];
        let decided = indices(decode_audio(&references, viewer));
        assert_eq!(decided.len(), viewer.len());
        let tail = viewer.len() - 100;
        assert_eq!(decided[tail..], (200..300).collect::<Vec<_>>()[..]);
    }

    #[test]
    fn audio_provisional_pairs_come_long_before_the_decisions() {
        let references = audio_references(&distinct(0..300));
        let mut matcher = FrameMatcher::default();
        let mut decided = Vec::new();
        for (frame, descriptor) in distinct(100..140).iter().enumerate() {
            decided.extend(matcher.observe(&references, descriptor, frame as i64));
        }
        assert_eq!(decided, vec![]);
        assert_eq!(matcher.provisional(8), Some((31, 131)));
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
    fn audio_a_flat_block_does_not_start_when_another_flat_stretch_exists() {
        let mut slightly_off = vec![128; 64];
        slightly_off[0] = 129;
        let references = audio_references(&flat_between_distinct(vec![128; 64], slightly_off));
        assert_eq!(decode_audio(&references, &vec![vec![128; 64]; 30]), vec![]);
    }

    #[test]
    fn audio_a_flat_block_does_not_resync_onto_a_pause() {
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
    fn audio_a_stall_inside_the_first_block_leaves_the_frames_before_it_without_a_pair() {
        let references = audio_references(&distinct(0..300));
        let viewer: Vec<Vec<u8>> = distinct(100..116)
            .into_iter()
            .chain(distinct(115..250))
            .collect();
        let indices = indices(decode_audio(&references, &viewer));
        assert!(indices.windows(2).all(|pair| pair[1] == pair[0] + 1));
        assert_eq!(indices.last(), Some(&249));
    }
}
