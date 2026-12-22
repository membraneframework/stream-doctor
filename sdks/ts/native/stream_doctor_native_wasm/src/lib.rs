use stream_doctor_native::bar::Bar;
use stream_doctor_native::tone::{self, S16le, Tone};
use wasm_bindgen::prelude::*;

#[wasm_bindgen(js_name = decodeRgbaBar)]
pub fn decode_rgba_bar(rgba: &[u8], width: u32, height: u32) -> Option<u32> {
    // Taking the green channel is a heuristic that saves a full RGB to luma conversion, which works
    // because the bar is only black and white.
    let green: Vec<u8> = rgba.iter().skip(1).step_by(4).copied().collect();
    Bar::new(width, height).ok()?.decode_bar_rows(&green).ok()
}

#[wasm_bindgen(js_name = barTopRow)]
pub fn bar_top_row(width: u32, height: u32) -> Option<u32> {
    Some(Bar::new(width, height).ok()?.top_row())
}

const MAX_FAILED_SYMBOLS: u32 = 8;

// TODO: move this to stream_doctor_native, so the daemon's MarkerDecoder can use it instead of its
// own copy of the same loop. See https://github.com/membraneframework/stream-doctor/issues/116.
#[wasm_bindgen]
pub struct ToneReader {
    tone: Tone,
    pcm: Vec<u8>,
    aligned: bool,
    failed_symbols: u32,
}

#[wasm_bindgen]
impl ToneReader {
    #[wasm_bindgen(constructor)]
    pub fn new(sample_rate: u32) -> Self {
        ToneReader {
            tone: Tone::new(sample_rate),
            pcm: Vec::new(),
            aligned: false,
            failed_symbols: 0,
        }
    }

    /// Forgets the samples read so far, which no longer line up with what comes next.
    pub fn reset(&mut self) {
        self.pcm.clear();
        self.aligned = false;
    }

    /// Returns a pair of numbers for every symbol found: its number and how many samples before the
    /// end of `samples` it starts.
    pub fn push(&mut self, samples: &[f32]) -> Vec<i32> {
        // Half scale leaves headroom for samples that overshoot full scale.
        let pcm = samples.iter().map(|sample| (sample * 16384.0) as i16);
        self.pcm.extend(pcm.flat_map(i16::to_le_bytes));

        let symbol_bytes = self.tone.symbol_bytes() as usize;
        let scan_bytes = (tone::scan_symbols() as usize + 1) * symbol_bytes;
        let mut symbols = Vec::new();
        let mut read = 0;
        while self.pcm.len() - read
            >= if self.aligned {
                symbol_bytes
            } else {
                scan_bytes
            }
        {
            let unread = &self.pcm[read..];
            if !self.aligned {
                let alignment = self.tone.find_alignment(S16le(unread));
                self.aligned = alignment.is_ok();
                self.failed_symbols = 0;
                read += alignment.map_or(symbol_bytes, |bytes| bytes as usize);
                continue;
            }
            let window = S16le(&unread[..symbol_bytes]);
            if let Ok(symbol_number) = self.tone.decode(window) {
                self.failed_symbols = 0;
                if let Some(offset) = self.tone.offset(window, symbol_number) {
                    symbols.push(symbol_number as i32);
                    symbols.push((unread.len() as i32 - offset) / 2);
                }
            } else {
                self.failed_symbols += 1;
                self.aligned = self.failed_symbols < MAX_FAILED_SYMBOLS;
            }
            read += symbol_bytes;
        }
        self.pcm.drain(..read);
        symbols
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use stream_doctor_native::tone::S16leMut;

    #[test]
    fn reads_symbols_from_small_blocks() {
        let sample_rate = 48_000;
        let tone = Tone::new(sample_rate);
        let symbol_length = tone.symbol_bytes() as usize / 2;
        let mut pcm = vec![0u8; 1000 * 2];
        for symbol_number in 20..32 {
            let mut symbol = vec![0u8; symbol_length * 2];
            tone.encode(S16leMut(&mut symbol), symbol_number);
            pcm.extend(symbol);
        }
        let samples: Vec<f32> = pcm
            .as_chunks::<2>()
            .0
            .iter()
            .map(|bytes| f32::from(i16::from_le_bytes(*bytes)) / 16384.0)
            .collect();

        let mut reader = ToneReader::new(sample_rate);
        let mut found = Vec::new();
        for (block, block_samples) in samples.chunks(128).enumerate() {
            let block_end = (block * 128 + block_samples.len()) as i32;
            for symbol in reader.push(block_samples).chunks(2) {
                found.push((symbol[0], block_end - symbol[1]));
            }
        }

        let expected: Vec<(i32, i32)> = (20..32)
            .map(|number| (number, 1000 + (number - 20) * symbol_length as i32))
            .collect();
        assert_eq!(found, expected[..11]);
    }
}
