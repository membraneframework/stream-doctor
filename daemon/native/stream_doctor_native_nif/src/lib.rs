use rustler::{Atom, Binary, Env, NewBinary, Resource, ResourceArc};
use std::sync::{Mutex, RwLock};
use stream_doctor_native::DecodingError;
use stream_doctor_native::audio_fingerprint::{Describer, Listener, Params};
use stream_doctor_native::bar::{self, Bar, BarError};
use stream_doctor_native::frame_matcher::{FrameMatcher, References};
use stream_doctor_native::picture;
use stream_doctor_native::tone::{self, Tone};
use stream_doctor_native::wide_thumbnail;

mod atoms {
    rustler::atoms! {
        ok,
        markers_not_found,
        parity_mismatch,
    }
}

struct BarResource(Bar);

#[rustler::resource_impl]
impl Resource for BarResource {}

struct ToneResource(Tone);

#[rustler::resource_impl]
impl Resource for ToneResource {}

struct ReferencesResource(RwLock<References>);

#[rustler::resource_impl]
impl Resource for ReferencesResource {}

struct MatcherResource {
    matcher: Mutex<FrameMatcher>,
    references: ResourceArc<ReferencesResource>,
}

#[rustler::resource_impl]
impl Resource for MatcherResource {}

struct AudioDescriberResource(Mutex<Describer>);

#[rustler::resource_impl]
impl Resource for AudioDescriberResource {}

struct AudioListenerResource {
    listener: Mutex<Listener>,
    references: ResourceArc<ReferencesResource>,
}

#[rustler::resource_impl]
impl Resource for AudioListenerResource {}

fn copy<'a>(env: Env<'a>, bytes: &[u8]) -> NewBinary<'a> {
    let mut out = NewBinary::new(env, bytes.len());
    out.as_mut_slice().copy_from_slice(bytes);
    out
}

fn decoding_error(error: DecodingError) -> Atom {
    match error {
        DecodingError::MarkersNotFound => atoms::markers_not_found(),
        DecodingError::ParityMismatch => atoms::parity_mismatch(),
    }
}

#[rustler::nif]
fn bar_new(width: u32, height: u32) -> Result<ResourceArc<BarResource>, String> {
    match Bar::new(width, height) {
        Ok(bar) => Ok(ResourceArc::new(BarResource(bar))),
        Err(BarError::TooNarrow(needed)) => Err(format!(
            "video is too narrow for the frame-number bar: {width}px, needs {needed}px"
        )),
        Err(BarError::TooShort(needed)) => Err(format!(
            "video is too short for the frame-number bar: {height}px, needs {needed}px"
        )),
    }
}

#[rustler::nif]
fn bar_max_frame() -> u32 {
    bar::max_frame()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bar_encode<'a>(
    env: Env<'a>,
    bar: &BarResource,
    payload: Binary<'a>,
    frame_number: u32,
) -> Binary<'a> {
    let mut out = copy(env, payload.as_slice());
    bar.0.encode(out.as_mut_slice(), frame_number);
    out.into()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bar_decode(bar: &BarResource, payload: Binary) -> Result<u32, Atom> {
    bar.0.decode(payload.as_slice()).map_err(decoding_error)
}

#[rustler::nif]
fn tone_new(sample_rate: u32) -> ResourceArc<ToneResource> {
    ResourceArc::new(ToneResource(Tone::new(sample_rate)))
}

#[rustler::nif]
fn tone_max_symbol() -> u32 {
    tone::max_symbol()
}

#[rustler::nif]
fn tone_symbol_ms() -> u32 {
    tone::symbol_ms()
}

#[rustler::nif]
fn tone_scan_symbols() -> u32 {
    tone::scan_symbols()
}

