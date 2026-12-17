//! An audio marker made of `SYMBOL_MS` long symbols. Every symbol mixes a reference tone that is
//! always on and gives the decoder a level to compare against, `GROUPS` groups of `GROUP_TONES`
//! tones with exactly one tone on in each, and a ramp: a tone that climbs steadily for
//! `RAMP_SYMBOLS` symbols and then starts again.
//!
//! Which tone of a group is on is a digit. The first `DATA_GROUPS` digits are the symbol number
//! with the highest digit first, the rest are the check digits of a Hamming code over GF(4), so
//! any two symbols differ in at least three groups. The symbol number wraps at `MAX_SYMBOL`.
//!
//! The decoder runs a Goertzel filter over the inner two thirds of the window, which makes it
//! tolerant to a few ms of misalignment. A codec changes how loud a tone is much more than which
//! tone of a group is the loudest, so every tone only gets a confidence, how far its power sits
//! from `REF_FLOOR` of the reference tone's, and the symbol number whose tones fit the
//! confidences best wins, as long as it leads the runner-up by `MIN_LEAD`. The reference tone
//! itself has to clearly beat the guard bins `GUARD_OFFSET` Hz on either side of it, so that
//! ordinary audio is not taken for a marker.
//!
//! The tones say which symbol a window holds, the pitch of the ramp says where exactly in the
//! window that symbol starts.
//!
//! Buffers are mono, signed 16-bit little-endian PCM passed as raw bytes. Lengths and offsets in
//! the API are counted in bytes unless said otherwise.

use crate::DecodingError;
use std::{
    f64::consts::PI,
    iter,
    ops::{Deref, DerefMut},
};

const SYMBOL_MS: u32 = 90;

const GROUPS: usize = 8;
const GROUP_TONES: usize = 4;
const DATA_GROUPS: usize = 5;
const MAX_SYMBOL: u32 = (GROUP_TONES as u32).pow(DATA_GROUPS as u32);

const REFERENCE_FREQ: u32 = 500;
const FIRST_TONE_FREQ: u32 = 1600;
const TONE_SPACING: u32 = 150;

const RAMP_START: f64 = 800.0;
const RAMP_SPAN: f64 = 600.0;
const RAMP_SYMBOLS: u32 = 8;
const RAMP_GAIN: f64 = 2.0;
const RAMP_SEARCH_STEPS: u32 = 16;

/// Multiplication in GF(4), where addition is xor.
const GF4_PRODUCTS: [[u8; GROUP_TONES]; GROUP_TONES] =
    [[0, 0, 0, 0], [0, 1, 2, 3], [0, 2, 3, 1], [0, 3, 1, 2]];
/// Each row weighs the data digits into one check digit.
const CHECK_ROWS: [[u8; DATA_GROUPS]; GROUPS - DATA_GROUPS] =
    [[1, 1, 0, 1, 1], [1, 0, 1, 1, 2], [0, 1, 1, 1, 3]];

const AMPLITUDE: f64 = 3000.0;
const SOURCE_GAIN: f64 = 0.5;

const GUARD_OFFSET: u32 = 100;
const LOCAL_CONTRAST: f64 = 8.0;
const REF_FLOOR: f64 = 0.05;

const MAX_CONFIDENCE: f64 = 3.0;
const MIN_LEAD: f64 = 1.0;

const MIN_SCORE: u32 = 10;
const SCAN_SYMBOLS: u32 = 6;
const BYTES_PER_SAMPLE: u32 = 2;

/// The digit of every group, so the tone that is on in it.
type Codeword = [u8; GROUPS];

#[derive(Debug, PartialEq)]
pub struct Tone {
    sample_rate: u32,
    symbol_length: u32,
    codewords: Vec<Codeword>,
}

struct Reading {
    symbol_number: u32,
    corrected: bool,
}

/// Mutable mono PCM with signed 16-bit little-endian samples, as raw bytes.
pub struct S16leMut<'a>(pub &'a mut [u8]);

impl<'a> Deref for S16leMut<'a> {
    type Target = [u8];

    fn deref(&self) -> &Self::Target {
        self.0
    }
}

impl<'a> DerefMut for S16leMut<'a> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        self.0
    }
}

/// Mono PCM with signed 16-bit little-endian samples, as raw bytes.
#[derive(Clone, Copy)]
pub struct S16le<'a>(pub &'a [u8]);

impl<'a> Deref for S16le<'a> {
    type Target = [u8];

    fn deref(&self) -> &Self::Target {
        self.0
    }
}

