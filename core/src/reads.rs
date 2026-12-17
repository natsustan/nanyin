//! Catalogue reads over the streaming session, for what the app's Web API
//! grant cannot read: since late 2024, Development Mode apps get no access
//! to playlists the listener does not own, nor to an artist's top tracks.
//! The session speaks the protocol Spotify's own clients use, as spotifast
//! does. Also resolves the play queue's tracks, so all go through one
//! batched, cached lookup. A song's credits come the same way, as the
//! desktop client reads them.

use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

use http::{
    HeaderMap, Method,
    header::{ACCEPT_LANGUAGE, HeaderValue},
};
use librespot_core::{Error, Session, SpotifyUri, error::ErrorKind, spotify_id::SpotifyId};
use librespot_metadata::{
    Artist, Metadata, Playlist, Track as SessionTrack, artist::CountryTopTracks,
    playlist::attribute::PlaylistAttributes,
};
use librespot_protocol::{
    extended_metadata::{
        BatchedEntityRequest, BatchedExtensionResponse, EntityRequest, ExtensionQuery,
    },
    extension_kind::ExtensionKind,
    metadata::Track as TrackMessage,
};
use protobuf::{EnumOrUnknown, Message};
use serde::{Deserialize, Serialize};

use crate::{
    events::Track,
    pathfinder::{ArtistOverview, HomeShelves, Image, Pathfinder, RelatedArtist, ReleaseAlbum},
};

/// Rows per page, as the Web API's limit.
const PAGE: usize = 50;
/// Songs on an artist's Popular list, as Spotify's own clients show.
const TOP: usize = 10;
/// Lists kept between pages of one read; past this the least recently
/// read is let go.
const KEPT: usize = 8;
/// How long a playlist's first page stays fresh when flipping back and forth.
const PLAYLIST_TTL: Duration = Duration::from_secs(30);
/// Artist top-tracks cache capacity and lifetime, aligned with Pathfinder.
const TOP_TRACKS_CACHE_LIMIT: usize = 32;
const TOP_TRACKS_CACHE_AGE: Duration = Duration::from_secs(600);
/// Tracks remembered; past this the oldest quarter is evicted instead of
/// clearing the whole cache.
const REMEMBERED: usize = 2000;
const REMEMBERED_AFTER_EVICT: usize = 1500;

#[derive(Debug, Serialize, PartialEq)]
pub struct PlaylistPage {
    /// The songs in the whole list; episodes and local files are not shown.
    pub total: usize,
    pub rows: Vec<PlaylistRow>,
    /// The offset of the next page, or none at the end.
    pub next: Option<usize>,
    /// Header metadata from the playlist itself, sent on the first page so
    /// entries the Web API left blank still get a title, description and cover.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<Image>,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct PlaylistRow {
    /// Position among the list's songs; a song Spotify no longer has is
    /// left out.
    pub index: usize,
    pub added_at_ms: Option<i64>,
    pub track: Track,
}

/// A song's credits as Spotify's own clients show them: roles (performers,
/// writers, producers), each with the people credited, and the labels or
/// distributors that supplied them. Read from the desktop client's
/// `track-credits-view`; anything missing reads as empty.
#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct Credits {
    #[serde(rename(deserialize = "roleCredits"))]
    pub roles: Vec<Role>,
    #[serde(rename(deserialize = "sourceNames"))]
    pub sources: Vec<String>,
}

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct Role {
    #[serde(rename(deserialize = "roleTitle"))]
    pub title: String,
    pub artists: Vec<Credit>,
}

#[derive(Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct Credit {
    pub name: String,
    /// Empty for someone with no artist page.
    pub uri: String,
    /// "Composer", "Lyricist", "Lead Vocal"…
    pub subroles: Vec<String>,
}

/// One line of Spotify lyrics, optionally timed to its start in milliseconds.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct LyricsLine {
    pub start_time_ms: Option<u32>,
    pub text: String,
}

/// Lyrics fetched from Spotify's `color-lyrics` service, shaped like `NanyinKit.Lyrics`.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Lyrics {
    pub lines: Vec<LyricsLine>,
    pub synced: bool,
    pub instrumental: bool,
    pub source: String,
}

/// Wrapped reply so `lyrics: None` serializes as `{"lyrics": null}` rather than
/// a bare null `ok` field in `Event::Reply`.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct LyricsReply {
    pub lyrics: Option<Lyrics>,
}

