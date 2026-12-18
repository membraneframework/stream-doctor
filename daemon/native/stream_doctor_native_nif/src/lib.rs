use rustler::{Atom, Binary, Env, NewBinary, Resource, ResourceArc};
use std::sync::{Mutex, RwLock};
use stream_doctor_native::DecodingError;
use stream_doctor_native::audio_fingerprint::{Describer, Listener, Numbered, references};
use stream_doctor_native::bar::{self, Bar, BarError};
use stream_doctor_native::matcher::{DescriptorError, Matcher, References};
use stream_doctor_native::picture;
use stream_doctor_native::thumbnail;
use stream_doctor_native::tone::{self, Tone};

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

struct VideoMatcherResource {
    matcher: Mutex<Matcher>,
    references: ResourceArc<ReferencesResource>,
}

#[rustler::resource_impl]
impl Resource for VideoMatcherResource {}

struct AudioDescriberResource(Mutex<Describer>);

#[rustler::resource_impl]
impl Resource for AudioDescriberResource {}

struct AudioMatcherResource {
    listener: Mutex<Listener>,
    references: ResourceArc<ReferencesResource>,
}

#[rustler::resource_impl]
impl Resource for AudioMatcherResource {}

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

fn descriptor_error(error: DescriptorError) -> String {
    match error {
        DescriptorError::WrongLength { expected, got } => {
            format!("expected a descriptor of {expected} bytes, got {got} bytes")
        }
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
fn thumbnail<'a>(env: Env<'a>, frame: Binary<'a>, width: u32, height: u32) -> Binary<'a> {
    copy(env, &thumbnail::thumbnail(frame.as_slice(), width, height)).into()
}

#[rustler::nif]
fn video_references_new() -> ResourceArc<ReferencesResource> {
    ResourceArc::new(ReferencesResource(RwLock::new(References::default())))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn references_insert(
    references: &ReferencesResource,
    index: u64,
    descriptor: Binary,
) -> Result<Atom, String> {
    references
        .0
        .write()
        .unwrap()
        .insert(index, descriptor.as_slice())
        .map(|()| atoms::ok())
        .map_err(descriptor_error)
}

#[rustler::nif]
fn video_matcher_new(
    references: ResourceArc<ReferencesResource>,
) -> ResourceArc<VideoMatcherResource> {
    ResourceArc::new(VideoMatcherResource {
        matcher: Mutex::new(Matcher::default()),
        references,
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn video_matcher_observe(
    matcher: &VideoMatcherResource,
    thumbnail: Binary,
    tag: i64,
) -> Result<Vec<(u64, i64)>, String> {
    let references = matcher.references.0.read().unwrap();
    matcher
        .matcher
        .lock()
        .unwrap()
        .observe(&references, thumbnail.as_slice(), tag)
        .map_err(descriptor_error)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn video_matcher_finish(matcher: &VideoMatcherResource) -> Vec<(u64, i64)> {
    let references = matcher.references.0.read().unwrap();
    matcher.matcher.lock().unwrap().finish(&references)
}

fn pcm_samples(pcm: &[u8]) -> Result<Vec<i16>, String> {
    let (pairs, rest) = pcm.as_chunks::<2>();
    if rest.is_empty() {
        Ok(pairs.iter().map(|pair| i16::from_le_bytes(*pair)).collect())
    } else {
        Err(format!(
            "s16le audio must have an even byte count, got {}",
            pcm.len()
        ))
    }
}

fn numbered(items: Vec<Numbered>) -> Vec<(u64, Option<i64>)> {
    items.into_iter().map(|n| (n.symbol, n.pts)).collect()
}

#[rustler::nif]
fn audio_references_new() -> ResourceArc<ReferencesResource> {
    ResourceArc::new(ReferencesResource(RwLock::new(references())))
}

#[rustler::nif]
fn audio_describer_new() -> ResourceArc<AudioDescriberResource> {
    ResourceArc::new(AudioDescriberResource(Mutex::new(Describer::default())))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_describer_push<'a>(
    env: Env<'a>,
    describer: &AudioDescriberResource,
    pcm: Binary<'a>,
    pts: Option<i64>,
) -> Result<Vec<(u64, Binary<'a>)>, String> {
    let samples = pcm_samples(pcm.as_slice())?;
    let described = describer.0.lock().unwrap().push(&samples, pts);
    Ok(described
        .into_iter()
        .map(|(index, bytes)| (index, copy(env, &bytes).into()))
        .collect())
}

#[rustler::nif]
fn audio_matcher_new(
    references: ResourceArc<ReferencesResource>,
) -> ResourceArc<AudioMatcherResource> {
    ResourceArc::new(AudioMatcherResource {
        listener: Mutex::new(Listener::default()),
        references,
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_matcher_observe(
    matcher: &AudioMatcherResource,
    pcm: Binary,
    pts: Option<i64>,
) -> Result<Vec<(u64, Option<i64>)>, String> {
    let samples = pcm_samples(pcm.as_slice())?;
    let references = matcher.references.0.read().unwrap();
    matcher
        .listener
        .lock()
        .unwrap()
        .push(&references, &samples, pts)
        .map(numbered)
        .map_err(descriptor_error)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn audio_matcher_finish(matcher: &AudioMatcherResource) -> Vec<(u64, Option<i64>)> {
    let references = matcher.references.0.read().unwrap();
    numbered(matcher.listener.lock().unwrap().finish(&references))
}

rustler::init!("Elixir.StreamDoctor.Native");
