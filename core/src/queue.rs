//! What plays next: Spirc reports the queue as bare URIs; this resolves
//! them to tracks through the session's batched, cached lookup and reports
//! the result once per change.

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};

use librespot_core::SpotifyUri;
use librespot_playback::player::QueueTrack;

use crate::{events::Event, reads::Reads};

/// About a screenful of upcoming tracks sent to Swift.
const SHOWN: usize = 20;
/// Batch size for warming `Reads`'s track cache when any shown track misses.
/// Stays within Spotify's 50-entity batch limit and cuts track-skip lookups by ~30x.
const PREFETCH: usize = 50;

pub struct QueueResolver {
    reads: Arc<Reads>,
    latest: Arc<AtomicU64>,
    last: Mutex<Option<(String, Vec<QueueTrack>)>>,
}

impl QueueResolver {
    pub fn new(reads: Arc<Reads>) -> Self {
        Self {
            reads,
            latest: Arc::default(),
            last: Mutex::default(),
        }
    }

    /// Resolves `next` and emits the first `SHOWN` tracks, unless a newer queue
    /// arrives first. Emits synchronously when all shown tracks are already
    /// cached; otherwise prefetches up to `PREFETCH` upcoming tracks in one batch.
    pub fn update(
        &self,
        context_uri: String,
        next: Vec<QueueTrack>,
        emit: impl Fn(Event) + Send + 'static,
    ) {
        let mut entries: Vec<(SpotifyUri, bool)> = Vec::with_capacity(PREFETCH);
        let mut kept: Vec<QueueTrack> = Vec::with_capacity(PREFETCH);
        for track in next {
            let Ok(uri) = SpotifyUri::from_uri(&track.uri) else {
                continue;
            };
            if !uri.is_playable() {
                continue;
            }
            entries.push((uri, track.provider == "queue"));
            kept.push(track);
            if entries.len() >= PREFETCH {
                break;
            }
        }
        *self
            .last
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some((context_uri.clone(), kept));
        let generation = self.latest.fetch_add(1, Ordering::SeqCst) + 1;
        let shown_len = entries.len().min(SHOWN);
        let shown_entries = &entries[..shown_len];

        // Fast path: every shown track is already cached — zero network I/O and no spawn.
        let mut cached_shown = Vec::with_capacity(shown_len);
        let mut all_cached = true;
        for (uri, is_manual) in shown_entries {
            if let Some(track) = self.reads.cached_track(&uri.to_uri()) {
                cached_shown.push((*is_manual, track));
            } else {
                all_cached = false;
                break;
            }
        }
        if all_cached {
            if self.latest.load(Ordering::SeqCst) == generation {
                emit(build_queue_event(context_uri, cached_shown));
            }
            return;
        }

        // Cold path: warm up to PREFETCH uncached tracks in a single batched lookup,
        // then emit the first SHOWN tracks.
        let (reads, latest) = (self.reads.clone(), self.latest.clone());
        let mut batch_uris: Vec<SpotifyUri> = shown_entries
            .iter()
            .map(|(uri, _)| uri.clone())
            .collect();
        for (uri, _) in entries.iter().skip(shown_len) {
            if !reads.has_cached_track(&uri.to_uri()) {
                batch_uris.push(uri.clone());
            }
        }
        let shown_flags: Vec<bool> = shown_entries.iter().map(|(_, is_manual)| *is_manual).collect();
        tokio::spawn(async move {
            let Ok(tracks) = reads.tracks(&batch_uris).await else {
                return;
            };
            if latest.load(Ordering::SeqCst) == generation {
                let resolved: Vec<(bool, crate::events::Track)> = shown_flags
                    .into_iter()
                    .zip(tracks.into_iter().take(shown_len))
                    .filter_map(|(is_manual, track)| Some((is_manual, track?)))
                    .collect();
                emit(build_queue_event(context_uri, resolved));
            }
        });
    }

    /// Re-resolves the last reported queue (e.g. after a metadata language change).
    pub fn refresh(&self, emit: impl Fn(Event) + Send + 'static) {
        let snapshot = self
            .last
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .clone();
        if let Some((context_uri, next)) = snapshot {
            self.update(context_uri, next, emit);
        }
    }
}

fn build_queue_event(context_uri: String, items: Vec<(bool, crate::events::Track)>) -> Event {
    let mut tracks = Vec::with_capacity(items.len());
    let mut manual_count = 0usize;
    for (is_manual, track) in items {
        if is_manual && tracks.len() == manual_count {
            manual_count += 1;
        }
        tracks.push(track);
    }
    Event::Queue {
        context_uri,
        tracks,
        manual_count,
    }
}
