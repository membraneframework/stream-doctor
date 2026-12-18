//! Tells whether an I420 frame is black. A frame that still shows the marker bar is not: its
//! picture was already black when it was sent.

use crate::bar::Bar;

const BLACK_LUMA: u8 = 32;
const BLACK_PERCENT: usize = 98;

/// Whether the marker bar is gone and `BLACK_PERCENT` of the frame has a luma of `BLACK_LUMA` or less.
///
/// # Panics
/// When `frame` is not an I420 frame of `width` x `height`.
#[must_use]
pub fn is_black(frame: &[u8], width: u32, height: u32) -> bool {
    let expected_size = (width * height * 3 / 2) as usize;
    assert_eq!(
        frame.len(),
        expected_size,
        "not an I420 {width}x{height} frame"
    );

    let y_plane = &frame[..(width * height) as usize];
    if Bar::new(width, height).is_ok_and(|bar| {
        let view = bar.view(y_plane);
        bar.is_visible(&view)
    }) {
        return false;
    }
    let dark = y_plane.iter().filter(|&&luma| luma <= BLACK_LUMA).count();

    // dark / len >= BLACK_PERCENT / 100, without integer division
    dark * 100 >= y_plane.len() * BLACK_PERCENT
}

#[cfg(test)]
mod tests {
    use super::*;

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
    fn a_black_frame_without_the_bar_is_black() {
        assert!(is_black(&frame(640, 360, 0, 16), 640, 360));
    }

    #[test]
    fn a_black_input_that_kept_its_bar_is_not_black() {
        let mut marked = frame(640, 360, 0, 16);
        Bar::new(640, 360).unwrap().encode(&mut marked, 0);
        assert!(!is_black(&marked, 640, 360));
    }
}
