use stream_doctor_native::bar::Bar;
use stream_doctor_native::tone::{self, S16le, Tone};
use wasm_bindgen::prelude::*;

fn js_error(error: impl std::fmt::Debug) -> JsError {
    JsError::new(&format!("{error:?}"))
}

#[wasm_bindgen(js_name = decodeRgbaBar)]
pub fn decode_rgba_bar(rgba: &[u8], width: u32, height: u32) -> Result<u32, JsError> {
    let bar = Bar::new(width, height).map_err(js_error)?;
    // Taking the green channel is a heuristic that saves a full RGB to luma conversion, which works
    // because the bar is only black and white.
    let green: Vec<u8> = rgba.iter().skip(1).step_by(4).copied().collect();
    bar.decode_bar_rows(&green).map_err(js_error)
}

#[wasm_bindgen(js_name = barTopRow)]
pub fn bar_top_row(width: u32, height: u32) -> Result<u32, JsError> {
    let bar = Bar::new(width, height).map_err(js_error)?;
    Ok(bar.top_row())
}

#[wasm_bindgen(js_name = toneScanSymbols)]
pub fn tone_scan_symbols() -> u32 {
    tone::scan_symbols()
}

#[wasm_bindgen(js_name = toneSymbolBytes)]
pub fn tone_symbol_bytes(sample_rate: u32) -> u32 {
    Tone::new(sample_rate).symbol_bytes()
}

#[wasm_bindgen(js_name = toneFindAlignment)]
pub fn tone_find_alignment(samples: &[u8], sample_rate: u32) -> Result<u32, JsError> {
    let tone = Tone::new(sample_rate);
    tone.find_alignment(S16le(samples)).map_err(js_error)
}

#[wasm_bindgen(js_name = toneDecode)]
pub fn tone_decode(window: &[u8], sample_rate: u32) -> Result<u32, JsError> {
    Tone::new(sample_rate)
        .decode(S16le(window))
        .map_err(js_error)
}

#[wasm_bindgen(js_name = toneOffset)]
pub fn tone_offset(window: &[u8], sample_rate: u32, symbol_number: u32) -> Option<i32> {
    Tone::new(sample_rate).offset(S16le(window), symbol_number)
}