/// A playlist's songs and header as fetched once, paged through without
/// fetching again.
struct KeptPlaylist {
    items: Vec<(SpotifyUri, Option<i64>)>,
    name: Option<String>,
    description: Option<String>,
    images: Vec<Image>,
    fetched_at: Instant,
}

type InFlightKey = (u64, String);
type InFlightOutcome = Option<Result<(), String>>;
type InFlightReceiver = tokio::sync::watch::Receiver<InFlightOutcome>;
type InFlightSender = tokio::sync::watch::Sender<InFlightOutcome>;

#[derive(Default)]
struct CacheState {
    accept_language: Option<String>,
    generation: u64,
    tick: u64,
    /// Most recently read last.
    lists: VecDeque<(String, Arc<KeptPlaylist>)>,
    /// URI -> (last-access tick, track).
    known: HashMap<String, (u64, Track)>,
    /// In-flight `/extended-metadata` lookups keyed by `(generation, uri)`,
    /// coalescing concurrent callers without leaking across language changes.
    /// Value is `None` while pending, `Some(Ok(()))` on success, or
    /// `Some(Err(message))` if the leader failed or was cancelled.
    in_flight: HashMap<InFlightKey, InFlightReceiver>,
    /// Artist id -> (fetched_at, top tracks).
    top_tracks: HashMap<String, (Instant, Vec<Track>)>,
}

pub struct Reads {
    session: Session,
    pathfinder: Pathfinder,
    state: Mutex<CacheState>,
}

impl Reads {
    pub fn new(session: Session, accept_language: Option<String>) -> Self {
        let sanitized = sanitize_accept_language(accept_language);
        let pathfinder = Pathfinder::new(session.clone(), sanitized.clone());
        Self {
            session,
            pathfinder,
            state: Mutex::new(CacheState {
                accept_language: sanitized,
                ..CacheState::default()
            }),
        }
    }

