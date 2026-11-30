//! Commands from Swift, decoded from JSON and applied to Spirc.

use librespot_connect::{
    LoadContextOptions, LoadRequest, LoadRequestOptions, Options, PlayingTrack, Spirc,
};
use librespot_core::{Error, SpotifyUri};
use serde::Deserialize;

#[derive(Debug, Deserialize, PartialEq)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum Command {
    Play,
    Pause,
    PlayPause,
    Next,
    Previous,
    Seek {
        position_ms: u32,
    },
    Volume {
        volume: u16,
    },
    Shuffle {
        on: bool,
    },
    Repeat {
        context: bool,
        track: bool,
    },
    AddToQueue {
        uri: String,
    },
    /// Clears manually queued tracks while keeping context tracks.
    ClearQueue,
    /// Takes over active Spotify Connect playback onto this Mac.
    Transfer,
    /// Updates `Accept-Language` for catalogue, queue, and playback metadata
    /// without reconnecting the session.
    SetLanguage {
        #[serde(default)]
        accept_language: Option<String>,
    },
    /// Start playing a context (playlist, album, artist, Liked Songs) or an
    /// explicit list of tracks. Large lists belong in a context: Spotify
    /// resolves it server-side instead of this device uploading every URI.
    Load(Load),
}

#[derive(Debug, Deserialize, PartialEq, Default)]
#[serde(default)]
pub struct Load {
    pub context_uri: Option<String>,
    pub track_uris: Vec<String>,
    /// The track to start at, by URI (preferred) or index.
    pub start_uri: Option<String>,
    pub start_index: Option<u32>,
    pub position_ms: u32,
    /// The listener's shuffle and repeat settings. Spirc resets all three on
    /// every load without reporting it, so they travel with the load.
    pub shuffle: Option<bool>,
    pub repeat_context: bool,
    pub repeat_track: bool,
}

impl Load {
    /// A plain list with a chosen start loads in order and is shuffled
    /// after: the chosen track plays and the rest follow shuffled, as in
    /// Spotify (spotifast found loading such a list shuffled misplaces the
    /// start).
    fn shuffles_after_load(&self) -> bool {
        self.shuffle == Some(true)
            && self.context_uri.is_none()
            && (self.start_uri.is_some() || self.start_index.is_some())
    }

    fn options(&self) -> Options {
        Options {
            shuffle: self.shuffle == Some(true) && !self.shuffles_after_load(),
            repeat: self.repeat_context,
            repeat_track: self.repeat_track,
        }
    }

    fn request(self) -> LoadRequest {
        let context_options = Some(LoadContextOptions::Options(self.options()));
        let playing_track = self
            .start_uri
            .map(PlayingTrack::Uri)
            .or(self.start_index.map(PlayingTrack::Index));
        let options = LoadRequestOptions {
            start_playing: true,
            seek_to: self.position_ms,
            context_options,
            playing_track,
        };
        match self.context_uri {
            Some(uri) => LoadRequest::from_context_uri(uri, options),
            None => LoadRequest::from_tracks(self.track_uris, options),
        }
    }
}

impl Command {
    pub fn apply(self, spirc: &Spirc) -> Result<(), Error> {
        match self {
            Self::Play => spirc.play(),
            Self::Pause => spirc.pause(),
            Self::PlayPause => spirc.play_pause(),
            Self::Next => spirc.next(),
            Self::Previous => spirc.prev(),
            Self::Seek { position_ms } => spirc.set_position_ms(position_ms),
            Self::Volume { volume } => spirc.set_volume(volume),
            Self::Shuffle { on } => spirc.shuffle(on),
            Self::Repeat { context, track } => {
                spirc.repeat(context)?;
                spirc.repeat_track(track)
            }
            Self::AddToQueue { uri } => spirc.add_to_queue(SpotifyUri::from_uri(&uri)?),
            Self::ClearQueue => spirc.clear_queue(),
            Self::Transfer => spirc.transfer(None),
            Self::SetLanguage { .. } => Ok(()),
            Self::Load(load) => {
                // Commands are ignored while this device is not the active
                // one; activating while already active is a no-op.
                spirc.activate()?;
                let shuffle_after = load.shuffles_after_load();
                spirc.load(load.request())?;
                if shuffle_after {
                    spirc.shuffle(true)?;
                }
                Ok(())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_commands() {
        let cmd: Command = serde_json::from_str(r#"{"cmd":"seek","position_ms":1200}"#).unwrap();
        assert_eq!(cmd, Command::Seek { position_ms: 1200 });
        assert_eq!(
            serde_json::from_str::<Command>(r#"{"cmd":"clear_queue"}"#).unwrap(),
            Command::ClearQueue
        );
        assert_eq!(
            serde_json::from_str::<Command>(r#"{"cmd":"transfer"}"#).unwrap(),
            Command::Transfer
        );
        assert_eq!(
            serde_json::from_str::<Command>(
                r#"{"cmd":"set_language","accept_language":"zh-CN,zh-Hans;q=0.9"}"#,
            )
            .unwrap(),
            Command::SetLanguage {
                accept_language: Some("zh-CN,zh-Hans;q=0.9".into())
            }
        );
        let cmd: Command = serde_json::from_str(
            r#"{"cmd":"load","context_uri":"spotify:playlist:abc","start_uri":"spotify:track:x"}"#,
        )
        .unwrap();
        assert_eq!(
            cmd,
            Command::Load(Load {
                context_uri: Some("spotify:playlist:abc".into()),
                start_uri: Some("spotify:track:x".into()),
                ..Load::default()
            })
        );
    }

    #[test]
    fn a_load_carries_shuffle_and_repeat() {
        let load: Load = serde_json::from_str(
            r#"{"context_uri":"spotify:album:a","shuffle":true,"repeat_context":true,"repeat_track":true}"#,
        )
        .unwrap();
        assert!(!load.shuffles_after_load());
        let options = load.options();
        assert!(options.shuffle && options.repeat && options.repeat_track);

        let plain = Load::default().options();
        assert!(!plain.shuffle && !plain.repeat && !plain.repeat_track);
    }

    #[test]
    fn a_shuffled_list_with_a_chosen_start_shuffles_after_loading() {
        let list = Load {
            track_uris: vec!["spotify:track:a".into(), "spotify:track:b".into()],
            start_uri: Some("spotify:track:b".into()),
            shuffle: Some(true),
            ..Load::default()
        };
        assert!(list.shuffles_after_load());
        assert!(!list.options().shuffle);

        let unchosen = Load {
            start_uri: None,
            ..list
        };
        assert!(!unchosen.shuffles_after_load());
        assert!(unchosen.options().shuffle);
    }
}