impl Tone {
    #[must_use]
    pub fn new(sample_rate: u32) -> Self {
        Tone {
            sample_rate,
            symbol_length: (sample_rate * SYMBOL_MS) / 1000,
            codewords: (0..MAX_SYMBOL).map(codeword).collect(),
        }
    }

    #[must_use]
    pub fn symbol_bytes(&self) -> u32 {
        self.symbol_length * BYTES_PER_SAMPLE
    }

    pub fn encode<'a>(&self, mut samples: S16leMut<'a>, symbol_number: u32) {
        self.check_window_size(samples.len());
        let samples = samples.as_chunks_mut::<2>().0;
        let sample_rate = f64::from(self.sample_rate);
        let codeword = self.codewords[(symbol_number % MAX_SYMBOL) as usize];
        let active_freqs: Vec<f64> = iter::once(REFERENCE_FREQ)
            .chain((0..GROUPS).map(|group| tone_freq(group, codeword[group])))
            .map(|freq| 2.0 * PI * f64::from(freq) / sample_rate)
            .collect();
        let ramp_position = (symbol_number % RAMP_SYMBOLS) * self.symbol_length;

        for (i, sample) in samples.iter_mut().enumerate() {
            let ramp_time = f64::from(ramp_position + i as u32) / sample_rate;
            let ramp =
                f64::sin(2.0 * PI * (RAMP_START + self.ramp_rate() * ramp_time / 2.0) * ramp_time);
            let tone = ((active_freqs
                .iter()
                .map(|freq| f64::sin(freq * i as f64))
                .sum::<f64>()
                + RAMP_GAIN * ramp)
                * AMPLITUDE)
                .round();

            let mixed = (f64::from(i16::from_le_bytes(*sample)) * SOURCE_GAIN + tone)
                .clamp(f64::from(i16::MIN), f64::from(i16::MAX)) as i16;
            *sample = mixed.to_le_bytes();
        }
    }

    /// Finds the byte offset at which the symbols in `samples` start.
    ///
    /// # Errors
    /// Fails with `MarkersNotFound` when no offset decodes enough consecutive symbols.
    pub fn find_alignment(&self, samples: S16le) -> Result<u32, DecodingError> {
        let min_bytes = ((SCAN_SYMBOLS + 1) * self.symbol_bytes()) as usize;
        assert!(
            samples.len() >= min_bytes,
            "expected at least {} bytes, got {}",
            min_bytes,
            samples.len()
        );
        let step = (self.symbol_length / 16).max(1) as usize;

        let mut scores: Vec<(u32, u32)> = (0..self.symbol_length)
            .step_by(step)
            .map(|offset| (offset, self.alignment_score(samples, offset)))
            .collect();

        let best_score = scores
            .iter()
            .filter(|(_, score)| *score >= MIN_SCORE)
            .max_by_key(|(_, score)| score)
            .map(|&(_, score)| score);

        match best_score {
            None => Err(DecodingError::MarkersNotFound),
            Some(best_score) => Ok(plateau_center(&mut scores, best_score) * BYTES_PER_SAMPLE),
        }
    }

    fn check_window_size(&self, bytes: usize) {
        assert_eq!(
            bytes,
            self.symbol_bytes() as usize,
            "expected a window of {} bytes, got {}",
            self.symbol_bytes(),
            bytes
        );
    }

    fn alignment_score(&self, samples: S16le, offset: u32) -> u32 {
        // A window that straddles two symbols can still be corrected into a number, so only clean readings count here.
        let results: Vec<Option<u32>> = samples[(offset * BYTES_PER_SAMPLE) as usize..]
            .chunks_exact(self.symbol_bytes() as usize)
            .take(SCAN_SYMBOLS as usize)
            .map(|window| match self.read(S16le(window)) {
                Ok(reading) if !reading.corrected => Some(reading.symbol_number),
                _ => None,
            })
            .collect();

        let clean_score = results.iter().flatten().count() as u32;

        let sequence_score = results
            .windows(2)
            .filter(|pair| match pair {
                [Some(a), Some(b)] => (*a + 1) % MAX_SYMBOL == *b,
                _ => false,
            })
            .count() as u32;

        clean_score + 2 * sequence_score
    }

    /// Decodes the symbol carried by one symbol-length window of samples.
    ///
    /// # Errors
    /// Fails with `MarkersNotFound` when the reference tone is missing,
    /// or `ParityMismatch` when no symbol number fits the tones clearly better than the rest.
    pub fn decode(&self, window: S16le) -> Result<u32, DecodingError> {
        self.read(window).map(|reading| reading.symbol_number)
    }

    /// Tells how many samples after the start of `window` the symbol `symbol_number` really
    /// starts, negative when it starts before the window. `None` means that the ramp is not
    /// within half a symbol of where that symbol number puts it.
    #[must_use]
    pub fn offset(&self, window: S16le, symbol_number: u32) -> Option<i32> {
        self.check_window_size(window.len());
        let inner = self.inner(window);
        let sample_rate = f64::from(self.sample_rate);
        let ramp_rate = self.ramp_rate();
        // Undoing the climb turns the ramp into a steady tone, which the whole window can then locate.
        let steady: Vec<(f64, f64)> = inner
            .iter()
            .enumerate()
            .map(|(i, &sample)| {
                let time = (i as f64 - inner.len() as f64 / 2.0) / sample_rate;
                let hann = 0.5 - 0.5 * f64::cos(2.0 * PI * i as f64 / inner.len() as f64);
                let (sin, cos) = (PI * ramp_rate * time * time).sin_cos();
                let sample = f64::from(sample) * hann;
                (sample * cos, -sample * sin)
            })
            .collect();
        let power = |freq: f64| {
            let (sin, cos) = (2.0 * PI * freq / sample_rate).sin_cos();
            let (mut re, mut im, mut turn) = (0.0, 0.0, (1.0, 0.0));
            for &(steady_re, steady_im) in &steady {
                re += steady_re * turn.0 + steady_im * turn.1;
                im += steady_im * turn.0 - steady_re * turn.1;
                turn = (turn.0 * cos - turn.1 * sin, turn.0 * sin + turn.1 * cos);
            }
            re * re + im * im
        };

        let ramp_position = (symbol_number % RAMP_SYMBOLS) * self.symbol_length;
        let expected = RAMP_START
            + ramp_rate * f64::from(ramp_position + self.symbol_length / 2) / sample_rate;
        let reach = ramp_rate * f64::from(self.symbol_length) / sample_rate / 2.0;
        let step = 2.0 * reach / f64::from(RAMP_SEARCH_STEPS);
        let coarse = (0..=RAMP_SEARCH_STEPS)
            .max_by(|&a, &b| {
                let freq = |i| expected - reach + step * f64::from(i);
                power(freq(a)).total_cmp(&power(freq(b)))
            })
            .filter(|&loudest| loudest != 0 && loudest != RAMP_SEARCH_STEPS)?;

        let centre = expected - reach + step * f64::from(coarse);
        // The Hann window leaves a steady tone a quarter of its power.
        let floor = REF_FLOOR * goertzel_power(&inner, REFERENCE_FREQ, self.sample_rate) / 4.0;
        if power(centre) < floor {
            return None;
        }
        let (mut low, mut high) = (centre - step, centre + step);
        for _ in 0..30 {
            let (lower, upper) = (low + (high - low) / 3.0, high - (high - low) / 3.0);
            if power(lower) < power(upper) {
                low = lower;
            } else {
                high = upper;
            }
        }
        Some(((expected - (low + high) / 2.0) / ramp_rate * sample_rate).round() as i32)
    }

    fn read(&self, window: S16le) -> Result<Reading, DecodingError> {
        self.check_window_size(window.len());
        let samples = self.inner(window);
        let power = |freq| goertzel_power(&samples, freq, self.sample_rate);

        let ref_power = power(REFERENCE_FREQ);
        let ref_noise =
            power(REFERENCE_FREQ - GUARD_OFFSET).max(power(REFERENCE_FREQ + GUARD_OFFSET));
        if ref_power < LOCAL_CONTRAST * ref_noise.max(1.0e-9) {
            return Err(DecodingError::MarkersNotFound);
        }

        let confidences: Vec<[f64; GROUP_TONES]> = (0..GROUPS)
            .map(|group| {
                [0, 1, 2, 3].map(|digit| {
                    (power(tone_freq(group, digit)) / (REF_FLOOR * ref_power))
                        .ln()
                        .clamp(-MAX_CONFIDENCE, MAX_CONFIDENCE)
                })
            })
            .collect();

        let (mut symbol_number, mut best, mut runner_up) = (0, f64::MIN, f64::MIN);
        for (number, codeword) in self.codewords.iter().enumerate() {
            let score: f64 = confidences
                .iter()
                .zip(codeword)
                .map(|(group, &digit)| group[digit as usize])
                .sum();
            if score > best {
                (symbol_number, runner_up, best) = (number, best, score);
            } else if score > runner_up {
                runner_up = score;
            }
        }
        if best - runner_up < MIN_LEAD {
            return Err(DecodingError::ParityMismatch);
        }

        let loudest = confidences.iter().map(|group| {
            (0..GROUP_TONES as u8)
                .max_by(|&a, &b| group[a as usize].total_cmp(&group[b as usize]))
                .unwrap()
        });
        Ok(Reading {
            symbol_number: symbol_number as u32,
            corrected: !loudest.eq(self.codewords[symbol_number]),
        })
    }

    fn inner(&self, window: S16le) -> Vec<i16> {
        let window = window.as_chunks::<2>().0;
        let margin = window.len() / 6;
        window[margin..window.len() - margin]
            .iter()
            .map(|bytes| i16::from_le_bytes(*bytes))
            .collect()
    }

    /// How fast the ramp climbs, in Hz per second.
    fn ramp_rate(&self) -> f64 {
        RAMP_SPAN * f64::from(self.sample_rate) / f64::from(RAMP_SYMBOLS * self.symbol_length)
    }
}

