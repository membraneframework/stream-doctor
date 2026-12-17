use stream_doctor_native::bar::Bar;
use wasm_bindgen::prelude::*;

#[wasm_bindgen(js_name = decodeRgbaBar)]
pub fn decode_rgba_bar(rgba: &[u8], width: u32, height: u32) -> Result<u32, JsError> {
    let bar = Bar::new(width, height)?;
    Ok(bar.decode_rgba_bar(rgba)?)
}

#[wasm_bindgen(js_name = barTopRow)]
pub fn bar_top_row(width: u32, height: u32) -> Result<u32, JsError> {
    let bar = Bar::new(width, height)?;
    Ok(bar.bar_top_y)
}