    fn lock_state(&self) -> MutexGuard<'_, CacheState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn has_accept_language(&self) -> bool {
        self.lock_state().accept_language.is_some()
    }

    pub fn set_accept_language(&self, accept_language: Option<String>) {
        let sanitized = sanitize_accept_language(accept_language);
        {
            let mut state = self.lock_state();
            state.accept_language = sanitized.clone();
            state.generation = state.generation.wrapping_add(1);
            state.known.clear();
            state.lists.clear();
            state.top_tracks.clear();
            state.in_flight.clear();
        }
        self.pathfinder.set_accept_language(sanitized);
    }

    fn language_headers(&self) -> Option<HeaderMap> {
        headers_for(self.lock_state().accept_language.as_deref())
    }

    pub async fn new_releases(&self, force: bool) -> Result<Vec<ReleaseAlbum>, Error> {
        self.pathfinder.new_releases(force).await
    }

    pub async fn made_for_you(&self, timezone: &str, force: bool) -> Result<HomeShelves, Error> {
        self.pathfinder.made_for_you(timezone, force).await
    }

    pub async fn artist_overview(&self, id: &str) -> Result<ArtistOverview, Error> {
        self.pathfinder.artist_overview(id).await
    }

    pub async fn related_artists(&self, id: &str) -> Result<Vec<RelatedArtist>, Error> {
        self.pathfinder.related_artists(id).await
    }

    /// One page of a playlist's songs. Reuses a freshly fetched list when
    /// navigating back within `PLAYLIST_TTL`, and always reuses it for later pages.
    pub async fn playlist(&self, id: &str, offset: usize) -> Result<PlaylistPage, Error> {
        let kept = match self
            .kept(id)
            .filter(|kept| offset > 0 || kept.fetched_at.elapsed() < PLAYLIST_TTL)
        {
            Some(kept) => kept,
            None => self.fetch(id).await?,
        };
        let list = &kept.items;
        let end = (offset + PAGE).min(list.len());
        let page = list.get(offset..end).unwrap_or_default();
        let uris: Vec<SpotifyUri> = page.iter().map(|(uri, _)| uri.clone()).collect();
        let tracks = self.tracks(&uris).await?;
        let rows = page
            .iter()
            .zip(tracks)
            .enumerate()
            .filter_map(|(i, ((_, added), track))| {
                Some(PlaylistRow {
                    index: offset + i,
                    added_at_ms: *added,
                    track: track?,
                })
            })
            .collect();
        Ok(PlaylistPage {
            total: list.len(),
            rows,
            next: (end < list.len()).then_some(end),
            name: (offset == 0).then(|| kept.name.clone()).flatten(),
            description: (offset == 0).then(|| kept.description.clone()).flatten(),
            images: if offset == 0 {
                kept.images.clone()
            } else {
                Vec::new()
            },
        })
    }

    /// An artist's most played songs in the account's country (or
    /// worldwide when Spotify ranks none there): one artist fetch, then one
    /// batched track lookup, cached briefly like Pathfinder artist data.
    pub async fn top_tracks(&self, id: &str) -> Result<Vec<Track>, Error> {
        let lang_gen = {
            let state = self.lock_state();
            if let Some((at, tracks)) = state.top_tracks.get(id)
                && at.elapsed() < TOP_TRACKS_CACHE_AGE
            {
                return Ok(tracks.clone());
            }
            state.generation
        };
        let uri = SpotifyUri::Artist {
            id: SpotifyId::from_base62(id)?,
        };
        let artist = Artist::get(&self.session, &uri).await?;
        let uris = top_track_uris(&artist.top_tracks, &self.session.country());
        let tracks: Vec<Track> = self.tracks(&uris).await?.into_iter().flatten().collect();
        let mut state = self.lock_state();
        if state.generation == lang_gen {
            if state.top_tracks.len() >= TOP_TRACKS_CACHE_LIMIT
                && !state.top_tracks.contains_key(id)
                && let Some(oldest) = state
                    .top_tracks
                    .iter()
                    .min_by_key(|(_, (at, _))| *at)
                    .map(|(key, _)| key.clone())
            {
                state.top_tracks.remove(&oldest);
            }
            state
                .top_tracks
                .insert(id.to_owned(), (Instant::now(), tracks.clone()));
        }
        Ok(tracks)
    }

    /// A song's credits: one request, made when the listener asks.
    pub async fn credits(&self, id: &str) -> Result<Credits, Error> {
        let id = SpotifyId::from_base62(id)?;
        let endpoint = format!(
            "/track-credits-view/v0/experimental/{}/credits",
            id.to_base62()
        );
        let body = self
            .session
            .spclient()
            .request_as_json(&Method::GET, &endpoint, self.language_headers(), None)
            .await?;
        Ok(serde_json::from_slice(&body)?)
    }

    /// A song's lyrics from Spotify's `color-lyrics` endpoint, made only when
    /// the listener has the lyrics panel open. Returns `lyrics: None` on 404.
    pub async fn lyrics(
        &self,
        id: &str,
        cover_file_id: Option<&str>,
    ) -> Result<LyricsReply, Error> {
        let spotify_id = SpotifyId::from_base62(id)?;
        let cover = match cover_file_id.filter(|c| is_hex_file_id(c)) {
            Some(c) => Some(c.to_owned()),
            None => self.track_cover_file_id(&spotify_id).await,
        };
        let endpoint = lyrics_endpoint(&spotify_id, cover.as_deref());
        match self
            .session
            .spclient()
            .request_as_json(&Method::GET, &endpoint, None, None)
            .await
        {
            Ok(body) => Ok(LyricsReply {
                lyrics: parse_spotify_lyrics(&body),
            }),
            Err(error) if error.kind == ErrorKind::NotFound => Ok(LyricsReply { lyrics: None }),
            Err(error) => Err(error),
        }
    }

    async fn track_cover_file_id(&self, id: &SpotifyId) -> Option<String> {
        let uri = SpotifyUri::Track { id: *id };
        if let Some(cover_url) = self
            .cached_track(&uri.to_uri())
            .and_then(|track| track.cover_url)
            && let Some(file_id) = extract_cover_file_id(&cover_url)
        {
            return Some(file_id.to_owned());
        }
        let track = SessionTrack::get(&self.session, &uri).await.ok()?;
        track.album.covers.first().map(|cover| cover.id.to_string())
    }

    /// Returns a track already in the session metadata cache, without network I/O.
    pub fn cached_track(&self, uri: &str) -> Option<Track> {
        let mut state = self.lock_state();
        let tick = next_tick(&mut state.tick);
        let entry = state.known.get_mut(uri)?;
        entry.0 = tick;
        Some(entry.1.clone())
    }

    /// Whether `uri` is already present in the session metadata cache.
    pub fn has_cached_track(&self, uri: &str) -> bool {
        self.lock_state().known.contains_key(uri)
    }

    /// The tracks at `uris`, in order; none where Spotify has no song.
    /// Known tracks are not asked for again; concurrent requests for the same
    /// URI coalesce, and remaining URIs go in batched requests (≤ 50 each).
    pub async fn tracks(&self, uris: &[SpotifyUri]) -> Result<Vec<Option<Track>>, Error> {
        let keys: Vec<String> = uris.iter().map(SpotifyUri::to_uri).collect();
        let (lang_gen, headers, to_fetch, waits, mut guard) = {
            let mut state = self.lock_state();
            let lang_gen = state.generation;
            let mut seen = HashSet::new();
            let mut to_fetch = Vec::new();
            let mut waits = Vec::new();
            let mut senders = Vec::new();
            for key in &keys {
                if !key.starts_with("spotify:track:")
                    || state.known.contains_key(key)
                    || !seen.insert(key.as_str())
                {
                    continue;
                }
                let flight_key = (lang_gen, key.clone());
                if let Some(rx) = state.in_flight.get(&flight_key) {
                    waits.push((key.clone(), rx.clone()));
                } else {
                    let (tx, rx) = tokio::sync::watch::channel(None);
                    state.in_flight.insert(flight_key.clone(), rx);
                    to_fetch.push(key.clone());
                    senders.push((flight_key, tx));
                }
            }
            (
                lang_gen,
                headers_for(state.accept_language.as_deref()),
                to_fetch,
                waits,
                InFlightGuard {
                    reads: self,
                    entries: senders,
                    outcome: Err("lookup cancelled".into()),
                },
            )
        };

        let mut fetched_fallback: Option<HashMap<String, Track>> = None;
        if !to_fetch.is_empty() {
            let mut found = HashMap::new();
            for chunk in to_fetch.chunks(PAGE) {
                match self.look_up(chunk, headers.clone()).await {
                    Ok(batch) => found.extend(batch),
                    Err(error) => {
                        guard.outcome = Err(error.to_string());
                        return Err(error);
                    }
                }
            }
            let mut state = self.lock_state();
            if !found.is_empty() && state.generation == lang_gen {
                if state.known.len() + found.len() > REMEMBERED {
                    evict_oldest_known(&mut state.known, REMEMBERED_AFTER_EVICT);
                }
                for (uri, track) in found {
                    let tick = next_tick(&mut state.tick);
                    state.known.insert(uri, (tick, track));
                }
            } else if !found.is_empty() {
                fetched_fallback = Some(found);
            }
            drop(state);
            guard.outcome = Ok(());
        }
        drop(guard);

        let mut retry_uris = Vec::new();
        for (uri, mut rx) in waits {
            let outcome = rx.wait_for(|done| done.is_some()).await.ok().and_then(|v| v.clone());
            if !matches!(outcome, Some(Ok(()))) {
                retry_uris.push(uri);
            }
        }
        if !retry_uris.is_empty() {
            // Leader failed or was cancelled: retry once directly so waiters never
            // silently drop tracks or cache empty top_tracks.
            let retry_headers = self.language_headers();
            let mut retried = HashMap::new();
            for chunk in retry_uris.chunks(PAGE) {
                retried.extend(self.look_up(chunk, retry_headers.clone()).await?);
            }
            let mut state = self.lock_state();
            if !retried.is_empty() && state.generation == lang_gen {
                if state.known.len() + retried.len() > REMEMBERED {
                    evict_oldest_known(&mut state.known, REMEMBERED_AFTER_EVICT);
                }
                for (uri, track) in retried {
                    let tick = next_tick(&mut state.tick);
                    state.known.insert(uri, (tick, track));
                }
            } else if !retried.is_empty() {
                fetched_fallback
                    .get_or_insert_with(HashMap::new)
                    .extend(retried);
            }
        }

        let mut state = self.lock_state();
        Ok(keys
            .iter()
            .map(|key| {
                if let Some(fallback) = &fetched_fallback
                    && let Some(track) = fallback.get(key)
                {
                    return Some(track.clone());
                }
                let tick = next_tick(&mut state.tick);
                let entry = state.known.get_mut(key)?;
                entry.0 = tick;
                Some(entry.1.clone())
            })
            .collect())
    }

    fn kept(&self, id: &str) -> Option<Arc<KeptPlaylist>> {
        let mut state = self.lock_state();
        let index = state.lists.iter().position(|(kept, _)| kept == id)?;
        let entry = state.lists.remove(index)?;
        let list = entry.1.clone();
        state.lists.push_back(entry);
        Some(list)
    }

    async fn fetch(&self, id: &str) -> Result<Arc<KeptPlaylist>, Error> {
        let lang_gen = self.lock_state().generation;
        let uri = SpotifyUri::Playlist {
            id: SpotifyId::from_base62(id)?,
            user: None,
        };
        let playlist = Playlist::get(&self.session, &uri).await?;
        let image_template = self
            .session
            .get_user_attribute("image-url")
            .unwrap_or_else(|| "https://i.scdn.co/image/{file_id}".into());
        let items = playlist
            .contents
            .items
            .iter()
            .filter(|item| matches!(item.id, SpotifyUri::Track { .. }))
            .map(|item| {
                let added = item.attributes.timestamp.as_timestamp_ms();
                (item.id.clone(), (added > 0).then_some(added))
            })
            .collect();
        let name = (!playlist.attributes.name.is_empty()).then(|| playlist.attributes.name.clone());
        let description = (!playlist.attributes.description.is_empty())
            .then(|| playlist.attributes.description.clone());
        let images = playlist_images(&playlist.attributes, &image_template);
        let kept = Arc::new(KeptPlaylist {
            items,
            name,
            description,
            images,
            fetched_at: Instant::now(),
        });
        let mut state = self.lock_state();
        if state.generation == lang_gen {
            state.lists.retain(|(kept, _)| kept != id);
            if state.lists.len() >= KEPT {
                state.lists.pop_front();
            }
            state.lists.push_back((id.to_owned(), kept.clone()));
        }
        Ok(kept)
    }

    /// Track metadata for `uris` in one batched request, by URI.
    async fn look_up(
        &self,
        uris: &[String],
        headers: Option<HeaderMap>,
    ) -> Result<HashMap<String, Track>, Error> {
        let mut request = BatchedEntityRequest::new();
        for uri in uris.iter().filter(|uri| uri.starts_with("spotify:track:")) {
            request.entity_request.push(EntityRequest {
                entity_uri: uri.clone(),
                query: vec![ExtensionQuery {
                    extension_kind: EnumOrUnknown::new(ExtensionKind::TRACK_V4),
                    ..Default::default()
                }],
                ..Default::default()
            });
        }
        if request.entity_request.is_empty() {
            return Ok(HashMap::new());
        }
        let images = self
            .session
            .get_user_attribute("image-url")
            .unwrap_or_else(|| "https://i.scdn.co/image/{file_id}".into());
        let bytes = self
            .session
            .spclient()
            .request_with_protobuf(
                &Method::POST,
                "/extended-metadata/v0/extended-metadata",
                headers,
                &request,
            )
            .await?;
        let response = BatchedExtensionResponse::parse_from_bytes(&bytes)?;
        let mut tracks = HashMap::new();
        for array in response.extended_metadata {
            for data in array.extension_data {
                let Some(any) = data.extension_data.as_ref() else {
                    continue;
                };
                let (Ok(message), Ok(uri)) = (
                    TrackMessage::parse_from_bytes(&any.value),
                    SpotifyUri::from_uri(&data.entity_uri),
                ) else {
                    continue;
                };
                if let Ok(track) = SessionTrack::parse(&message, &uri) {
                    tracks.insert(data.entity_uri, Track::from_metadata(&track, &images));
                }
            }
        }
        Ok(tracks)
    }
}