fn tone_freq(group: usize, digit: u8) -> u32 {
    FIRST_TONE_FREQ + TONE_SPACING * (group * GROUP_TONES + digit as usize) as u32
}

fn codeword(symbol_number: u32) -> Codeword {
    let mut codeword = [0; GROUPS];
    for (i, digit) in codeword[..DATA_GROUPS].iter_mut().enumerate() {
        let place = (GROUP_TONES as u32).pow((DATA_GROUPS - 1 - i) as u32);
        *digit = (symbol_number / place % GROUP_TONES as u32) as u8;
    }
    for (i, row) in CHECK_ROWS.iter().enumerate() {
        codeword[DATA_GROUPS + i] = (0..DATA_GROUPS).fold(0, |check, data| {
            check ^ GF4_PRODUCTS[row[data] as usize][codeword[data] as usize]
        });
    }
    codeword
}

#[must_use]
pub const fn max_symbol() -> u32 {
    MAX_SYMBOL
}

#[must_use]
pub const fn symbol_ms() -> u32 {
    SYMBOL_MS
}

#[must_use]
pub const fn scan_symbols() -> u32 {
    SCAN_SYMBOLS
}

fn plateau_center(scores: &mut [(u32, u32)], best_score_value: u32) -> u32 {
    let is_best = |&(_, score_value): &(u32, u32)| score_value == best_score_value;
    let rotation = scores.iter().position(|score| !is_best(score)).unwrap_or(0);
    scores.rotate_left(rotation);
    let plateau = scores
        .chunk_by(|a, b| is_best(a) == is_best(b))
        .filter(|run| is_best(&run[0]))
        .max_by_key(|run| run.len())
        .unwrap();

    plateau[plateau.len() / 2].0
}

