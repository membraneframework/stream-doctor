//! Tells whether the picture of an I420 frame is black. Only the luma above the marker bar is
//! read: the bar is drawn on black pictures too.

use crate::bar::Bar;

const BLACK_LUMA: u8 = 32;
const BLACK_PERCENT: usize = 98;

/// Whether `BLACK_PERCENT` of the picture has a luma of `BLACK_LUMA` or less.
///
/// # Panics
/// When `frame` is not an I420 frame of `width` x `height`.
#[must_use]
pub fn is_black(frame: &[u8], width: u32, height: u32) -> bool {
    let expected = (width * height * 3 / 2) as usize;
    assert_eq!(frame.len(), expected, "not an I420 {width}x{height} frame");

    let rows = Bar::new(width, height).map_or(height, |bar| bar.bar_top_y);
    let picture = &frame[..(width * rows) as usize];
    let dark = picture.iter().filter(|&&luma| luma <= BLACK_LUMA).count();

    dark * 100 >= picture.len() * BLACK_PERCENT
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bar::max_frame;

    fn frame(width: usize, height: usize, bright_pixels: usize, luma: u8) -> Vec<u8> {
        let mut frame = vec![128; width * height * 3 / 2];
        frame[..width * height].fill(luma);
        frame[..bright_pixels].fill(255);
        frame
    }

    #[test]
    fn a_picture_is_black_up_to_a_luma_of_32() {
        assert!(is_black(&frame(16, 8, 0, 32), 16, 8));
        assert!(!is_black(&frame(16, 8, 0, 33), 16, 8));
    }

    #[test]
    fn a_frame_with_a_picture_in_2_percent_of_it_is_still_black() {
        assert!(is_black(&frame(100, 10, 20, 16), 100, 10));
        assert!(!is_black(&frame(100, 10, 21, 16), 100, 10));
    }

    #[test]
    fn the_bar_is_not_part_of_the_picture() {
        let mut marked = frame(640, 360, 0, 16);
        Bar::new(640, 360)
            .unwrap()
            .encode(&mut marked, max_frame() - 1);
        assert!(is_black(&marked, 640, 360));
    }
}
