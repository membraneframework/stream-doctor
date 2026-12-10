//! The luma plane of an I420 frame scaled to `WIDE_WIDTH` x `WIDE_HEIGHT` by exact area
//! averaging, so the same picture gives the same thumbnail at any resolution.

pub const WIDE_WIDTH: usize = 128;
pub const WIDE_HEIGHT: usize = 72;

/// # Panics
/// When `frame` is not an I420 frame of `width` x `height`.
#[must_use]
pub fn wide_thumbnail(frame: &[u8], width: u32, height: u32) -> Vec<u8> {
    let expected = (width as usize * height as usize * 3).div_ceil(2);
    assert_eq!(
        frame.len(),
        expected,
        "expected an I420 frame of {width}x{height} ({expected} bytes), got {} bytes",
        frame.len()
    );
    assert!(width > 0 && height > 0, "expected a frame with a picture");

    let (width, height) = (width as usize, height as usize);
    let columns = overlaps(width, WIDE_WIDTH);
    let mut sums = vec![0u64; WIDE_WIDTH];
    let mut out = Vec::with_capacity(WIDE_WIDTH * WIDE_HEIGHT);

    for rows in overlaps(height, WIDE_HEIGHT) {
        sums.fill(0);
        for &(row, row_weight) in &rows {
            let line = &frame[row * width..(row + 1) * width];
            for (sum, column) in sums.iter_mut().zip(&columns) {
                let across: u64 = column
                    .iter()
                    .map(|&(x, weight)| u64::from(line[x]) * weight)
                    .sum();
                *sum += across * row_weight;
            }
        }
        let area = (height as u64) * (width as u64);
        out.extend(
            sums.iter()
                .map(|&sum| u8::try_from((2 * sum + area) / (2 * area)).unwrap_or(u8::MAX)),
        );
    }
    out
}

/// For each of `cells`, the pixels it overlaps along an axis of `length` pixels, with the overlap
/// in units of 1 / `cells` pixel.
fn overlaps(length: usize, cells: usize) -> Vec<Vec<(usize, u64)>> {
    (0..cells)
        .map(|cell| {
            let (start, end) = (cell * length, (cell + 1) * length);
            (start / cells..end.div_ceil(cells))
                .map(|pixel| {
                    let overlap = end.min((pixel + 1) * cells) - start.max(pixel * cells);
                    (pixel, overlap as u64)
                })
                .collect()
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn uniform(width: u32, height: u32, luma: u8) -> Vec<u8> {
        let mut frame = vec![128; (width * height * 3 / 2) as usize];
        frame[..(width * height) as usize].fill(luma);
        frame
    }

    fn smooth(width: u32, height: u32) -> Vec<u8> {
        let mut frame = uniform(width, height, 0);
        for y in 0..height {
            for x in 0..width {
                let fx = (x as f32 + 0.5) / width as f32;
                let fy = (y as f32 + 0.5) / height as f32;
                frame[(y * width + x) as usize] = (20.0 + 80.0 * fx + 140.0 * fy).round() as u8;
            }
        }
        frame
    }

    fn mean_difference(a: &[u8], b: &[u8]) -> f64 {
        let total: u32 = a
            .iter()
            .zip(b)
            .map(|(&a, &b)| u32::from(a.abs_diff(b)))
            .sum();
        f64::from(total) / a.len() as f64
    }

    #[test]
    fn agrees_across_resolutions() {
        let reference = wide_thumbnail(&smooth(1280, 720), 1280, 720);
        for (width, height) in [(960, 540), (854, 480), (640, 360)] {
            let wide = wide_thumbnail(&smooth(width, height), width, height);
            let difference = mean_difference(&reference, &wide);
            assert!(difference < 0.1, "{width}x{height}: {difference}");
        }
    }

    #[test]
    fn a_flat_picture_stays_flat_when_sizes_do_not_divide() {
        for (width, height) in [(854, 480), (1000, 563), (130, 73)] {
            let wide = wide_thumbnail(&uniform(width, height, 137), width, height);
            assert_eq!(wide, vec![137; WIDE_WIDTH * WIDE_HEIGHT]);
        }
    }

    #[test]
    #[should_panic(expected = "expected an I420 frame")]
    fn a_frame_of_another_size_panics() {
        let _ = wide_thumbnail(&uniform(320, 180, 128), 640, 360);
    }
}
