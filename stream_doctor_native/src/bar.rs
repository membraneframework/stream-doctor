//! A black bar at the bottom of the frame with `TOTAL_SQUARES` squares. The first square is white, the
//! second is black. They show the decoder what white and black look like. The next `DATA_BITS` squares
//! are the frame number, highest bit first. The last square is a parity bit.
//! Supports encoding of I420 frames and decoding of I420 and RGBA.

use crate::{DecodingError, generate_bits};
use std::{array::from_fn, iter::zip};

use bitvec::prelude::*;
use thiserror::Error;

const DATA_BITS: u32 = 14;
const TOTAL_SQUARES: u32 = 2 + DATA_BITS + 1;
const MAX_FRAME: u32 = 1 << DATA_BITS;

const WHITE: u8 = 235;
const BLACK: u8 = 16;
const NEUTRAL_CHROMA: u8 = 128;

const MIN_CONTRAST: f32 = 32.0;

/// Position and size of the bar and its squares for one resolution.
///
/// Create it once with [`Bar::new`] and use it for every frame.
#[derive(Debug, PartialEq)]
pub struct Bar {
    width: u32,
    height: u32,
    square_size: u32,
    bar_top_y: u32,
    square_top_y: u32,
    square_xs: [u32; TOTAL_SQUARES as usize],
}

#[derive(Debug, PartialEq, Error)]
pub enum BarError {
    #[error("the frame is too narrow to fit all squares (needs {0} pixels)")]
    TooNarrow(u32),
    #[error("the frame is too short to fit the bar (needs {0} pixels)")]
    TooShort(u32),
}

pub(crate) struct BarView<'a> {
    bytes: &'a [u8],
    row_stride: usize,
    pixel_stride: usize,
    channel: usize,
}

impl<'a> BarView<'a> {
    fn from_luma(bytes: &'a [u8], bar: &Bar) -> Self {
        BarView {
            bytes,
            row_stride: bar.width as usize,
            pixel_stride: 1,
            channel: 0,
        }
    }

    fn from_rgba(bytes: &'a [u8], bar: &Bar) -> Self {
        BarView {
            bytes,
            row_stride: (bar.width * 4) as usize,
            pixel_stride: 4,
            channel: 1,
        }
    }

    fn run(&self, x: usize, row: usize, len: usize) -> impl Iterator<Item = u8> {
        self.bytes[self.idx(x, row)..]
            .iter()
            .step_by(self.pixel_stride)
            .take(len)
            .copied()
    }

    fn idx(&self, x: usize, row: usize) -> usize {
        row * self.row_stride + x * self.pixel_stride + self.channel
    }
}

/// The frame number starts from zero again when it reaches this value.
#[must_use]
pub const fn max_frame() -> u32 {
    MAX_FRAME
}

impl Bar {
    /// Computes the bar layout for a frame of this size.
    ///
    /// # Errors
    /// Fails when the frame is too small to fit the bar.
    pub fn new(width: u32, height: u32) -> Result<Self, BarError> {
        let square_size = round_to_even((width / 24).max(8));
        let gap = round_to_even((square_size / 4).max(2));
        let pad_width = gap;

        let needed_width = pad_width + TOTAL_SQUARES * (square_size + gap);
        if needed_width > width {
            return Err(BarError::TooNarrow(needed_width));
        }
        let bar_height = square_size + 2 * pad_width;
        if bar_height > height {
            return Err(BarError::TooShort(bar_height));
        }

        Ok(Bar {
            width,
            height,
            square_size,
            bar_top_y: height - bar_height,
            square_top_y: height - gap - square_size,
            square_xs: from_fn(|i| pad_width + i as u32 * (square_size + gap)),
        })
    }

    /// The first row of the frame the bar covers; the bar runs from it to the bottom of the frame.
    #[must_use]
    pub fn top_row(&self) -> u32 {
        self.bar_top_y
    }

