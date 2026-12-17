pub mod bar;
pub mod picture;
pub mod tone;
use bitvec::prelude::*;
use thiserror::Error;

#[derive(Debug, PartialEq, Error)]
pub enum DecodingError {
    #[error("there is no marker in this frame")]
    MarkersNotFound,
    #[error("marker parity does not match, the frame is probably damaged")]
    ParityMismatch,
    /// There is a marker, but no symbol number fits its tones clearly better than the rest.
    AmbiguousSymbol,
}

/// Encodes `number` as marker bits, prefixed with the calibration bits and
/// followed by a parity bit. Data bits are stored with the highest bit first.
pub fn generate_bits<const DATA_BITS: usize>(
    number: u32,
    calibration_bits: BitVec<u8, Msb0>,
) -> BitVec<u8, Msb0> {
    let n = number % (1 << DATA_BITS);

    let mut bits = calibration_bits;
    let start = bits.len();
    bits.resize(start + DATA_BITS, false);
    bits[start..].store_be(n);
    bits.push(n.count_ones() % 2 == 1);

    bits
}
