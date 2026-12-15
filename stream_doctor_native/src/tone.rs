//! An audio marker made of `SYMBOL_MS` long symbols. Each symbol is a mix of sine tones from
//! `FREQS`: the first one is always on and gives the decoder a reference level, the rest carry
//! the symbol number as a Hamming(15,11) codeword extended with a parity bit over all of it.
//! The check bits take the lowest tones and the `DATA_BITS` follow with the highest bit first.
//! The symbol number wraps at `MAX_SYMBOL`.
//!
//! The decoder runs a Goertzel filter over the inner two thirds of the window, which makes it
//! tolerant to a few ms of misalignment. A tone leans towards on when its power is above
//! `REF_FLOOR` of the reference tone's. The floor is that low because codecs make high tones
//! quieter than low ones. How far each tone sits from the floor is its confidence, and the symbol
//! number whose codeword fits the confidences best wins, as long as it leads the runner-up by
//! `MIN_LEAD`. That way a tone or two that a codec dropped or smeared does not lose the symbol.
//! The reference tone itself has to clearly beat the guard bins `GUARD_OFFSET` Hz on either
//! side of it, so that ordinary audio is not taken for a marker.
//!
//! Buffers are mono, signed 16-bit little-endian PCM passed as raw bytes. Lengths and offsets in
//! the API are counted in bytes.

use crate::DecodingError;
use std::{
    f64::consts::PI,
    ops::{Deref, DerefMut},
};

const SYMBOL_MS: u32 = 30;

const DATA_BITS: u32 = 11;
const MAX_SYMBOL: u32 = 1 << DATA_BITS;

const FREQS: [u32; 17] = [
    500, 800, 1100, 1400, 1700, 2000, 2300, 2600, 2900, 3200, 3500, 3800, 4100, 4400, 4700, 5000,
    5300,
];

/// The codeword position each tone after the reference carries. Positions 1 to 15 are the
/// Hamming code, with its check bits at the powers of two, and position 0 is the overall parity.
const TONE_POSITIONS: [u32; 16] = [0, 1, 2, 4, 8, 3, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15];
const CHECK_TONES: usize = 5;

const AMPLITUDE: f64 = 3000.0;
const SOURCE_GAIN: f64 = 0.5;

const GUARD_OFFSET: u32 = 150;
const LOCAL_CONTRAST: f64 = 8.0;
const REF_FLOOR: f64 = 0.05;

const MAX_CONFIDENCE: f64 = 3.0;
const MIN_LEAD: f64 = 3.0;

const MIN_SCORE: u32 = 10;
const SCAN_SYMBOLS: u32 = 6;
const BYTES_PER_SAMPLE: u32 = 2;

#[derive(Debug, PartialEq)]
pub struct Tone {
    sample_rate: u32,
    symbol_length: u32,
    codewords: Vec<u16>,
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
        let codeword = self.codewords[(symbol_number % MAX_SYMBOL) as usize];
        let active_freqs: Vec<f64> = FREQS
            .iter()
            .enumerate()
            .filter(|(i, _)| *i == 0 || codeword >> (i - 1) & 1 == 1)
            .map(|(_, freq)| f64::from(*freq))
            .map(|freq| 2.0 * PI * freq / f64::from(self.sample_rate))
            .collect();