fn goertzel_power(samples: &[i16], freq: u32, sample_rate: u32) -> f64 {
    let n = samples.len() as f64;
    let k = (f64::from(freq) * n / f64::from(sample_rate)).round();
    let omega = 2.0 * PI * k / n;
    let coeff = 2.0 * f64::cos(omega);
    let (s1, s2) = samples.iter().fold((0.0, 0.0), |(s1, s2), &sample| {
        (f64::from(sample) + coeff * s1 - s2, s1)
    });
    s1 * s1 + s2 * s2 - coeff * s1 * s2
}

#[cfg(test)]
mod tests {
    use super::*;

    fn symbols(tone: &Tone, numbers: impl Iterator<Item = u32>) -> Vec<u8> {
        numbers
            .flat_map(|number| {
                let mut samples = vec![0u8; tone.symbol_bytes() as usize];
                tone.encode(S16leMut(&mut samples), number);
                samples
            })
            .collect()
    }

    fn add_sines(samples: &mut [u8], sines: &[(f64, u32)]) {
        for (i, sample) in samples.as_chunks_mut::<2>().0.iter_mut().enumerate() {
            let added: f64 = sines
                .iter()
                .map(|(gain, freq)| {
                    gain * AMPLITUDE * f64::sin(2.0 * PI * f64::from(*freq) * i as f64 / 48_000.0)
                })
                .sum();
            *sample = ((f64::from(i16::from_le_bytes(*sample)) + added) as i16).to_le_bytes();
        }
    }

    #[test]
    fn decode_round_trip() {
        let tone = Tone::new(48_000);
        for symbol in [0, 1, 42, MAX_SYMBOL - 1] {
            let samples = symbols(&tone, iter::once(symbol));
            assert_eq!(tone.decode(S16le(&samples)), Ok(symbol));
        }
    }

