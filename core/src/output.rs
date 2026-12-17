//! The audio output: a sink that plays through the device Swift chose and
//! moves to another one between two packets, without a new player or
//! session.
//!
//! librespot's own Rodio sink opens its device once, when the player is
//! built, and panics when that device is missing. This one opens lazily,
//! reopens whenever the choice changes, and falls back to the system
//! default output when the chosen device is gone.

use std::{
    sync::{
        LazyLock, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::Duration,
};

/// Maximum queued packets in Rodio (~110 ms at ~18.5 ms/packet). Keeps audio
/// glitch-free while making pause, seek, track skips and volume responsive.
const MAX_BUFFERED_PACKETS: usize = 6;

use cpal::traits::{DeviceTrait, HostTrait};
use librespot_playback::{
    NUM_CHANNELS, SAMPLE_RATE,
    audio_backend::{Sink, SinkError, SinkResult},
    config::AudioFormat,
    convert::Converter,
    decoder::AudioPacket,
};

/// The device to play through, by its Core Audio name (`None`: the system
/// default), and a count of changes so a sink notices one.
struct Choice {
    device: Mutex<Option<String>>,
    changes: AtomicU64,
}

static CHOICE: LazyLock<Choice> = LazyLock::new(|| Choice {
    device: Mutex::new(None),
    changes: AtomicU64::new(0),
});

/// Plays through `device` from the next packet on, or through the system
/// default output for `None`. Every call reopens the output, so Swift can
/// also call it when the system default changes.
pub fn choose(device: Option<String>) {
    log::info!(
        "audio output: {}",
        device.as_deref().unwrap_or("system default")
    );
    // The counter moves under the same lock as the device, so `chosen` never
    // pairs one choice's device with another's count.
    let mut chosen = CHOICE.device.lock().unwrap_or_else(|p| p.into_inner());
    *chosen = device;
    CHOICE.changes.fetch_add(1, Ordering::Release);
}

fn changes() -> u64 {
    CHOICE.changes.load(Ordering::Acquire)
}

fn chosen() -> (u64, Option<String>) {
    let device = CHOICE.device.lock().unwrap_or_else(|p| p.into_inner());
    (changes(), device.clone())
}

struct Open {
    change: u64,
    sink: rodio::Sink,
    stream: rodio::OutputStream,
}

impl Open {
    /// Whether another device was chosen since this one opened. A device
    /// that went away stops taking audio, so waits on it end then too.
    fn superseded(&self) -> bool {
        changes() != self.change
    }
}

pub struct OutputSink {
    format: AudioFormat,
    open: Option<Open>,
    running: bool,
}

impl OutputSink {
    pub fn new(format: AudioFormat) -> Self {
        Self {
            format,
            open: None,
            running: false,
        }
    }

    /// The open output, reopened first when the choice changed since.
    fn current(&mut self) -> SinkResult<&Open> {
        let change = changes();
        if self.open.as_ref().is_some_and(|open| open.change == change) {
            return Ok(self.open.as_ref().expect("checked above"));
        }
        let (change, device) = chosen();
        if self.open.as_ref().is_none_or(|open| open.change != change) {
            // Drop the old stream first: it stops at once, and two streams
            // never play at the same moment.
            self.open = None;
            let (sink, stream) = open(device.as_deref(), self.format)?;
            if self.running {
                sink.play();
            } else {
                sink.pause();
            }
            self.open = Some(Open {
                change,
                sink,
                stream,
            });
        }
        Ok(self.open.as_ref().expect("opened above"))
    }
}

impl Sink for OutputSink {
    fn start(&mut self) -> SinkResult<()> {
        self.running = true;
        self.current()?.sink.play();
        Ok(())
    }

    /// Stops and discards buffered audio immediately without blocking on the
    /// audio device (which would hang if a Bluetooth/USB output disappeared).
    /// Replacing the `rodio::Sink` on the existing mixer marks the old sink
    /// stopped in `Drop` (lock-free, non-blocking) so a subsequent `start()`
    /// never plays a stale tail and does not reopen Core Audio.
    /// Never fails: librespot's player exits the process when stopping does.
    fn stop(&mut self) -> SinkResult<()> {
        self.running = false;
        if let Some(open) = &mut self.open {
            let fresh = rodio::Sink::connect_new(open.stream.mixer());
            fresh.pause();
            open.sink = fresh;
        }
        Ok(())
    }

    fn write(&mut self, packet: AudioPacket, converter: &mut Converter) -> SinkResult<()> {
        let samples = packet
            .samples()
            .map_err(|e| SinkError::OnWrite(e.to_string()))?;
        let samples_f32: &[f32] = &converter.f64_to_f32(samples);
        let source = rodio::buffer::SamplesBuffer::new(
            NUM_CHANNELS as cpal::ChannelCount,
            SAMPLE_RATE,
            samples_f32,
        );
        let open = self.current()?;
        open.sink.append(source);
        while open.sink.len() > MAX_BUFFERED_PACKETS && !open.superseded() {
            thread::sleep(Duration::from_millis(5));
        }
        Ok(())
    }
}

/// Opens `name`, or the default output when it is `None` or missing.
fn open(name: Option<&str>, format: AudioFormat) -> SinkResult<(rodio::Sink, rodio::OutputStream)> {
    let host = cpal::default_host();
    let named = name.and_then(|name| {
        let found = host
            .output_devices()
            .ok()?
            .find(|device| device.name().is_ok_and(|n| n == name));
        if found.is_none() {
            log::warn!("audio device \"{name}\" is not available; using the default output");
        }
        found
    });
    let device = named
        .or_else(|| host.default_output_device())
        .ok_or_else(|| SinkError::ConnectionRefused("no audio output device".into()))?;
    log::info!(
        "opening audio device: {}",
        device.name().as_deref().unwrap_or("[unknown name]")
    );

    // Native stereo 44.1 kHz first, then the device's own rate (Rodio
    // resamples), then whatever the device prefers.
    let refused = |e: &dyn std::fmt::Display| SinkError::ConnectionRefused(e.to_string());
    let default_config = device.default_output_config().map_err(|e| refused(&e))?;
    let config = device
        .supported_output_configs()
        .map_err(|e| refused(&e))?
        .find(|c| c.channels() == NUM_CHANNELS as cpal::ChannelCount)
        .and_then(|c| {
            c.try_with_sample_rate(cpal::SampleRate(SAMPLE_RATE))
                .or_else(|| c.try_with_sample_rate(default_config.sample_rate()))
        })
        .unwrap_or(default_config);
    let sample_format = match format {
        AudioFormat::F64 => cpal::SampleFormat::F64,
        AudioFormat::F32 => cpal::SampleFormat::F32,
        AudioFormat::S32 => cpal::SampleFormat::I32,
        AudioFormat::S24 | AudioFormat::S24_3 => cpal::SampleFormat::I24,
        AudioFormat::S16 => cpal::SampleFormat::I16,
    };
    let mut stream = match rodio::OutputStreamBuilder::default()
        .with_device(device.clone())
        .with_config(&config.config())
        .with_sample_format(sample_format)
        .open_stream()
    {
        Ok(stream) => stream,
        Err(e) => {
            log::warn!("unable to open the exact output format, falling back: {e}");
            rodio::OutputStreamBuilder::from_device(device)
                .and_then(|builder| builder.open_stream_or_fallback())
                .map_err(|e| refused(&e))?
        }
    };
    stream.log_on_drop(false);
    let sink = rodio::Sink::connect_new(stream.mixer());
    Ok((sink, stream))
}