#[rustler::nif]
fn tone_symbol_bytes(tone: &ToneResource) -> u32 {
    tone.0.symbol_bytes()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn tone_encode<'a>(
    env: Env<'a>,
    tone: &ToneResource,
    payload: Binary<'a>,
    symbol_number: u32,
) -> Binary<'a> {
    let mut out = copy(env, payload.as_slice());
    tone.0
        .encode(tone::S16leMut(out.as_mut_slice()), symbol_number);
    out.into()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn tone_find_alignment(tone: &ToneResource, payload: Binary) -> Result<u32, Atom> {
    tone.0
        .find_alignment(tone::S16le(payload.as_slice()))
        .map_err(decoding_error)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn tone_decode(tone: &ToneResource, payload: Binary) -> Result<u32, Atom> {
    tone.0
        .decode(tone::S16le(payload.as_slice()))
        .map_err(decoding_error)
}

#[rustler::nif(name = "video_black?", schedule = "DirtyCpu")]
fn video_black(frame: Binary, width: u32, height: u32) -> bool {
    picture::is_black(frame.as_slice(), width, height)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn wide_thumbnail<'a>(env: Env<'a>, frame: Binary<'a>, width: u32, height: u32) -> Binary<'a> {
    copy(
        env,
        &wide_thumbnail::wide_thumbnail(frame.as_slice(), width, height),
    )
    .into()
}

#[rustler::nif]
fn references_new() -> ResourceArc<ReferencesResource> {
    ResourceArc::new(ReferencesResource(RwLock::new(References::default())))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn references_insert(references: &ReferencesResource, index: u64, wide: Binary) -> Atom {
    references.0.write().unwrap().insert(index, wide.as_slice());
    atoms::ok()
}

#[rustler::nif]
fn matcher_new(references: ResourceArc<ReferencesResource>) -> ResourceArc<MatcherResource> {
    ResourceArc::new(MatcherResource {
        matcher: Mutex::new(FrameMatcher::default()),
        references,
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn matcher_observe(matcher: &MatcherResource, wide: Binary, tag: i64) -> Vec<(i64, u64)> {
    let references = matcher.references.0.read().unwrap();
    matcher
        .matcher
        .lock()
        .unwrap()
        .observe(&references, wide.as_slice(), tag)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn matcher_finish(matcher: &MatcherResource) -> Vec<(i64, u64)> {
    let references = matcher.references.0.read().unwrap();
    matcher.matcher.lock().unwrap().finish(&references)
}

fn pcm_samples(pcm: &[u8]) -> Vec<i16> {
    assert!(
        pcm.len().is_multiple_of(2),
        "s16le audio must have an even byte count, got {}",
        pcm.len()
    );
    pcm.as_chunks::<2>()
        .0
        .iter()
        .map(|pair| i16::from_le_bytes(*pair))
        .collect()
}

fn descriptors<'a>(env: Env<'a>, items: Vec<(u64, Vec<u8>)>) -> Vec<(u64, Binary<'a>)> {
    items
        .into_iter()
        .map(|(index, bytes)| (index, copy(env, &bytes).into()))
        .collect()
}

#[rustler::nif]
fn audio_references_new() -> ResourceArc<ReferencesResource> {
    ResourceArc::new(ReferencesResource(RwLock::new(
        Params::default().references(),
    )))
}

#[rustler::nif]
fn audio_describer_new() -> ResourceArc<AudioDescriberResource> {
    ResourceArc::new(AudioDescriberResource(Mutex::new(Describer::new(
        Params::default(),
    ))))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_describer_push<'a>(
    env: Env<'a>,
    describer: &AudioDescriberResource,
    pcm: Binary<'a>,
) -> Vec<(u64, Binary<'a>)> {
    let samples = pcm_samples(pcm.as_slice());
    descriptors(env, describer.0.lock().unwrap().push(&samples))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_describer_finish<'a>(
    env: Env<'a>,
    describer: &AudioDescriberResource,
) -> Vec<(u64, Binary<'a>)> {
    descriptors(env, describer.0.lock().unwrap().finish())
}

#[rustler::nif]
fn audio_listener_new(
    references: ResourceArc<ReferencesResource>,
) -> ResourceArc<AudioListenerResource> {
    ResourceArc::new(AudioListenerResource {
        listener: Mutex::new(Listener::new(Params::default())),
        references,
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_listener_push(listener: &AudioListenerResource, pcm: Binary) -> Vec<(u64, f64)> {
    let samples = pcm_samples(pcm.as_slice());
    let references = listener.references.0.read().unwrap();
    let numbered = listener
        .listener
        .lock()
        .unwrap()
        .push(&references, &samples);
    numbered
        .into_iter()
        .map(|n| (n.symbol, n.position))
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_listener_finish(listener: &AudioListenerResource) -> Vec<(u64, f64)> {
    let references = listener.references.0.read().unwrap();
    let numbered = listener.listener.lock().unwrap().finish(&references);
    numbered
        .into_iter()
        .map(|n| (n.symbol, n.position))
        .collect()
}

rustler::init!("Elixir.StreamDoctor.Native");