fn headers_for(accept_language: Option<&str>) -> Option<HeaderMap> {
    let value = HeaderValue::from_str(accept_language?).ok()?;
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT_LANGUAGE, value);
    Some(headers)
}

fn sanitize_accept_language(raw: Option<String>) -> Option<String> {
    let trimmed = raw?.trim().to_owned();
    if trimmed.is_empty() || HeaderValue::from_str(&trimmed).is_err() {
        return None;
    }
    Some(trimmed)
}

/// The cover, from the sized pictures when the list carries them, else the
/// single raw picture hash on the playlist attributes.
fn playlist_images(attributes: &PlaylistAttributes, template: &str) -> Vec<Image> {
    let sized: Vec<Image> = attributes
        .picture_sizes
        .iter()
        .filter_map(|picture| {
            Some(Image {
                url: resolve_image_url(&picture.url, template)?,
                width: match picture.target_name.as_str() {
                    "small" => Some(60),
                    "default" => Some(300),
                    "large" => Some(640),
                    _ => None,
                },
            })
        })
        .collect();
    if !sized.is_empty() {
        return sized;
    }
    if attributes.picture.is_empty() {
        return Vec::new();
    }
    let mut hex = String::with_capacity(attributes.picture.len() * 2);
    for byte in &attributes.picture {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    vec![Image {
        url: template.replace("{file_id}", &hex),
        width: None,
    }]
}

fn resolve_image_url(reference: &str, template: &str) -> Option<String> {
    if reference.starts_with("https://") {
        return Some(reference.to_owned());
    }
    reference
        .strip_prefix("spotify:image:")
        .filter(|id| !id.is_empty())
        .map(|id| template.replace("{file_id}", id))
}

fn next_tick(tick: &mut u64) -> u64 {
    *tick = tick.wrapping_add(1);
    *tick
}

/// Evicts the least-recently-used tracks until at most `target` remain.
fn evict_oldest_known(known: &mut HashMap<String, (u64, Track)>, target: usize) {
    if known.len() <= target {
        return;
    }
    let remove_count = known.len() - target;
    let mut ticks: Vec<u64> = known.values().map(|(tick, _)| *tick).collect();
    let (_, &mut cutoff, _) = ticks.select_nth_unstable(remove_count - 1);
    let mut removed = 0usize;
    known.retain(|_, (tick, _)| {
        if *tick < cutoff {
            removed += 1;
            false
        } else {
            true
        }
    });
    if removed < remove_count {
        let remaining = remove_count - removed;
        let mut tied = 0usize;
        known.retain(|_, (tick, _)| {
            if *tick == cutoff && tied < remaining {
                tied += 1;
                false
            } else {
                true
            }
        });
    }
}

struct InFlightGuard<'a> {
    reads: &'a Reads,
    entries: Vec<(InFlightKey, InFlightSender)>,
    outcome: Result<(), String>,
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        if self.entries.is_empty() {
            return;
        }
        let mut state = self.reads.lock_state();
        for (key, tx) in self.entries.drain(..) {
            state.in_flight.remove(&key);
            let _ = tx.send(Some(self.outcome.clone()));
        }
    }
}