    /// Draws the bar with `frame_number` on the frame. Changes `frame` in place.
    ///
    /// Numbers bigger than [`max_frame`] wrap around.
    ///
    /// # Panics
    /// When `frame` is not an I420 frame of this bar's size.
    pub fn encode(&self, frame: &mut [u8], frame_number: u32) {
        let width = self.width as usize;
        let y_size = width * self.height as usize;
        let chroma_size = y_size / 4;
        self.validate_i420(frame);

        let (y, chroma) = frame.split_at_mut(y_size);
        let (u, v) = chroma.split_at_mut(chroma_size);

        y[self.bar_top_y as usize * width..].fill(BLACK);

        let squares_row = self.squares_row(&generate_bits::<{ DATA_BITS as usize }>(
            frame_number,
            bitvec![u8, Msb0; 1, 0],
        ));
        for row in self.square_top_y..self.square_top_y + self.square_size {
            let start = row as usize * width;
            y[start..start + width].copy_from_slice(&squares_row);
        }

        let chroma_kept = (self.bar_top_y / 2 * (self.width / 2)) as usize;
        u[chroma_kept..].fill(NEUTRAL_CHROMA);
        v[chroma_kept..].fill(NEUTRAL_CHROMA);
    }

    pub(crate) fn is_visible(&self, view: &BarView) -> bool {
        let white_reference = self.square_luma_average(view, self.square_xs[0] as usize);
        let black_reference = self.square_luma_average(view, self.square_xs[1] as usize);
        white_reference - black_reference >= MIN_CONTRAST
    }

    fn validate_i420(&self, frame: &[u8]) {
        let expected = (self.width * self.height * 3 / 2) as usize;
        assert_eq!(
            frame.len(),
            expected,
            "expected an I420 frame of {}x{} ({expected} bytes), got {} bytes",
            self.width,
            self.height,
            frame.len()
        );
    }

    fn validate_rgba_bar(&self, rgba: &[u8]) {
        let bar_height = (self.height - self.bar_top_y) as usize;
        let bar_width = self.width as usize;
        let expected = bar_width * bar_height * 4;
        assert_eq!(
            rgba.len(),
            expected,
            "expected an RGBA bar of {}x{} ({expected} bytes), got {} bytes",
            bar_width,
            bar_height,
            rgba.len()
        );
    }

    /// Reads the frame number from the bar on an I420 frame.
    ///
    /// # Errors
    /// Fails when the markers are missing or the parity bit does not match.
    ///
    /// # Panics
    /// When `frame` is not an I420 frame of this bar's size.
    pub fn decode_i420(&self, frame: &[u8]) -> Result<u32, DecodingError> {
        self.validate_i420(frame);
        let y_size = self.width as usize * self.height as usize;
        let y_plane = &frame[..y_size];
        let view = self.view(y_plane);
        self.decode_view(&view)
    }

    /// Reads the frame number from the bar on an RGBA frame cropped to just the bar.
    ///
    /// # Errors
    /// Fails when the markers are missing or the parity bit does not match.
    ///
    /// # Panics
    /// When `rgba` is not an RGBA bar of this bar's size.
    pub fn decode_rgba_bar(&self, rgba: &[u8]) -> Result<u32, DecodingError> {
        self.validate_rgba_bar(rgba);
        let view = BarView::from_rgba(rgba, self);
        self.decode_view(&view)
    }