    #[test]
    fn codewords_differ_in_at_least_three_groups() {
        let codewords: Vec<Codeword> = (0..MAX_SYMBOL).map(codeword).collect();
        for (i, a) in codewords.iter().enumerate() {
            for b in &codewords[i + 1..] {
                assert!(a.iter().zip(b).filter(|(a, b)| a != b).count() >= 3);
            }
        }
    }

    #[test]
    fn decode_repairs_a_group_with_the_wrong_tone_loudest() {
        let tone = Tone::new(48_000);
        let mut samples = symbols(&tone, iter::once(42));
        let wrong_digit = (codeword(42)[2] + 1) % GROUP_TONES as u8;
        add_sines(&mut samples, &[(2.0, tone_freq(2, wrong_digit))]);
        assert_eq!(tone.decode(S16le(&samples)), Ok(42));
    }

    #[test]
    fn decode_gives_up_when_no_group_has_a_tone() {
        let tone = Tone::new(48_000);
        let mut samples = vec![0u8; tone.symbol_bytes() as usize];
        add_sines(&mut samples, &[(1.0, REFERENCE_FREQ)]);
        assert_eq!(
            tone.decode(S16le(&samples)),
            Err(DecodingError::ParityMismatch)
        );
    }

    #[test]
    fn alignment_does_not_count_corrected_symbols() {
        let tone = Tone::new(48_000);
        let symbol_bytes = tone.symbol_bytes() as usize;
        let mut samples = symbols(&tone, 100..100 + SCAN_SYMBOLS);
        let clean = tone.alignment_score(S16le(&samples), 0);
        let wrong_digit = (codeword(100)[2] + 1) % GROUP_TONES as u8;
        add_sines(
            &mut samples[..symbol_bytes],
            &[(2.0, tone_freq(2, wrong_digit))],
        );
        assert_eq!(tone.decode(S16le(&samples[..symbol_bytes])), Ok(100));
        assert_eq!(tone.alignment_score(S16le(&samples), 0), clean - 3);
    }

    #[test]
    fn offset_tells_where_the_symbol_starts() {
        let tone = Tone::new(48_000);
        let symbol_bytes = tone.symbol_bytes() as usize;
        let samples = symbols(&tone, 40..44);
        for late in [-300i32, 0, 7, 300] {
            let start = (symbol_bytes as i32 - late * 2) as usize;
            let window = S16le(&samples[start..start + symbol_bytes]);
            let offset = tone.offset(window, 41).unwrap();
            assert!(
                (offset - late).abs() <= 1,
                "found {offset}, expected {late}"
            );
        }
    }

    #[test]
    fn offset_is_unknown_for_another_symbol() {
        let tone = Tone::new(48_000);
        let samples = symbols(&tone, iter::once(41));
        assert_eq!(tone.offset(S16le(&samples), 44), None);
    }

    #[test]
    fn find_alignment_recovers_symbol_offset() {
        let tone = Tone::new(48_000);
        let symbol_bytes = tone.symbol_bytes() as usize;
        let offset = symbol_bytes / 3;
        let mut samples = vec![0u8; offset];
        samples.extend(symbols(&tone, 100..102 + SCAN_SYMBOLS));
        let found = tone.find_alignment(S16le(&samples)).unwrap() as usize;
        let step = symbol_bytes / 16;
        assert!(
            found.abs_diff(offset) <= step,
            "found {found}, expected {offset}"
        );
    }

    #[test]
    fn find_alignment_in_silence_is_not_a_marker() {
        let tone = Tone::new(48_000);
        let samples = vec![0u8; tone.symbol_bytes() as usize * 8];
        assert_eq!(
            tone.find_alignment(S16le(&samples)),
            Err(DecodingError::MarkersNotFound)
        );
    }

    #[test]
    #[should_panic(expected = "expected at least 60480 bytes")]
    fn find_alignment_panics_on_a_short_buffer() {
        let tone = Tone::new(48_000);
        let samples = vec![0u8; tone.symbol_bytes() as usize * SCAN_SYMBOLS as usize];
        tone.find_alignment(S16le(&samples)).ok();
    }

    #[test]
    #[should_panic(expected = "expected a window of 8640 bytes")]
    fn panics_on_a_window_of_the_wrong_size() {
        Tone::new(48_000).decode(S16le(&[0; 1000])).ok();
    }

    #[test]
    fn decode_silence_is_not_a_marker() {
        let tone = Tone::new(48_000);
        let window = vec![0u8; tone.symbol_bytes() as usize];
        assert_eq!(
            tone.decode(S16le(&window)),
            Err(DecodingError::MarkersNotFound)
        );
    }
}
