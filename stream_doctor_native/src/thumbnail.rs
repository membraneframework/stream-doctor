//! The luma plane of an I420 frame scaled to `WIDTH` x `HEIGHT` by exact area
//! averaging, so the same picture gives the same thumbnail at any resolution.

pub const WIDTH: usize = 128;
pub const HEIGHT: usize = 72;

/// # Panics
/// When `frame` is not an I420 frame of `width` x `height`.
#[must_use]
pub fn thumbnail(frame: &[u8], width: u32, height: u32) -> Vec<u8> {
    let expected = (width as usize * height as usize * 3).div_ceil(2);
    assert_eq!(
        frame.len(),
        expected,
        "expected an I420 frame of {width}x{height} ({expected} bytes), got {} bytes",
        frame.len()
    );

    let (width, height) = (width as usize, height as usize);
    let area = (height as u64) * (width as u64);
    let columns = overlaps(width, WIDTH);
    let mut sums = vec![0u64; WIDTH];
    let mut out = Vec::with_capacity(WIDTH * HEIGHT);

    for rows in overlaps(height, HEIGHT) {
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
        out.extend(
            sums.iter().map(|&sum| {
                u8::try_from((2 * sum + area) / (2 * area)).expect("an average of bytes")
            }),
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