    pub(crate) fn view<'a>(&self, y_plane: &'a [u8]) -> BarView<'a> {
        let bar_top_y_bytes = self.bar_top_y as usize * self.width as usize;
        BarView::from_luma(&y_plane[bar_top_y_bytes..], self)
    }

    fn decode_view(&self, view: &BarView) -> Result<u32, DecodingError> {
        if !self.is_visible(view) {
            return Err(DecodingError::MarkersNotFound);
        }

        let square_luma_averages = self
            .square_xs
            .map(|x| self.square_luma_average(view, x as usize));
        let threshold = f32::midpoint(square_luma_averages[0], square_luma_averages[1]);
        let bits: BitVec<u8, Msb0> = square_luma_averages
            .iter()
            .map(|&v| v > threshold)
            .collect();

        let parity_bit = bits[(TOTAL_SQUARES - 1) as usize];

        let data_bits = &bits[2..(TOTAL_SQUARES - 1) as usize];

        if !data_bits.count_ones().is_multiple_of(2) == parity_bit {
            Ok(data_bits.load_be::<u32>())
        } else {
            Err(DecodingError::ParityMismatch)
        }
    }

    fn squares_row(&self, bits: &BitVec<u8, Msb0>) -> Vec<u8> {
        let mut row = vec![BLACK; self.width as usize];

        for (x, bit) in zip(self.square_xs, bits) {
            if *bit {
                row[x as usize..(x + self.square_size) as usize].fill(WHITE);
            }
        }
        row
    }

    fn square_luma_average(&self, view: &BarView, square_left_x: usize) -> f32 {
        let gap = (self.square_top_y - self.bar_top_y) as usize;
        let square_size = self.square_size as usize;
        let margin = square_size / 4;
        let x0 = square_left_x + margin;
        let y0 = gap + margin;
        let side = square_size - 2 * margin;

        (y0..y0 + side)
            .map(|row| {
                let sum = view.run(x0, row, side).map(f32::from).sum::<f32>();
                sum / side as f32
            })
            .sum::<f32>()
            / side as f32
    }
}

fn round_to_even(n: u32) -> u32 {
    n & !1
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_and_decodes_i420() {
        let (width, height) = (640, 360);
        let bar = Bar::new(width, height).unwrap();
        let frame_size = (width * height * 3 / 2) as usize;

        for frame_number in [0, 1, 42, 12_345, MAX_FRAME - 1, MAX_FRAME + 7] {
            let mut frame = vec![128; frame_size];
            bar.encode(&mut frame, frame_number);
            assert_eq!(bar.decode_i420(&frame).ok(), Some(frame_number % MAX_FRAME));
        }

        assert!(bar.decode_i420(&vec![128; frame_size]).is_err());
    }

    #[test]
    #[should_panic(expected = "expected an I420 frame of 640x360")]
    fn i420_decode_panics_on_a_frame_of_the_wrong_size() {
        Bar::new(640, 360).unwrap().decode_i420(&[128; 1000]).ok();
    }

    /// Crops the bar out of an I420 frame's Y plane into RGBA, the way a browser canvas would hand it
    /// over, mapping each luma value to a pixel with `pixel`.
    fn rgba_bar_from_i420(bar: &Bar, frame: &[u8], pixel: impl Fn(u8) -> [u8; 4]) -> Vec<u8> {
        let y_plane = &frame[..(bar.width * bar.height) as usize];
        y_plane[(bar.top_row() * bar.width) as usize..]
            .iter()
            .flat_map(|&luma| pixel(luma))
            .collect()
    }

    #[test]
    fn encodes_i420_and_decodes_rgba_bar() {
        let (width, height) = (640, 360);
        let bar = Bar::new(width, height).unwrap();
        let frame_size = (width * height * 3 / 2) as usize;

        let luma_to_px = |l| [255 - l, l, 0, 255];

        for frame_number in [0, 1, 42, 12_345, MAX_FRAME - 1, MAX_FRAME + 7] {
            let mut frame = vec![128; frame_size];
            bar.encode(&mut frame, frame_number);
            let rgba_bar_frame = rgba_bar_from_i420(&bar, &frame, luma_to_px);
            assert_eq!(
                bar.decode_rgba_bar(&rgba_bar_frame).ok(),
                Some(frame_number % MAX_FRAME)
            );
        }

        assert!(
            bar.decode_rgba_bar(&rgba_bar_from_i420(
                &bar,
                &vec![128; frame_size],
                luma_to_px
            ))
            .is_err()
        );
    }

    #[test]
    #[should_panic(expected = "expected an RGBA bar of 640x")]
    fn rgba_decode_panics_on_a_bar_of_the_wrong_size() {
        Bar::new(640, 360)
            .unwrap()
            .decode_rgba_bar(&[128; 1000])
            .ok();
    }

    #[test]
    fn rejects_frames_too_small_for_the_bar() {
        assert!(matches!(
            Bar::new(100, 360),
            Err(BarError::TooNarrow(needed)) if needed > 100
        ));
        assert!(matches!(
            Bar::new(640, 10),
            Err(BarError::TooShort(needed)) if needed > 10
        ));
    }
}