        for (i, sample) in samples.iter_mut().enumerate() {
            let tone = active_freqs
                .iter()
                .map(|freq| f64::sin(freq * i as f64) * AMPLITUDE)
                .sum::<f64>()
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

    fn read(&self, window: S16le) -> Result<Reading, DecodingError> {
        self.check_window_size(window.len());
        let window = window.as_chunks::<2>().0;
        let margin = window.len() / 6;
        let inner = &window[margin..window.len() - margin];
        let samples: Vec<i16> = inner
            .iter()
            .map(|bytes| i16::from_le_bytes(*bytes))
            .collect();
        let power = |freq| goertzel_power(&samples, freq, self.sample_rate);

        let ref_power = power(FREQS[0]);
        let ref_noise = power(FREQS[0] - GUARD_OFFSET).max(power(FREQS[0] + GUARD_OFFSET));
        if ref_power < LOCAL_CONTRAST * ref_noise.max(1.0e-9) {
            return Err(DecodingError::MarkersNotFound);
        }

        let confidences: Vec<f64> = FREQS[1..]
            .iter()
            .map(|&freq| {
                (power(freq) / (REF_FLOOR * ref_power))
                    .ln()
                    .clamp(-MAX_CONFIDENCE, MAX_CONFIDENCE)
            })
            .collect();
        let score = |codeword: u16| -> f64 {
            confidences
                .iter()
                .enumerate()
                .map(|(i, confidence)| {
                    if codeword >> i & 1 == 1 {
                        *confidence
                    } else {
                        -*confidence
                    }
                })
                .sum()
        };

        let (mut symbol_number, mut best, mut runner_up) = (0, f64::MIN, f64::MIN);
        for (number, &codeword) in self.codewords.iter().enumerate() {
            let score = score(codeword);
            if score > best {
                (symbol_number, runner_up, best) = (number, best, score);
            } else if score > runner_up {
                runner_up = score;
            }
        }
        if best - runner_up < MIN_LEAD {
            return Err(DecodingError::ParityMismatch);
        }

        let heard = confidences
            .iter()
            .enumerate()
            .filter(|(_, confidence)| **confidence > 0.0)
            .fold(0u16, |heard, (i, _)| heard | 1 << i);
        Ok(Reading {
            symbol_number: symbol_number as u32,
            corrected: heard != self.codewords[symbol_number],
        })
    }
}

/// The tones of a symbol as a bit mask, bit `i` is the tone `FREQS[i + 1]`.
fn codeword(symbol_number: u32) -> u16 {
    let mut word = TONE_POSITIONS[CHECK_TONES..]
        .iter()
        .enumerate()
        .filter(|(i, _)| symbol_number >> (DATA_BITS - 1 - *i as u32) & 1 == 1)
        .fold(0u16, |word, (_, position)| word | 1 << position);
    for check in [1u32, 2, 4, 8] {
        let covered = (1..16).filter(|position| position & check != 0 && word >> position & 1 == 1);
        if covered.count() % 2 == 1 {
            word |= 1 << check;
        }
    }
    if word.count_ones() % 2 == 1 {
        word |= 1;
    }

    TONE_POSITIONS
        .iter()
        .enumerate()
        .filter(|(_, position)| word >> **position & 1 == 1)
        .fold(0u16, |tones, (i, _)| tones | 1 << i)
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

    #[test]
    fn decode_round_trip() {
        let tone = Tone::new(48_000);
        for symbol in [0, 1, 42, MAX_SYMBOL - 1] {
            let mut samples = vec![0u8; tone.symbol_bytes() as usize];
            tone.encode(S16leMut(&mut samples), symbol);
            assert_eq!(tone.decode(S16le(&samples)), Ok(symbol));
        }
    }

    fn add_sines(samples: &mut [u8], sines: &[(f64, u32)]) {
        for (i, sample) in samples.as_chunks_mut::<2>().0.iter_mut().enumerate() {
            let added: f64 = sines
                .iter()
                .map(|(gain, freq)| {
                    gain * AMPLITUDE * f64::sin(2.0 * PI * f64::from(*freq) * i as f64 / 48_000.0)
                })
                .sum();
            let mixed = f64::from(i16::from_le_bytes(*sample)) + added;
            *sample = (mixed as i16).to_le_bytes();
        }
    }

    fn tones(symbol: u32) -> Vec<u32> {
        (0..16)
            .filter(|i| codeword(symbol) >> i & 1 == 1)
            .map(|i| FREQS[i + 1])
            .collect()
    }

    #[test]
    fn codewords_differ_in_at_least_four_tones() {
        let codewords: Vec<u16> = (0..MAX_SYMBOL).map(codeword).collect();
        for (i, a) in codewords.iter().enumerate() {
            for b in &codewords[i + 1..] {
                assert!((a ^ b).count_ones() >= 4);
            }
        }
    }

    #[test]
    fn decode_survives_codec_smearing() {
        let tone = Tone::new(48_000);
        let mut samples = vec![0u8; tone.symbol_bytes() as usize];
        tone.encode(S16leMut(&mut samples), 42);
        let on = tones(42)[0];
        let off = FREQS[1..]
            .iter()
            .find(|freq| !tones(42).contains(freq))
            .unwrap();
        // Half of a tone's amplitude next to it and 30% of it leaked into a tone that is off.
        add_sines(&mut samples, &[(0.5, on + GUARD_OFFSET), (0.3, *off)]);
        assert_eq!(tone.decode(S16le(&samples)), Ok(42));
    }

    #[test]
    fn decode_repairs_a_dropped_tone() {
        let tone = Tone::new(48_000);
        for dropped in tones(1234) {
            let mut samples = vec![0u8; tone.symbol_bytes() as usize];
            tone.encode(S16leMut(&mut samples), 1234);
            add_sines(&mut samples, &[(-1.0, dropped)]);
            assert_eq!(tone.decode(S16le(&samples)), Ok(1234));
        }
    }

    #[test]
    fn decode_gives_up_on_two_dropped_tones() {
        let tone = Tone::new(48_000);
        let mut samples = vec![0u8; tone.symbol_bytes() as usize];
        tone.encode(S16leMut(&mut samples), 1234);
        add_sines(
            &mut samples,
            &[(-1.0, tones(1234)[0]), (-1.0, tones(1234)[1])],
        );
        assert_eq!(
            tone.decode(S16le(&samples)),
            Err(DecodingError::ParityMismatch)
        );
    }

    #[test]
    fn alignment_does_not_count_corrected_symbols() {
        let tone = Tone::new(48_000);
        let symbol_bytes = tone.symbol_bytes() as usize;
        let mut samples = vec![0u8; symbol_bytes * (SCAN_SYMBOLS as usize + 1)];
        for (i, chunk) in samples.chunks_exact_mut(symbol_bytes).enumerate() {
            tone.encode(S16leMut(chunk), 100 + i as u32);
            add_sines(chunk, &[(-1.0, tones(100 + i as u32)[0])]);
        }
        assert_eq!(
            tone.find_alignment(S16le(&samples)),
            Err(DecodingError::MarkersNotFound)
        );
    }

    #[test]
    fn find_alignment_recovers_symbol_offset() {
        let tone = Tone::new(48_000);
        let symbol_bytes = tone.symbol_bytes() as usize;
        let offset = symbol_bytes / 3;
        let mut samples = vec![0u8; symbol_bytes * (SCAN_SYMBOLS as usize + 2)];
        for (i, chunk) in samples[offset..].chunks_exact_mut(symbol_bytes).enumerate() {
            tone.encode(S16leMut(chunk), 100 + i as u32);
        }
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
    #[should_panic(expected = "expected at least 20160 bytes")]
    fn find_alignment_panics_on_a_short_buffer() {
        let tone = Tone::new(48_000);
        let samples = vec![0u8; tone.symbol_bytes() as usize * SCAN_SYMBOLS as usize];
        tone.find_alignment(S16le(&samples)).ok();
    }

    #[test]
    #[should_panic(expected = "expected a window of 2880 bytes")]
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
