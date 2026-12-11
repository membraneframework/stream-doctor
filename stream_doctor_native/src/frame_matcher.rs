//! Finds, for each frame a viewer received, the index of the frame the sender sent. Both sides
//! describe their frames with the wide thumbnail.
//!
//! The thumbnails are normalised, compared by mean squared difference and decoded with a Viterbi
//! search that prefers the next frame over a repeated or a dropped one.

use crate::wide_thumbnail::{WIDE_HEIGHT, WIDE_WIDTH};
use std::collections::VecDeque;

const WIDE_LEN: usize = WIDE_WIDTH * WIDE_HEIGHT;
const RING_FRAMES: usize = 2048;
const START_FRAMES: usize = 30;
const WINDOW: usize = 33;
const WINDOW_BEFORE: i64 = 16;
const LAG_FRAMES: usize = 60;
const MEDIAN_FRAMES: usize = 61;
const MIN_SCALE: f64 = 1e-6;
const LOST_FACTOR: f64 = 4.0;
const REPEAT_PENALTY: f64 = 4.0;
const DROP_PENALTY: f64 = 0.25;
const PER_MORE_DROPPED_PENALTY: f64 = 0.0625;
const BACKWARD_PENALTY: f64 = 1e6;
const NORMAL_MEAN: f32 = 128.0;
const NORMAL_STD: f32 = 40.0;
const MIN_STD: f32 = 1e-3;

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
        assert_wide(wide);
        let viewer = normalised(wide);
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
        let (offset, _) = references.find_offset(&self.waiting);
        let mut tracker = Tracker::new(offset);
        let decided = tracker.replay(&self.waiting, references);
        self.tracker = Some(tracker);
        decided
    }

    #[allow(clippy::cast_precision_loss)]
    fn resync(&mut self, references: &References) -> Vec<(i64, u64)> {
        let Some(mut old) = self.tracker.take() else {
            return Vec::new();
        };
        let (offset, cost) = references.find_offset(&self.waiting);
        let off_mean = old.off.iter().sum::<f64>() / old.off.len() as f64;
        if cost * LOST_FACTOR < off_mean {
            let (mut tracker, mut decided) = old.jump_to(offset);
            decided.extend(tracker.replay(&self.waiting, references));
            self.tracker = Some(tracker);
            decided
        } else {
            old.minima = std::mem::take(&mut old.off).into();
            self.tracker = Some(old);
            Vec::new()
        }
    }
}

fn assert_wide(wide: &[u8]) {
    assert_eq!(
        wide.len(),
        WIDE_LEN,
        "expected a {WIDE_WIDTH}x{WIDE_HEIGHT} thumbnail ({WIDE_LEN} bytes), got {} bytes",
        wide.len()
    );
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
    sum as f64 / WIDE_LEN as f64
}

/// The most recent `RING_FRAMES` sender frames, normalised.
#[derive(Default)]
pub struct References {
    frames: Vec<u8>,
    end: u64,
}

impl References {
    /// A frame the sender sent. Indices are consecutive, starting at 0.
    ///
    /// # Panics
    /// When `wide` is not `WIDE_WIDTH` x `WIDE_HEIGHT` bytes.
    pub fn insert(&mut self, index: u64, wide: &[u8]) {
        assert_wide(wide);
        let slot = index as usize % RING_FRAMES;
        if self.frames.len() < (slot + 1) * WIDE_LEN {
            self.frames.resize((slot + 1) * WIDE_LEN, 0);
        }
        self.frames[slot * WIDE_LEN..(slot + 1) * WIDE_LEN].copy_from_slice(&normalised(wide));
        self.end = index + 1;
    }

    fn get(&self, index: u64) -> &[u8] {
        let slot = index as usize % RING_FRAMES;
        &self.frames[slot * WIDE_LEN..(slot + 1) * WIDE_LEN]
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
    /// frames as there are references as consecutive, and the mean cost per frame there.
    #[allow(clippy::cast_precision_loss)]
    fn find_offset(&self, waiting: &VecDeque<(i64, Vec<u8>)>) -> (u64, f64) {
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
            .into_iter()
            .enumerate()
            .min_by(|a, b| a.1.total_cmp(&b.1))
            .unwrap_or((0, f64::INFINITY));
        (first + offset as u64, total / block as f64)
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

    fn scale(&self) -> f64 {
        median(&self.minima).max(MIN_SCALE)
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
        let scale = self.scale();
        let emission = costs.map(|cost| {
            if minimum.is_finite() {
                (cost - minimum) / scale
            } else {
                0.0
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
        if cost.is_finite() && cost > LOST_FACTOR * scale {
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
    fn the_start_is_found_after_the_ring_wraps() {
        let viewer: Vec<u64> = (2500..2900).collect();
        assert_eq!(decode(&references(3000), &viewer), viewer);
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
}