fn extract_cover_file_id(cover_url: &str) -> Option<&str> {
    let candidate = cover_url.split('?').next()?.rsplit('/').next()?;
    is_hex_file_id(candidate).then_some(candidate)
}

fn is_hex_file_id(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn lyrics_endpoint(id: &SpotifyId, cover: Option<&str>) -> String {
    let track = id.to_base62();
    let query = "format=json&vocalRemoval=false&market=from_token";
    match cover {
        Some(cover) => {
            format!("/color-lyrics/v2/track/{track}/image/spotify:image:{cover}?{query}")
        }
        None => format!("/color-lyrics/v2/track/{track}?{query}"),
    }
}

#[derive(Deserialize)]
struct RawLyricsEnvelope {
    lyrics: Option<RawLyricsBody>,
}

#[derive(Deserialize)]
struct RawLyricsBody {
    #[serde(rename = "syncType")]
    sync_type: Option<String>,
    #[serde(default)]
    lines: Vec<RawLyricsLine>,
}

#[derive(Deserialize)]
struct RawLyricsLine {
    words: Option<String>,
    #[serde(rename = "startTimeMs")]
    start_time_ms: Option<StringOrU32>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum StringOrU32 {
    Str(String),
    Num(u32),
}

impl StringOrU32 {
    fn as_u32(&self) -> Option<u32> {
        match self {
            Self::Str(text) => text.parse().ok(),
            Self::Num(value) => Some(*value),
        }
    }
}

fn parse_spotify_lyrics(bytes: &[u8]) -> Option<Lyrics> {
    let envelope: RawLyricsEnvelope = serde_json::from_slice(bytes).ok()?;
    let lyrics = envelope.lyrics?;
    let synced_flag = lyrics.sync_type.as_deref() == Some("LINE_SYNCED");
    let mut lines: Vec<LyricsLine> = lyrics
        .lines
        .into_iter()
        .filter_map(|line| {
            let text = line.words?.trim().to_owned();
            if text.is_empty() || text == "\u{266a}" {
                return None;
            }
            let start_time_ms = line
                .start_time_ms
                .and_then(|value| value.as_u32())
                .filter(|_| synced_flag);
            Some(LyricsLine {
                start_time_ms,
                text,
            })
        })
        .collect();
    if lines.is_empty() {
        return None;
    }
    let synced = synced_flag && lines.iter().all(|line| line.start_time_ms.is_some());
    if synced {
        lines.sort_by_key(|line| line.start_time_ms.unwrap_or(0));
    }
    Some(Lyrics {
        lines,
        synced,
        instrumental: false,
        source: "Spotify".into(),
    })
}

/// The first songs of the account's country's ranking, or of the worldwide
/// one (`ZZ`; librespot's `for_country` falls back to an empty country,
/// which Spotify does not send). An empty ranking counts as none.
fn top_track_uris(top: &CountryTopTracks, country: &str) -> Vec<SpotifyUri> {
    let ranked = |code: &str| {
        top.iter()
            .find(|ranking| ranking.country == code && !ranking.tracks.is_empty())
    };
    ranked(country)
        .or_else(|| ranked("ZZ"))
        .map(|ranking| ranking.tracks.iter().take(TOP).cloned().collect())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use librespot_metadata::{artist::TopTracks, track::Tracks};

    use super::*;

    fn ranking(country: &str, ids: &[u128]) -> TopTracks {
        TopTracks {
            country: country.into(),
            tracks: Tracks(
                ids.iter()
                    .map(|&id| SpotifyUri::Track {
                        id: SpotifyId { id },
                    })
                    .collect(),
            ),
        }
    }

    #[test]
    fn decodes_credits() {
        let credits: Credits = serde_json::from_str(
            r#"{"trackUri":"spotify:track:x","trackTitle":"Song","roleCredits":[
                {"roleTitle":"Performers","artists":[{"uri":"spotify:artist:a","name":"A",
                  "imageUri":"","subroles":["main artist"],"weight":0.9}]},
                {"roleTitle":"Writers","artists":[{"name":"W","subroles":["Composer","Lyricist"]}]}],
              "extendedCredits":[],"sourceNames":["Label"]}"#,
        )
        .unwrap();
        assert_eq!(credits.roles.len(), 2);
        assert_eq!(credits.roles[0].artists[0].uri, "spotify:artist:a");
        assert_eq!(credits.roles[1].artists[0].uri, "");
        assert_eq!(
            credits.roles[1].artists[0].subroles,
            ["Composer", "Lyricist"]
        );
        assert_eq!(credits.sources, ["Label"]);
        let json = serde_json::to_value(&credits).unwrap();
        assert_eq!(json["roles"][0]["title"], "Performers");
        assert_eq!(json["sources"][0], "Label");
    }

    #[test]
    fn top_tracks_prefer_the_country_then_worldwide() {
        let top = CountryTopTracks(vec![
            ranking("ZZ", &[1, 2]),
            ranking("SE", &[3]),
            ranking("NO", &[]),
        ]);
        assert_eq!(top_track_uris(&top, "SE").len(), 1);
        assert_eq!(top_track_uris(&top, "JP").len(), 2);
        assert_eq!(top_track_uris(&top, "NO").len(), 2);
        assert!(top_track_uris(&CountryTopTracks::default(), "JP").is_empty());
        let many = CountryTopTracks(vec![ranking("ZZ", &(0..15).collect::<Vec<_>>())]);
        assert_eq!(top_track_uris(&many, "JP").len(), TOP);
    }

    #[test]
    fn extracts_playlist_images_from_sizes_or_raw_picture() {
        use librespot_metadata::image::{PictureSize, PictureSizes};

        let template = "https://i.scdn.co/image/{file_id}";
        let mut attributes = PlaylistAttributes {
            name: String::new(),
            description: String::new(),
            picture: vec![0xab, 0xcd],
            is_collaborative: false,
            pl3_version: String::new(),
            is_deleted_by_owner: false,
            client_id: String::new(),
            format: String::new(),
            format_attributes: Default::default(),
            picture_sizes: PictureSizes(vec![
                PictureSize {
                    target_name: "small".into(),
                    url: "spotify:image:1122".into(),
                },
                PictureSize {
                    target_name: "large".into(),
                    url: "https://image-cdn.spotifycdn.com/cover".into(),
                },
            ]),
        };
        let sized = playlist_images(&attributes, template);
        assert_eq!(
            sized,
            vec![
                Image {
                    url: "https://i.scdn.co/image/1122".into(),
                    width: Some(60)
                },
                Image {
                    url: "https://image-cdn.spotifycdn.com/cover".into(),
                    width: Some(640)
                },
            ]
        );

        attributes.picture_sizes = PictureSizes::default();
        assert_eq!(
            playlist_images(&attributes, template),
            vec![Image {
                url: "https://i.scdn.co/image/abcd".into(),
                width: None
            }]
        );

        attributes.picture.clear();
        assert!(playlist_images(&attributes, template).is_empty());
    }

    #[test]
    fn builds_lyrics_endpoint_and_parses_synced_response() {
        let id = SpotifyId::from_base62("4uLU6hMCjMI75M1A2tKUQC").unwrap();
        assert_eq!(
            lyrics_endpoint(&id, Some("ab12")),
            "/color-lyrics/v2/track/4uLU6hMCjMI75M1A2tKUQC/image/spotify:image:ab12?format=json&vocalRemoval=false&market=from_token"
        );
        assert_eq!(
            lyrics_endpoint(&id, None),
            "/color-lyrics/v2/track/4uLU6hMCjMI75M1A2tKUQC?format=json&vocalRemoval=false&market=from_token"
        );

        let body = br#"{
            "lyrics": {
                "syncType": "LINE_SYNCED",
                "lines": [
                    {"startTimeMs": "1200", "words": "Hello world"},
                    {"startTimeMs": "3400", "words": "\u266a"},
                    {"startTimeMs": "5000", "words": "Second line"}
                ]
            }
        }"#;
        let parsed = parse_spotify_lyrics(body).unwrap();
        assert!(parsed.synced);
        assert_eq!(parsed.source, "Spotify");
        assert_eq!(parsed.lines.len(), 2);
        assert_eq!(parsed.lines[0].start_time_ms, Some(1200));
        assert_eq!(parsed.lines[0].text, "Hello world");
        assert_eq!(parsed.lines[1].start_time_ms, Some(5000));
    }

    #[test]
    fn sanitizes_accept_language_header_values() {
        assert_eq!(sanitize_accept_language(None), None);
        assert_eq!(sanitize_accept_language(Some("   ".into())), None);
        assert_eq!(
            sanitize_accept_language(Some("zh-CN\r\nX-Inject: 1".into())),
            None
        );
        assert_eq!(
            sanitize_accept_language(Some("  zh-CN,zh-Hans;q=0.9,zh;q=0.8  ".into())),
            Some("zh-CN,zh-Hans;q=0.9,zh;q=0.8".into())
        );
    }

    #[test]
    fn evicts_only_oldest_known_tracks() {
        let dummy = |n: u64| Track {
            uri: format!("spotify:track:{n}"),
            linked_uri: None,
            name: format!("Track {n}"),
            artists: Vec::new(),
            album: String::new(),
            album_uri: None,
            cover_url: None,
            duration_ms: 0,
            explicit: false,
        };
        let mut known = HashMap::new();
        for i in 1..=10u64 {
            known.insert(format!("spotify:track:{i}"), (i, dummy(i)));
        }
        evict_oldest_known(&mut known, 6);
        assert_eq!(known.len(), 6);
        for i in 1..=4 {
            assert!(!known.contains_key(&format!("spotify:track:{i}")));
        }
        for i in 5..=10 {
            assert!(known.contains_key(&format!("spotify:track:{i}")));
        }
    }

    #[test]
    fn extracts_hex_cover_file_id_from_cdn_url() {
        assert_eq!(
            extract_cover_file_id("https://i.scdn.co/image/ab67616d0000b273deadbeef"),
            Some("ab67616d0000b273deadbeef")
        );
        assert_eq!(
            extract_cover_file_id("https://i.scdn.co/image/ab12?size=large"),
            Some("ab12")
        );
        assert_eq!(
            extract_cover_file_id("https://example.com/not-hex-file!"),
            None
        );
    }
}
