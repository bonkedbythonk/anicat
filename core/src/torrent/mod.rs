//! Torrent streaming provider ("nyaa"): searches SubsPlease/Nyaa for an HD
//! release of the requested episode (1080p preferred, 720p as a fallback tier
//! — see `search::SD_PENALTY`), downloads it with an embedded librqbit
//! session, and serves it to mpv over the local proxy with HTTP ranges. No
//! external client, no scraping of player pages — torrents don't rot the way
//! streaming-site extractors do.

pub mod cinema;
pub mod layout;
pub mod seadex;
pub mod series;
pub mod search;
pub mod stream;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;

use librqbit::{AddTorrent, AddTorrentOptions, AddTorrentResponse, PeerConnectionOptions, Session, SessionOptions};

const VIDEO_EXTS: &[&str] = &["mkv", "mp4", "avi", "ts", "webm", "m4v"];
/// Metadata fetch (magnet -> torrent info via trackers/DHT) timeout.
const INIT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(45);
/// Keep the stream cache under this many bytes; least-recently-touched
/// torrents are evicted first.
const CACHE_CAP_BYTES: u64 = 3 * 1024 * 1024 * 1024;

#[derive(Clone, Copy)]
struct Resolved {
    torrent_id: usize,
    file_id: usize,
    /// Whether the release this came from is playable in a `<video>` element.
    /// The cache is keyed by episode alone, so a resolution made for mpv can
    /// be handed to the phone — fine when the release is browser-compatible
    /// (no second download of the same episode), wrong when it is an AV1 or
    /// Hi10P batch mpv was happy with. A browser caller re-resolves in that
    /// case instead of reusing it.
    browser_playable: bool,
    /// The dub preference this resolution was made under. The cache is keyed
    /// by `(media, episode)` alone, so flipping Sub/Dub and replaying an
    /// episode already resolved this session used to hand back the release
    /// picked under the *old* preference — the setting looked dead. Stored
    /// as the preference rather than the release's own dub-ness: a show with
    /// no dub at all resolves to a sub release under `prefer_dub`, and
    /// comparing dub-ness there would miss the cache on every single play.
    prefer_dub: bool,
}

/// The release that last played for an episode: enough of a `Candidate` to
/// add it to the session again without running the indexer search. Persisted
/// by the registry (`resolved_releases`) and handed back in on the next play
/// of the same episode.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RememberedRelease {
    pub name: String,
    pub magnet: Option<String>,
    pub torrent_url: Option<String>,
    /// `Candidate::assume_batch` at the time it won. The layout check that
    /// flag gates (a file whose name carries the episode) has to run the
    /// same way it did then, or a batch remembered for episode 3 could hand
    /// back some other file of the pack for episode 4.
    pub assume_batch: bool,
    /// The preference it was picked under, so a Sub/Dub flip re-searches
    /// instead of replaying yesterday's pick.
    pub prefer_dub: bool,
}

impl RememberedRelease {
    fn from_candidate(cand: &search::Candidate, prefer_dub: bool) -> Self {
        Self {
            name: cand.name.clone(),
            magnet: cand.magnet.clone(),
            torrent_url: cand.torrent_url.clone(),
            assume_batch: cand.assume_batch,
            prefer_dub,
        }
    }

    fn to_candidate(&self) -> search::Candidate {
        search::Candidate {
            name: self.name.clone(),
            magnet: self.magnet.clone(),
            torrent_url: self.torrent_url.clone(),
            // Unknown until the swarm answers; only the search ranking read
            // these and this candidate is not ranked against anything.
            seeders: 0,
            seeders_known: false,
            size_bytes: None,
            score: 0,
            assume_batch: self.assume_batch,
        }
    }
}

/// The season a release may state, as `try_candidate` enforces it: only a TV
/// entry has one, so a film or a specials entry filters nothing.
fn tv_season(hint: layout::EntryHint) -> Option<u32> {
    if hint.kind == layout::EntryKind::Tv { hint.season } else { None }
}

/// Whether the race may start `next` while `dubs_in_flight` dub releases are
/// still being tried. A dub was asked for, so a sub must not run beside one:
/// the sub release already in the session answers in ~40ms and takes the race
/// from a dub that needs its metadata and pre-buffer first, and the viewer
/// who picked Dubbed hears Japanese (seen 2026-10-14: AnoZu Dual-Audio ranked
/// first, Erai-raws played). A failing dub starts the next candidate at once,
/// as every failure does.
fn may_start(prefer_dub: bool, dubs_in_flight: usize, next_is_dub: bool) -> bool {
    !prefer_dub || next_is_dub || dubs_in_flight == 0
}

/// What to find a torrent stream for. Grouped (rather than passed as five
/// separate `resolve()` params) since they're all "what episode, searched
/// how" — one cohesive unit distinct from the infra params (`client`,
/// `proxy_port`) alongside it.
pub struct ResolveTarget<'a> {
    pub media: crate::media::MediaKey,
    pub episode: i64,
    /// Search candidates, best first (AniList romaji, english, synonyms).
    pub titles: &'a [String],
    /// Movies/OVAs legitimately have no episode number in their release
    /// names; allow an episodeless match for those.
    pub allow_episodeless: bool,
    /// How many episodes this AniList entry has, when known. Used to recognise
    /// a release that numbers a split cour absolutely — see
    /// `search::absolute_episode`.
    pub episode_count: Option<i64>,
    /// How many of them have aired, when known. See
    /// `search::ReleaseCriteria::aired_episodes`.
    pub aired_episodes: Option<i64>,
    pub prefer_dub: bool,
    /// A download rather than a stream: the smallest release that is as good
    /// a match goes first. See `search::prefer_smaller`.
    pub prefer_small: bool,
    /// The stream is bound for a browser `<video>` element rather than mpv,
    /// which narrows what codecs are acceptable. See
    /// `search::ReleaseCriteria::browser_client`.
    pub browser_client: bool,
    /// When the user picked a specific release from the server list, its
    /// name. That candidate is tried first; the rest stay as fallbacks so a
    /// pick that turns out to be dead still plays something.
    pub chosen_name: Option<String>,
    /// Set for a film, which is searched by title and year rather than by
    /// episode. Everything past candidate generation — the session, the
    /// candidate loop, the range stream — is identical either way, so this
    /// only swaps which search runs.
    pub movie: Option<cinema::MovieCriteria>,
    /// Set for an episode of a series, which is searched by season and
    /// episode. Mutually exclusive with `movie`.
    pub series: Option<series::EpisodeCriteria>,
    /// The titles of the franchise's other AniList entries, when known.
    /// Only read for an OVA or specials entry, where every sibling shares
    /// this entry's title and a release of one matches all of them — see
    /// `search::names_a_sibling`.
    pub sibling_titles: &'a [String],
    /// Where this AniList entry sits in its franchise — which season it is,
    /// and whether it is a TV run, an OVA/specials collection or a film. Used
    /// only once a torrent's file list is in hand, to find this entry's own
    /// episodes inside a pack that holds several seasons' worth. See
    /// `layout::select`.
    pub entry: layout::EntryHint,
    /// How far into the file playback will start, as a fraction of its
    /// length (0.0-1.0). `None`/`Some(0.0)` means a fresh play from byte 0,
    /// which `prebuffer` already probes. Set for a resume: the player opens
    /// with mpv's `--start=<seconds>`, so its first real read lands deep into
    /// the file rather than at byte 0, and the pre-buffer gate has to probe
    /// the same region it hands off — otherwise it proves the swarm is
    /// delivering unrelated bytes near the start, waves mpv through, and mpv
    /// then blocks forever on `--cache-pause-initial` waiting for a piece
    /// nothing prioritized. An estimate from the client's own
    /// stopTime/duration is close enough: this only needs to warm roughly the
    /// right region, not land on the exact byte.
    pub resume_fraction: Option<f64>,
    /// The release that played this episode last time, tried before any
    /// search. `None` on a first play or after a Sub/Dub flip.
    pub remembered: Option<RememberedRelease>,
    /// Releases the viewer marked as the wrong episode or show for this
    /// title. Never offered again unless picked by hand.
    pub rejected: &'a [String],
    /// Releases the player opened for this title and found without the audio
    /// language now asked for. A preference, not a filter: every other
    /// release is tried first and these only when nothing else is left.
    pub lacking_audio: &'a [String],
    /// A floor on the stated resolution: a release whose name states a
    /// height below it, or none at all, is dropped before anything is raced.
    /// Set for Mac downloads only. See `search::lacks_height`.
    pub min_height: Option<u32>,
}

/// Drops the releases the player has already found without the audio language
/// asked for, unless that would leave nothing to play: then they stay, in
/// order, and the viewer gets the language the file has. A hand pick is kept
/// whatever its record says. Pure, so the rule is testable without a swarm.
fn prefer_without_lacking(candidates: &mut Vec<search::Candidate>, lacking: &[String], chosen: Option<&str>) {
    if lacking.is_empty() {
        return;
    }
    let keeps = |c: &search::Candidate| !lacking.contains(&c.name) || chosen == Some(c.name.as_str());
    if candidates.iter().any(keeps) {
        candidates.retain(keeps);
    }
}

/// Where an in-flight `resolve` has got to, for the player to say so.
///
/// Polled, not a channel: the host reads it a few times a second for the
/// length of a play start, and a callback interface across the prelinked
/// FFI boundary is more machinery than four words of status deserve.
///
/// One entry per (media, episode), not one slot. The N+1 preload, the launch
/// preresolve and a download all run through `resolve` beside the play the
/// viewer is waiting on. With one slot checked against its key only when
/// cleared, their "Connecting to ..." lines landed on that play's status and
/// whichever resolve ended first blanked it for the other.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResolvePhase {
    /// Trying last time's release before any search.
    Remembered,
    /// The indexer wave and SeaDex are in flight.
    Searching,
    /// A candidate is being added and its peers awaited.
    Connecting,
    /// Peers connected; bytes are being measured against the bar.
    Buffering,
}

/// A snapshot of the playing torrent; see `TorrentManager::playing_torrent_stats`.
#[derive(Debug, Clone, uniffi::Record)]
pub struct PlayingTorrentStats {
    pub torrent_name: Option<String>,
    pub file_name: Option<String>,
    pub file_bytes: u64,
    pub file_downloaded_bytes: u64,
    /// librqbit's own state word ("live", "paused", "initializing").
    pub state: String,
    pub download_mib_per_sec: f64,
    pub upload_mib_per_sec: f64,
    pub peers_live: u32,
    pub peers_connecting: u32,
    pub peers_seen: u32,
    pub finished: bool,
}

#[derive(Debug, Clone)]
pub struct ResolveProgress {
    pub media: crate::media::MediaKey,
    pub episode: i64,
    pub phase: ResolvePhase,
    /// The release currently being tried, once one is.
    pub release: Option<String>,
    /// Pool size after search, 0 before.
    pub candidates: u32,
    /// Candidates started so far, counting the remembered one.
    pub attempt: u32,
    /// Throughput of the current attempt's swarm, 0 until measured.
    pub bytes_per_second: u64,
}

/// The app's own (media, absolute episode) a resolve is for: what its
/// progress entry is keyed on.
type ProgressKey = (crate::media::MediaKey, i64);

/// Ends a resolve's progress entry however `resolve` exits. Nothing else
/// removes an entry once it is keyed per episode, so a resolve future the
/// host dropped mid-flight, or a panic inside it, would otherwise leave that
/// episode reading "Connecting" for the rest of the session.
struct ProgressGuard<'a> {
    manager: &'a TorrentManager,
    key: ProgressKey,
}

impl Drop for ProgressGuard<'_> {
    fn drop(&mut self) {
        self.manager.end_progress(self.key);
    }
}

/// What every candidate in one resolve is judged against. Constant across the
/// candidate loop, so it is built once and lent to each `try_candidate` rather
/// than passed as six repeated arguments.
struct CandidateContext<'a> {
    titles: &'a [String],
    alts: &'a [String],
    hint: layout::EntryHint,
    /// The episode as the *files* number it: within-season for Western TV,
    /// entry-relative for anime. Distinct from the absolute number the app
    /// keys everything else by.
    episode: i64,
    episode_count: Option<i64>,
    allow_episodeless: bool,
    /// See `ResolveTarget::resume_fraction`.
    resume_fraction: Option<f64>,
    /// Stamped onto the `Resolved` this attempt produces, so the reuse
    /// early-return can tell which preference picked it.
    prefer_dub: bool,
    /// Where this attempt's progress writes go. Not `episode` above, which
    /// is the files' numbering rather than the one the host polls with.
    progress_key: ProgressKey,
    /// Whether a failure here still leaves another release to try. Gates the
    /// pre-buffer's zero-bytes cutoff, which must never skip the only swarm.
    others_remain: bool,
}

/// Elapsed time of each stage of one candidate's attempt, logged as a single
/// line when the attempt ends either way.
///
/// The torrent path is where "pressing play took ages" now lives, and until
/// this existed the log said only which candidate won and how long the whole
/// resolve took. The stages behave nothing alike: fetching a `.torrent` and
/// adding it are HTTP-fast, metadata is a DHT round trip, `peers` is bounded
/// by `PEER_GRACE`, and `throughput` spends a flat 3s (6s if the first sample
/// is low) *by design*. Which of those a slow play was made of decides which
/// constant is worth touching -- and two of them are already tuned against
/// numbers nothing has re-measured since.
struct CandidateStages {
    last: std::time::Instant,
    /// Downloading the `.torrent` file (skipped for a magnet).
    fetch_ms: u128,
    /// `session.add_torrent`.
    add_ms: u128,
    /// Waiting for torrent metadata -- the magnet/DHT round trip.
    metadata_ms: u128,
    /// Picking the file inside the torrent and selecting it.
    select_ms: u128,
    /// Waiting for the first live peer (bounded by `PEER_GRACE`).
    peers_ms: u128,
    /// Reading the first `PREBUFFER_BYTES` off the swarm.
    prebuffer_ms: u128,
    /// The fixed-length throughput sample that follows it.
    throughput_ms: u128,
}

impl CandidateStages {
    fn new() -> Self {
        Self {
            last: std::time::Instant::now(),
            fetch_ms: 0,
            add_ms: 0,
            metadata_ms: 0,
            select_ms: 0,
            peers_ms: 0,
            prebuffer_ms: 0,
            throughput_ms: 0,
        }
    }

    /// Milliseconds since the previous stage ended, and start the next one.
    fn take(&mut self) -> u128 {
        let elapsed = self.last.elapsed().as_millis();
        self.last = std::time::Instant::now();
        elapsed
    }

    fn log(&self, name: &str, outcome: &str, total_ms: u128) {
        log::info!(
            "[resolve] torrent candidate outcome={} total={}ms fetch={}ms add={}ms \
             metadata={}ms select={}ms peers={}ms prebuffer={}ms throughput={}ms '{}'",
            outcome, total_ms, self.fetch_ms, self.add_ms, self.metadata_ms,
            self.select_ms, self.peers_ms, self.prebuffer_ms, self.throughput_ms, name
        );
    }
}

/// Everything the indexer search reads, so a hit can never be a pool scored
/// for a different request. `media` covers anything derived from it, but
/// `titles` and `sibling_titles` are here because they are handed to
/// `search::find_candidates` directly: the title the frontend sends changes
/// the titles without changing `media`, and for an extras entry the
/// sibling list is what *rejects* releases of the franchise's other entries,
/// so a pool built while relations were still unknown holds candidates a
/// later call must not be given.
///
/// `chosen_name` is deliberately absent: it only reorders an existing pool
/// after the fact, so keying on it would split the cache for no gain.
#[derive(PartialEq, Eq, Hash)]
struct CandidateKey {
    media: crate::media::MediaKey,
    titles: Vec<String>,
    sibling_titles: Vec<String>,
    /// Holds `episode` too, so nothing about the wanted episode is spelled
    /// out twice here.
    criteria: search::ReleaseCriteria,
}

/// How long a cached candidate pool stays usable. Long enough to cover the
/// burst this exists for — a retry, a fallback, a preload overlapping a manual
/// play — and short enough that a release published (or a swarm that died)
/// mid-session is picked up on the next play rather than sat on.
const CANDIDATE_CACHE_TTL: std::time::Duration = std::time::Duration::from_secs(60);

/// One selectable torrent release, surfaced to the stream-server picker.
pub struct TorrentChoice {
    pub name: String,
    pub seeders: u64,
    pub seeders_known: bool,
    pub size_bytes: Option<u64>,
    pub is_dub: bool,
    /// Not in the filtered pool: listed for a hand pick only.
    pub is_other: bool,
}

pub struct TorrentManager {
    /// Not a `OnceCell`: on the phone the session has to be droppable, see
    /// `purge_stream_cache`. `session_init` keeps two first plays from
    /// building two.
    session: std::sync::Mutex<Option<Arc<Session>>>,
    session_init: tokio::sync::Mutex<()>,
    cache_dir: PathBuf,
    resolved: tokio::sync::Mutex<HashMap<(crate::media::MediaKey, i64), Resolved>>,
    /// The candidate behind each entry of `resolved`, for the host to
    /// persist. Kept beside rather than inside `Resolved` so that stays
    /// `Copy` for the hot reuse path.
    winners: tokio::sync::Mutex<HashMap<(crate::media::MediaKey, i64), RememberedRelease>>,
    /// Torrent ids with a `spawn_stall_logger` task currently running —
    /// dedupes against the burst of range requests mpv fires per seek.
    stall_logging: std::sync::Mutex<std::collections::HashSet<usize>>,
    /// Written by the stall logger, read by `swarm_is_dead`.
    swarm_health: std::sync::Mutex<HashMap<usize, SwarmHealth>>,
    /// SeaDex's parsed release list per AniList id — see
    /// `seadex::find_candidates`'s doc comment for why this is cached at all.
    seadex_cache: tokio::sync::Mutex<HashMap<i64, Vec<seadex::SeadexRelease>>>,
    /// The merged, sorted indexer pool of a recent search, with the instant it
    /// was produced. Nyaa answers four concurrent queries and starts returning
    /// 429s at eight, and a throttled query doesn't fail — it just yields a
    /// smaller pool. A retry, a fallback attempt and a preload racing a manual
    /// play all re-ran the whole wave against that host within seconds of each
    /// other, so the second search was the one likely to come back thin.
    ///
    /// Only ever written from `resolve`, which searches at `Breadth::Fast`.
    /// `list_candidates` asks for `Breadth::Full` under what would be the same
    /// key, so sharing this map with the picker would show the user a pool
    /// truncated to what the play path stops at.
    candidate_cache: tokio::sync::Mutex<HashMap<CandidateKey, (std::time::Instant, Vec<search::Candidate>)>>,
    /// Which files are currently selected inside each live torrent, oldest
    /// first. librqbit's own `only_files()` is an unordered set, so the
    /// recency this needs to bound the selection is tracked here instead.
    selected_files: tokio::sync::Mutex<HashMap<usize, Vec<usize>>>,
    /// The `(torrent, file)` a player is currently reading, exempt from
    /// `retain_recent`'s eviction. Recency alone picked the wrong victim: with
    /// the playing episode selected and the next one preloaded behind it, the
    /// selection is already at `SELECTED_FILES_KEPT`, so any *third* resolve
    /// into the same pack — the episode-list hover guess is one, and it
    /// resolves for real the first time it fires — dropped the oldest entry,
    /// which is the file mpv is reading. librqbit then cancels its pieces and
    /// playback stalls as soon as the reader passes what it had buffered.
    ///
    /// One slot, not a map keyed by torrent: the tuple carries the torrent id,
    /// so a pin on one pack can never protect the same file *index* in
    /// another, and moving to a different torrent invalidates it by
    /// overwriting. A map would instead accumulate a stale pin per torrent
    /// across a binge, each one a permanent extra selected file — the exact
    /// bandwidth leak `SELECTED_FILES_KEPT` exists to stop.
    playing_file: std::sync::Mutex<Option<(usize, usize)>>,
    /// Directory name of the torrent last played, by name because ids restart
    /// with a new session. The background purge keeps it, see
    /// `purge_stream_cache`.
    last_played_name: std::sync::Mutex<Option<String>>,
    /// Files the cache sweep truncated inside a torrent that stayed in the
    /// session, by torrent. librqbit still counts their pieces as held, so
    /// selecting one again would stream zeros; `try_candidate` reads this and
    /// re-adds the torrent instead, which re-hashes and re-fetches the file.
    /// An `Arc` because the sweep runs in a spawned task.
    evicted_files: Arc<std::sync::Mutex<HashMap<usize, HashSet<usize>>>>,
    /// One in-flight or finished "Download Episode" per (torrent, file).
    /// Session-only — nothing here survives a relaunch, on purpose: there is
    /// no queue to resume, only a status the episode row polls while it's
    /// open.
    downloads: tokio::sync::Mutex<HashMap<(usize, usize), EpisodeDownloadStatus>>,
    /// Torrents a download is still fetching, with how many downloads each.
    /// A std mutex beside the tokio one above because the places that must
    /// spare these (`cleanup_protected`, `pause_all`) are sync or hold no
    /// await point to spend on it. See `spawn_episode_download`.
    /// Bumped by `halt_all`; a download task started before the bump ends.
    halts: std::sync::atomic::AtomicU64,
    /// Set by `halt_all`, cleared by `allow`: nothing is added or unpaused.
    blocked: std::sync::atomic::AtomicBool,
    downloading: std::sync::Mutex<HashMap<usize, u32>>,
    /// See `ResolveProgress`. Each entry carries how many resolves are
    /// writing it. A std mutex: written from inside the racing candidate
    /// futures and read from a synchronous FFI call, neither of which may
    /// await.
    progress: std::sync::Mutex<HashMap<ProgressKey, (ResolveProgress, u32)>>,
}

/// Status of one "Download Episode" — see `TorrentManager::spawn_episode_download`.
#[derive(Debug, Clone)]
pub enum EpisodeDownloadStatus {
    NotStarted,
    Downloading { percent: f64 },
    Done { path: String },
    Failed { message: String },
}

/// How many files stay selected inside one torrent: the one playing, and the
/// one preloaded behind it.
const SELECTED_FILES_KEPT: usize = 2;

/// `try_candidate_inner`'s signal that it dropped a torrent to re-add it.
const READD_EVICTED: &str = "re-adding a torrent whose file was evicted";

/// Where finished downloads land: the Mac's own Downloads folder, where they
/// are the viewer's files, and the app's Documents on a phone. On iOS
/// `dirs::download_dir()` answers `$HOME/Downloads`, the container's root,
/// which the sandbox does not let an app write -- only Documents, Library and
/// tmp -- so every phone download reached 100% and then failed at the copy,
/// with no file anywhere (owner, 2026-09-23: Clannad 01 in 8 s, then a failure
/// mark).
pub(crate) fn downloads_root() -> PathBuf {
    #[cfg(target_os = "ios")]
    let base = dirs::document_dir();
    #[cfg(not(target_os = "ios"))]
    let base = dirs::download_dir();
    base.unwrap_or_else(std::env::temp_dir).join("Anicat")
}

/// No byte for this long, with the swarm reduced to a few live peers among
/// many dead ones, is a swarm that will not recover on its own. Shorter than
/// the player's 20s opening watchdog so the record already says "dead" when
/// the watchdog asks for the same release again.
const DEAD_SWARM_WINDOW: std::time::Duration = std::time::Duration::from_secs(15);
/// At most this many live peers for a swarm to count as dead. A buffered
/// stream also receives no bytes (the lookahead cap) but keeps its 15-25
/// peers, which is what tells the two apart.
const DEAD_SWARM_MAX_LIVE: u32 = 3;
/// And at least this many dead peers: a small healthy swarm has few peers of
/// any kind. The failing torrent sat at dead=117..149 of seen=152.
const DEAD_SWARM_MIN_DEAD: u32 = 20;

/// What the 5s stall logger last saw of a torrent, kept so a *reuse* can tell
/// a dead swarm from a live one. Reading the torrent at reuse time cannot:
/// closing the player pauses it, and a paused torrent reports no peers at all.
struct SwarmHealth {
    progress_bytes: u64,
    last_progress: std::time::Instant,
    peers_live: u32,
    peers_dead: u32,
    finished: bool,
}

impl SwarmHealth {
    fn new(now: std::time::Instant) -> Self {
        Self { progress_bytes: 0, last_progress: now, peers_live: u32::MAX, peers_dead: 0, finished: false }
    }

    /// `peers` is `None` while the torrent is not live (paused, initializing):
    /// the last live reading stands, since that is the evidence a later reuse
    /// has to go on.
    fn observe(&mut self, now: std::time::Instant, progress_bytes: u64, peers: Option<(u32, u32)>, finished: bool) {
        if progress_bytes != self.progress_bytes {
            self.progress_bytes = progress_bytes;
            self.last_progress = now;
        }
        self.finished = finished;
        if let Some((live, dead)) = peers {
            self.peers_live = live;
            self.peers_dead = dead;
        }
    }

    fn is_dead(&self, now: std::time::Instant) -> bool {
        !self.finished
            && now.saturating_duration_since(self.last_progress) >= DEAD_SWARM_WINDOW
            && self.peers_live <= DEAD_SWARM_MAX_LIVE
            && self.peers_dead >= DEAD_SWARM_MIN_DEAD
    }
}

/// The torrents `pause_all` may pause: all of them but those a download is
/// still fetching. A pure function so the rule is tested without a session.
fn pausable_torrents(all: &[usize], downloading: &HashSet<usize>) -> HashSet<usize> {
    all.iter().copied().filter(|id| !downloading.contains(id)).collect()
}

/// Whether a download's stall clock restarts this tick: bytes arrived for its
/// own file, or for the torrent as a whole. Only two files of a pack stay
/// selected and one at a time gets the swarm, so the second download of a
/// pack sat at 0.9% of 1420 MB for the five minutes the first one took
/// (measured, Vampire Knight BD pack, 4-5 MiB/s) and a slower link ran it
/// into the limit while the torrent was healthy. A torrent that moves is
/// not stalled.
fn download_progressed(file_done: u64, last_file_done: u64, torrent_done: u64, last_torrent_done: u64) -> bool {
    file_done > last_file_done || torrent_done > last_torrent_done
}

/// Record `file_id` as the most recently wanted file of a torrent, dropping
/// whatever fell out of the window. Most recent last.
///
/// `pinned` is the file a player is reading right now, if it lives in this
/// torrent. It is skipped when choosing what to drop — never kept *extra*, so
/// the window stays `SELECTED_FILES_KEPT` wide whether or not one is set.
fn retain_recent(recent: &mut Vec<usize>, file_id: usize, pinned: Option<usize>) {
    recent.retain(|f| *f != file_id);
    recent.push(file_id);
    while recent.len() > SELECTED_FILES_KEPT {
        // Oldest first, as before, but stepping over the pin. Only one file is
        // ever pinned, so with more than one entry to choose from this always
        // finds a victim; the `break` is for the impossible case rather than a
        // silent overshoot of the window.
        match recent.iter().position(|f| Some(*f) != pinned) {
            Some(i) => {
                recent.remove(i);
            }
            None => break,
        }
    }
}

/// How many bytes a throughput sample has to see before it can call the swarm
/// fast enough.
///
/// The sample used to ask `fetched_bytes_delta / window >= required_bps` after
/// sleeping out the whole window. Asking for the byte count instead is the
/// same verdict -- the rate form is that inequality multiplied by the window --
/// except that a byte count can be checked *before* the window closes.
/// librqbit only ever `fetch_add`s `fetched_bytes` (in `on_received_piece`, on
/// a block actually received from a peer), so a target already met cannot
/// un-meet itself by the end of the window: polling for it accepts exactly the
/// set the flat sleep accepted, and never one the flat sleep would have
/// rejected.
fn throughput_target_bytes(required_bps: f64, window: std::time::Duration) -> u64 {
    // Ceiling, not rounding: a target rounded down would pass a swarm one byte
    // short of the bar that the flat sample failed.
    (required_bps * window.as_secs_f64()).ceil().max(0.0) as u64
}

/// Strips characters a filesystem path component can't hold. Episode/series
/// titles come from AniList free text and routinely carry `/` (a season
/// subtitle written "Show / Subtitle") and other separators that would
/// otherwise be read as directory boundaries or fail outright on APFS.
fn sanitize_path_component(name: &str) -> String {
    // Windows refuses more characters than the other platforms do: without
    // this a title like "...Girls in a Dungeon?" made the copy fail there.
    let cleaned: String = name
        .chars()
        .filter(|c| !(cfg!(windows) && matches!(c, '?' | '"' | '*' | '<' | '>')))
        .map(|c| if matches!(c, '/' | '\\' | ':') || (cfg!(windows) && c == '|') { '-' } else { c })
        .collect();
    // Windows also drops a trailing dot or space from a folder name, so the
    // path the copy returns would no longer exist.
    let trimmed = if cfg!(windows) { cleaned.trim().trim_end_matches('.') } else { cleaned.trim() };
    if trimmed.is_empty() { "Untitled".to_string() } else { trimmed.to_string() }
}

/// The file name (without extension) a finished download is saved under:
/// "Title - 07" for an episode, padded to the width of the last episode's
/// number (at least two digits) so the folder sorts in order, and just
/// "Title" for a film. `filename_episode` reads the numbered form back, which
/// is what lets the Downloads-folder scan adopt these files.
pub(crate) fn download_file_stem(title: &str, episode: i64, episode_count: Option<i64>, is_movie: bool) -> String {
    if is_movie {
        return title.to_string();
    }
    let width = episode_count.unwrap_or(0).max(episode).max(0).to_string().len().max(2);
    format!("{title} - {episode:0width$}")
}

impl Default for TorrentManager {
    fn default() -> Self {
        Self::new()
    }
}

impl TorrentManager {
    pub fn new() -> Self {
        let cache_dir = dirs::cache_dir()
            .unwrap_or_else(std::env::temp_dir)
            .join("anicat")
            .join("torrent-streams");
        Self::with_cache_dir(cache_dir)
    }

    pub fn with_cache_dir(cache_dir: PathBuf) -> Self {
        let dir = cache_dir.clone();
        // No session exists yet at construction time, so there's nothing to
        // reconcile against -- these are leftovers from a previous process,
        // not anything a live Session is tracking.
        std::thread::spawn(move || {
            tokio::runtime::Builder::new_current_thread()
                .build()
                .expect("tokio runtime for startup cache cleanup")
                .block_on(cleanup_cache(&dir, None, &HashSet::new(), None));
        });
        Self {
            session: std::sync::Mutex::new(None),
            session_init: tokio::sync::Mutex::new(()),
            cache_dir,
            resolved: tokio::sync::Mutex::new(HashMap::new()),
            winners: tokio::sync::Mutex::new(HashMap::new()),
            stall_logging: std::sync::Mutex::new(std::collections::HashSet::new()),
            swarm_health: std::sync::Mutex::new(HashMap::new()),
            seadex_cache: tokio::sync::Mutex::new(HashMap::new()),
            candidate_cache: tokio::sync::Mutex::new(HashMap::new()),
            selected_files: tokio::sync::Mutex::new(HashMap::new()),
            evicted_files: Default::default(),
            playing_file: std::sync::Mutex::new(None),
            last_played_name: std::sync::Mutex::new(None),
            downloads: tokio::sync::Mutex::new(HashMap::new()),
            downloading: std::sync::Mutex::new(HashMap::new()),
            halts: Default::default(),
            blocked: Default::default(),
            progress: std::sync::Mutex::new(HashMap::new()),
        }
    }

    /// The status of the resolve in flight for this episode, if one is.
    pub fn resolve_progress(&self, media: crate::media::MediaKey, episode: i64) -> Option<ResolveProgress> {
        self.progress
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&(media, episode))
            .map(|(p, _)| p.clone())
    }

    /// Opens this resolve's entry, or joins the one already open: the launch
    /// preresolve of the first Up Next entry and the viewer pressing Play on
    /// that entry are two resolves under one key, and the first to finish
    /// must not remove the entry the other is still writing.
    fn begin_progress(&self, key: ProgressKey, phase: ResolvePhase) -> ProgressGuard<'_> {
        self.progress
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(key)
            .and_modify(|(_, writers)| *writers += 1)
            .or_insert_with(|| {
                let progress = ResolveProgress {
                    media: key.0,
                    episode: key.1,
                    phase,
                    release: None,
                    candidates: 0,
                    attempt: 0,
                    bytes_per_second: 0,
                };
                (progress, 1)
            });
        ProgressGuard { manager: self, key }
    }

    fn update_progress(&self, key: ProgressKey, f: impl FnOnce(&mut ResolveProgress)) {
        if let Some((p, _)) = self.progress.lock().unwrap_or_else(|e| e.into_inner()).get_mut(&key) {
            f(p);
        }
    }

    /// Through `ProgressGuard` only.
    fn end_progress(&self, key: ProgressKey) {
        let mut map = self.progress.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((_, writers)) = map.get_mut(&key) {
            *writers = writers.saturating_sub(1);
            if *writers == 0 {
                map.remove(&key);
            }
        }
    }

    /// The session if one has been built and not dropped since.
    fn session_if_ready(&self) -> Option<Arc<Session>> {
        self.session.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub async fn session(&self) -> Result<Arc<Session>, String> {
        if let Some(session) = self.session_if_ready() {
            return Ok(session);
        }
        let _init = self.session_init.lock().await;
        if let Some(session) = self.session_if_ready() {
            return Ok(session);
        }
        let session = self.build_session().await?;
        *self.session.lock().unwrap_or_else(|e| e.into_inner()) = Some(session.clone());
        Ok(session)
    }

    async fn build_session(&self) -> Result<Arc<Session>, String> {
        async {
                std::fs::create_dir_all(&self.cache_dir).map_err(|e| e.to_string())?;
                // Built twice: once normally, once without DHT persistence if
                // the stored state turns out to be unusable. See below.
                let opts = move |disable_dht_persistence: bool| SessionOptions {
                    disable_dht_persistence,
                    // Never seed — see the Cargo.toml note on the feature.
                    disable_upload: true,
                    // A dead/unreachable peer under the library's 10s default
                    // holds its connection slot for that whole time before
                    // it's abandoned. Anime torrent swarms are often mostly
                    // stale peer-list entries (long-offline seeders trackers
                    // never pruned), so with the default this spends most of
                    // its time waiting on peers that were never coming — at
                    // the cost of not trying the ones that would actually
                    // answer. Failing faster cycles through candidates
                    // quicker, which is what actually helps buffering when we
                    // can't make ourselves more attractive to the swarm
                    // (never uploading is a deliberate, separate choice).
                    peer_opts: Some(PeerConnectionOptions {
                        connect_timeout: Some(std::time::Duration::from_secs(4)),
                        ..Default::default()
                    }),
                    ..Default::default()
                };
                match Session::new_with_opts(self.cache_dir.clone(), opts(false)).await {
                    Ok(session) => Ok(session),
                    Err(persistent_err) => {
                        // librqbit persists the DHT routing table *and the UDP
                        // port it was listening on* to a file of its own
                        // (~/Library/Caches/com.rqbit.dht/dht.json on macOS).
                        // If that file is corrupt, or the port it names is
                        // taken by something else, `PersistentDht::create`
                        // fails and takes the whole session with it — so every
                        // torrent play died with "error initializing
                        // persistent DHT" until someone found and deleted a
                        // cache file they had no reason to know about.
                        //
                        // The stored table is a startup optimisation, not a
                        // requirement: without it the DHT just bootstraps from
                        // the well-known nodes again. So fall back rather than
                        // fail. Deliberately not deleting the file — this is a
                        // play path, and a stale cache file is not ours to
                        // remove behind the user's back; the fallback costs one
                        // bootstrap per launch and nothing else.
                        log::warn!(
                            "torrent: stored DHT state is unusable ({}); starting without DHT persistence",
                            persistent_err
                        );
                        Session::new_with_opts(self.cache_dir.clone(), opts(true))
                            .await
                            .map_err(|e| {
                                format!(
                                    "torrent session init failed: {} (also failed with stored DHT state: {})",
                                    e, persistent_err
                                )
                            })
                    }
                }
        }
        .await
    }

    /// A candidate pool from the last `CANDIDATE_CACHE_TTL`, if one was
    /// searched for exactly this request.
    async fn cached_candidates(&self, key: &CandidateKey) -> Option<Vec<search::Candidate>> {
        let cache = self.candidate_cache.lock().await;
        cache
            .get(key)
            .filter(|(at, _)| at.elapsed() < CANDIDATE_CACHE_TTL)
            .map(|(_, candidates)| candidates.clone())
    }

    /// Remember a candidate pool for `CANDIDATE_CACHE_TTL`.
    ///
    /// An empty pool is not stored: that is the one result a retry exists to
    /// re-ask, and it is also what a rate-limited Nyaa returns, so caching it
    /// would pin the failure for a minute.
    async fn store_candidates(&self, key: CandidateKey, candidates: &[search::Candidate]) {
        if candidates.is_empty() {
            return;
        }
        let mut cache = self.candidate_cache.lock().await;
        // Swept here rather than on a timer: nothing else ever removes an
        // entry, and a long binge inserts one per episode per criteria, so the
        // map would grow for the life of the process.
        cache.retain(|_, (at, _)| at.elapsed() < CANDIDATE_CACHE_TTL);
        cache.insert(key, (std::time::Instant::now(), candidates.to_vec()));
    }

    /// The file pinned inside `torrent_id`, or `None` when the player is
    /// reading somewhere else entirely.
    fn pinned_file_in(&self, torrent_id: usize) -> Option<usize> {
        self.playing_file
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .filter(|(t, _)| *t == torrent_id)
            .map(|(_, f)| f)
    }

    /// The session ids a cache sweep must not evict: the torrent a player is
    /// reading, and the one a resolve just produced (the preload, whose file
    /// has not been opened yet and so has no pin of its own).
    fn cleanup_protected(&self, just_resolved: Option<usize>) -> HashSet<usize> {
        let mut ids = HashSet::new();
        if let Some((t, _)) = *self.playing_file.lock().unwrap_or_else(|e| e.into_inner()) {
            ids.insert(t);
        }
        ids.extend(just_resolved);
        // A download in flight is neither playing nor just resolved, and the
        // size cap evicted it part-way.
        ids.extend(self.downloading_ids());
        ids
    }

    /// What the sweep may truncate inside the torrents it keeps. See
    /// `PackEviction`.
    async fn pack_eviction(&self) -> PackEviction {
        let mut keep: HashMap<usize, HashSet<usize>> = self
            .selected_files
            .lock()
            .await
            .iter()
            .map(|(t, files)| (*t, files.iter().copied().collect()))
            .collect();
        if let Some((t, f)) = *self.playing_file.lock().unwrap_or_else(|e| e.into_inner()) {
            keep.entry(t).or_default().insert(f);
        }
        PackEviction { keep, skip: self.downloading_ids(), evicted: self.evicted_files.clone() }
    }

    fn is_evicted(&self, torrent_id: usize, file_id: usize) -> bool {
        self.evicted_files
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&torrent_id)
            .is_some_and(|files| files.contains(&file_id))
    }

    fn downloading_ids(&self) -> HashSet<usize> {
        self.downloading.lock().unwrap_or_else(|e| e.into_inner()).keys().copied().collect()
    }

    /// Record the file behind `(media, episode)` as the one a player is now
    /// reading, and make sure it is still selected inside its torrent.
    ///
    /// Called by the playback layer at the point a stream is committed to a
    /// player, which is the only place that can tell a real play from a
    /// speculative preload — `resolve` cannot, since it serves both.
    ///
    /// The re-selection is not belt-and-braces. A play served out of
    /// `preloaded_stream` hands mpv the cached URL without going through
    /// `resolve` at all, so the reuse path's own re-assert never runs for it —
    /// and that file may well have been deselected in the meantime by a
    /// hover-preload resolve that landed between the preload and the click.
    /// Pin first, then re-select, so the re-select's own `retain_recent` can
    /// see the pin and drop something else.
    ///
    /// Cleared by `clear_playing`, and overwritten by the next play.
    /// The `(torrent, file)` a previous `resolve` landed on, if it is still
    /// cached. The url `resolve` returns names these two ids, so this exists
    /// for callers that need them without re-parsing that url.
    pub async fn resolved_ids(
        &self,
        media: crate::media::MediaKey,
        episode: i64,
    ) -> Option<(usize, usize)> {
        self.resolved
            .lock()
            .await
            .get(&(media, episode))
            .map(|r| (r.torrent_id, r.file_id))
    }

    /// The release behind the current resolution of an episode, for the host
    /// to persist. `None` for an episode served from a reuse of a resolution
    /// made before this process started.
    pub async fn winning_release(
        &self,
        media: crate::media::MediaKey,
        episode: i64,
    ) -> Option<RememberedRelease> {
        self.winners.lock().await.get(&(media, episode)).cloned()
    }

    /// Records a successful candidate as this episode's resolution. Every
    /// success path in `resolve` goes through here so the winner map can
    /// never disagree with the reuse cache.
    /// Drops this title's reusable resolutions and cached search pools, so a
    /// rejected release is not handed back from memory.
    pub async fn forget_media(&self, media: crate::media::MediaKey) {
        self.resolved.lock().await.retain(|(m, _), _| *m != media);
        self.winners.lock().await.retain(|(m, _), _| *m != media);
        self.candidate_cache.lock().await.retain(|key, _| key.media != media);
    }

    /// The release that won this episode in this session, by name.
    pub async fn winner_name(&self, media: crate::media::MediaKey, episode: i64) -> Option<String> {
        self.winners.lock().await.get(&(media, episode)).map(|r| r.name.clone())
    }

    async fn commit_resolution(
        &self,
        media: crate::media::MediaKey,
        episode: i64,
        mut r: Resolved,
        cand: &search::Candidate,
    ) {
        // A release without an English track is filed under the sub
        // preference even when a dub was asked for. Filed under the dub
        // preference it was replayed, unsearched, by every later Dub play: a
        // dub that failed once, or lost a race to the sub already in the
        // session, left the episode on Japanese audio until the entry was
        // forgotten. A show with no dub at all pays one cached-pool search per
        // Dub play for this.
        r.prefer_dub = r.prefer_dub && search::is_dub_release(&search::normalize(&cand.name));
        self.resolved.lock().await.insert((media, episode), r);
        self.winners
            .lock()
            .await
            .insert((media, episode), RememberedRelease::from_candidate(cand, r.prefer_dub));
    }

    /// Evicts everything the cache holds except the torrent a player is
    /// currently reading.
    ///
    /// For the moment the app stops being used — backgrounded on a phone, or
    /// quit. The 3 GiB cap is sized for playback (one episode plus the N+1
    /// preload is most of it), which is the right budget while watching and
    /// the wrong one for a device that has finished. The playing torrent is
    /// kept because on iOS a background is not a stop: audio can still be
    /// running with the screen off.
    ///
    /// `keep_last` is the app leaving the foreground; a button that says
    /// "Clear" passes false, and the episode last played goes too.
    pub async fn purge_stream_cache(&self, keep_last: bool) {
        let protected: HashSet<usize> = self
            .playing_file
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .map(|(t, _)| t)
            .into_iter()
            .chain(self.downloading_ids())
            .collect();
        let session = self.session_if_ready();
        let pack = self.pack_eviction().await;
        // The episode last played stays. The purge used to take it too once
        // the player had closed, so coming back to it, which is what a
        // viewer does, started from an empty file: measured on a phone, a
        // resume at 10:00 showed its first frame after 108 seconds and about
        // 70% of the file downloaded, because the container's index at the
        // end of the file and the resume point both had to arrive first.
        // One episode is the cost.
        let keep = {
            let mut last = self.last_played_name.lock().unwrap_or_else(|e| e.into_inner());
            if keep_last { last.clone() } else { last.take(); None }
        };
        cleanup_cache_to(&self.cache_dir, session.as_ref(), &protected, Some(pack), 0, false, keep.as_deref()).await;
        // iOS takes a suspended app's UDP sockets away. Seen on a phone after
        // a 2.5 minute lock: the DHT's framer quit with "Socket is not
        // connected (os error 57)", and the UDP tracker client's receive loop
        // (which logs the error and loops, with no backoff) then wrote 415,000
        // identical lines in a few minutes with a core pinned, stalling the
        // whole app, while nothing could be discovered any more because the
        // DHT and the trackers were both dead. The session cannot be given
        // new sockets, so with nothing playing or downloading it is dropped
        // here and the next play builds a fresh one (the persisted DHT table
        // makes that cheap). A playing torrent keeps its session.
        #[cfg(target_os = "ios")]
        if protected.is_empty() {
            let old = self.session.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(old) = old {
                let _ = old.stop().await;
            }
        }
    }

    /// Bytes the stream cache is holding on disk right now.
    pub async fn cache_bytes(&self) -> u64 {
        stream_cache_bytes(&self.cache_dir).await
    }

    pub async fn set_playing(&self, media: crate::media::MediaKey, episode: i64) {
        let resolved = self.resolved.lock().await.get(&(media, episode)).copied();
        let Some(r) = resolved else {
            // Nothing in the session backs this episode (a scraper provider,
            // a direct URL): whatever was pinned before is not being read any
            // more, and keeping it would hold a file selected for nobody.
            self.clear_playing();
            return;
        };
        *self.playing_file.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((r.torrent_id, r.file_id));
        let Some(session) = self.session_if_ready() else { return };
        if let Some(name) = session.get(r.torrent_id.into()).and_then(|handle| handle.name()) {
            *self.last_played_name.lock().unwrap_or_else(|e| e.into_inner()) = Some(name);
        }
        self.ensure_selected(&session, r.torrent_id, r.file_id).await;
    }

    /// Which byte ranges of the file a player is reading are on disk, as
    /// fractions of that file, merged and sorted. Empty when nothing is
    /// pinned or the torrent has left the session.
    ///
    /// The piece bitfield is read through librqbit's `Api::api_dump_haves`,
    /// a debug string, because `with_chunk_tracker` is `pub(crate)` and
    /// nothing else public exposes which pieces are held; `file_progress`
    /// is a byte count, which cannot say *where* the bytes are, and a
    /// buffer bar built on it painted a stream that had fetched its tail
    /// (from a seek) as fully buffered from the start.
    pub fn playing_file_ranges(&self) -> Vec<(f64, f64)> {
        let Some((torrent_id, file_id)) =
            *self.playing_file.lock().unwrap_or_else(|e| e.into_inner())
        else {
            return Vec::new();
        };
        let Some(session) = self.session_if_ready() else {
            return Vec::new();
        };
        let Some(handle) = session.get(torrent_id.into()) else {
            return Vec::new();
        };
        let Ok(Some((file_offset, file_len, piece_len))) = handle.with_metadata(|m| {
            m.file_infos.get(file_id).map(|f| {
                (
                    f.offset_in_torrent,
                    f.len,
                    m.lengths.default_piece_length() as u64,
                )
            })
        }) else {
            return Vec::new();
        };
        if file_len == 0 || piece_len == 0 {
            return Vec::new();
        }
        let haves = match librqbit::Api::new(session.clone(), None)
            .api_dump_haves(librqbit::api::TorrentIdOrHash::Id(torrent_id))
        {
            Ok(text) => text,
            Err(_) => return Vec::new(),
        };
        // "BitSlice<u8, bitvec::order::Msb0> [1, 0, 1]": the type prefix
        // carries a `0` of its own (Msb0), so only the list part is read.
        let bits: Vec<bool> = haves
            .rsplit_once('[')
            .map(|(_, list)| list)
            .unwrap_or("")
            .bytes()
            .filter_map(|b| match b {
                b'1' => Some(true),
                b'0' => Some(false),
                _ => None,
            })
            .collect();
        piece_ranges_in_file(&bits, piece_len, file_offset, file_len)
    }

    /// The swarm behind the file being played, for the player's stream
    /// details. `None` when nothing is pinned (a downloaded file, or no
    /// playback).
    pub fn playing_torrent_stats(&self) -> Option<PlayingTorrentStats> {
        let (torrent_id, file_id) = (*self.playing_file.lock().unwrap_or_else(|e| e.into_inner()))?;
        let session = self.session_if_ready()?;
        let handle = session.get(torrent_id.into())?;
        let stats = handle.stats();
        let file_name = handle
            .with_metadata(|m| {
                m.file_infos
                    .get(file_id)
                    .map(|f| f.relative_filename.to_string_lossy().into_owned())
            })
            .ok()
            .flatten();
        let file_len = handle
            .with_metadata(|m| m.file_infos.get(file_id).map(|f| f.len))
            .ok()
            .flatten()
            .unwrap_or(0);
        let live = stats.live.as_ref();
        let peers = live.map(|l| &l.snapshot.peer_stats);
        Some(PlayingTorrentStats {
            torrent_name: handle.name(),
            file_name,
            file_bytes: file_len,
            file_downloaded_bytes: stats.file_progress.get(file_id).copied().unwrap_or(0),
            state: stats.state.to_string(),
            download_mib_per_sec: live.map(|l| l.download_speed.mbps).unwrap_or(0.0),
            upload_mib_per_sec: live.map(|l| l.upload_speed.mbps).unwrap_or(0.0),
            peers_live: peers.map(|p| p.live as u32).unwrap_or(0),
            peers_connecting: peers.map(|p| p.connecting as u32).unwrap_or(0),
            peers_seen: peers.map(|p| p.seen as u32).unwrap_or(0),
            finished: stats.finished,
        })
    }

    /// Release the pin. Playback has ended, so the file it protected is just
    /// another recently-watched one — left pinned it would be a permanent
    /// third selected file for the rest of the binge.
    pub fn clear_playing(&self) {
        *self.playing_file.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    /// Before a real play's resolve: drop the pin when the episode asked for
    /// was truncated by the sweep. Auto-next and the in-player episode list
    /// resolve while the pin still names the episode being left, and
    /// `try_candidate` refuses to re-add a pack whose pinned file differs, so
    /// a remux pack's preload, truncated by a hover resolve in between, could
    /// never play from the pack again. A preload must not get here.
    pub async fn release_pin_for_evicted(&self, media: crate::media::MediaKey, episode: i64) {
        let resolved = self.resolved.lock().await.get(&(media, episode)).copied();
        if resolved.is_some_and(|r| self.is_evicted(r.torrent_id, r.file_id)) {
            self.clear_playing();
        }
    }

    /// Select `file_id` inside `torrent_id` if this process hasn't already,
    /// recording it as the most recently wanted file.
    ///
    /// The check reads `selected_files`, our own record of what librqbit was
    /// last asked for, so the ordinary case — the file is still selected —
    /// costs one mutex and no round trip. That is what lets this sit on the
    /// instant-play path: `update_only_files` is reached only when the
    /// selection genuinely has to change.
    async fn ensure_selected(&self, session: &Arc<Session>, torrent_id: usize, file_id: usize) {
        let Some(handle) = session.get(torrent_id.into()) else { return };
        let wanted: std::collections::HashSet<usize> = {
            let mut selected = self.selected_files.lock().await;
            let recent = selected.entry(torrent_id).or_default();
            if recent.contains(&file_id) {
                return;
            }
            retain_recent(recent, file_id, self.pinned_file_in(torrent_id));
            recent.iter().copied().collect()
        };
        log::info!(
            "torrent: re-selecting file {} of torrent {} (it had been deselected)",
            file_id, torrent_id
        );
        if let Err(e) = session.update_only_files(&handle, &wanted).await {
            log::warn!(
                "torrent: could not re-select file {} of torrent {}: {}",
                file_id, torrent_id, e
            );
        }
    }

    /// Resolve (search + start downloading) a stream URL for an episode.
    /// `titles` are search candidates, best first (AniList romaji, english,
    /// synonyms).
    pub async fn resolve(
        &self,
        client: &reqwest::Client,
        target: ResolveTarget<'_>,
        proxy_port: u16,
    ) -> Result<String, String> {
        let (media, episode) = (target.media, target.episode);
        let phase = if target.remembered.is_some() && target.chosen_name.is_none() {
            ResolvePhase::Remembered
        } else {
            ResolvePhase::Searching
        };
        let _progress = self.begin_progress((media, episode), phase);
        self.resolve_inner(client, target, proxy_port).await
    }

    async fn resolve_inner(
        &self,
        client: &reqwest::Client,
        target: ResolveTarget<'_>,
        proxy_port: u16,
    ) -> Result<String, String> {
        let ResolveTarget { media, episode, titles, allow_episodeless, episode_count, aired_episodes, prefer_dub, prefer_small, browser_client, chosen_name, movie, series: series_criteria, entry, sibling_titles, resume_fraction, remembered, rejected, lacking_audio, min_height } = target;
        let criteria = search::ReleaseCriteria {
            episode,
            allow_episodeless,
            prefer_dub,
            browser_client,
            extras: entry.kind == layout::EntryKind::Extra,
            episode_count,
            aired_episodes,
        };
        let mut stage = std::time::Instant::now();
        let session = self.session().await?;
        // Normally ~0 because startup warms the session, but a cold one
        // bootstraps DHT before anything else can happen — worth telling
        // apart from a slow search.
        let session_ms = stage.elapsed().as_millis();
        stage = std::time::Instant::now();

        // Reuse a previous resolution if the torrent is still in the session.
        // It may have been paused when the last playback stopped, so unpause
        // before handing back the URL.
        //
        // Never for a chosen release: this gate ran before the chosen-first
        // sort below it, so picking another release in the player's Info
        // popover for an episode already resolved this session handed back
        // the file that was playing and the pick did nothing (observed
        // 2026-09-13: "[resolve] torrent reused torrent 0 file 0" right after
        // choosing a batch). A pick of the current release now costs one
        // search and resolves back to the same URL, which the Swift side
        // already treats as a no-op switch.
        let reusable = if chosen_name.is_some() {
            None
        } else if min_height.is_some() {
            // The resolved map keeps no name, so a floor cannot be checked
            // against it: a download searches instead of reusing a release
            // an earlier play may have taken in 480p.
            None
        } else {
            let resolved = self.resolved.lock().await;
            resolved
                .get(&(media, episode))
                .filter(|r| r.browser_playable || !browser_client)
                .filter(|r| r.prefer_dub == prefer_dub)
                .copied()
        };
        // The release behind a dropped dead torrent, so it is re-added by
        // name below even when the host passed nothing remembered and the
        // indexers cannot be reached (the search failed in the log that
        // showed this).
        let mut revived: Option<RememberedRelease> = None;
        // An evicted file goes through the full path, where `try_candidate`
        // re-adds its torrent.
        if let Some(r) = reusable.filter(|r| !self.is_evicted(r.torrent_id, r.file_id)) {
            let dead = session.get(r.torrent_id.into()).is_some() && self.swarm_is_dead(r.torrent_id);
            if dead {
                // Handing this back froze playback until the opening watchdog
                // gave up: the torrent had stopped receiving bytes with 145 of
                // 152 peers dead, and a fresh add of the same release then
                // ran at 47 MiB/s. Falls through to the remembered release or
                // a search, either of which adds it as a new torrent.
                log::warn!(
                    "[resolve] torrent {} has a dead swarm, dropping it instead of reusing for media={} ep={}",
                    r.torrent_id, media, episode
                );
                self.drop_dead_swarm(&session, r.torrent_id).await;
                self.resolved.lock().await.remove(&(media, episode));
                revived = self.winners.lock().await.get(&(media, episode)).cloned();
            } else if let Some(handle) = session.get(r.torrent_id.into()) {
                self.check_allowed()?;
                let _ = session.unpause(&handle).await;
                self.keep_if_allowed(&session, r.torrent_id).await?;
                // Being in the session is not the same as still being
                // selected: another episode of the same pack resolving in the
                // meantime narrows `only_files` down to its own window, and
                // this early return used to hand back the URL of a file
                // librqbit had stopped fetching, which reads as a stream that
                // opens and then never advances. Costs nothing when the file
                // is selected, which is the usual case.
                self.ensure_selected(&session, r.torrent_id, r.file_id).await;
                // Says why a play was instant, so a fast one isn't
                // mistaken for evidence about the cold path.
                log::info!(
                    "[resolve] torrent reused torrent {} file {} for media={} ep={} (session={}ms)",
                    r.torrent_id, r.file_id, media, episode, session_ms
                );
                return Ok(stream_url(proxy_port, r.torrent_id, r.file_id));
            }
        }

        if titles.is_empty() {
            return Err("No title to search torrents for".into());
        }
        // Which number the *files* inside a torrent use. For a series that is
        // the within-season episode, since a season pack names its files
        // SxxEyy — while `episode` stays absolute, because it is the identity
        // the resolved-stream cache and the whole app are keyed by, and
        // within-season numbers collide across seasons.
        let file_episode = series_criteria.map(|c| c.episode as i64).unwrap_or(episode);

        // Where this entry sits in its franchise, as `try_candidate` needs it
        // to find the right season's files inside a combined pack. Western TV
        // states its season outright in `EpisodeCriteria`; for anime it comes
        // from AniList via `gather_media_info`, and is left unknown rather
        // than guessed when nothing establishes it.
        let hint = match series_criteria {
            Some(c) => layout::EntryHint {
                kind: layout::EntryKind::Tv,
                season: Some(c.season),
                season_at_least: None,
            },
            None => entry,
        };
        // Titles normalized once, so an alias inside a torrent's own paths is
        // told apart from a title continuation — same rule the search uses.
        let alts: Vec<String> = titles.iter().map(|t| search::normalize(t)).collect();
        // Last time's release, before any search. When it is still alive this
        // is the whole cold path: no indexer wave, no SeaDex round-trip, no
        // scoring — add, connect, pre-buffer. Sequential rather than raced
        // against the search because the win condition is the search not
        // running at all; the attempt is bounded so a release that has died
        // since costs a few seconds, not `PREBUFFER_TIMEOUT`. A dead swarm
        // fails in `PEER_GRACE` anyway; the budget is for the "peers connect,
        // nothing arrives" case and for a magnet whose metadata has to come
        // over DHT. Skipped when the user picked a release by hand, since
        // that pick is the stronger instruction.
        // A release remembered before the sibling check covered TV entries
        // is dropped here rather than trusted: Sword Art Online II had the
        // Gun Gale Online spin-off stored for three episodes, and this path
        // never looks at a name.
        //
        // A cinema search matches on TMDB titles and a series episode names
        // its show in its own way, so the foreign-lead check is anime only.
        let plain_anime = movie.is_none() && series_criteria.is_none();
        // A row written before `commit_resolution` stopped filing a sub under
        // the dub preference still says "dub" over a sub release, and replayed
        // it on every Dub play without a search. Dropped here so those rows
        // heal on their next play instead of needing a migration.
        let remembered = remembered
            .or(revived)
            .filter(|rem| !prefer_dub || search::is_dub_release(&search::normalize(&rem.name)));
        let remembered = remembered
            .filter(|rem| !rejected.contains(&rem.name))
            .filter(|rem| !lacking_audio.contains(&rem.name))
            .filter(|rem| !min_height.is_some_and(|h| search::lacks_height(&rem.name, h)))
            .filter(|rem| {
            let disowned = search::names_a_sibling(&search::normalize(&rem.name), titles, sibling_titles);
            if disowned {
                log::warn!("[resolve] remembered release '{}' names a related entry, searching", rem.name);
            }
            !disowned
        }).filter(|rem| {
            let foreign = plain_anime && search::leads_with_foreign_title(&rem.name, titles);
            if foreign {
                log::warn!("[resolve] remembered release '{}' leads with another show's title, searching", rem.name);
            }
            !foreign
        }).filter(|rem| {
            let other = series_criteria.is_some_and(|c| series::remembered_is_other_show(&rem.name, titles, c));
            if other {
                log::warn!("[resolve] remembered release '{}' states another show's year, searching", rem.name);
            }
            !other
        });
        if let (Some(rem), None) = (remembered.as_ref(), chosen_name.as_ref()) {
            const REMEMBERED_BUDGET: std::time::Duration = std::time::Duration::from_secs(10);
            let cand = rem.to_candidate();
            let ctx = CandidateContext { titles, alts: &alts, hint, episode: file_episode, episode_count, allow_episodeless, resume_fraction, prefer_dub, progress_key: (media, episode), others_remain: true };
            let added = std::sync::Mutex::new(None);
            let attempt = tokio::time::timeout(
                REMEMBERED_BUDGET,
                self.try_candidate(client, &session, &cand, &ctx, &added),
            )
            .await;
            match attempt {
                Ok(Ok(r)) => {
                    self.commit_resolution(media, episode, r, &cand).await;
                    warm_matroska_head(&session, &r, resume_fraction).await;
                    let dir = self.cache_dir.clone();
                    let session_for_cleanup = session.clone();
                    let protected = self.cleanup_protected(Some(r.torrent_id));
                    let pack = self.pack_eviction().await;
                    tokio::spawn(async move { cleanup_cache(&dir, Some(&session_for_cleanup), &protected, Some(pack)).await });
                    log::info!(
                        "[resolve] torrent remembered release '{}' still good for media={} ep={} (torrent {}, file {}, session={}ms, total={}ms)",
                        cand.name, media, episode, r.torrent_id, r.file_id, session_ms, stage.elapsed().as_millis()
                    );
                    return Ok(stream_url(proxy_port, r.torrent_id, r.file_id));
                }
                Ok(Err(e)) => {
                    log::warn!("[resolve] remembered release '{}' failed ({}), searching", cand.name, e);
                }
                Err(_) => {
                    log::warn!(
                        "[resolve] remembered release '{}' exceeded {}s, searching",
                        cand.name, REMEMBERED_BUDGET.as_secs()
                    );
                }
            }
            // Same teardown as a losing racer: a cancelled or failed attempt
            // leaves its torrent in the session pulling at full speed against
            // whatever the search is about to start. Skipped when the torrent
            // is one another episode already plays from (`AlreadyManaged` is
            // recorded as None by `try_candidate`).
            let added_id = *added.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(id) = added_id {
                let _ = session.delete(id.into(), true).await;
                self.selected_files.lock().await.remove(&id);
            }
            stage = std::time::Instant::now();
            self.update_progress((media, episode), |p| {
                p.phase = ResolvePhase::Searching;
                p.release = None;
                p.bytes_per_second = 0;
            });
        }

        // SeaDex is a different host answering a different question (which
        // release did a human pick for this AniList entry), so it has no
        // reason to wait for the indexer search to finish first — which is
        // what it used to do, adding its whole round-trip to every single
        // play. Started here and joined below.
        let seadex_query = seadex::find_candidates(
            client,
            &self.seadex_cache,
            media.anilist_id(),
            titles,
            file_episode,
            allow_episodeless,
            episode_count,
        );
        let indexer_query = async {
            match (movie, series_criteria) {
                (Some(movie_criteria), _) => {
                    cinema::find_movie_candidates(client, titles, movie_criteria).await
                }
                (_, Some(episode_criteria)) => {
                    series::find_episode_candidates(client, titles, episode_criteria).await
                }
                // Cached for the plain-anime path only. A film and a series
                // episode take an entirely different search whose inputs
                // (`MovieCriteria`, `EpisodeCriteria`) are not in the key, so
                // a cinema pool would have to either widen the key or be
                // handed back for the wrong request.
                _ => {
                    let key = CandidateKey {
                        media,
                        titles: titles.to_vec(),
                        sibling_titles: sibling_titles.to_vec(),
                        criteria,
                    };
                    match self.cached_candidates(&key).await {
                        Some(cached) => {
                            // Says why a play was fast, so it isn't mistaken
                            // for evidence about what the indexers are
                            // answering with right now.
                            log::info!(
                                "[resolve] torrent reused candidate pool ({} candidates) for media={} ep={}",
                                cached.len(), media, episode
                            );
                            cached
                        }
                        None => {
                            let found = search::find_candidates(
                                client,
                                titles,
                                sibling_titles,
                                criteria,
                                tv_season(hint),
                                search::Breadth::Fast,
                            )
                            .await;
                            self.store_candidates(key, &found).await;
                            found
                        }
                    }
                }
            }
        };
        let (mut candidates, mut seadex_candidates) =
            tokio::join!(indexer_query, seadex_query);
        // One wall-clock number covers both now that they overlap; splitting
        // them would only report which of the two happened to finish last.
        let search_ms = stage.elapsed().as_millis();
        // A human already picked the release for this exact AniList entry, so
        // when SeaDex has one it goes in ahead of every regex-matched result —
        // and, unlike the regex search, it can be the *only* candidate for the
        // scattered OVA/special/"Lite" entries a franchise splits into, so this
        // is merged before the "no candidates" check below, not after it.
        if !seadex_candidates.is_empty() {
            candidates.append(&mut seadex_candidates);
            candidates.sort_by(|a, b| b.score.cmp(&a.score).then(b.seeders.cmp(&a.seeders)));
        }
        // A pick from the picker's unfiltered section is in neither list, so
        // it is fetched again here. Alone, so a failure says so instead of
        // quietly playing some other release.
        if let Some(chosen) = chosen_name.as_deref() {
            if movie.is_none() && series_criteria.is_none() && !candidates.iter().any(|c| c.name == chosen) {
                match search::unfiltered(client, titles).await.into_iter().find(|c| c.name == chosen) {
                    Some(pick) => candidates = vec![pick],
                    // Falling through played the auto-pick and remembered
                    // it as if it were the release picked.
                    None => return Err(format!("Could not find '{chosen}' again. Try once more.")),
                }
            }
        }
        // Honor an explicit release pick: float the matching candidate to the
        // front (stable partition keeps the rest as ordered fallbacks).
        if let Some(ref chosen) = chosen_name {
            candidates.sort_by_key(|c| c.name != *chosen);
        }
        // A hand pick overrides an earlier rejection; nothing else does.
        candidates.retain(|c| !rejected.contains(&c.name) || chosen_name.as_deref() == Some(c.name.as_str()));
        if plain_anime && chosen_name.is_none() {
            search::prefer_healthy_swarm(&mut candidates);
        }
        // After a hand pick is floated, so a pick below the floor is dropped
        // too: a download has no picker.
        let below_floor_msg = min_height.map(|h| format!("No {h}p release found for episode {episode}"));
        if let Some(h) = min_height {
            let before = candidates.len();
            candidates.retain(|c| !search::lacks_height(&c.name, h));
            if candidates.is_empty() && before > 0 {
                return Err(below_floor_msg.unwrap_or_default());
            }
        }
        prefer_without_lacking(&mut candidates, lacking_audio, chosen_name.as_deref());
        if prefer_small && chosen_name.is_none() {
            search::prefer_smaller(&mut candidates);
        }
        // Behind everything else, not dropped: a show airing now can have only
        // releases whose title is the streaming service's own, and those must
        // stay playable. A stable sort keeps the rest in score order.
        if plain_anime && chosen_name.is_none() {
            candidates.sort_by_key(|c| search::leads_with_foreign_title(&c.name, titles));
        }
        // The other half of the picture is per-candidate (see
        // `CandidateStages`); this half is everything that happens before the
        // first candidate is touched, which on a rate-limited Nyaa is where a
        // surprising amount of a slow play actually goes.
        log::info!(
            "[resolve] torrent lookup media={} ep={} candidates={} session={}ms search+seadex={}ms (best: {})",
            media,
            episode,
            candidates.len(),
            session_ms,
            search_ms,
            candidates.first().map(|c| c.name.as_str()).unwrap_or("-")
        );
        self.update_progress((media, episode), |p| p.candidates = candidates.len() as u32);
        if candidates.is_empty() {
            return Err(if movie.is_some() || series_criteria.is_some() {
                format!("No torrent found for '{}'", titles[0])
            } else {
                format!("No torrent found for '{}' episode {}", titles[0], episode)
            });
        }

        let mut last_err = String::new();
        // Collected rather than iterated. Peeling two candidates off an
        // iterator to test for a pair consumes both even when there is only
        // one — so a media with a single candidate (every scattered
        // OVA/specials entry, whose one release is often the only one that
        // exists) raced nothing, then walked an already-empty iterator, and
        // failed with "All torrent candidates failed (last error: )" without
        // ever having tried it.
        let shortlist: Vec<&search::Candidate> = candidates.iter().take(search::SHORTLIST_SIZE).collect();
        // A pick is tried alone, never raced. Floated to the front it still
        // lost every race to the release already in the session, which
        // answers in ~40ms with no metadata to fetch: two picks of a batch on
        // 2026-09-13 both ended in "candidate outcome=ok total=38ms" for the
        // file that was playing. The sequential loop below tries the pick
        // first and keeps the rest as fallbacks should it fail.
        let chosen_first = chosen_name
            .as_ref()
            .is_some_and(|chosen| shortlist.first().is_some_and(|c| c.name == *chosen));
        let raced = shortlist.len() >= 2 && !chosen_first;
        const EXTENDED_FALLBACK_SIZE: usize = 6;
        let tried_total = candidates.len().min(search::SHORTLIST_SIZE + EXTENDED_FALLBACK_SIZE);

        // Keep two candidates in flight until one succeeds, instead of trying
        // them one at a time. A dead-but-not-quite candidate (peers connect,
        // then nothing -- "no seeders (pre-buffer timed out)") burns most of
        // PREBUFFER_TIMEOUT before a sequential loop even starts the next one;
        // observed live, that alone was 35-40s of a 65s resolve.
        //
        // Racing only the first pair was not enough: when one racer failed the
        // code waited on the surviving racer's full budget before starting any
        // fallback. Measured 2026-09-19 (anilist:169420 ep=6): the single-file
        // magnet failed at 5.2s, the batch magnet then sat 26s on DHT metadata
        // before failing, and the .torrent fallback that finally won needed
        // 3.6s -- a ~9s job the viewer waited ~30s for. Now a failure starts
        // the next untried candidate at once, so the wait is bounded by
        // whichever candidate actually works, never by however long the
        // slowest one takes to fail.
        //
        // Every candidate owns an `added` slot: the torrent it put into the
        // session, or None for one the session already had (`AlreadyManaged`
        // may be the episode mpv is reading). When a winner lands, every other
        // slot is torn down. Not just the in-flight ones: several of
        // `try_candidate`'s error exits (metadata timeout, file selection)
        // return without deleting, and a cancelled future never reaches its
        // own cleanup -- observed as a release that lost the race still
        // writing chunks to disk at session teardown.
        {
            use futures_util::StreamExt;
            let in_flight_cap = if raced { 2 } else { 1 };
            let ctxs: Vec<CandidateContext> = (0..shortlist.len())
                .map(|index| CandidateContext { titles, alts: &alts, hint, episode: file_episode, episode_count, allow_episodeless, resume_fraction, prefer_dub, progress_key: (media, episode), others_remain: index + 1 < tried_total })
                .collect();
            let added: Vec<std::sync::Mutex<Option<usize>>> =
                (0..shortlist.len()).map(|_| std::sync::Mutex::new(None)).collect();
            let launch = |index: usize| {
                let cand = shortlist[index];
                let ctx = &ctxs[index];
                let slot = &added[index];
                let session = &session;
                async move { (index, self.try_candidate(client, session, cand, ctx, slot).await) }
            };
            let is_dub: Vec<bool> = shortlist
                .iter()
                .map(|c| prefer_dub && search::is_dub_release(&search::normalize(&c.name)))
                .collect();
            let mut dubs_in_flight = 0usize;
            let mut in_flight = futures_util::stream::FuturesUnordered::new();
            let mut next = 0;
            while next < shortlist.len() && in_flight.len() < in_flight_cap && may_start(prefer_dub, dubs_in_flight, is_dub[next]) {
                dubs_in_flight += is_dub[next] as usize;
                in_flight.push(launch(next));
                next += 1;
            }
            let mut won: Option<(Resolved, usize)> = None;
            while let Some((index, result)) = in_flight.next().await {
                dubs_in_flight -= is_dub[index] as usize;
                match result {
                    Ok(r) => {
                        won = Some((r, index));
                        break;
                    }
                    Err(e) => {
                        log::warn!("torrent: candidate '{}' failed: {}", shortlist[index].name, e);
                        last_err = e;
                        if next < shortlist.len() && may_start(prefer_dub, dubs_in_flight, is_dub[next]) {
                            dubs_in_flight += is_dub[next] as usize;
                            in_flight.push(launch(next));
                            next += 1;
                        }
                    }
                }
            }
            // Dropping the set stops the survivors being polled; their
            // torrents are still in the session until the loop below.
            drop(in_flight);

            if let Some((r, winner)) = won {
                let cand = shortlist[winner];
                for (index, slot) in added.iter().enumerate() {
                    if index == winner {
                        continue;
                    }
                    // The id comparison covers two candidates that resolved
                    // to the same torrent.
                    let id = *slot.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(id) = id.filter(|id| *id != r.torrent_id) {
                        log::info!(
                            "torrent: dropping losing candidate '{}' (torrent {})",
                            shortlist[index].name, id
                        );
                        // librqbit logs any chunk that lands after this as
                        // "FATAL: error writing chunk to disk ... file is None".
                        // Benign -- writes already queued for a torrent that is
                        // going away -- and not worth avoiding: pausing first was
                        // measured and produced exactly the same lines.
                        let _ = session.delete(id.into(), true).await;
                        self.selected_files.lock().await.remove(&id);
                    }
                }

                self.commit_resolution(media, episode, r, cand).await;
                warm_matroska_head(&session, &r, resume_fraction).await;
                let dir = self.cache_dir.clone();
                let session_for_cleanup = session.clone();
                let protected = self.cleanup_protected(Some(r.torrent_id));
                let pack = self.pack_eviction().await;
                tokio::spawn(async move { cleanup_cache(&dir, Some(&session_for_cleanup), &protected, Some(pack)).await });
                log::info!(
                    "torrent: streaming '{}' (torrent {}, file {})",
                    cand.name, r.torrent_id, r.file_id
                );
                return Ok(stream_url(proxy_port, r.torrent_id, r.file_id));
            }
        }

        // The whole shortlist can fail for reasons search never sees: a
        // release's swarm goes cold between being indexed and being tried, or
        // never had real seeders to begin with. Measured live on one episode:
        // 17 candidates found, all four shortlisted ones genuinely dead (0-21
        // KB/s against a 789 KB/s bar, one hitting the full prebuffer timeout
        // with zero bytes) -- and the other 13 were never touched. Extending
        // into the rest of the pool costs no extra search (already fetched),
        // only the per-candidate liveness check the shortlist already pays,
        // and a dead-with-no-peers candidate fails that in ~PEER_GRACE, not
        // the full PREBUFFER_TIMEOUT. Capped, not exhaustive: a pool of
        // hundreds must not turn one failed play into a multi-minute wait.
        for (index, cand) in candidates.iter().enumerate().take(tried_total).skip(search::SHORTLIST_SIZE) {
            match self
                .try_candidate(
                    client,
                    &session,
                    cand,
                    &CandidateContext { titles, alts: &alts, hint, episode: file_episode, episode_count, allow_episodeless, resume_fraction, prefer_dub, progress_key: (media, episode), others_remain: index + 1 < tried_total },
                    &std::sync::Mutex::new(None),
                )
                .await
            {
                Ok(r) => {
                    self.commit_resolution(media, episode, r, cand).await;
                    warm_matroska_head(&session, &r, resume_fraction).await;
                    let dir = self.cache_dir.clone();
                    let session_for_cleanup = session.clone();
                    let protected = self.cleanup_protected(Some(r.torrent_id));
                    let pack = self.pack_eviction().await;
                    tokio::spawn(async move { cleanup_cache(&dir, Some(&session_for_cleanup), &protected, Some(pack)).await });
                    log::info!(
                        "torrent: streaming '{}' (torrent {}, file {}) from the extended fallback pool",
                        cand.name, r.torrent_id, r.file_id
                    );
                    return Ok(stream_url(proxy_port, r.torrent_id, r.file_id));
                }
                Err(e) => {
                    log::warn!("torrent: candidate '{}' failed: {}", cand.name, e);
                    last_err = e;
                }
            }
        }
        if let Some(msg) = below_floor_msg {
            log::warn!("[resolve] every release at the floor failed (last error: {last_err})");
            return Err(msg);
        }
        Err(format!("All torrent candidates failed (last error: {})", last_err))
    }

    /// Search-only: list the release candidates for an episode without adding
    /// any torrent to the session. Powers the stream-server picker so the user
    /// can choose a specific release (fansub group, batch, seeder count)
    /// instead of always taking the auto-picked best. Returns descriptors,
    /// best first.
    pub async fn list_candidates(
        &self,
        client: &reqwest::Client,
        target: ResolveTarget<'_>,
    ) -> Vec<TorrentChoice> {
        let ResolveTarget {
            media, episode, titles, allow_episodeless, episode_count, aired_episodes, prefer_dub,
            browser_client, movie, series: series_criteria, entry, sibling_titles, ..
        } = target;
        if titles.is_empty() {
            return vec![];
        }
        // Which catalog this belongs to has to be honoured here exactly as it
        // is in `resolve`. Destructuring these away and always running the
        // anime search meant the picker offered nothing at all for a film or
        // an episode: it searched nyaa for a title nyaa has never carried.
        let mut candidates = match (movie, series_criteria) {
            (Some(movie_criteria), _) => cinema::find_movie_candidates(client, titles, movie_criteria).await,
            (_, Some(episode_criteria)) => {
                series::find_episode_candidates(client, titles, episode_criteria).await
            }
            _ => {
                search::find_candidates(
                    client,
                    titles,
                    sibling_titles,
                    search::ReleaseCriteria {
                        episode,
                        allow_episodeless,
                        prefer_dub,
                        browser_client,
                        extras: entry.kind == layout::EntryKind::Extra,
                        episode_count,
                        aired_episodes,
                    },
                    tv_season(entry),
                    // The picker exists to show what the auto-pick didn't
                    // take, so it asks every title variant even though the
                    // play path no longer does.
                    search::Breadth::Full,
                )
                .await
            }
        };
        let file_episode = series_criteria.map(|c| c.episode as i64).unwrap_or(episode);
        let mut seadex_candidates =
            seadex::find_candidates(client, &self.seadex_cache, media.anilist_id(), titles, file_episode, allow_episodeless, episode_count).await;
        if !seadex_candidates.is_empty() {
            candidates.append(&mut seadex_candidates);
            candidates.sort_by(|a, b| b.score.cmp(&a.score).then(b.seeders.cmp(&a.seeders)));
        }
        // Anime only: films and series search other indexes.
        let other = if movie.is_none() && series_criteria.is_none() {
            let mut found = search::unfiltered(client, titles).await;
            found.retain(|c| !candidates.iter().any(|k| k.name == c.name));
            found
        } else {
            vec![]
        };
        let choice = |c: search::Candidate, is_other: bool| {
            let is_dub = search::is_dub_release(&search::normalize(&c.name));
            TorrentChoice {
                name: c.name,
                seeders: c.seeders,
                seeders_known: c.seeders_known,
                size_bytes: c.size_bytes,
                is_dub,
                is_other,
            }
        };
        candidates
            .into_iter()
            .map(|c| choice(c, false))
            .chain(other.into_iter().map(|c| choice(c, true)))
            .collect()
    }

    /// Pause every active torrent. Called when playback stops so the download
    /// (and its DHT/peer traffic) goes quiet the moment mpv closes, instead of
    /// finishing the episode in the background. Files stay on disk, so pressing
    /// play again resumes instantly. No-op if the session was never started.
    ///
    /// Also kicks off a cache sweep: this is the natural point where an
    /// episode just went from "actively playing" to "sitting idle", so it's
    /// the best moment to trim anything over the cap instead of waiting for
    /// the next resolve() (which only happens once the user picks something
    /// new — during a long binge that could be many episodes away).
    pub async fn pause_all(&self) {
        // Every caller of this is a real teardown (mpv stopped, mpv exited),
        // so nothing is reading a file here any more.
        self.clear_playing();
        let Some(session) = self.session_if_ready() else { return };
        let handles = std::sync::Mutex::new(Vec::new());
        session.with_torrents(|it| {
            let mut hs = handles.lock().unwrap();
            for (id, h) in it {
                hs.push((id, h.clone()));
            }
        });
        let handles = handles.into_inner().unwrap();
        // Not a torrent a download is fetching: closing the player paused
        // every torrent in the session, the download's included, and nothing
        // ever resumed it, so a download started before or during a play sat
        // at its last percent until the poll gave up (owner, 2026-09-23:
        // "downloading takes absolutely ages").
        let ids: Vec<usize> = handles.iter().map(|(id, _)| *id).collect();
        let pausable = pausable_torrents(&ids, &self.downloading_ids());
        for (id, h) in handles {
            if pausable.contains(&id) {
                let _ = session.pause(&h).await;
            }
        }
        let pack = self.pack_eviction().await;
        cleanup_cache(&self.cache_dir, Some(&session), &self.cleanup_protected(None), Some(pack)).await;
    }

    /// `pause_all` for a tunnel that went away: downloads included. Their
    /// tasks unpause whatever they find paused, so they are told to end.
    pub async fn halt_all(&self) {
        self.blocked.store(true, std::sync::atomic::Ordering::SeqCst);
        self.halts.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let Some(session) = self.session_if_ready() else { return };
        let handles = std::sync::Mutex::new(Vec::new());
        session.with_torrents(|it| {
            let mut hs = handles.lock().unwrap();
            for (_, h) in it {
                hs.push(h.clone());
            }
        });
        for h in handles.into_inner().unwrap() {
            let _ = session.pause(&h).await;
        }
    }

    pub fn allow(&self) {
        self.blocked.store(false, std::sync::atomic::Ordering::SeqCst);
    }

    /// Asked before every add and unpause. A resolve outlives the cancel of
    /// the play that started it, and reached the swarm after the VPN was gone.
    fn check_allowed(&self) -> Result<(), String> {
        if self.blocked.load(std::sync::atomic::Ordering::SeqCst) {
            return Err("the VPN disconnected, so torrents are stopped".into());
        }
        Ok(())
    }

    /// For the moment after an add or unpause: `halt_all` may have run
    /// while it was in flight and missed this torrent.
    async fn keep_if_allowed(&self, session: &Arc<Session>, torrent_id: usize) -> Result<(), String> {
        if let Err(e) = self.check_allowed() {
            if let Some(handle) = session.get(torrent_id.into()) {
                let _ = session.pause(&handle).await;
            }
            return Err(e);
        }
        Ok(())
    }

    /// Whether the stall logger last saw this torrent starved of bytes with
    /// almost no live peers left. False for a torrent it has not sampled.
    fn swarm_is_dead(&self, torrent_id: usize) -> bool {
        self.swarm_health
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&torrent_id)
            .is_some_and(|h| h.is_dead(std::time::Instant::now()))
    }

    /// Removes a dead torrent from the session so the next add starts a new
    /// swarm: fresh tracker announces and DHT lookups instead of a peer list
    /// that is 95% dead. Files stay on disk, so what was fetched is kept and
    /// re-checked rather than downloaded again.
    async fn drop_dead_swarm(&self, session: &Session, torrent_id: usize) {
        let _ = session.delete(torrent_id.into(), false).await;
        self.selected_files.lock().await.remove(&torrent_id);
        self.swarm_health
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&torrent_id);
    }

    /// Samples peer counts and download speed every 5s into the app log for
    /// as long as the torrent is downloading, so "why isn't this buffering"
    /// can be answered from Anicat.log after the fact instead of needing
    /// tracing turned on to reproduce it live.
    ///
    /// Deduped per torrent id: mpv fires a burst of range requests per seek,
    /// and `torrent_stream_handler` calls this on every one of them — only
    /// the first actually starts a logger. Stops once the torrent finishes,
    /// disappears from the session (evicted, deleted), or after a generous
    /// cap so a paused/idle torrent doesn't log forever.
    pub fn spawn_stall_logger(self: &Arc<Self>, session: &Arc<Session>, torrent_id: usize) {
        {
            let mut active = self.stall_logging.lock().unwrap_or_else(|e| e.into_inner());
            if !active.insert(torrent_id) {
                return;
            }
        }
        let mgr = self.clone();
        let session = session.clone();
        tokio::spawn(async move {
            const INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);
            const MAX_SAMPLES: u32 = 240; // 20 minutes
            for _ in 0..MAX_SAMPLES {
                tokio::time::sleep(INTERVAL).await;
                let Some(handle) = session.get(torrent_id.into()) else { break };
                let stats = handle.stats();
                let finished = stats.finished;
                let peers = stats.live.as_ref().map(|l| &l.snapshot.peer_stats);
                mgr.swarm_health
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .entry(torrent_id)
                    .or_insert_with(|| SwarmHealth::new(std::time::Instant::now()))
                    .observe(
                        std::time::Instant::now(),
                        stats.progress_bytes,
                        peers.map(|p| (p.live as u32, p.dead as u32)),
                        finished,
                    );
                log::info!(
                    "torrent: stall-check id {} — {} [peers live={} connecting={} seen={} dead={}]",
                    torrent_id,
                    stats,
                    peers.map(|p| p.live).unwrap_or(0),
                    peers.map(|p| p.connecting).unwrap_or(0),
                    peers.map(|p| p.seen).unwrap_or(0),
                    peers.map(|p| p.dead).unwrap_or(0),
                );
                if finished {
                    break;
                }
            }
            mgr.stall_logging
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&torrent_id);
            // Ids are handed out again, and a stale "dead" would condemn an
            // unrelated torrent that inherits this one.
            mgr.swarm_health
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&torrent_id);
        });
    }

    pub async fn download_status(&self, torrent_id: usize, file_id: usize) -> EpisodeDownloadStatus {
        self.downloads
            .lock()
            .await
            .get(&(torrent_id, file_id))
            .cloned()
            .unwrap_or(EpisodeDownloadStatus::NotStarted)
    }

    /// Downloads one already-resolved episode to completion and copies it out
    /// of the stream cache into the user's Downloads folder. A no-op if this
    /// (torrent, file) already has a status recorded — the episode row calls
    /// this on every tap of the download button, and a second tap while the
    /// first download is still running must not start a second copy racing
    /// the first.
    ///
    /// Deliberately outside the eviction system `playing_file` protects: that
    /// pin is one slot, already spoken for by whatever is actually playing.
    /// Instead this re-asserts the file's selection on every poll tick via
    /// `ensure_selected` — the same call `resolve`'s reuse path makes — so a
    /// download surviving a different episode of the same pack being watched
    /// costs one extra `update_only_files` call a second rather than a
    /// dedicated second pin.
    pub fn spawn_episode_download(self: &Arc<Self>, session: &Arc<Session>, torrent_id: usize, file_id: usize, display_title: String, file_stem: String) {
        let mgr = self.clone();
        let session = session.clone();
        let halts = self.halts.load(std::sync::atomic::Ordering::SeqCst);
        tokio::spawn(async move {
            {
                let mut downloads = mgr.downloads.lock().await;
                // A `Failed` entry is not a running download: the episode
                // row's button reads "click to retry" in that state, and
                // deduping against it made the retry a silent no-op.
                match downloads.get(&(torrent_id, file_id)) {
                    None | Some(EpisodeDownloadStatus::Failed { .. }) => {}
                    Some(_) => return,
                }
                downloads.insert((torrent_id, file_id), EpisodeDownloadStatus::Downloading { percent: 0.0 });
            }
            // Spares the torrent from `pause_all` and every cache sweep for as
            // long as this task runs, whichever way it returns.
            struct Downloading(Arc<TorrentManager>, usize);
            impl Drop for Downloading {
                fn drop(&mut self) {
                    let mut map = self.0.downloading.lock().unwrap_or_else(|e| e.into_inner());
                    if let Some(n) = map.get_mut(&self.1) {
                        *n -= 1;
                        if *n == 0 {
                            map.remove(&self.1);
                        }
                    }
                }
            }
            *mgr.downloading.lock().unwrap_or_else(|e| e.into_inner()).entry(torrent_id).or_insert(0) += 1;
            let _downloading = Downloading(mgr.clone(), torrent_id);

            async fn fail(mgr: &TorrentManager, torrent_id: usize, file_id: usize, msg: String) {
                mgr.downloads.lock().await.insert(
                    (torrent_id, file_id),
                    EpisodeDownloadStatus::Failed { message: msg },
                );
            }

            let Some(handle) = session.get(torrent_id.into()) else {
                fail(&mgr, torrent_id, file_id, "torrent is no longer in the session".into()).await;
                return;
            };
            let Ok((relative_filename, expected_len)) = handle.with_metadata(|m| {
                let info = &m.file_infos[file_id];
                (info.relative_filename.clone(), info.len)
            }) else {
                fail(&mgr, torrent_id, file_id, "could not read file metadata".into()).await;
                return;
            };
            // `ManagedTorrentShared.options` (which holds the resolved
            // per-torrent output folder) is `pub(crate)` inside librqbit —
            // invisible from here. `Api::api_torrent_details` is librqbit's
            // own public wrapper around that same field, built fresh and
            // cheaply since `Api` is just a session handle plus two `None`s.
            let output_folder = match librqbit::Api::new(session.clone(), None)
                .api_torrent_details(librqbit::api::TorrentIdOrHash::Id(torrent_id))
            {
                Ok(details) => PathBuf::from(details.output_folder),
                Err(e) => {
                    fail(&mgr, torrent_id, file_id, format!("could not read output folder: {e}")).await;
                    return;
                }
            };
            let source_path = output_folder.join(&relative_filename);

            const POLL: std::time::Duration = std::time::Duration::from_secs(1);
            // A dead swarm must still end in a failure rather than a row
            // spinning forever, but the bound is time without progress, not
            // time in total: it was 40 minutes flat, and a 1.4 GB episode at
            // 500 KB/s takes 47, so a slow and perfectly live download failed
            // exactly when it was taking longest.
            const STALL_LIMIT: std::time::Duration = std::time::Duration::from_secs(600);
            // There was no line at all about a download's speed, so "it takes
            // ages" had nothing to measure against.
            const LOG_EVERY_TICKS: u64 = 30;
            let started = std::time::Instant::now();
            let mut last_done = 0u64;
            let mut last_torrent_done = 0u64;
            let mut last_progress = std::time::Instant::now();
            let mut tick = 0u64;
            let mut finished = false;
            let mut stalled = false;
            loop {
                if mgr.halts.load(std::sync::atomic::Ordering::SeqCst) != halts {
                    // Paused here too: `halt_all` may have run between this
                    // loop's own unpause and its sleep.
                    let _ = session.pause(&handle).await;
                    fail(&mgr, torrent_id, file_id, "download stopped: the VPN disconnected".into()).await;
                    return;
                }
                mgr.ensure_selected(&session, torrent_id, file_id).await;
                // Belt to `pause_all`'s braces: whatever else pauses the
                // torrent, the download resumes it.
                if matches!(handle.stats().state, librqbit::TorrentStatsState::Paused) {
                    log::info!("[downloads] torrent {torrent_id} was paused; resuming it");
                    let _ = session.unpause(&handle).await;
                }
                // Hashed pieces, never the length on disk: librqbit
                // `set_len`s every file to its full size while the torrent
                // initializes (`ensure_file_length` in `initializing.rs`),
                // so a metadata read said 100% on the first tick and the
                // copy below ran one second after the tap. What landed in
                // Downloads had the right name, the pre-buffered head and
                // zeros for the rest of the episode — reported as "it
                // downloaded the wrong episode".
                let done = handle.stats().file_progress.get(file_id).copied().unwrap_or(0);
                if expected_len > 0 {
                    let percent = (done as f64 / expected_len as f64 * 100.0).min(100.0);
                    mgr.downloads.lock().await.insert(
                        (torrent_id, file_id),
                        EpisodeDownloadStatus::Downloading { percent },
                    );
                }
                if done >= expected_len && expected_len > 0 {
                    finished = true;
                    break;
                }
                let torrent_done = handle.stats().progress_bytes;
                if download_progressed(done, last_done, torrent_done, last_torrent_done) {
                    last_done = last_done.max(done);
                    last_torrent_done = last_torrent_done.max(torrent_done);
                    last_progress = std::time::Instant::now();
                } else if last_progress.elapsed() >= STALL_LIMIT {
                    stalled = true;
                    break;
                }
                if session.get(torrent_id.into()).is_none() {
                    break;
                }
                tick += 1;
                if tick.is_multiple_of(LOG_EVERY_TICKS) {
                    let stats = handle.stats();
                    let live = stats.live.as_ref();
                    log::info!(
                        "[downloads] {} {:.1}% of {} MB, {:.2} MiB/s, {} live peers, {}, {}s in",
                        display_title,
                        if expected_len > 0 { done as f64 / expected_len as f64 * 100.0 } else { 0.0 },
                        expected_len / 1_048_576,
                        live.map(|l| l.download_speed.mbps).unwrap_or(0.0),
                        live.map(|l| l.snapshot.peer_stats.live).unwrap_or(0),
                        stats.state,
                        started.elapsed().as_secs(),
                    );
                }
                tokio::time::sleep(POLL).await;
            }

            if !finished {
                let msg = if stalled {
                    "download stalled: nothing arrived for 10 minutes"
                } else {
                    "download did not complete (the torrent was removed)"
                };
                log::info!("[downloads] {display_title} failed after {}s: {msg}", started.elapsed().as_secs());
                fail(&mgr, torrent_id, file_id, msg.into()).await;
                return;
            }
            log::info!("[downloads] {display_title} finished in {}s", started.elapsed().as_secs());

            let dest_dir = downloads_root().join(sanitize_path_component(&display_title));
            // Named by title and episode, not by the release's own name: a
            // folder holding two groups' releases, or a pack that does not pad
            // its numbers, listed out of order in Explorer or Finder.
            let file_name = match relative_filename.extension() {
                Some(ext) => format!("{file_stem}.{}", ext.to_string_lossy()),
                None => file_stem,
            };
            let dest_path = dest_dir.join(sanitize_path_component(&file_name));

            let copy_result = tokio::task::spawn_blocking({
                let source_path = source_path.clone();
                let dest_dir = dest_dir.clone();
                let dest_path = dest_path.clone();
                move || -> std::io::Result<()> {
                    std::fs::create_dir_all(&dest_dir)?;
                    std::fs::copy(&source_path, &dest_path)?;
                    Ok(())
                }
            })
            .await;

            match copy_result {
                Ok(Ok(())) => {
                    mgr.downloads.lock().await.insert(
                        (torrent_id, file_id),
                        EpisodeDownloadStatus::Done { path: dest_path.to_string_lossy().to_string() },
                    );
                }
                Ok(Err(e)) => {
                    // The only report of this used to be a tooltip, which a
                    // phone never shows.
                    log::info!("[downloads] {display_title} could not be copied to {}: {e}", dest_path.display());
                    fail(&mgr, torrent_id, file_id, format!("could not copy file to Downloads: {e}")).await
                }
                Err(e) => fail(&mgr, torrent_id, file_id, format!("copy task panicked: {e}")).await,
            }
        });
    }

    /// Read the first bit of the chosen file so playback starts on warm data
    /// and dead torrents fail fast. Bounded by time, not just bytes, so a
    /// slow-but-alive swarm still passes.
    async fn prebuffer(
        &self,
        handle: &Arc<librqbit::ManagedTorrent>,
        file_id: usize,
        stages: &mut CandidateStages,
        resume_fraction: Option<f64>,
        progress_key: ProgressKey,
        others_remain: bool,
    ) -> Result<(), String> {
        use tokio::io::{AsyncReadExt, AsyncSeekExt};
        // Was 6MB: on a slow-but-alive swarm this alone was the wait (a
        // ~180KB/s peer took 33s just to deliver 6MB before mpv even
        // started). This only needs to (a) prove the swarm is actually
        // delivering bytes and (b) hand mpv a header it can parse — a
        // container header is comfortably under 1MB. mpv's own
        // --cache-pause/--demuxer-readahead-secs (see the is_torrent_stream
        // args) already handle gracefully pausing/rebuffering mid-playback
        // if it catches up to the download edge, so there's no need to front-
        // load minutes of runway here — that tradeoff belongs to mpv's cache,
        // not this one-time startup gate.
        const PREBUFFER_BYTES: usize = 1024 * 1024;
        const PREBUFFER_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(40);
        // A candidate that never connects a single peer is dead — don't make
        // the user sit through the full PREBUFFER_TIMEOUT to learn that. A
        // swarm that DOES have peers still gets the full timeout below, even
        // if those peers are slow to actually send data.
        const PEER_GRACE: std::time::Duration = std::time::Duration::from_millis(3500);
        // Short, because this poll is a flat tax on *every* play, not just the
        // dead ones: a fresh add never has a live peer on the first check, so
        // at the old 1000ms every resolve slept a full second here regardless
        // of when peers actually connected — measured at peers=1000ms on three
        // consecutive healthy resolves, to the millisecond. Checking a stats
        // snapshot is cheap; the grace budget above is unchanged.
        const PEER_POLL: std::time::Duration = std::time::Duration::from_millis(150);
        // A torrent whose file is already in the cache directory (the
        // episode played before, in a previous process) is hash-checked
        // before it goes live, and until then `stats().live` is `None`.
        // That read as "no peers" here, so every replay of a cached episode
        // after a restart was declared dead at the grace line and fell
        // through to a *different* release, downloaded from scratch:
        // observed as four copies of one episode in the cache, 4.6 GB, and
        // three consecutive launches each "failing" the release that had
        // streamed fine the launch before. The grace clock starts when the
        // torrent reaches `Live`; the check itself gets its own, longer
        // budget, since a 1.4 GB file takes several seconds to hash.
        const CHECK_BUDGET: std::time::Duration = std::time::Duration::from_secs(90);
        // The file is already complete on disk (this episode played to the
        // end in an earlier process and the cache kept it). A finished
        // torrent has nothing left to request, so librqbit connects to
        // nobody, and waiting for a peer here meant the one case that could
        // play instantly from disk was the one declared dead: three
        // consecutive launches each rejected the release that had streamed
        // the launch before, and the cache filled with a fresh copy from a
        // different release every time. Nothing to wait for; the read
        // below verifies the bytes are really there.
        let wanted_len = handle
            .with_metadata(|m| m.file_infos.get(file_id).map(|f| f.len))
            .ok()
            .flatten();
        let complete_on_disk = match (wanted_len, handle.stats().file_progress.get(file_id)) {
            (Some(len), Some(done)) => len > 0 && *done >= len,
            _ => false,
        };
        if complete_on_disk {
            log::info!("[resolve] torrent {} file {} already complete on disk, skipping the peer wait", handle.id(), file_id);
        }
        let check_start = std::time::Instant::now();
        let mut grace_start: Option<std::time::Instant> = None;
        loop {
            if complete_on_disk {
                break;
            }
            let stats = handle.stats();
            let checking = matches!(stats.state, librqbit::TorrentStatsState::Initializing);
            let live = stats.live.map(|l| l.snapshot.peer_stats.live).unwrap_or(0);
            if live > 0 {
                break;
            }
            if checking {
                if check_start.elapsed() >= CHECK_BUDGET {
                    stages.peers_ms = stages.take();
                    return Err("still hash-checking cached data after 90s".to_string());
                }
            } else {
                let started = *grace_start.get_or_insert_with(std::time::Instant::now);
                if started.elapsed() >= PEER_GRACE {
                    stages.peers_ms = stages.take();
                    return Err("no seeders (no peers connected)".to_string());
                }
            }
            tokio::time::sleep(PEER_POLL).await;
        }
        if check_start.elapsed() > std::time::Duration::from_secs(1) {
            log::info!(
                "[resolve] torrent {} spent {}ms hash-checking cached data before going live",
                handle.id(),
                check_start.elapsed().as_millis()
            );
        }

        stages.peers_ms = stages.take();

        let mut stream = handle
            .clone()
            .stream(file_id)
            .map_err(|e| format!("prebuffer stream open failed: {}", e))?;
        let file_len = stream.len();
        // Ask for the file's last bytes now, alongside the first. A Matroska
        // file keeps its index (cues, tags) at the end and mpv reads it right
        // after the header, one request after the first: sequential, so a
        // slow swarm paid for two pieces back to back. Measured on a phone on
        // a slow network (0.3-0.6 MiB/s, 4 MiB pieces): the head piece took
        // 57s, then the 23 KB at the end timed out at 60s and arrived 22s
        // after the retry, 3m20s from open to the first picture. Reading the
        // tail here makes librqbit fetch both pieces at once, so the wait is
        // the slower of the two instead of their sum. Detached and bounded:
        // nothing waits on it, and the stream is released when it finishes.
        const TAIL_WARM_BYTES: u64 = 128 * 1024;
        if file_len > 8 * 1024 * 1024 {
            let tail_handle = handle.clone();
            tokio::spawn(async move {
                use tokio::io::{AsyncReadExt, AsyncSeekExt};
                let Ok(mut tail) = tail_handle.stream(file_id) else { return };
                let start = file_len.saturating_sub(TAIL_WARM_BYTES);
                if tail.seek(std::io::SeekFrom::Start(start)).await.is_err() {
                    return;
                }
                let mut buf = vec![0u8; (file_len - start) as usize];
                let _ = tokio::time::timeout(std::time::Duration::from_secs(240), tail.read_exact(&mut buf)).await;
            });
        }
        // Resume opens mpv at `--start=<seconds>`, not byte 0 — its first real
        // read lands wherever that maps to in the file. Probing byte 0 in that
        // case proves nothing about the region mpv is about to block on, so
        // seek here to (roughly) the same offset before reading. The fraction
        // is an estimate (client-side stopTime/duration against a constant
        // bitrate assumption), which is fine: this only has to warm the right
        // neighborhood of pieces, not land on an exact byte.
        let resume_offset = resume_fraction
            .filter(|f| *f > 0.0)
            .map(|f| (file_len as f64 * f.clamp(0.0, 1.0)) as u64)
            .unwrap_or(0);
        if resume_offset > 0 {
            stream
                .seek(std::io::SeekFrom::Start(resume_offset))
                .await
                .map_err(|e| format!("prebuffer seek failed: {}", e))?;
        }
        let want = PREBUFFER_BYTES.min((file_len - resume_offset) as usize);
        let mut got = 0usize;
        let mut buf = vec![0u8; 256 * 1024];
        let fetched_at_prebuffer_start = handle
            .stats()
            .live
            .as_ref()
            .map(|l| l.snapshot.fetched_bytes)
            .unwrap_or(0);
        // What this read is actually waiting for, and why finishing it is not
        // worth much.
        //
        // The read blocks until the *first piece* of the file lands, and a
        // piece is the unit the swarm delivers however few bytes are asked for
        // -- lowering PREBUFFER_BYTES cannot speed it up. Measured on the
        // Chivalry BD remux (1MB pieces): ~3s to satisfy a 1MB read, while the
        // swarm moved ~32MB torrent-wide in the same window at 9.6MB/s. The
        // head piece simply isn't raced -- one slow peer holding it stalls the
        // read while fast peers race ahead through librqbit's 32MB stream
        // lookahead.
        //
        // Both jobs of this gate are already done by then. "The swarm is alive"
        // is proven by those bytes moving, which is the same evidence the
        // throughput check below uses. And handing mpv the URL earlier costs
        // nothing: mpv opens it with --cache-pause-initial and waits for that
        // identical piece, except the viewer is looking at the player instead
        // of a loading toast. So once the swarm has demonstrably cleared the
        // bar, stop waiting for one particular piece and let mpv wait for it.
        //
        // Deliberately *not* an unconditional early exit: a candidate whose
        // swarm never delivers has to keep failing here, or nothing falls
        // through to the next release and mpv is handed a stream that never
        // flows.
        //
        // Known limit, shared with the throughput check below: `fetched_bytes`
        // is torrent-wide, so on a season pack where the previous episode is
        // still selected (`SELECTED_FILES_KEPT` is 2) its bytes count towards
        // this bar. That can only happen mid-binge, where the swarm has already
        // proven itself on the file just watched, so the reading is optimistic
        // rather than wrong -- but it is not per-file evidence and shouldn't be
        // read as such.
        //
        // Measured on the Chivalry BD remux, same candidate, n=3 each:
        // pre-buffer median 3160ms before, 1129ms after; total candidate time
        // 3865ms before, 1819ms after. Nothing is dismissed early on the UI
        // side either -- the loading modal is gated on mpv's own file-loaded,
        // not on this returning.
        const HEAD_PIECE_GRACE: std::time::Duration = std::time::Duration::from_millis(1200);
        // The same bar the throughput check below applies: fast enough to
        // finish the file inside half an hour.
        let required_bps = file_len as f64 / NEEDS_TO_FINISH_WITHIN_SECS;
        // Peers that connect and then send nothing. Buddy Daddies' ASW and
        // Erai-raws releases on 2026-09-14 connected in ~500ms and sat out all
        // of PREBUFFER_TIMEOUT, three times in one play, for 2 minutes of a
        // resolve another release answered in 2.6s. Longer than one 10s
        // unchoke round, so a slow-starting live swarm gets to send its first
        // block; today's thinnest working one (3 live peers) moved 3 MB in
        // 15s. Skipped when nothing else is left to try.
        const ZERO_BYTES_CUTOFF: std::time::Duration = std::time::Duration::from_secs(12);

        let fetched_since_start = || {
            handle
                .stats()
                .live
                .as_ref()
                .map(|l| l.snapshot.fetched_bytes)
                .unwrap_or(0)
                .saturating_sub(fetched_at_prebuffer_start)
        };
        let started = std::time::Instant::now();
        while got < want {
            let Some(remaining) = PREBUFFER_TIMEOUT.checked_sub(started.elapsed()) else {
                stages.prebuffer_ms = stages.take();
                return Err(format!(
                    "no seeders (pre-buffer timed out, {} KB off the swarm)",
                    fetched_since_start() / 1024
                ));
            };
            let waited = started.elapsed();
            if waited >= HEAD_PIECE_GRACE {
                let fetched = fetched_since_start();
                if others_remain && got == 0 && fetched == 0 && waited >= ZERO_BYTES_CUTOFF {
                    stages.prebuffer_ms = stages.take();
                    return Err(format!(
                        "no seeders (peers connected, nothing sent in {}s)",
                        ZERO_BYTES_CUTOFF.as_secs()
                    ));
                }
                let bps = fetched as f64 / waited.as_secs_f64();
                self.update_progress(progress_key, |p| {
                    p.phase = ResolvePhase::Buffering;
                    p.bytes_per_second = bps as u64;
                });
                if bps >= required_bps {
                    stages.prebuffer_ms = stages.take();
                    // The piece length is what a 60s head-piece wait is read
                    // against: Maoyu ep 1 handed off at 228 KB/s (needs
                    // 189) and mpv's byte-0 read then timed out after 60s,
                    // with nothing in the log to say how big the piece was.
                    log::info!(
                        "torrent: swarm proven at {:.0} KB/s (needs {:.0} KB/s) after {:?}; \
                         handing off with {} of {} KB read, piece length {} KB -- mpv waits out the head piece",
                        bps / 1024.0,
                        required_bps / 1024.0,
                        waited,
                        got / 1024,
                        want / 1024,
                        handle
                            .with_metadata(|m| m.lengths.default_piece_length())
                            .unwrap_or(0)
                            / 1024
                    );
                    return Ok(());
                }
            }
            let remaining = remaining.min(std::time::Duration::from_millis(200));
            match tokio::time::timeout(remaining, stream.read(&mut buf)).await {
                Ok(Ok(0)) => break, // reached EOF (tiny file)
                Ok(Ok(n)) => got += n,
                Ok(Err(e)) => {
                    stages.prebuffer_ms = stages.take();
                    return Err(format!("pre-buffer read failed: {}", e));
                }
                // A poll tick expiring, not the gate expiring: the loop goes
                // back to re-check the swarm's rate. `PREBUFFER_TIMEOUT` above
                // is still the only thing that fails a candidate.
                Err(_) => {}
            }
        }
        stages.prebuffer_ms = stages.take();
        log::info!(
            // Piece length is the number that explains a slow pre-buffer, and
            // nothing used to report it: reading byte 0 needs the whole first
            // piece, so a pack with 16MB pieces cannot pre-buffer faster than
            // the swarm delivers 16MB however few bytes are asked for.
            "torrent: pre-buffered {} KB in {:?} (piece length {} KB)",
            got / 1024,
            started.elapsed(),
            handle
                .with_metadata(|m| m.lengths.default_piece_length())
                .unwrap_or(0)
                / 1024
        );

        // The read above proves nothing on its own: `cache_dir` (see `new()`)
        // survives across app launches, so a file already partly downloaded
        // from an earlier attempt satisfies it entirely from disk — in
        // 516 microseconds, observed live — with zero bytes actually coming
        // from today's swarm. That let a candidate whose live peers can't
        // sustain real-time playback right now sail through this check
        // instead of falling through to one of the other candidates that
        // might be healthier: SubsPlease Horimiya ep3 measured 21 peers seen,
        // never more than 4 live, 0.3-0.5MiB/s sustained against a 1.2GiB
        // file (needs ~0.7MiB/s to even plausibly finish in 30 minutes) —
        // "pre-buffered instantly" and "buffers too slowly to actually play"
        // at once.
        //
        // `fetched_bytes` only increments on bytes actually received from a
        // peer this session (librqbit's `on_received_piece`), never on
        // pieces the disk cache already had, so sampling its delta over a
        // few seconds measures the swarm, not the disk. The threshold is
        // deliberately generous — "would finish within 30 minutes", not
        // "keeps up in real time" — since the real episode duration isn't
        // known this early; a swarm that fails even that bar is failing hard
        // enough that another candidate is worth trying.
        const NEEDS_TO_FINISH_WITHIN_SECS: f64 = 30.0 * 60.0;
        let required_bps = file_len as f64 / NEEDS_TO_FINISH_WITHIN_SECS;

        // Nothing left to download means nothing to measure: the whole
        // question this gate asks is whether the swarm can keep ahead of
        // playback, and for a file already complete on disk the answer does
        // not depend on the swarm at all. Sampled anyway, it read 0 KB/s
        // and rejected every fully cached episode as "too slow".
        if complete_on_disk {
            stages.throughput_ms = stages.take();
            return Ok(());
        }

        // Two samples, not one: right after a network hiccup (the machine
        // waking from sleep, Wi-Fi reassociating, a VPN reconnect) a swarm's
        // *actual* peers are still reconnecting, and the first few seconds
        // read exactly like a genuinely dead swarm — observed live, 507 KB/s
        // then 0 KB/s on two candidates moments after wake, before a third
        // candidate came back at 13 MB/s once connectivity had caught up.
        // One retry window gives a recovering swarm a second chance without
        // meaningfully softening the check for one that's actually just slow
        // (still two strikes, not an escalating grace period).
        // ...but when the pre-buffer above did real network work, it already
        // *is* that measurement, and sampling again just to re-learn it costs
        // a flat THROUGHPUT_SAMPLE on every healthy play. Three consecutive
        // resolves of the same episode measured prebuffer=12021/5055/1439ms
        // followed by throughput=3001/3001/3000ms, then reported 4.8-8.9 MB/s
        // against a 291 KB/s requirement -- three seconds spent confirming
        // what the previous twelve had just shown.
        //
        // Only when the window is long enough to mean something and the bytes
        // came off the swarm: `fetched_bytes` ignores anything the disk cache
        // served, so the case this whole check exists for -- an instant
        // pre-buffer out of a previous session's partial download, proving
        // nothing about today's peers -- reads as zero here and falls through
        // to the explicit sample below exactly as before.
        const MIN_IMPLICIT_SAMPLE: std::time::Duration = std::time::Duration::from_secs(1);
        let prebuffer_window = started.elapsed();
        let live_fetched = handle.stats().live.as_ref().map(|l| l.snapshot.fetched_bytes);
        // No live state at this one call reads as zero rather than as an
        // error, and a live state that was torn down and rebuilt restarts the
        // counter, which `saturating_sub` also turns into zero. Both fail
        // *closed*: the explicit sample below does the measuring instead.
        let fetched_during_prebuffer = live_fetched
            .unwrap_or(0)
            .saturating_sub(fetched_at_prebuffer_start);
        let prebuffer_secs = prebuffer_window.as_secs_f64().max(0.001);
        let prebuffer_bps = fetched_during_prebuffer as f64 / prebuffer_secs;
        let window_is_long_enough =
            prebuffer_window >= MIN_IMPLICIT_SAMPLE || fetched_during_prebuffer >= want as u64;
        if fetched_during_prebuffer > 0 && window_is_long_enough && prebuffer_bps >= required_bps {
            stages.throughput_ms = stages.take();
            log::info!(
                "torrent: throughput check passed at {:.0} KB/s (needs {:.0} KB/s) from the pre-buffer window itself ({:?})",
                prebuffer_bps / 1024.0,
                required_bps / 1024.0,
                prebuffer_window
            );
            return Ok(());
        }
        // Declining used to be silent, which made it undiagnosable: a resolve
        // logged prebuffer=2900ms followed by throughput=1500ms -- exactly the
        // case this fast path exists to spare -- and nothing said which of the
        // three conditions had failed, or whether the delta was zero because
        // the pre-buffer came off disk, because the live stats were absent at
        // that instant, or simply because the swarm had not ramped up yet.
        log::info!(
            "torrent: pre-buffer window is not proof ({}): {} KB off the swarm in {:?} = {:.0} KB/s, needs {:.0} KB/s",
            match live_fetched {
                None => "no live stats at this call",
                Some(_) if fetched_during_prebuffer == 0 => "nothing came off the swarm",
                Some(_) if !window_is_long_enough => "window too short to mean anything",
                Some(_) => "under the bar",
            },
            fetched_during_prebuffer / 1024,
            prebuffer_window,
            prebuffer_bps / 1024.0,
            required_bps / 1024.0
        );

        // Was a flat sleep for the whole window on every play, healthy or not,
        // and that is the cost the fast path above only sometimes avoids.
        // Measured: total=5116ms with prebuffer=2900ms and throughput=1500ms,
        // the sample then reporting 24278 KB/s against a 785 KB/s bar -- 30x
        // the bar, so the bytes the full window demands were in hand long
        // before it closed. Stopping at that point is not a softer bar: see
        // `throughput_target_bytes` for why an early stop cannot pass a swarm
        // the full window would have failed.
        const THROUGHPUT_SAMPLE: std::time::Duration = std::time::Duration::from_millis(1500);
        const THROUGHPUT_POLL: std::time::Duration = std::time::Duration::from_millis(100);
        let target_bytes = throughput_target_bytes(required_bps, THROUGHPUT_SAMPLE);
        let fetched_now = || {
            handle
                .stats()
                .live
                .as_ref()
                .map(|l| l.snapshot.fetched_bytes)
                .unwrap_or(0)
        };

        let mut last_bps = 0.0f64;
        for attempt in 0..2 {
            let fetched_before = fetched_now();
            let sample_started = std::time::Instant::now();
            let mut diff;
            loop {
                let remaining = THROUGHPUT_SAMPLE.saturating_sub(sample_started.elapsed());
                tokio::time::sleep(THROUGHPUT_POLL.min(remaining)).await;
                diff = fetched_now().saturating_sub(fetched_before);
                if diff >= target_bytes || sample_started.elapsed() >= THROUGHPUT_SAMPLE {
                    break;
                }
            }
            let sampled_for = sample_started.elapsed();
            last_bps = diff as f64 / sampled_for.as_secs_f64();
            if diff >= target_bytes {
                stages.throughput_ms = stages.take();
                log::info!(
                    "torrent: throughput check passed at {:.0} KB/s (needs {:.0} KB/s) after {:?}{}",
                    last_bps / 1024.0,
                    required_bps / 1024.0,
                    sampled_for,
                    if attempt > 0 { " on retry" } else { "" }
                );
                return Ok(());
            }
            let live_peers = handle
                .stats()
                .live
                .as_ref()
                .map(|l| l.snapshot.peer_stats.live)
                .unwrap_or(0);
            if diff == 0 && live_peers == 0 {
                // Completely dead swarm with zero connected peers and zero bytes transferred — fail immediately.
                break;
            }
            if attempt == 0 {
                log::info!(
                    "torrent: throughput low on first sample ({:.0} KB/s, needs {:.0} KB/s, {} live peers); resampling once before giving up",
                    last_bps / 1024.0,
                    required_bps / 1024.0,
                    live_peers
                );
            }
        }
        stages.throughput_ms = stages.take();
        Err(format!(
            "swarm too slow: {:.0} KB/s, needs {:.0} KB/s to plausibly keep up",
            last_bps / 1024.0,
            required_bps / 1024.0
        ))
    }

    /// Times every stage of the attempt and logs one line for it, win or
    /// lose -- a candidate that *fails* slowly is exactly as interesting as
    /// one that succeeds slowly, since the play path waits on both.
    /// `added` records the torrent this attempt put into the session, and only
    /// when the session did not already have it. The caller uses it to clean up
    /// after a *cancelled* attempt: a losing racer's future stops being polled
    /// the moment the other one wins, so its own error-path cleanup never runs,
    /// while the torrent it added keeps downloading. `AlreadyManaged` is
    /// deliberately not recorded -- that torrent belongs to whatever put it
    /// there, very possibly the episode mpv is reading right now.
    async fn try_candidate(
        &self,
        client: &reqwest::Client,
        session: &Arc<Session>,
        cand: &search::Candidate,
        ctx: &CandidateContext<'_>,
        added: &std::sync::Mutex<Option<usize>>,
    ) -> Result<Resolved, String> {
        let started = std::time::Instant::now();
        let mut stages = CandidateStages::new();
        let mut out = self
            .try_candidate_inner(client, session, cand, ctx, &mut stages, added)
            .await;
        // The inner attempt dropped a torrent whose wanted file had been
        // truncated; the second one adds it fresh.
        if out.as_ref().is_err_and(|e| e == READD_EVICTED) {
            out = self
                .try_candidate_inner(client, session, cand, ctx, &mut stages, added)
                .await;
        }
        stages.log(
            &cand.name,
            if out.is_ok() { "ok" } else { "failed" },
            started.elapsed().as_millis(),
        );
        out
    }

    #[allow(clippy::too_many_arguments)] // resolve context, passed field-by-field
    async fn try_candidate_inner(
        &self,
        client: &reqwest::Client,
        session: &Arc<Session>,
        cand: &search::Candidate,
        ctx: &CandidateContext<'_>,
        stages: &mut CandidateStages,
        added: &std::sync::Mutex<Option<usize>>,
    ) -> Result<Resolved, String> {
        // Two racers write this in turn; the entry names whichever started
        // last, which is fine for a status line and wrong for anything else.
        self.update_progress(ctx.progress_key, |p| {
            p.phase = ResolvePhase::Connecting;
            p.release = Some(cand.name.clone());
            p.attempt += 1;
            p.bytes_per_second = 0;
        });
        // Every path comes through here -- the remembered release,
        // the race and its fallbacks -- so a season-2 release that scored as
        // season 1 cannot be played as episode 1 by any of them.
        if matches!(ctx.hint.kind, layout::EntryKind::Tv) && search::names_another_season(&cand.name, ctx.hint.season) {
            return Err(format!("release states another season than season {}", ctx.hint.season.unwrap_or(0)));
        }
        // Prefer the .torrent file (instant metadata) over the magnet.
        let torrent_bytes: Option<bytes::Bytes> = if let Some(ref url) = cand.torrent_url {
            // Bounded like every index request: this one had only the 5s
            // connect timeout, so a host that answered and then trickled the
            // body held its candidate until the 120s resolve ceiling, one
            // candidate of the race at a time on a weak link.
            let fetched = match client.get(url).timeout(search::INDEX_TIMEOUT).send().await {
                Ok(r) => match r.error_for_status() {
                    Ok(r) => r.bytes().await.map_err(|e| e.to_string()),
                    Err(e) => Err(e.to_string()),
                },
                Err(e) => Err(e.to_string()),
            };
            match fetched {
                Ok(b) => Some(b),
                // The magnet reaches the same swarm through DHT and the
                // trackers. Without it, one nyaa.si blip failed the four
                // best Kono Oto Tomare releases in a row (12:40 UTC, "error
                // sending request for url"), and a 1-minute fallback won.
                Err(e) if cand.magnet.is_some() => {
                    log::warn!("torrent: '{}' .torrent fetch failed ({}), trying its magnet", cand.name, e);
                    None
                }
                Err(e) => return Err(format!("torrent file fetch failed: {}", e)),
            }
        } else {
            None
        };

        let make_add = |tb: &Option<bytes::Bytes>| -> Result<AddTorrent<'_>, String> {
            if let Some(ref b) = tb {
                Ok(AddTorrent::from_bytes(b.to_vec()))
            } else if let Some(ref magnet) = cand.magnet {
                Ok(AddTorrent::from_url(magnet))
            } else {
                Err("candidate has neither torrent url nor magnet".into())
            }
        };

        stages.fetch_ms = stages.take();

        // Read the file list before adding the torrent for real, so the wanted
        // episode can be named in `only_files` from the start. Without it
        // librqbit briefly adopts *every* file in a complete-series pack --
        // allocating and checking all of them on disk -- before
        // `update_only_files` narrows it back down, which on a 12-file BD pack
        // is the single largest chunk of a cold play.
        //
        // Only ever for a candidate that came with a `.torrent`: parsing those
        // bytes is local and instant, while a magnet has to fetch its metadata
        // over DHT. Doing that here would pay that fetch twice, serially, on
        // the play path -- and this probe has no timeout of its own, so a
        // magnet whose metadata never arrives would hang the whole resolve
        // past the player's own ceiling. A magnet keeps the original path:
        // add, wait out INIT_TIMEOUT, then narrow.
        let mut pre_selected_file_id = None;
        if torrent_bytes.is_some() {
            let list_opts = AddTorrentOptions {
                list_only: true,
                ..Default::default()
            };
            let add_lo = make_add(&torrent_bytes)?;
            self.check_allowed()?;
            if let Ok(AddTorrentResponse::ListOnly(lo)) = session.add_torrent(add_lo, Some(list_opts)).await {
                if let Ok(iter) = lo.info.iter_file_details() {
                    let files: Vec<(usize, String, u64)> = iter
                        .enumerate()
                        .map(|(i, f)| {
                            let fname = f
                                .filename
                                .to_pathbuf()
                                .map(|p| p.to_string_lossy().to_string())
                                .unwrap_or_else(|_| f.filename.to_string().unwrap_or_default());
                            (i, fname, f.len)
                        })
                        .collect();
                    let videos: Vec<(usize, String, u64)> = files
                        .into_iter()
                        .filter(|(_, name, _)| {
                            let lower = name.to_lowercase();
                            VIDEO_EXTS.iter().any(|e| lower.ends_with(&format!(".{}", e)))
                        })
                        .collect();
                    if videos.len() == 1 && !cand.assume_batch {
                        pre_selected_file_id = Some(videos[0].0);
                    } else {
                        let req = layout::SelectRequest {
                            titles: ctx.titles,
                            alts: ctx.alts,
                            hint: ctx.hint,
                            episode: ctx.episode,
                            episode_count: ctx.episode_count,
                            release_name: &cand.name,
                            allow_episodeless: ctx.allow_episodeless,
                        };
                        match layout::select(&videos, &req) {
                            Ok(index) => pre_selected_file_id = Some(index),
                            // The post-add check below runs the identical
                            // `layout::select` over the identical file list, so
                            // this rejection is the one it would reach anyway --
                            // just without first adding the torrent, waiting out
                            // its initialization and deleting it again. Falling
                            // through would spend that on a pack already known
                            // not to contain the episode, delaying the next
                            // candidate by the whole of it.
                            Err(e) => {
                                log::info!("torrent: '{}' rejected before add: {}", cand.name, e);
                                return Err(format!(
                                    "episode {} not found inside torrent",
                                    ctx.episode
                                ));
                            }
                        }
                    }
                }
            }
        }

        let add = make_add(&torrent_bytes)?;

        let opts = AddTorrentOptions {
            overwrite: true,
            only_files: pre_selected_file_id.map(|id| vec![id]),
            ..Default::default()
        };
        self.check_allowed()?;
        let mut resp = session
            .add_torrent(add, Some(opts))
            .await
            .map_err(|e| format!("add_torrent failed: {}", e))?;
        // The session already has this release, but its swarm has gone dead
        // (see `swarm_is_dead`): adding it again would hand back the same
        // stalled torrent, which is how the only candidate left stayed
        // unplayable until the watchdog gave up. Drop it and add it anew.
        if let AddTorrentResponse::AlreadyManaged(id, _) = &resp {
            let id = *id;
            if self.swarm_is_dead(id) {
                log::warn!("[resolve] torrent {} '{}' has a dead swarm, adding it again", id, cand.name);
                self.drop_dead_swarm(session, id).await;
                // The pin names a file in a torrent that no longer exists.
                if self.pinned_file_in(id).is_some() {
                    self.clear_playing();
                }
                self.check_allowed()?;
                resp = session
                    .add_torrent(make_add(&torrent_bytes)?, Some(AddTorrentOptions {
                        overwrite: true,
                        only_files: pre_selected_file_id.map(|id| vec![id]),
                        ..Default::default()
                    }))
                    .await
                    .map_err(|e| format!("add_torrent failed: {}", e))?;
            }
        }
        let (handle, already_managed) = match resp {
            AddTorrentResponse::Added(_, h) => (h, false),
            AddTorrentResponse::AlreadyManaged(_, h) => (h, true),
            AddTorrentResponse::ListOnly(_) => return Err("unexpected list-only response".into()),
        };
        let torrent_id = handle.id();
        if !already_managed {
            *added.lock().unwrap_or_else(|e| e.into_inner()) = Some(torrent_id);
        }
        stages.add_ms = stages.take();

        if tokio::time::timeout(INIT_TIMEOUT, handle.wait_until_initialized())
            .await
            .map_err(|_| {
                stages.metadata_ms = stages.take();
                "timed out fetching torrent metadata".to_string()
            })?
            .is_err()
        {
            stages.metadata_ms = stages.take();
            let _ = session.delete(torrent_id.into(), false).await;
            self.selected_files.lock().await.remove(&torrent_id);
            return Err("torrent failed to initialize".into());
        }
        stages.metadata_ms = stages.take();

        // Pick the file: single video file, or the one whose name carries the
        // requested episode number.
        let files: Vec<(usize, String, u64)> = handle
            .with_metadata(|m| {
                m.file_infos
                    .iter()
                    .enumerate()
                    .map(|(i, f)| {
                        (i, f.relative_filename.to_string_lossy().to_string(), f.len)
                    })
                    .collect()
            })
            .map_err(|e| format!("no metadata: {}", e))?;

        let videos: Vec<(usize, String, u64)> = files
            .into_iter()
            .filter(|(_, name, _)| {
                let lower = name.to_lowercase();
                VIDEO_EXTS.iter().any(|e| lower.ends_with(&format!(".{}", e)))
            })
            .collect();

        // A lone video file is normally the episode by definition — the search
        // already matched the release name to this episode, so there is nothing
        // to disambiguate.
        //
        // Not so for a candidate accepted on the *assumption* that it is a
        // complete-series batch (see `Candidate::assume_batch`): its name said
        // nothing about episodes, so "one video file" is evidence the
        // assumption was wrong — a real 25-episode batch has 25 files. Fall
        // through to the layout check, which rejects it and moves on to the
        // next candidate rather than playing episode 1 when episode 13 was
        // asked for.
        let file_id = if let Some(fid) = pre_selected_file_id {
            Some(fid)
        } else if videos.len() == 1 && !cand.assume_batch {
            Some(videos[0].0)
        } else {
            // Everything else — which season's folder this entry is, whether
            // the pack numbers its files absolutely, where the specials live —
            // is `layout`'s problem, decided from the paths themselves.
            let req = layout::SelectRequest {
                titles: ctx.titles,
                alts: ctx.alts,
                hint: ctx.hint,
                episode: ctx.episode,
                episode_count: ctx.episode_count,
                release_name: &cand.name,
                allow_episodeless: ctx.allow_episodeless,
            };
            match layout::select(&videos, &req) {
                Ok(index) => Some(index),
                Err(e) => {
                    log::info!("torrent: '{}' rejected: {}", cand.name, e);
                    None
                }
            }
        };

        let Some(file_id) = file_id else {
            let _ = session.delete(torrent_id.into(), false).await;
            self.selected_files.lock().await.remove(&torrent_id);
            return Err(format!("episode {} not found inside torrent", ctx.episode));
        };

        // librqbit still counts a truncated file as complete, so the only way
        // to fetch it again is a fresh add, whose initial check reads the
        // short file as missing pieces. Dropping the torrent ends any stream
        // from it, so not while a different file of it is playing: this
        // candidate fails and the resolve moves on to the next release.
        if already_managed && self.is_evicted(torrent_id, file_id) {
            if self.pinned_file_in(torrent_id).is_some_and(|f| f != file_id) {
                return Err("episode was evicted from a pack that is still playing".into());
            }
            log::info!("torrent: file {} of torrent {} was evicted; re-adding the torrent", file_id, torrent_id);
            let _ = session.delete(torrent_id.into(), false).await;
            self.selected_files.lock().await.remove(&torrent_id);
            self.evicted_files.lock().unwrap_or_else(|e| e.into_inner()).remove(&torrent_id);
            return Err(READD_EVICTED.into());
        }

        // Select the wanted file alongside the one selected just before it,
        // and nothing older.
        //
        // Not a plain replacement: preloading the next episode reuses the same
        // batch torrent, and deselecting the episode currently streaming to
        // mpv makes librqbit cancel its queued pieces, capping it to the 32MB
        // rolling stream-lookahead window while the preloaded file downloads
        // full-speed in natural piece order. That bandwidth theft plus a tiny
        // runway is what showed up as "cache 0.0MB, chunk, freeze" mid-play.
        //
        // But it was a union with everything ever selected, which never shrank
        // — so an evening on one season pack ended up selecting every episode
        // watched and fetching all of them at full speed, long after playback
        // had moved on. Measured on a real session: six episodes of a 12-file
        // pack, 10.1 GiB, downloaded to completion while the viewer was
        // watching something else entirely.
        //
        // Two is the whole requirement: whatever is playing, and whatever was
        // preloaded next. A resolve only ever happens for one or the other —
        // except that a *speculative* one (the episode list's hover guess) can
        // arrive while both slots are full, which is why the playing file is
        // pinned out of the eviction rather than left to lose on age.
        let wanted: std::collections::HashSet<usize> = {
            // A freshly added torrent shares nothing with whatever held this
            // id before it — a pin included, since librqbit hands ids out
            // again and a stale one would protect an unrelated file index in
            // the new torrent.
            if !already_managed && self.pinned_file_in(torrent_id).is_some() {
                self.clear_playing();
            }
            let pinned = self.pinned_file_in(torrent_id);
            let mut selected = self.selected_files.lock().await;
            let recent = selected.entry(torrent_id).or_default();
            if !already_managed {
                recent.clear();
                self.evicted_files.lock().unwrap_or_else(|e| e.into_inner()).remove(&torrent_id);
            }
            retain_recent(recent, file_id, pinned);
            recent.iter().copied().collect()
        };
        session
            .update_only_files(&handle, &wanted)
            .await
            .map_err(|e| format!("file selection failed: {}", e))?;

        // Errors if the torrent isn't paused — that's the normal case.
        self.check_allowed()?;
        let _ = session.unpause(&handle).await;
        self.keep_if_allowed(session, handle.id()).await?;
        stages.select_ms = stages.take();

        // Pre-buffer the file header before handing mpv the URL. This does two
        // things: it proves the torrent actually has reachable seeders (a dead
        // one is rejected here, so the caller falls through to the next
        // candidate instead of opening mpv onto a stream that never flows), and
        // it means mpv starts reading into already-downloaded data instead of
        // spinning on byte 0. Reading the start also forces the first pieces,
        // which for these releases is where the container header lives.
        if let Err(e) = self.prebuffer(&handle, file_id, stages, ctx.resume_fraction, ctx.progress_key, ctx.others_remain).await {
            let _ = session.delete(torrent_id.into(), false).await;
            self.selected_files.lock().await.remove(&torrent_id);
            return Err(e);
        }

        Ok(Resolved {
            torrent_id,
            file_id,
            // Judged from the release name, the same text the scorer used, so
            // the cache agrees with the ranking that picked this candidate.
            browser_playable: !search::browser_incompatible_codec(&search::normalize(&cand.name)),
            prefer_dub: ctx.prefer_dub,
        })
    }
}

/// What a media is, as far as searching torrents for it is concerned.
pub struct MediaInfo {
    /// Search titles, best first: AniList romaji/english/synonyms, then
    /// whatever the frontend sent.
    pub titles: Vec<String>,
    /// AniList `episodes`, or aired-so-far for currently-airing shows.
    pub episode_count: Option<i64>,
    /// How many episodes have aired. Equal to `episode_count` for a finished
    /// entry, smaller while one is still airing — see
    /// `search::ReleaseCriteria::aired_episodes`.
    pub aired_episodes: Option<i64>,
    /// Where this entry sits in its franchise — see `layout::EntryHint`.
    pub hint: layout::EntryHint,
    /// The franchise's other AniList entries, by title. See
    /// `ResolveTarget::sibling_titles`.
    pub siblings: Vec<String>,
}

/// Gather everything about a media that a torrent search needs.
///
/// Takes the catalog client rather than an app-wide state handle. That is
/// what lets this file compile with no UI framework underneath it.
pub async fn gather_media_info(
    catalog: &crate::catalog::Catalogs,
    media: crate::media::MediaKey,
    frontend_title: Option<String>,
) -> MediaInfo {
    let mut titles: Vec<String> = vec![];

    let mut episode_count = None;
    let mut aired_episodes = None;
    let mut kind = layout::EntryKind::Tv;
    // Whether AniList knows of an earlier TV entry this one continues. Not a
    // season number — a franchise can be three entries deep — but enough to
    // rule out a pack's season-1 files for an entry that cannot be season 1.
    let mut has_tv_prequel = false;
    let mut sibling_titles: Vec<String> = vec![];
    // Only AniList describes a franchise's shape (relations, format,
    // synonyms). A TMDB key gets the frontend title alone, which is all the
    // cinema search paths read anyway — they match on title and year.
    let detail_res = match media.anilist_id() {
        Some(id) => catalog.media_detail(id, false).await,
        None => Err("not an anilist entry".to_string()),
    };
    if let Ok(detail) = detail_res {
        if let Some(m) = detail.media {
            if let Some(t) = m.title {
                for cand in [t.romaji, t.english] {
                    if let Some(c) = cand.filter(|c| !c.is_empty()) {
                        if !titles.contains(&c) {
                            titles.push(c);
                        }
                    }
                }
            }
            for s in m.synonyms.unwrap_or_default() {
                // Synonyms include native-language titles; torrent release
                // names are searched with latin titles, so skip non-ascii.
                if !s.is_empty() && s.is_ascii() && !titles.contains(&s) {
                    titles.push(s);
                }
            }
            // Two different numbers, and a currently-airing cour is where
            // they part: AniList fills `episodes` with the whole run's length
            // as soon as it is announced (10 for Bleach's fourth cour) while
            // `nextAiringEpisode` says only seven have aired. `episode_count`
            // keeps preferring the announced length -- `layout` and
            // `absolute_episode` ask "how long is this entry" -- and
            // `aired_episodes` carries what actually exists, which is what
            // `absolute_offset` has to compare a run of release numbers to.
            let aired = m
                .next_airing_episode
                .and_then(|n| n.episode)
                .map(|e| (e as i64 - 1).max(0));
            episode_count = m.episodes.map(|e| e as i64).or(aired);
            aired_episodes = aired.or(episode_count);
            // An OVA or a specials collection is not a season of anything:
            // release groups file both under `Extras/`, `Specials/` or `S00`,
            // and number them in their own `SP01..` sequence.
            kind = match m.format.as_deref() {
                Some("MOVIE") => layout::EntryKind::Movie,
                Some("OVA") | Some("SPECIAL") | Some("MUSIC") => layout::EntryKind::Extra,
                _ => layout::EntryKind::Tv,
            };
            let is_tv = |f: Option<&str>| matches!(f, Some("TV") | Some("TV_SHORT") | Some("ONA"));
            let edges = m.relations.and_then(|r| r.edges).unwrap_or_default();
            has_tv_prequel = edges.iter().any(|e| {
                e.relation_type.as_deref() == Some("PREQUEL")
                    && e.node.as_ref().is_some_and(|n| is_tv(n.format.as_deref()))
            });
            // Every directly related entry's titles. Which relation it is
            // doesn't matter — an OVA can be a SIDE_STORY of the series, a
            // SEQUEL of another OVA, or a SPECIAL of either, and all three
            // are equally capable of being mistaken for this one.
            // Adaptations of and by other media are the exception: the
            // manga's title is this entry's own title, so keeping it would
            // make the entry disown its own releases.
            for edge in &edges {
                if matches!(edge.relation_type.as_deref(), Some("ADAPTATION") | Some("SOURCE")) {
                    continue;
                }
                let Some(node) = edge.node.as_ref() else { continue };
                // Nyaa's anime category holds no manga or novel releases, and
                // a manga named after an arc ("Sword Art Online: Phantom
                // Bullet") would disown the TV entry's releases of that arc.
                if matches!(node.format.as_deref(), Some("MANGA") | Some("NOVEL") | Some("ONE_SHOT")) {
                    continue;
                }
                let Some(t) = node.title.as_ref() else { continue };
                for cand in [t.romaji.as_ref(), t.english.as_ref()] {
                    if let Some(c) = cand.filter(|c| !c.is_empty() && c.is_ascii()) {
                        if !sibling_titles.contains(c) {
                            sibling_titles.push(c.clone());
                        }
                    }
                }
            }
        }
    }

    if let Some(t) = frontend_title.filter(|t| !t.is_empty()) {
        if !titles.contains(&t) {
            titles.push(t);
        }
    }

    // The season number, only when something actually establishes it: the
    // title spelling it out ("Mob Psycho 100 II"), or the entry having no TV
    // prequel at all, which makes it the franchise's first season by
    // definition. A named sequel ("... Burst") states nothing and gets
    // `None` — treating that as season 1 is precisely what selects the
    // previous season's files out of a combined pack.
    //
    // Only for a TV entry. An OVA or specials entry has no season of its own —
    // it belongs to one — and its titles are full of numbers that are not
    // season markers ("Shinmai Maou no Testament Burst Episode 11" is a real
    // AniList synonym for a one-episode OVA).
    let season = if kind == layout::EntryKind::Tv {
        search::stated_season(&titles).or(if has_tv_prequel { None } else { Some(1) })
    } else {
        None
    };
    let hint = layout::EntryHint {
        kind,
        season,
        season_at_least: if kind == layout::EntryKind::Tv && has_tv_prequel && season.is_none() {
            Some(2)
        } else {
            None
        },
    };
    MediaInfo { titles, episode_count, aired_episodes, hint, siblings: sibling_titles }
}

/// Downloads a Matroska file's front matter -- everything before its first
/// cluster -- before a resumed play hands the stream to mpv.
///
/// mpv reads that region in full, front to back, before it looks at the
/// index or seeks to the resume point. Usually under 1 MB, but not always
/// (attachments go there): switching Spy x Family ep 5 to a LostYears
/// release on the Apple TV, mpv read 0 to 63.8 MB for 6.5 s of black screen
/// before asking for anything else. Done here, the episode being replaced
/// keeps playing through that wait; an 11 MB one then took 0.9 s and the
/// picture came back 0.6 s after the handover. Only for a resumed play (a
/// Sub/Dub or release switch, an Up Next resume): a play from the start
/// would only move the same wait from the player to the loading screen.
/// Best effort and bounded; a failure leaves mpv to fetch it as before.
async fn warm_matroska_head(session: &Arc<Session>, r: &Resolved, resume_fraction: Option<f64>) {
    use tokio::io::AsyncReadExt;
    const PROBE: usize = 256 * 1024;
    const MAX_HEAD: u64 = 256 * 1024 * 1024;
    const BUDGET: std::time::Duration = std::time::Duration::from_secs(20);
    if !resume_fraction.is_some_and(|f| f > 0.0) {
        return;
    }
    let Some(handle) = session.get(r.torrent_id.into()) else { return };
    let Ok(mut stream) = handle.stream(r.file_id) else { return };
    let file_len = stream.len();
    let started = std::time::Instant::now();
    let mut probe = vec![0u8; PROBE.min(file_len as usize)];
    if !matches!(tokio::time::timeout(BUDGET, stream.read_exact(&mut probe)).await, Ok(Ok(_))) {
        return;
    }
    let Some(end) = matroska_head_end(&probe) else { return };
    if end <= probe.len() as u64 || end > MAX_HEAD.min(file_len) {
        return;
    }
    let mut pos = probe.len() as u64;
    let mut buf = vec![0u8; 1024 * 1024];
    let remaining = BUDGET.saturating_sub(started.elapsed());
    let _ = tokio::time::timeout(remaining, async {
        while pos < end {
            let want = buf.len().min((end - pos) as usize);
            match stream.read(&mut buf[..want]).await {
                Ok(0) | Err(_) => break,
                Ok(n) => pos += n as u64,
            }
        }
    })
    .await;
    log::info!(
        "torrent: warmed {} of {} KB of Matroska front matter in {:?} before handing off",
        pos / 1024,
        end / 1024,
        started.elapsed()
    );
}

/// Where a Matroska file's first cluster starts, read from its first bytes:
/// the end of the first top-level element that runs past `buf` (in practice
/// the attachments), or the first cluster's offset when it is inside `buf`.
/// `None` for anything that is not Matroska or cannot be walked.
fn matroska_head_end(buf: &[u8]) -> Option<u64> {
    const EBML: u64 = 0x1A45_DFA3;
    const SEGMENT: u64 = 0x1853_8067;
    const CLUSTER: u64 = 0x1F43_B675;
    // An EBML variable-length integer: the leading zeros of the first byte
    // give its length. Ids keep the length marker, sizes drop it.
    fn vint(buf: &[u8], pos: usize, keep_marker: bool) -> Option<(u64, usize, bool)> {
        let first = *buf.get(pos)?;
        if first == 0 {
            return None;
        }
        let len = first.leading_zeros() as usize + 1;
        let bytes = buf.get(pos..pos + len)?;
        let mask = if keep_marker { 0xFF } else { (1u16 << (8 - len)) as u8 - 1 };
        let mut v = (first & mask) as u64;
        let mut all_ones = (first & mask) == mask;
        for b in &bytes[1..] {
            v = (v << 8) | *b as u64;
            all_ones &= *b == 0xFF;
        }
        Some((v, len, all_ones))
    }
    let (id, n, _) = vint(buf, 0, true)?;
    if id != EBML {
        return None;
    }
    let (size, m, _) = vint(buf, n, false)?;
    let mut pos = n + m + usize::try_from(size).ok()?;
    let (id, n, _) = vint(buf, pos, true)?;
    if id != SEGMENT {
        return None;
    }
    // The segment's own size may be "unknown"; only its children matter.
    let (_, m, _) = vint(buf, pos + n, false)?;
    pos += n + m;
    loop {
        let (id, n, _) = vint(buf, pos, true)?;
        if id == CLUSTER {
            return Some(pos as u64);
        }
        let (size, m, unknown) = vint(buf, pos + n, false)?;
        if unknown {
            return None;
        }
        let end = pos as u64 + (n + m) as u64 + size;
        if end > buf.len() as u64 {
            return Some(end);
        }
        pos = end as usize;
    }
}

fn stream_url(proxy_port: u16, torrent_id: usize, file_id: usize) -> String {
    format!(
        "http://127.0.0.1:{}/torrent-stream?t={}&f={}",
        proxy_port, torrent_id, file_id
    )
}

/// Evict least-recently-touched entries until the cache is under the cap.
/// Anything written to in the last hour is considered in use and skipped.
/// Evicts old cached torrent-stream files once the cache exceeds its cap.
///
/// When `session` is given, this also tells librqbit to drop any live
/// torrent whose output folder is being evicted, via `session.delete`.
/// Without that, deleting the files out from under the Session doesn't tell
/// it the torrent is gone -- it keeps the `ManagedTorrent` (peer
/// connections, piece bitfield, stats) resident for the rest of the
/// process's life. This function used to always go straight to
/// `std::fs::remove_*`, so *every* torrent ever streamed in a session's
/// lifetime stayed fully live in memory even after its file was deleted —
/// across a long session watching many episodes, that's how memory grew
/// large enough to trigger the OS's own out-of-memory prompt.
/// `protected` holds session ids the sweep must step over whatever their
/// age. The grace window is keyed on the newest file mtime under each
/// directory, and a finished download stops changing: on a fast swarm an
/// episode is complete a few minutes in, so by the 75% preload (18 min into
/// a 24 min episode) the file being played was more than 10 minutes "old",
/// the cache sat at 8.7 GB against a 3 GB cap, and this sweep deleted the
/// torrent mpv was reading. Playback then stopped at around 20 minutes,
/// every episode, with nothing to buffer because the file was gone.
/// Bytes the stream cache is holding on disk right now.
///
/// Scanned rather than tracked: the cache is a directory librqbit also
/// writes to, so a counter kept in memory would drift the moment anything
/// evicted, resumed or preallocated behind our back.
pub async fn stream_cache_bytes(dir: &std::path::Path) -> u64 {
    let scan = dir.to_path_buf();
    tokio::task::spawn_blocking(move || {
        let Ok(entries) = std::fs::read_dir(&scan) else { return 0 };
        entries
            .flatten()
            .map(|e| dir_size_and_mtime(&e.path()).0)
            .sum()
    })
    .await
    .unwrap_or(0)
}

async fn cleanup_cache(
    dir: &std::path::Path,
    session: Option<&Arc<Session>>,
    protected: &HashSet<usize>,
    pack: Option<PackEviction>,
) {
    cleanup_cache_to(dir, session, protected, pack, CACHE_CAP_BYTES, true, None).await
}

/// Lets the sweep reach inside a torrent it has to keep.
///
/// The sweep only ever deleted whole torrent folders, and it must step over
/// the one being played. A season pack is one folder, so every episode
/// watched from it stayed on disk until the viewer moved to another show:
/// seven episodes of a BD remux pack reached 41 GB against the 3 GB cap in
/// one evening, with the disk at 1.7 GB free.
struct PackEviction {
    /// Files that must stay, by torrent: the selection window and the pin.
    /// A torrent missing here is never reached into.
    keep: HashMap<usize, HashSet<usize>>,
    /// Torrents a download is fetching, left whole.
    skip: HashSet<usize>,
    /// Where truncated files are recorded. See `TorrentManager::evicted_files`.
    evicted: Arc<std::sync::Mutex<HashMap<usize, HashSet<usize>>>>,
}

/// Which files to truncate, oldest first, until `total` fits under `cap`.
/// `files` is `(index, bytes on disk, mtime)`. Pure so it is tested without
/// a session.
fn pick_file_victims(
    files: &[(usize, u64, std::time::SystemTime)],
    keep: &HashSet<usize>,
    mut total: u64,
    cap: u64,
) -> Vec<usize> {
    let mut candidates: Vec<_> = files
        .iter()
        .filter(|(i, size, _)| *size > 0 && !keep.contains(i))
        .collect();
    candidates.sort_by_key(|(_, _, mtime)| *mtime);
    let mut victims = vec![];
    for (i, size, _) in candidates {
        if total <= cap {
            break;
        }
        victims.push(*i);
        total = total.saturating_sub(*size);
    }
    victims
}

/// Truncates files outside the selection window inside the torrents the
/// sweep kept, and returns the cache total afterwards.
///
/// `set_len(0)`, never unlink: librqbit holds every file of a torrent open,
/// selected or not, and an unlinked open file frees nothing until the torrent
/// leaves the session.
async fn evict_unselected_files(
    dir: &std::path::Path,
    session: &Arc<Session>,
    pack: &PackEviction,
    total: u64,
    cap: u64,
) -> u64 {
    // Single-file torrents are skipped: their one file is the one selected.
    let torrents: Vec<(usize, Vec<(usize, PathBuf)>)> = session.with_torrents(|it| {
        it.filter(|(id, _)| pack.keep.contains_key(id) && !pack.skip.contains(id))
            .filter_map(|(id, h)| {
                let folder = dir.join(h.name()?);
                let files = h
                    .with_metadata(|m| {
                        m.file_infos
                            .iter()
                            .enumerate()
                            .filter(|(_, fi)| !fi.attrs.padding)
                            .map(|(i, fi)| (i, folder.join(&fi.relative_filename)))
                            .collect::<Vec<_>>()
                    })
                    .ok()?;
                (files.len() > 1).then_some((id, files))
            })
            .collect()
    });
    let keep = pack.keep.clone();
    let Ok((total, evicted)) = tokio::task::spawn_blocking(move || {
        let mut total = total;
        let mut evicted: Vec<(usize, usize)> = vec![];
        for (id, files) in torrents {
            if total <= cap {
                break;
            }
            let stats: Vec<(usize, u64, std::time::SystemTime)> = files
                .iter()
                .filter_map(|(i, path)| {
                    let md = path.metadata().ok()?;
                    Some((*i, allocated_size(&md), md.modified().ok()?))
                })
                .collect();
            let victims = pick_file_victims(&stats, &keep[&id], total, cap);
            for i in victims {
                let Some((_, path)) = files.iter().find(|(f, _)| *f == i) else { continue };
                let size = stats.iter().find(|(f, _, _)| *f == i).map_or(0, |s| s.1);
                let truncated = std::fs::OpenOptions::new()
                    .write(true)
                    .open(path)
                    .and_then(|f| f.set_len(0));
                if truncated.is_ok() {
                    log::info!("torrent: evicted file {} of torrent {} ({} MB)", i, id, size / (1024 * 1024));
                    total = total.saturating_sub(size);
                    evicted.push((id, i));
                }
            }
        }
        (total, evicted)
    })
    .await
    else {
        return total;
    };
    let mut record = pack.evicted.lock().unwrap_or_else(|e| e.into_inner());
    for (id, i) in evicted {
        record.entry(id).or_default().insert(i);
    }
    total
}

/// `cleanup_cache` with the cap made explicit, so a purge can ask for zero.
///
/// `respect_grace` is what separates the two callers. The periodic cleanup
/// must not evict the episode being watched, so it skips anything touched in
/// the last ten minutes. A deliberate purge has to ignore that: everything in
/// the cache when someone taps "Clear now" was, by definition, watched
/// recently, so the grace window protected all of it and the button did
/// nothing at all.
async fn cleanup_cache_to(
    dir: &std::path::Path,
    session: Option<&Arc<Session>>,
    protected: &HashSet<usize>,
    pack: Option<PackEviction>,
    cap: u64,
    respect_grace: bool,
    keep: Option<&str>,
) {
    // The scan walks every torrent directory in the cache and stats every file
    // in it, which on a multi-GB cache is real, uninterruptible disk work.
    // This function became async so it could tell the Session about what it
    // evicts, and that moved the scan onto a runtime worker thread — where a
    // slow disk stalls whatever else that worker was driving, including the
    // resolve this cleanup was spawned from. Keep the blocking half blocking.
    let scan_dir = dir.to_path_buf();
    let Ok(mut items) = tokio::task::spawn_blocking(move || {
        let mut items: Vec<(PathBuf, std::time::SystemTime, u64)> = vec![];
        let Ok(entries) = std::fs::read_dir(&scan_dir) else { return items };
        for e in entries.flatten() {
            let path = e.path();
            let (size, mtime) = dir_size_and_mtime(&path);
            items.push((path, mtime, size));
        }
        items
    })
    .await
    else {
        return;
    };
    let mut total: u64 = items.iter().map(|(_, _, s)| s).sum();
    if total <= cap {
        return;
    }
    items.sort_by_key(|(_, mtime, _)| *mtime);
    // Only protect what was touched very recently (still buffering/playing).
    // This used to be a 1-hour grace window, which let an hour of binge-
    // watching (many episodes, each several GB) sit fully protected from
    // eviction regardless of the cap — that's how the cache grew unbounded
    // in practice. 10 minutes is enough to cover the current episode without
    // giving a whole session immunity.
    let grace_cutoff = std::time::SystemTime::now() - std::time::Duration::from_secs(600);

    // librqbit's default per-torrent output folder (or, for a single-file
    // torrent, the file itself) is named after `handle.name()` directly —
    // confirmed against what's actually on disk here, since the private
    // field that holds the real output path isn't part of librqbit's public
    // API. `name()` is.
    let id_by_name: HashMap<String, usize> = match session {
        Some(session) => session.with_torrents(|it| {
            it.filter_map(|(id, h)| h.name().map(|name| (name, id))).collect()
        }),
        None => HashMap::new(),
    };

    for (path, mtime, size) in items {
        if total <= cap {
            break;
        }
        if respect_grace && mtime > grace_cutoff {
            continue;
        }
        if keep.is_some() && path.file_name().and_then(|n| n.to_str()) == keep {
            continue;
        }
        let matched_id = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|name| id_by_name.get(name));
        if matched_id.is_some_and(|id| protected.contains(id)) {
            continue;
        }
        if let (Some(session), Some(&id)) = (session, matched_id) {
            if session.delete(id.into(), true).await.is_ok() {
                log::info!("torrent: evicted {} (session id {}, {} MB)", path.display(), id, size / (1024 * 1024));
                total = total.saturating_sub(size);
                continue;
            }
        }
        let ok = if path.is_dir() {
            tokio::fs::remove_dir_all(&path).await.is_ok()
        } else {
            tokio::fs::remove_file(&path).await.is_ok()
        };
        if ok {
            log::info!("torrent: evicted {} ({} MB)", path.display(), size / (1024 * 1024));
            total = total.saturating_sub(size);
        }
    }
    if total > cap {
        if let (Some(session), Some(pack)) = (session, pack.as_ref()) {
            evict_unselected_files(dir, session, pack, total, cap).await;
        }
    }
}

/// What a file actually costs on disk, rather than how long it claims to be.
///
/// librqbit lays down every file in a torrent up front, whether or not it is
/// selected, so a 20GB season pack occupies 20GB of *apparent* length from the
/// moment it is added while holding only the few episodes actually fetched.
/// Summing `len()` therefore told the cache it was 7x over its cap when it was
/// under it, and evicted a whole session's worth of episodes — the two just
/// watched included — the moment the grace window let it.
#[cfg(unix)]
fn allocated_size(md: &std::fs::Metadata) -> u64 {
    use std::os::unix::fs::MetadataExt;
    // st_blocks is always in 512-byte units, whatever the filesystem's own
    // block size is.
    md.blocks() * 512
}

/// Windows has no sparse-aware size in `std`, and the alternative is a raw
/// `GetCompressedFileSize` call for a cache heuristic. Overcounting a sparse
/// file there costs an early eviction, never a wrong file.
#[cfg(not(unix))]
fn allocated_size(md: &std::fs::Metadata) -> u64 {
    md.len()
}

fn dir_size_and_mtime(path: &std::path::Path) -> (u64, std::time::SystemTime) {
    let mut size = 0u64;
    let mut mtime = std::time::SystemTime::UNIX_EPOCH;
    let meta_of = |p: &std::path::Path| p.metadata().ok();
    if path.is_dir() {
        if let Ok(rd) = std::fs::read_dir(path) {
            for e in rd.flatten() {
                let (s, m) = dir_size_and_mtime(&e.path());
                size += s;
                if m > mtime {
                    mtime = m;
                }
            }
        }
    } else if let Some(md) = meta_of(path) {
        size = allocated_size(&md);
        mtime = md.modified().unwrap_or(mtime);
    }
    (size, mtime)
}

/// Runs of held pieces, clipped to one file and expressed as fractions of
/// it. Pure so it can be tested without a session.
fn piece_ranges_in_file(
    have: &[bool],
    piece_len: u64,
    file_offset: u64,
    file_len: u64,
) -> Vec<(f64, f64)> {
    let file_end = file_offset + file_len;
    let first = (file_offset / piece_len) as usize;
    let last = (file_end.saturating_sub(1) / piece_len) as usize;
    let mut out: Vec<(u64, u64)> = Vec::new();
    let mut run_start: Option<u64> = None;
    let upper = last.min(have.len().saturating_sub(1));
    for (piece, &has) in have.iter().enumerate().take(upper + 1).skip(first) {
        let p_start = piece as u64 * piece_len;
        if has && run_start.is_none() {
            run_start = Some(p_start);
        }
        if !has {
            if let Some(start) = run_start.take() {
                out.push((start, p_start));
            }
        }
    }
    if let Some(start) = run_start {
        out.push((start, (last as u64 + 1) * piece_len));
    }
    out.into_iter()
        .map(|(a, b)| (a.max(file_offset), b.min(file_end)))
        .filter(|(a, b)| b > a)
        .map(|(a, b)| {
            (
                (a - file_offset) as f64 / file_len as f64,
                (b - file_offset) as f64 / file_len as f64,
            )
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_download_is_named_by_title_and_padded_episode() {
        assert_eq!(download_file_stem("Frieren", 7, Some(28), false), "Frieren - 07");
        assert_eq!(download_file_stem("One Piece", 7, Some(1150), false), "One Piece - 0007");
        assert_eq!(download_file_stem("Dune", 1, Some(1), true), "Dune");
        // A count the catalog does not know yet never narrows the number.
        assert_eq!(download_file_stem("Show", 120, None, false), "Show - 120");
    }

    /// The Downloads-folder scan adopts a file only if the indexer's parser
    /// reads an episode back out of its name; a digit in the title must not
    /// win over the number the stem puts last.
    #[test]
    fn a_download_name_reads_back_as_its_episode() {
        for (title, ep, count) in [("Mob Psycho 100", 3, 12), ("86 EIGHTY-SIX", 11, 11), ("Frieren", 7, 28), ("One Piece", 1156, 1160)] {
            let stem = download_file_stem(title, ep, Some(count), false);
            assert_eq!(search::filename_episode(&format!("{stem}.mkv")), Some(ep), "{stem}");
        }
    }

    #[test]
    fn windows_only_characters_are_removed_on_windows() {
        let cleaned = sanitize_path_component("Is It Wrong?: A \"Dungeon\" <Tale> | Part.");
        if cfg!(windows) {
            assert_eq!(cleaned, "Is It Wrong- A Dungeon Tale - Part");
        } else {
            assert_eq!(cleaned, "Is It Wrong?- A \"Dungeon\" <Tale> | Part.");
        }
    }

    /// EBML header, then a segment of unknown size holding `children`.
    fn matroska(children: &[u8]) -> Vec<u8> {
        let mut v = vec![0x1A, 0x45, 0xDF, 0xA3, 0x84, 0x42, 0x86, 0x81, 0x01];
        v.extend([0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
        v.extend(children);
        v
    }

    #[test]
    fn matroska_head_ends_where_large_attachments_end() {
        // Info (3 bytes of payload), then Attachments sized 60 MB, cut off.
        let mut children = vec![0x15, 0x49, 0xA9, 0x66, 0x83, 0, 0, 0];
        children.extend([0x19, 0x41, 0xA4, 0x69, 0x08, 0x03, 0xC0, 0x00, 0x00]);
        children.extend([0u8; 64]);
        let buf = matroska(&children);
        let attachments_at = 9 + 12 + 8;
        assert_eq!(matroska_head_end(&buf), Some(attachments_at as u64 + 9 + 60 * 1024 * 1024));
    }

    #[test]
    fn matroska_head_ends_at_a_cluster_inside_the_probe() {
        let mut children = vec![0x15, 0x49, 0xA9, 0x66, 0x83, 0, 0, 0];
        children.extend([0x1F, 0x43, 0xB6, 0x75, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
        assert_eq!(matroska_head_end(&matroska(&children)), Some(9 + 12 + 8));
    }

    #[test]
    fn matroska_head_is_none_for_other_containers() {
        assert_eq!(matroska_head_end(b"\x00\x00\x00\x18ftypmp42"), None);
        assert_eq!(matroska_head_end(&[]), None);
    }

    /// Torrent 6 of the 2026-10-20 log, sampled every 5s from its own
    /// stall-check lines: (progress MiB, live, dead). Bytes stopped at 20:56:14
    /// and the peers drained; it is dead by 20:56:34, and stays dead through
    /// the pause that follows, which is when the reopen reused it.
    #[test]
    fn a_swarm_that_stops_receiving_and_drains_is_dead() {
        let t0 = std::time::Instant::now();
        let at = |s: u64| t0 + std::time::Duration::from_secs(s);
        let mut h = SwarmHealth::new(t0);
        let samples: [(u64, u64, u32, u32); 9] = [
            (0, 20, 16, 90),   // 20:56:09
            (5, 24, 11, 117),  // 20:56:14 last byte
            (10, 24, 6, 143),
            (15, 24, 3, 146),
            (20, 24, 3, 145),  // 20:56:29, 15s without a byte
            (25, 24, 3, 146),
            (30, 24, 1, 149),
            (35, 24, 1, 141),
            (40, 24, 0, 136),
        ];
        let mut dead_at = None;
        for (t, mib, live, dead) in samples {
            h.observe(at(t), mib << 20, Some((live, dead)), false);
            if dead_at.is_none() && h.is_dead(at(t)) {
                dead_at = Some(t);
            }
        }
        assert_eq!(dead_at, Some(20));
        // Paused afterwards: no peers reported, the last reading stands.
        h.observe(at(45), 24 << 20, None, false);
        assert!(h.is_dead(at(46)));
    }

    /// The same silence from a healthy stream whose buffer is full must not
    /// condemn it: it keeps its peers.
    #[test]
    fn a_buffered_stream_with_peers_is_not_dead() {
        let t0 = std::time::Instant::now();
        let mut h = SwarmHealth::new(t0);
        h.observe(t0, 100 << 20, Some((22, 110)), false);
        h.observe(t0 + std::time::Duration::from_secs(120), 100 << 20, Some((22, 110)), false);
        assert!(!h.is_dead(t0 + std::time::Duration::from_secs(120)));
    }

    /// A small swarm that is simply idle, and a finished torrent, are alive.
    #[test]
    fn few_peers_of_any_kind_or_a_finished_file_is_not_dead() {
        let t0 = std::time::Instant::now();
        let later = t0 + std::time::Duration::from_secs(60);
        let mut small = SwarmHealth::new(t0);
        small.observe(t0, 1 << 20, Some((1, 4)), false);
        assert!(!small.is_dead(later));
        let mut done = SwarmHealth::new(t0);
        done.observe(t0, 1 << 20, Some((0, 100)), true);
        assert!(!done.is_dead(later));
    }

    /// Progress resets the clock, and a torrent never sampled is not dead.
    #[test]
    fn progress_keeps_a_swarm_alive() {
        let t0 = std::time::Instant::now();
        let mut h = SwarmHealth::new(t0);
        h.observe(t0, 1 << 20, Some((0, 100)), false);
        h.observe(t0 + std::time::Duration::from_secs(14), 2 << 20, Some((0, 100)), false);
        assert!(!h.is_dead(t0 + std::time::Duration::from_secs(28)));
        assert!(h.is_dead(t0 + std::time::Duration::from_secs(29)));
        assert!(!SwarmHealth::new(t0).is_dead(t0 + std::time::Duration::from_secs(600)));
    }

    /// Closing the player paused the download's torrent with the rest, and
    /// nothing resumed it.
    #[test]
    fn closing_the_player_never_pauses_a_download() {
        let downloading: HashSet<usize> = [2].into_iter().collect();
        let pausable = pausable_torrents(&[0, 1, 2, 3], &downloading);
        assert_eq!(pausable, [0, 1, 3].into_iter().collect());
        assert_eq!(pausable_torrents(&[0, 1], &HashSet::new()), [0, 1].into_iter().collect());
    }

    #[test]
    fn a_waiting_download_is_not_stalled_while_its_torrent_moves() {
        // Own file idle, torrent fetching another file of the pack.
        assert!(download_progressed(0, 0, 2_000, 1_000));
        // Own file moved.
        assert!(download_progressed(500, 400, 500, 500));
        // Nothing arrived anywhere: the clock keeps running.
        assert!(!download_progressed(400, 400, 1_000, 1_000));
    }

    /// The background purge empties the cache except for the episode last
    /// played: without it a resume re-downloaded the episode from nothing.
    #[tokio::test]
    async fn the_background_purge_keeps_the_episode_last_played() {
        let dir = std::env::temp_dir().join(format!("anicat-keep-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        for name in ["last played", "older one"] {
            std::fs::create_dir_all(dir.join(name)).unwrap();
            std::fs::write(dir.join(name).join("episode.mkv"), vec![0u8; 4096]).unwrap();
        }
        cleanup_cache_to(&dir, None, &HashSet::new(), None, 0, false, Some("last played")).await;
        assert!(dir.join("last played").exists());
        assert!(!dir.join("older one").exists());
        cleanup_cache_to(&dir, None, &HashSet::new(), None, 0, false, None).await;
        assert!(!dir.join("last played").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn piece_runs_are_clipped_to_the_file_and_merged() {
        // Pieces of 10 bytes; the file spans bytes 15..45 (pieces 1..=4).
        // Held: 0,1,2 and 4. The run 0..3 clips to the file's start, piece
        // 3 breaks it, piece 4 clips to the file's end.
        let have = [true, true, true, false, true, true];
        let ranges = piece_ranges_in_file(&have, 10, 15, 30);
        assert_eq!(ranges.len(), 2);
        assert!((ranges[0].0 - 0.0).abs() < 1e-9);
        assert!((ranges[0].1 - 0.5).abs() < 1e-9); // byte 30 -> (30-15)/30
        assert!((ranges[1].0 - (25.0 / 30.0)).abs() < 1e-9); // byte 40
        assert!((ranges[1].1 - 1.0).abs() < 1e-9);
        // A bitfield shorter than the torrent (metadata still arriving)
        // must not index out of bounds.
        assert!(piece_ranges_in_file(&[true], 10, 15, 30).is_empty());
    }

    use crate::media::MediaKey;
    use tokio::io::{AsyncReadExt, AsyncSeekExt};

    #[test]
    fn a_preload_finishing_does_not_blank_the_real_plays_status() {
        // The N+1 preload and the real play both run through `resolve`, and
        // the preload usually finishes first. An unconditional clear at its
        // end wiped the status line of the play the viewer was watching
        // start.
        let manager = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-progress-test"));
        let real = MediaKey::anilist(1);
        let play = manager.begin_progress((real, 3), ResolvePhase::Searching);
        manager.update_progress((real, 3), |p| p.candidates = 7);
        let preload = manager.begin_progress((real, 4), ResolvePhase::Searching);
        // A candidate of the preload's must not land on the real play's line:
        // one slot key-checked only at clear put "Connecting to <next
        // episode's release>" under the episode just pressed Play on.
        manager.update_progress((real, 4), |p| p.release = Some("next episode".into()));
        drop(preload);
        let live = manager.resolve_progress(real, 3).expect("the real play's entry survives");
        assert_eq!(live.candidates, 7);
        assert_eq!(live.release, None);
        drop(play);
        assert!(manager.resolve_progress(real, 3).is_none());
    }

    #[test]
    fn two_resolves_of_one_episode_keep_its_status_until_both_end() {
        // The launch preresolve of the first Up Next entry and the viewer
        // pressing Play on that entry resolve under one key. Whichever
        // finished first used to remove the entry the other was writing.
        let manager = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-progress-test"));
        let key = (MediaKey::anilist(1), 5);
        let preresolve = manager.begin_progress(key, ResolvePhase::Remembered);
        let play = manager.begin_progress(key, ResolvePhase::Searching);
        drop(preresolve);
        assert!(manager.resolve_progress(key.0, key.1).is_some());
        drop(play);
        assert!(manager.resolve_progress(key.0, key.1).is_none());
    }

    #[tokio::test]
    async fn a_cached_candidate_pool_answers_only_the_request_it_was_searched_for() {
        let manager =
            TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-candidate-cache-test"));
        let key = |prefer_dub| CandidateKey {
            media: MediaKey::anilist(1),
            titles: vec!["Some Show".to_string()],
            sibling_titles: vec![],
            criteria: search::ReleaseCriteria {
                episode: 3,
                allow_episodeless: false,
                prefer_dub,
                browser_client: false,
                extras: false,
                episode_count: Some(12),
                aired_episodes: Some(12),
            },
        };
        let pool = vec![search::Candidate {
            name: "[Group] Some Show - 03 [1080p]".to_string(),
            magnet: None,
            torrent_url: None,
            seeders: 40,
            seeders_known: true,
            size_bytes: None,
            score: 1000,
            assume_batch: false,
        }];

        manager.store_candidates(key(false), &pool).await;
        assert_eq!(
            manager.cached_candidates(&key(false)).await.map(|c| c.len()),
            Some(1)
        );
        // A dub preference penalizes every non-dub release, so it reorders the
        // pool rather than filtering it -- handing this one back for a dub
        // request would play a sub with no sign anything was wrong.
        assert!(manager.cached_candidates(&key(true)).await.is_none());

        // An empty pool is what a throttled Nyaa answers with; caching it
        // would hold the failure for the whole TTL.
        manager.store_candidates(key(true), &[]).await;
        assert!(manager.cached_candidates(&key(true)).await.is_none());

        {
            let mut cache = manager.candidate_cache.lock().await;
            let stale = std::time::Instant::now()
                .checked_sub(CANDIDATE_CACHE_TTL + std::time::Duration::from_secs(1))
                .expect("machine booted long enough ago to age an entry past the TTL");
            cache.get_mut(&key(false)).expect("pool stored above").0 = stale;
        }
        assert!(manager.cached_candidates(&key(false)).await.is_none());
        manager.store_candidates(key(true), &pool).await;
        assert_eq!(
            manager.candidate_cache.lock().await.len(),
            1,
            "an expired entry must be dropped on insert, or the map grows for the whole session"
        );
    }

    #[test]
    fn a_sub_does_not_race_a_dub_that_was_asked_for() {
        // Dub asked for, one dub in flight: a sub waits for it.
        assert!(!may_start(true, 1, false));
        // Another dub may run beside it, and a sub may start once no dub is left.
        assert!(may_start(true, 1, true));
        assert!(may_start(true, 0, false));
        // Subs asked for: the race is the old one.
        assert!(may_start(false, 1, false));
        assert!(may_start(false, 0, false));
    }

    fn resolved(prefer_dub: bool) -> Resolved {
        Resolved { torrent_id: 3, file_id: 0, browser_playable: true, prefer_dub }
    }

    #[test]
    fn releases_without_the_audio_asked_for_go_last_but_are_never_all_there_is() {
        let names = |v: &[search::Candidate]| v.iter().map(|c| c.name.clone()).collect::<Vec<_>>();
        let pool = || vec![candidate("cut"), candidate("plain"), candidate("other")];
        let lacking = vec!["cut".to_string()];

        let mut kept = pool();
        prefer_without_lacking(&mut kept, &lacking, None);
        assert_eq!(names(&kept), ["plain", "other"], "order of the rest is kept");

        // Nothing else to play: the lacking release stays, so the episode still plays.
        let mut only = vec![candidate("cut")];
        prefer_without_lacking(&mut only, &lacking, None);
        assert_eq!(names(&only), ["cut"]);

        // A hand pick wins over the record.
        let mut picked = pool();
        prefer_without_lacking(&mut picked, &lacking, Some("cut"));
        assert_eq!(names(&picked), ["cut", "plain", "other"]);

        // Every release recorded: all stay rather than none.
        let mut all = pool();
        prefer_without_lacking(&mut all, &["cut".into(), "plain".into(), "other".into()], None);
        assert_eq!(all.len(), 3);

        let mut untouched = pool();
        prefer_without_lacking(&mut untouched, &[], None);
        assert_eq!(untouched.len(), 3);
    }

    fn candidate(name: &str) -> search::Candidate {
        search::Candidate {
            name: name.to_string(),
            magnet: None,
            torrent_url: None,
            seeders: 10,
            seeders_known: true,
            size_bytes: None,
            score: 0,
            assume_batch: false,
        }
    }

    #[tokio::test]
    async fn a_sub_that_won_a_dub_request_is_not_remembered_as_the_dub() {
        let manager = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-dub-memory-test"));
        let media = MediaKey::anilist(210031);
        let sub = candidate("[Erai-raws] Seihantai na Kimi to Boku 2nd Season - 07 [1080p CR WEB-DL AVC AAC][MultiSub]");
        manager.commit_resolution(media, 7, resolved(true), &sub).await;
        let kept = manager.winning_release(media, 7).await.expect("winner recorded");
        assert!(!kept.prefer_dub, "a sub release must not be replayed for the next Dub play");
        assert!(!manager.resolved.lock().await[&(media, 7)].prefer_dub);
    }

    #[tokio::test]
    async fn a_dub_that_won_a_dub_request_is_remembered_as_the_dub() {
        let manager = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-dub-memory-test"));
        let media = MediaKey::anilist(210031);
        let dub = candidate("[AnoZu] You and I Are Polar Opposites 2026 S02E07 1080p CR WEB-DL Dual-Audio DDP 2.0 H.264");
        manager.commit_resolution(media, 7, resolved(true), &dub).await;
        assert!(manager.winning_release(media, 7).await.expect("winner recorded").prefer_dub);
        assert!(manager.resolved.lock().await[&(media, 7)].prefer_dub);
    }

    #[tokio::test]
    async fn a_sub_request_keeps_its_own_preference() {
        let manager = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-dub-memory-test"));
        let media = MediaKey::anilist(210031);
        let sub = candidate("[Erai-raws] Seihantai na Kimi to Boku 2nd Season - 07 [1080p CR WEB-DL AVC AAC][MultiSub]");
        manager.commit_resolution(media, 7, resolved(false), &sub).await;
        assert!(!manager.winning_release(media, 7).await.expect("winner recorded").prefer_dub);
    }

    /// The two safety rails on tearing down a losing racer. Both exist because
    /// deleting the wrong torrent kills the stream mpv is reading.
    #[test]
    fn a_losing_racer_is_only_torn_down_when_it_is_safe_to() {
        // What `try_candidate` records: a torrent it actually added, never one
        // the session already had (that one belongs to whoever put it there --
        // very possibly the episode currently playing).
        let record = |already_managed: bool, id: usize| -> Option<usize> {
            let slot = std::sync::Mutex::new(None);
            if !already_managed {
                *slot.lock().unwrap() = Some(id);
            }
            let held = *slot.lock().unwrap();
            held
        };
        assert_eq!(record(false, 7), Some(7), "a freshly added torrent is ours to drop");
        assert_eq!(record(true, 7), None, "an already-managed torrent is not");

        // What `resolve` does with it: never delete the torrent that won,
        // which is what the id comparison guards. That case is real -- the
        // raced pick can fail and the loser gets awaited into the winner's
        // place, so the "loser" slot then holds the winner's id.
        let should_delete = |loser: Option<usize>, winner_id: usize| -> Option<usize> {
            loser.filter(|id| *id != winner_id)
        };
        assert_eq!(should_delete(Some(3), 9), Some(3));
        assert_eq!(should_delete(Some(9), 9), None, "the loser became the winner");
        assert_eq!(should_delete(None, 9), None, "it never got as far as adding one");
    }

    /// The throughput gate stops sampling as soon as the swarm has delivered
    /// the bytes the full window would have demanded. That is only allowed to
    /// be a speed-up, never a softer bar, so the property under test is that
    /// the early verdict and the flat-window verdict agree.
    #[test]
    fn stopping_the_throughput_sample_early_never_passes_a_slower_swarm() {
        let window = std::time::Duration::from_millis(1500);
        // The bar from the live 5116ms resolve: a 1.4 GiB file that has to
        // finish inside 30 minutes.
        let required_bps = 785.0 * 1024.0;
        let target = throughput_target_bytes(required_bps, window);

        // What the flat sample used to ask, at the end of the window.
        let flat_verdict = |delivered: u64| delivered as f64 / window.as_secs_f64() >= required_bps;
        // What the poll loop asks, at every tick.
        let early_verdict = |delivered: u64| delivered >= target;

        // Either side of the bar, plus the live reading that started this.
        let rates = [0.0, 100.0, 784.0, 785.0, 786.0, 24_278.0];
        for kb_per_sec in rates {
            let delivered = (kb_per_sec * 1024.0 * window.as_secs_f64()) as u64;
            assert_eq!(
                early_verdict(delivered),
                flat_verdict(delivered),
                "{kb_per_sec} KB/s decided differently by the two forms"
            );
        }

        // At the 24278 KB/s that resolve's sample reported, one 100ms poll is
        // already past the target and the other 1400ms decide nothing.
        let one_poll = (24_278.0 * 1024.0 * 0.1) as u64;
        assert!(early_verdict(one_poll), "24278 KB/s clears a 785 KB/s bar inside one poll");

        // A swarm under the bar never reaches the target however long it is
        // watched, so it still pays the whole window and falls through to the
        // next release -- the guarantee the gate exists for.
        let slow_for_the_whole_window = (700.0 * 1024.0 * window.as_secs_f64()) as u64;
        assert!(!early_verdict(slow_for_the_whole_window));
        assert!(!flat_verdict(slow_for_the_whole_window));
    }

    #[test]
    fn the_selection_keeps_what_plays_and_what_was_preloaded() {
        // Watching straight through a season pack: each episode is resolved,
        // then the next is preloaded behind it. Only ever two files stay
        // selected, and in this order age alone is enough to drop the right
        // one -- what plays is always newer than what it replaced.
        let mut recent = vec![];
        retain_recent(&mut recent, 0, None); // play episode 1
        assert_eq!(recent, vec![0]);
        retain_recent(&mut recent, 1, None); // preload episode 2
        assert_eq!(recent, vec![0, 1]);
        retain_recent(&mut recent, 2, None); // episode 2 plays, preload episode 3
        assert_eq!(recent, vec![1, 2], "episode 1 dropped, episode 2 still playing");
        retain_recent(&mut recent, 3, None);
        assert_eq!(recent, vec![2, 3]);
        // Re-resolving a file already selected re-dates it rather than
        // selecting it twice -- jumping back to the previous episode must not
        // evict the one it is jumping from.
        retain_recent(&mut recent, 2, None);
        assert_eq!(recent, vec![3, 2]);
    }

    /// Regression: a hover-preload deselected the file mpv was reading, and
    /// the stream froze the moment playback passed the buffered bytes.
    #[test]
    fn a_speculative_resolve_evicts_the_preload_not_what_is_playing() {
        // Episode 5 playing, episode 6 preloaded behind it at the ceiling.
        let playing = 5;
        let mut recent = vec![];
        retain_recent(&mut recent, playing, Some(playing));
        retain_recent(&mut recent, 6, Some(playing));
        assert_eq!(recent, vec![5, 6]);

        // The user hovers episode 7 in the list. Its first-time resolve lands
        // in the same pack and needs a slot; by age that slot is episode 5's,
        // which is the one being read.
        retain_recent(&mut recent, 7, Some(playing));
        assert_eq!(recent, vec![5, 7], "the preload goes, never the playing file");
        assert!(recent.contains(&playing));
        assert_eq!(recent.len(), SELECTED_FILES_KEPT);

        // Hovering along the whole list never widens the selection either --
        // the pin changes which entry is dropped, not how many are kept.
        for file in 8..20 {
            retain_recent(&mut recent, file, Some(playing));
            assert!(recent.contains(&playing), "file {} evicted the playing one", file);
            assert_eq!(recent.len(), SELECTED_FILES_KEPT);
        }

        // Playback moves on: the pin follows it, and the file that was pinned
        // is now ordinary and evictable.
        retain_recent(&mut recent, 6, Some(6));
        retain_recent(&mut recent, 7, Some(6));
        assert_eq!(recent, vec![6, 7]);
        retain_recent(&mut recent, 8, Some(6));
        assert_eq!(recent, vec![6, 8], "episode 5 is no longer protected");
    }

    /// Regression: one remux pack held 41 GB of watched episodes because the
    /// sweep could only delete the whole folder, and that folder was playing.
    #[test]
    fn a_playing_pack_sheds_watched_episodes_but_not_its_window() {
        const GB: u64 = 1024 * 1024 * 1024;
        let at = |s: u64| std::time::UNIX_EPOCH + std::time::Duration::from_secs(s);
        // Episodes 0-6 at 6 GB each, watched in order; 5 plays, 6 is preloaded.
        let files: Vec<_> = (0..7).map(|i| (i, 6 * GB, at(i as u64))).collect();
        let keep: HashSet<usize> = [5, 6].into();
        let victims = pick_file_victims(&files, &keep, 42 * GB, 3 * GB);
        assert_eq!(victims, vec![0, 1, 2, 3, 4], "oldest first, window untouched");

        // The window alone is over the cap: stop when nothing else is left.
        let victims = pick_file_victims(&files[5..], &keep, 12 * GB, 3 * GB);
        assert!(victims.is_empty());

        // Stop as soon as the total fits, and skip files already empty.
        let mut files = files;
        files[0].1 = 0;
        let victims = pick_file_victims(&files, &keep, 30 * GB, 20 * GB);
        assert_eq!(victims, vec![1, 2]);
    }

    /// Regression: a 20GB pack whose files are laid down up front, holding
    /// almost nothing, counted as 20GB against a 3GB cap.
    #[cfg(unix)]
    #[test]
    fn cache_accounting_counts_disk_used_not_length_claimed() {
        let dir = std::env::temp_dir().join(format!("anicat-sparse-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("episode.mkv");
        // Two gigabytes of nothing, exactly as librqbit leaves an unselected
        // file in a season pack.
        std::fs::File::create(&file).unwrap().set_len(2 * 1024 * 1024 * 1024).unwrap();
        assert_eq!(std::fs::metadata(&file).unwrap().len(), 2 * 1024 * 1024 * 1024);

        let (size, _) = dir_size_and_mtime(&dir);
        assert!(
            size < 16 * 1024 * 1024,
            "sparse file counted as {} bytes; the cap can't hold against that",
            size
        );
        let _ = std::fs::remove_dir_all(&dir);
    }


    fn client() -> reqwest::Client {
        reqwest::Client::builder()
            .user_agent("Anicat/5.0")
            .build()
            .unwrap()
    }

    // Live network test: search candidates for a well-seeded show.
    #[tokio::test]
    #[ignore]
    async fn live_find_candidates() {
        // These tests are the only way to see the `[resolve]` stage timings
        // without running the whole app; nothing else here initializes a
        // logger, so `--nocapture` would otherwise print none of them.
        let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
            .try_init();
        let titles = vec!["Sousou no Frieren".to_string()];
        let cands = search::find_candidates(&client(), &titles, &[], search::ReleaseCriteria { episode: 1, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None }, None, search::Breadth::Full).await;
        assert!(!cands.is_empty(), "no candidates found");
        let best = &cands[0];
        println!("best: {} (score {}, seeders {})", best.name, best.score, best.seeders);
        assert!(best.score >= 600, "best candidate score too low: {}", best.score);
        // Season 1 was requested; S2 releases must not win.
        assert!(
            !search::normalize(&best.name).contains(" s2"),
            "wrong season matched: {}",
            best.name
        );
        // A short/ambiguous title must not match unrelated shows.
        let titles = vec!["Monster".to_string()];
        let cands = search::find_candidates(&client(), &titles, &[], search::ReleaseCriteria { episode: 3, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None }, None, search::Breadth::Full).await;
        for c in &cands {
            let n = search::normalize(&c.name);
            assert!(!n.contains("pocket"), "false positive: {}", c.name);
        }
    }

    /// Live. DB's "(Season 1-2)" pack, the best-seeded release of Kono Oto
    /// Tomare 2 (26 seeders when this was written), must reach the season 2
    /// entry's candidates; it read as season 1 and never did.
    #[tokio::test]
    #[ignore]
    async fn live_combined_pack_reaches_the_second_season() {
        let titles: Vec<String> =
            ["Kono Oto Tomare! 2", "Kono Oto Tomare!: Sounds of Life Season 2", "Stop at this Sound! 2"].iter().map(|t| t.to_string()).collect();
        let cands = search::find_candidates(&client(), &titles, &[], search::ReleaseCriteria { episode: 1, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: Some(13), aired_episodes: None }, None, search::Breadth::Full).await;
        for c in &cands {
            println!("{} (score {}, seeders {})", c.name, c.score, c.seeders);
        }
        assert!(cands.iter().any(|c| c.name.contains("(Season 1-2)")), "combined pack missing");
    }

    /// Live. A first season whose show has a newer season airing: Nyaa's RSS
    /// answers the 75 newest items and ignores the seeders sort, so the bare
    /// title listed only season 4 and season 1 episode 1 had no playable
    /// candidate. Seeded "S01" packs existed the whole time (2026-12-06).
    /// Episode 11 on the play path's breadth: twelve S03E11/S04E11 releases
    /// filled the pool, the pack round never ran, and every one of them was
    /// then refused as another season (2026-12-08).
    #[tokio::test]
    #[ignore]
    async fn live_old_season_packs_survive_a_newer_season_airing() {
        let titles: Vec<String> = ["Youkoso Jitsuryoku Shijou Shugi no Kyoushitsu e", "Classroom of the Elite", "Youjitsu", "You-Zitsu"]
            .iter()
            .map(|t| t.to_string())
            .collect();
        let cands = search::find_candidates(&client(), &titles, &[], search::ReleaseCriteria { episode: 11, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: Some(12), aired_episodes: Some(12) }, Some(1), search::Breadth::Fast).await;
        for c in &cands {
            println!("{} (score {}, seeders {})", c.name, c.score, c.seeders);
        }
        assert!(!cands.iter().any(|c| search::names_another_season(&c.name, Some(1))), "another season's release left in the pool");
        assert!(cands.iter().any(|c| c.name.contains("S01") && c.seeders > 0), "no seeded season 1 pack");
    }

    /// Live. The app's "dub is out" alert (`AppModel+DubAlerts.swift`) asks
    /// the picker's search -- which runs with `prefer_dub: false` -- whether
    /// any release of the next episode is labelled a dub. That only works if
    /// weekly dub releases come back from that search at all, under AniList's
    /// titles and an `S03E11` numbering, and if `is_dub_release` reads their
    /// names. Both shows had a weekly English dub on Nyaa in September 2026.
    #[tokio::test]
    #[ignore]
    async fn live_weekly_dub_releases_are_found_and_labelled() {
        let cases: [(&[&str], i64); 2] = [
            (&["Mushoku Tensei III: Isekai Ittara Honki Dasu", "Mushoku Tensei: Jobless Reincarnation Season 3"], 11),
            (&["Mairimashita! Iruma-kun 4th Season", "Welcome to Demon School! Iruma-kun Season 4"], 23),
        ];
        for (titles, episode) in cases {
            let titles: Vec<String> = titles.iter().map(|t| t.to_string()).collect();
            let cands = search::find_candidates(&client(), &titles, &[], search::ReleaseCriteria { episode, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None }, None, search::Breadth::Full).await;
            let dubs: Vec<&str> = cands.iter().filter(|c| search::is_dub_release(&search::normalize(&c.name))).map(|c| c.name.as_str()).collect();
            println!("{} ep {}: {} candidates, {} dub: {:?}", titles[0], episode, cands.len(), dubs.len(), dubs);
            assert!(!dubs.is_empty(), "no dub release found for {} ep {}", titles[0], episode);
        }
    }

    /// Live. `cargo test --lib torrent -- --ignored --nocapture`
    ///
    /// The play path stops querying title variants once it has enough healthy
    /// releases (`Breadth::Fast`). That is only safe if it still finds the
    /// same release the exhaustive search would have picked — a faster search
    /// that picks a worse torrent is not faster, it just fails later, in
    /// prebuffer, having spent the peer grace to get there.
    #[tokio::test]
    #[ignore]
    async fn live_fast_breadth_finds_the_same_best_candidate() {
        // These tests are the only way to see the `[resolve]` stage timings
        // without running the whole app; nothing else here initializes a
        // logger, so `--nocapture` would otherwise print none of them.
        let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
            .try_init();
        // The worst case on purpose: a title long enough to expand to the
        // full four variants, i.e. twelve queries in three throttled waves
        // under `Full`. A one-variant show has nothing to skip.
        let titles = vec![
            "Saijo no Osewa: Takane no Hanadarake na Meimonkou de, Gakuin Ichi no Ojou-sama \
             (Seikatsu Nouryoku Kaimu) wo Kagenagara Osewa suru Koto ni Narimashita"
                .to_string(),
            "Rich Girl Caretaker: I'm Secretly the Caregiver of the Most Popular Girl in This \
             Rich Kid School"
                .to_string(),
        ];
        let criteria = search::ReleaseCriteria {
            episode: 6,
            allow_episodeless: false,
            prefer_dub: false,
            browser_client: false,
            extras: false,
            episode_count: None,
            aired_episodes: None,
        };
        let full_started = std::time::Instant::now();
        let full =
            search::find_candidates(&client(), &titles, &[], criteria, None, search::Breadth::Full).await;
        let full_ms = full_started.elapsed().as_millis();
        let fast_started = std::time::Instant::now();
        let fast =
            search::find_candidates(&client(), &titles, &[], criteria, None, search::Breadth::Fast).await;
        let fast_ms = fast_started.elapsed().as_millis();
        println!(
            "full: {} candidates in {}ms (best: {})\nfast: {} candidates in {}ms (best: {})",
            full.len(), full_ms, full[0].name,
            fast.len(), fast_ms, fast[0].name,
        );
        assert!(!fast.is_empty(), "fast breadth found nothing");
        assert_eq!(
            fast[0].name, full[0].name,
            "fast breadth picked a different best candidate"
        );
    }

    /// Live. `cargo test --lib live_date_a_live_dub_pick -- --ignored --nocapture`
    ///
    /// Searches only, nothing is downloaded. Date A Live season 1 under a dub
    /// preference used to rank an Anime Time Director's Cut pack first, whose
    /// season 1 is Japanese only; the plain pack beside it has English.
    #[tokio::test]
    #[ignore]
    async fn live_date_a_live_dub_pick_is_not_the_directors_cut() {
        let titles = vec!["Date A Live".to_string()];
        let criteria = search::ReleaseCriteria {
            episode: 3,
            allow_episodeless: false,
            prefer_dub: true,
            browser_client: false,
            extras: false,
            episode_count: Some(12),
            aired_episodes: Some(12),
        };
        let found =
            search::find_candidates(&client(), &titles, &[], criteria, None, search::Breadth::Full).await;
        for (i, c) in found.iter().take(8).enumerate() {
            println!("{i}: score={} seeders={} {}", c.score, c.seeders, c.name);
        }
        assert!(!found.is_empty(), "nothing found");
        let best = search::normalize(&found[0].name);
        assert!(search::is_dub_release(&best), "best is not a dub: {}", found[0].name);
        assert!(!search::is_directors_cut(&best), "best is a Director's Cut: {}", found[0].name);
    }

    // Live network test: a show whose AniList title is a 95-character mouthful
    // and whose release groups all use the glued `Title SxxEyy` convention.
    // Both of those independently produced "no streams found" on every episode
    // — the long title returns nothing from Nyaa's AND-search, and the glued
    // name failed title matching even when handed to it directly.
    #[tokio::test]
    #[ignore]
    async fn live_find_candidates_for_a_long_titled_sxxeyy_show() {
        let titles = vec![
            "Saijo no Osewa: Takane no Hanadarake na Meimonkou de, Gakuin Ichi no Ojou-sama \
             (Seikatsu Nouryoku Kaimu) wo Kagenagara Osewa suru Koto ni Narimashita"
                .to_string(),
            "Rich Girl Caretaker: I'm Secretly the Caregiver of the Most Popular Girl in This \
             Rich Kid School"
                .to_string(),
        ];
        let cands = search::find_candidates(
            &client(),
            &titles,
            &[],
            search::ReleaseCriteria { episode: 6, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None },
            None,
            search::Breadth::Full,
        )
        .await;
        assert!(!cands.is_empty(), "no candidates found");
        let best = &cands[0];
        println!("best: {} (score {}, seeders {})", best.name, best.score, best.seeders);
        assert!(
            search::filename_matches_episode(&best.name, 6) || best.assume_batch,
            "best candidate is not episode 6: {}",
            best.name
        );
        // "has an episode 6" is not enough — a wrong show or a wrong season has
        // one too. Name the show.
        let norm = search::normalize(&best.name);
        assert!(
            norm.contains("saijo no osewa") || norm.contains("rich girl caretaker"),
            "best candidate is a different show: {}",
            best.name
        );
    }

    // Live network test: SeaDex has a Nyaa-tracked, single-file "best" pick
    // for a Chuunibyou OVA (AniList id 16934) — exactly the class of entry
    // (a franchise special split off into its own AniList id) the lookup
    // exists for, and the simple case: one file, nothing to disambiguate.
    #[tokio::test]
    #[ignore]
    async fn live_seadex_finds_a_single_file_ova() {
        let titles = vec!["Chuunibyou demo Koi ga Shitai!: Kirameki no... Slapstick Noel".to_string()];
        let cache = tokio::sync::Mutex::new(HashMap::new());
        let cands = seadex::find_candidates(&client(), &cache, Some(16934), &titles, 1, true, Some(1)).await;
        assert!(!cands.is_empty(), "no SeaDex candidates found for alID 16934");
        let best = &cands[0];
        println!("best: {} (score {})", best.name, best.score);
        assert!(best.name.starts_with("[SeaDex"), "not a SeaDex candidate: {}", best.name);
        assert!(best.magnet.as_ref().is_some_and(|m| m.starts_with("magnet:?xt=urn:btih:")));
        assert!(!best.assume_batch, "a single-file OVA is not a batch");
    }

    // Live network test, regression coverage for the bug this module's
    // box-set guard exists to prevent: SeaDex's record for Chuunibyou's "Ren
    // Lite" shorts (AniList id 20582) is a 22-file YURI release that also
    // contains all of season 2 ("S02E01".."S02E12") and a handful of other
    // specials — the *only* Nyaa-tracked entries for this alID are that box
    // set and a single combined-range file the title check can't place. Both
    // must be rejected rather than hand back a wrong-season file.
    #[tokio::test]
    #[ignore]
    async fn live_seadex_rejects_a_franchise_box_set() {
        let titles = vec![
            "Chuunibyou demo Koi ga Shitai! Ren Lite".to_string(),
            "Love, Chunibyo & Other Delusions Ren Lite".to_string(),
        ];
        let cache = tokio::sync::Mutex::new(HashMap::new());
        for episode in 1..=6 {
            let cands = seadex::find_candidates(&client(), &cache, Some(20582), &titles, episode, false, Some(6)).await;
            assert!(
                cands.is_empty(),
                "episode {}: expected no safe SeaDex candidate, got {:?}",
                episode,
                cands.iter().map(|c| &c.name).collect::<Vec<_>>()
            );
        }
    }

    // Live network test: a colon in an AniList title separates a sequel or arc
    // from its series as often as it separates a descriptive tail, and only the
    // latter may be dropped from the search query. Truncating the former queries
    // season 1, which has the same episode numbers, so nothing downstream
    // catches it — the failure is silently watching the wrong season.
    #[tokio::test]
    #[ignore]
    async fn live_sequels_are_not_collapsed_into_their_first_season() {
        for (title, required) in [
            ("Kaguya-sama wa Kokurasetai: Ultra Romantic", "ultra romantic"),
            ("Kimetsu no Yaiba: Yuukaku-hen", "yuukaku"),
            // A dash inside the title rather than a colon: the cour that
            // follows it is a separate AniList entry with its own episode 6.
            ("Sword Art Online: Alicization - War of Underworld", "war of underworld"),
        ] {
            let titles = vec![title.to_string()];
            let cands = search::find_candidates(
                &client(),
                &titles,
                &[],
                search::ReleaseCriteria { episode: 6, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None },
                None,
                search::Breadth::Full,
            )
            .await;
            let best = cands.first().unwrap_or_else(|| panic!("no candidates for {}", title));
            println!("best for {}: {} (score {})", title, best.name, best.score);
            assert!(
                search::normalize(&best.name).contains(required),
                "{} resolved to a different season: {}",
                title,
                best.name
            );
        }
    }

    /// Live, one-off content check: resolve an episode, write the first
    /// megabytes to a file and leave it for `ffprobe`/`mpv` to inspect. Not
    /// an assertion — the path it prints is what a human plays to confirm the
    /// picture on screen is the episode that was asked for.
    #[tokio::test]
    #[ignore]
    async fn live_dump_a_resolved_episode_for_inspection() {
        let dir = std::env::temp_dir().join("anicat-torrent-dump");
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let titles = vec![
            "Shinmai Maou no Testament".to_string(),
            "The Testament of Sister New Devil".to_string(),
        ];
        mgr.resolve(
            &client(),
            ResolveTarget {
                media: MediaKey::anilist(20678),
                episode: 1,
                titles: &titles,
                allow_episodeless: false,
                episode_count: Some(12),
                aired_episodes: Some(12),
                prefer_dub: false,
                prefer_small: false,
                browser_client: false,
                chosen_name: None,
                movie: None,
                series: None,
                sibling_titles: &[],
                entry: layout::EntryHint {
                    kind: layout::EntryKind::Tv,
                    season: Some(1),
                    season_at_least: None,
                },
                resume_fraction: None,
                remembered: None,
                rejected: &[],
                lacking_audio: &[],
                min_height: None,
            },
            13370,
        )
        .await
        .expect("resolve failed");
        let session = mgr.session().await.unwrap();
        let r = *mgr.resolved.lock().await.get(&(MediaKey::anilist(20678), 1)).unwrap();
        let handle = session.get(r.torrent_id.into()).unwrap();
        let mut stream = handle.stream(r.file_id).unwrap();
        let mut buf = vec![0u8; 8 * 1024 * 1024];
        tokio::time::timeout(std::time::Duration::from_secs(300), stream.read_exact(&mut buf))
            .await
            .expect("timed out")
            .expect("read failed");
        let out = std::env::temp_dir().join("anicat-episode-head.mkv");
        std::fs::write(&out, &buf).unwrap();
        println!("wrote {}", out.display());
        let _ = session.stop().await;
    }

    /// Live. `cargo test --lib live_remembered -- --ignored --nocapture`
    ///
    /// The persisted-release fast path end to end: a cold resolve records a
    /// winner, a second manager (a fresh process, as far as the session is
    /// concerned) is handed that winner and must play it without a search.
    /// Prints both wall-clock times; the second is the number the feature
    /// exists for, and it should be a fraction of the first.
    #[tokio::test]
    #[ignore]
    async fn live_remembered_release_skips_the_search() {
        let _ = env_logger::builder().is_test(true).try_init();
        let titles = vec!["Frieren: Beyond Journey's End".to_string(), "Sousou no Frieren".to_string()];
        let media = MediaKey::anilist(154587);
        let target = |remembered: Option<RememberedRelease>| ResolveTarget {
            media,
            episode: 1,
            titles: &titles,
            allow_episodeless: false,
            episode_count: Some(28),
            aired_episodes: Some(28),
            prefer_dub: false,
            prefer_small: false,
            browser_client: false,
            chosen_name: None,
            movie: None,
            series: None,
            sibling_titles: &[],
            entry: layout::EntryHint { kind: layout::EntryKind::Tv, season: Some(1), season_at_least: None },
            resume_fraction: None,
            remembered,
            rejected: &[],
            lacking_audio: &[],
            min_height: None,
        };

        let cold = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-remembered-cold"));
        let t0 = std::time::Instant::now();
        cold.resolve(&client(), target(None), 13370).await.expect("cold resolve failed");
        let cold_ms = t0.elapsed().as_millis();
        let winner = cold.winning_release(media, 1).await.expect("cold resolve recorded no winner");
        let _ = cold.session().await.unwrap().stop().await;

        let warm = TorrentManager::with_cache_dir(std::env::temp_dir().join("anicat-remembered-warm"));
        // Session up first, so the second number measures the fast path and
        // not DHT bootstrap; warm_up does the same in the app.
        warm.session().await.unwrap();
        let t1 = std::time::Instant::now();
        warm.resolve(&client(), target(Some(winner.clone())), 13370).await.expect("remembered resolve failed");
        let warm_ms = t1.elapsed().as_millis();
        let replayed = warm.winning_release(media, 1).await.unwrap();
        assert_eq!(replayed.name, winner.name, "remembered path played a different release");
        // Empty means the search never ran: the pool cache is only written by
        // the indexer branch.
        assert!(warm.candidate_cache.lock().await.is_empty(), "search ran despite a live remembered release");
        println!("cold={cold_ms}ms remembered={warm_ms}ms release={}", winner.name);
        let _ = warm.session().await.unwrap().stop().await;
    }

    /// Live. `cargo test --lib torrent -- --ignored --nocapture`
    ///
    /// Selection against live search results, with no swarm involved: every
    /// candidate the real search returns for each entry of a split franchise
    /// has its .torrent fetched over HTTP and its file list run through
    /// `layout::select`. A candidate is allowed to decline (that is the
    /// designed answer for a pack it cannot place), but a candidate that
    /// answers must answer with a file belonging to the entry that asked.
    ///
    /// Separate from `live_resolves_every_entry_of_a_split_franchise` on
    /// purpose: that one proves bytes flow, and so depends on swarm health;
    /// this one proves the *choice* is right and depends on nothing but Nyaa
    /// being reachable.
    #[tokio::test]
    #[ignore]
    async fn live_selects_the_right_file_for_every_entry() {
        struct Case {
            titles: &'static [&'static str],
            episode: i64,
            episode_count: Option<i64>,
            hint: layout::EntryHint,
            allow_episodeless: bool,
            expect_any: &'static [&'static str],
            reject: &'static [&'static str],
            /// The franchise's other entries, as AniList relations give them.
            siblings: &'static [&'static str],
        }
        let tv = |season: Option<u32>, at_least: Option<u32>| layout::EntryHint {
            kind: layout::EntryKind::Tv,
            season,
            season_at_least: at_least,
        };
        let extra = layout::EntryHint {
            kind: layout::EntryKind::Extra,
            season: None,
            season_at_least: None,
        };
        // What AniList's `relations` actually return for each entry — one hop,
        // and thinner than the franchise. 20678 knows the specials and the
        // season 1 OVA; the season 1 OVA knows only the two TV seasons, which
        // is why Departures cannot be recognised as a relative of it at all.
        // Modelled exactly rather than idealised: a test fed the whole
        // franchise would prove a check that production never gets to run.
        const REL_SEASON_ONE: &[&str] = &[
            "Shinmai Maou no Testament Specials",
            "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou",
        ];
        const REL_BURST: &[&str] = &[
            "Shinmai Maou no Testament Burst Specials",
            "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou",
            "Shinmai Maou no Testament Burst: Toujou Basara no Shigoku Heiwa na Nichijou",
        ];
        const REL_SPECIALS: &[&str] = &["Shinmai Maou no Testament"];
        const REL_BURST_SPECIALS: &[&str] = &["Shinmai Maou no Testament Burst"];
        const REL_DEPARTURES: &[&str] = &[
            "Shinmai Maou no Testament Departures: Maria no Hizou Eizou",
            "Shinmai Maou no Testament Burst: Toujou Basara no Shigoku Heiwa na Nichijou",
        ];
        const REL_SEASON_ONE_OVA: &[&str] = &[
            "Shinmai Maou no Testament",
            "Shinmai Maou no Testament Burst",
        ];
        // The real AniList entries: 20678 (TV, 12), 21110 (TV, 10), 21209
        // (SPECIAL, 6), 102508 (SPECIAL, 5), 100451 (OVA, 1), 21247 (OVA, 1).
        let cases = [
            Case {
                titles: &["Shinmai Maou no Testament", "The Testament of Sister New Devil"],
                episode: 1,
                episode_count: Some(12),
                hint: tv(Some(1), None),
                allow_episodeless: false,
                expect_any: &["01", "e01", "- 1 "],
                siblings: REL_SEASON_ONE,
                reject: &["burst", "s02", "season 2", "departures", "ncop", "nced"],
            },
            Case {
                titles: &["Shinmai Maou no Testament", "The Testament of Sister New Devil"],
                episode: 12,
                episode_count: Some(12),
                hint: tv(Some(1), None),
                allow_episodeless: false,
                expect_any: &["12"],
                siblings: REL_SEASON_ONE,
                reject: &["burst", "s02", "season 2", "departures"],
            },
            Case {
                titles: &["Shinmai Maou no Testament Burst", "The Testament of Sister New Devil BURST"],
                episode: 1,
                episode_count: Some(10),
                hint: tv(None, Some(2)),
                allow_episodeless: false,
                expect_any: &["burst", "s02", "season 2"],
                siblings: REL_BURST,
                reject: &["departures", "ncop", "nced", "s01", "season 1"],
            },
            Case {
                titles: &["Shinmai Maou no Testament Burst", "The Testament of Sister New Devil BURST"],
                episode: 10,
                episode_count: Some(10),
                hint: tv(None, Some(2)),
                allow_episodeless: false,
                expect_any: &["10"],
                siblings: REL_BURST,
                reject: &["departures", "s01", "season 1"],
            },
            Case {
                titles: &["Shinmai Maou no Testament Specials", "The Testament of Sister New Devil Specials"],
                episode: 1,
                episode_count: Some(6),
                hint: extra,
                allow_episodeless: false,
                expect_any: &["sp1", "sp01", "special", "s00"],
                siblings: REL_SPECIALS,
                reject: &["burst"],
            },
            Case {
                titles: &[
                    "Shinmai Maou no Testament Burst Specials",
                    "The Testament of Sister New Devil BURST Specials",
                ],
                episode: 1,
                episode_count: Some(5),
                hint: extra,
                allow_episodeless: false,
                expect_any: &["sp1", "sp01", "special", "s00"],
                siblings: REL_BURST_SPECIALS,
                reject: &[],
            },
            Case {
                titles: &["Shinmai Maou no Testament Departures", "The Testament of Sister New Devil DEPARTURES"],
                episode: 1,
                episode_count: Some(1),
                hint: extra,
                allow_episodeless: true,
                expect_any: &["departures"],
                siblings: REL_DEPARTURES,
                reject: &["ncop", "nced"],
            },
            Case {
                titles: &[
                    "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou",
                    "Shinmai Maou no Testament OVA",
                ],
                episode: 1,
                episode_count: Some(1),
                hint: extra,
                allow_episodeless: true,
                expect_any: &["ova", "oad", "e13", "hard"],
                siblings: REL_SEASON_ONE_OVA,
                reject: &["burst", "departures", "ncop", "nced"],
            },
        ];

        let http = client();
        let mut failures: Vec<String> = vec![];
        for case in cases {
            tokio::time::sleep(std::time::Duration::from_secs(3)).await;
            let titles: Vec<String> = case.titles.iter().map(|t| t.to_string()).collect();
            let alts: Vec<String> = titles.iter().map(|t| search::normalize(t)).collect();
            let siblings: Vec<String> = case.siblings.iter().map(|t| t.to_string()).collect();
            let candidates = search::find_candidates(
                &http,
                &titles,
                &siblings,
                search::ReleaseCriteria {
                    episode: case.episode,
                    allow_episodeless: case.allow_episodeless,
                    prefer_dub: false,
                    browser_client: false,
                    extras: case.hint.kind == layout::EntryKind::Extra,
                    episode_count: case.episode_count,
                    aired_episodes: case.episode_count,
                },
                tv_season(case.hint),
                search::Breadth::Full,
            )
            .await;
            println!("\n=== {} ep {} — {} candidates", titles[0], case.episode, candidates.len());
            if candidates.is_empty() {
                failures.push(format!("{} ep {}: no candidates at all", titles[0], case.episode));
                continue;
            }
            let mut answered = 0;
            for cand in candidates.iter().take(8) {
                let Some(ref url) = cand.torrent_url else { continue };
                let Ok(resp) = http.get(url).send().await else { continue };
                let Ok(bytes) = resp.bytes().await else { continue };
                let Ok(meta) = librqbit::torrent_from_bytes::<librqbit::ByteBuf>(&bytes) else {
                    continue;
                };
                let Ok(details) = meta.info.iter_file_details() else { continue };
                let files: Vec<(usize, String, u64)> = details
                    .enumerate()
                    .filter_map(|(i, d)| {
                        let path = d.filename.to_pathbuf().ok()?.to_string_lossy().to_string();
                        Some((i, path, d.len))
                    })
                    .filter(|(_, name, _)| {
                        let lower = name.to_lowercase();
                        VIDEO_EXTS.iter().any(|e| lower.ends_with(&format!(".{}", e)))
                    })
                    .collect();
                if files.is_empty() {
                    continue;
                }
                let req = layout::SelectRequest {
                    titles: &titles,
                    alts: &alts,
                    hint: case.hint,
                    episode: case.episode,
                    episode_count: case.episode_count,
                    release_name: &cand.name,
                    allow_episodeless: case.allow_episodeless,
                };
                // A single-file release is taken as-is by `try_candidate`
                // before `layout` is consulted; mirror that here.
                let chosen = if files.len() == 1 && !cand.assume_batch {
                    Ok(files[0].0)
                } else {
                    layout::select(&files, &req)
                };
                match chosen {
                    Ok(index) => {
                        let path = &files.iter().find(|(i, _, _)| *i == index).unwrap().1;
                        answered += 1;
                        println!("    {} -> {}", cand.name, path);
                        let lower = path.to_lowercase();
                        if !case.expect_any.is_empty()
                            && !case.expect_any.iter().any(|f| lower.contains(f))
                        {
                            failures.push(format!(
                                "{} ep {}: '{}' chose '{}', which carries none of {:?}",
                                titles[0], case.episode, cand.name, path, case.expect_any
                            ));
                        }
                        if let Some(bad) = case.reject.iter().find(|f| lower.contains(**f)) {
                            failures.push(format!(
                                "{} ep {}: '{}' chose '{}', which belongs to another entry ('{}')",
                                titles[0], case.episode, cand.name, path, bad
                            ));
                        }
                    }
                    Err(e) => println!("    {} -> declined ({})", cand.name, e),
                }
            }
            if answered == 0 {
                failures.push(format!(
                    "{} ep {}: every candidate declined; nothing would play",
                    titles[0], case.episode
                ));
            }
        }
        assert!(failures.is_empty(), "\n  {}", failures.join("\n  "));
    }

    /// Live. `cargo test --lib torrent -- --ignored --nocapture`
    ///
    /// The franchise-splitting case end to end, on the real network: five
    /// separate AniList entries of "The Testament of Sister New Devil" — two
    /// TV seasons, two specials collections and an OVA — each resolved
    /// through the real search and the real torrent session, asserting the
    /// file that comes back belongs to that entry and no other.
    ///
    /// Ids, titles and episode counts are the real ones. The hints are what
    /// `gather_media_info` derives for each: season 1 is known outright (no
    /// TV prequel), Burst is known only to be a sequel, and neither specials
    /// entry has a season of its own.
    #[tokio::test]
    #[ignore]
    async fn live_resolves_every_entry_of_a_split_franchise() {
        struct Case {
            media: MediaKey,
            titles: &'static [&'static str],
            episode: i64,
            episode_count: Option<i64>,
            hint: layout::EntryHint,
            allow_episodeless: bool,
            /// Lowercased fragments, one of which the chosen path must carry.
            expect_any: &'static [&'static str],
            /// Lowercased fragments the chosen path must not carry.
            reject: &'static [&'static str],
            siblings: &'static [&'static str],
        }
        /// The franchise's other entries, as AniList relations give them.
        const FRANCHISE: &[&str] = &[
            "Shinmai Maou no Testament",
            "Shinmai Maou no Testament Burst",
            "Shinmai Maou no Testament Specials",
            "Shinmai Maou no Testament Burst Specials",
            "Shinmai Maou no Testament Departures",
            "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou",
        ];
        let tv = |season: Option<u32>, at_least: Option<u32>| layout::EntryHint {
            kind: layout::EntryKind::Tv,
            season,
            season_at_least: at_least,
        };
        let extra = layout::EntryHint {
            kind: layout::EntryKind::Extra,
            season: None,
            season_at_least: None,
        };
        let cases = [
            Case {
                media: MediaKey::anilist(20678),
                titles: &["Shinmai Maou no Testament", "The Testament of Sister New Devil"],
                episode: 1,
                episode_count: Some(12),
                hint: tv(Some(1), None),
                allow_episodeless: false,
                expect_any: &["01", "e01", "- 1"],
                siblings: FRANCHISE,
                reject: &["burst", "s02", "season 2", "departures", "ncop", "nced"],
            },
            Case {
                media: MediaKey::anilist(20678),
                titles: &["Shinmai Maou no Testament", "The Testament of Sister New Devil"],
                episode: 12,
                episode_count: Some(12),
                hint: tv(Some(1), None),
                allow_episodeless: false,
                expect_any: &["12"],
                siblings: FRANCHISE,
                reject: &["burst", "s02", "season 2", "departures"],
            },
            Case {
                media: MediaKey::anilist(21110),
                titles: &["Shinmai Maou no Testament Burst", "The Testament of Sister New Devil BURST"],
                episode: 1,
                episode_count: Some(10),
                hint: tv(None, Some(2)),
                allow_episodeless: false,
                expect_any: &["burst", "s02", "season 2"],
                siblings: FRANCHISE,
                reject: &["departures", "ncop", "nced"],
            },
            Case {
                media: MediaKey::anilist(21209),
                titles: &["Shinmai Maou no Testament Specials", "The Testament of Sister New Devil Specials"],
                episode: 1,
                episode_count: Some(6),
                hint: extra,
                allow_episodeless: false,
                expect_any: &["sp1", "sp01", "special", "s00"],
                siblings: FRANCHISE,
                reject: &["burst"],
            },
            Case {
                media: MediaKey::anilist(100451),
                titles: &["Shinmai Maou no Testament Departures", "The Testament of Sister New Devil DEPARTURES"],
                episode: 1,
                episode_count: Some(1),
                hint: extra,
                allow_episodeless: true,
                expect_any: &["departures"],
                siblings: FRANCHISE,
                reject: &["ncop", "nced"],
            },
        ];

        let dir = std::env::temp_dir().join("anicat-torrent-franchise-test");
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let mut failures: Vec<String> = vec![];
        for case in cases {
            // Nyaa rate-limits, and one pass of this test fires six RSS
            // queries per case. Without a pause between them the later cases
            // come back empty and read as a matching failure that isn't one.
            tokio::time::sleep(std::time::Duration::from_secs(3)).await;
            let titles: Vec<String> = case.titles.iter().map(|t| t.to_string()).collect();
            let siblings: Vec<String> = case.siblings.iter().map(|t| t.to_string()).collect();
            let resolved = mgr
                .resolve(
                    &client(),
                    ResolveTarget {
                        media: case.media,
                        episode: case.episode,
                        titles: &titles,
                        allow_episodeless: case.allow_episodeless,
                        episode_count: case.episode_count,
                        aired_episodes: case.episode_count,
                        prefer_dub: false,
                        prefer_small: false,
                        browser_client: false,
                        chosen_name: None,
                        movie: None,
                        series: None,
                        entry: case.hint,
                        sibling_titles: &siblings,
                        resume_fraction: None,
                        remembered: None,
                        rejected: &[],
                        lacking_audio: &[],
                        min_height: None,
                    },
                    13370,
                )
                .await;
            let url = match resolved {
                Ok(url) => url,
                Err(e) => {
                    failures.push(format!("{} ep {}: resolve failed: {}", case.media, case.episode, e));
                    continue;
                }
            };
            let session = mgr.session().await.unwrap();
            let r = *mgr.resolved.lock().await.get(&(case.media, case.episode)).unwrap();
            let handle = session.get(r.torrent_id.into()).unwrap();
            let path = handle
                .with_metadata(|m| {
                    m.file_infos[r.file_id]
                        .relative_filename
                        .to_string_lossy()
                        .to_string()
                })
                .unwrap();
            println!("{} ep {} -> {}\n    ({})", case.media, case.episode, path, url);
            let lower = path.to_lowercase();
            if !case.expect_any.iter().any(|f| lower.contains(f)) {
                failures.push(format!(
                    "{} ep {}: chose '{}', which carries none of {:?}",
                    case.media, case.episode, path, case.expect_any
                ));
            }
            if let Some(bad) = case.reject.iter().find(|f| lower.contains(**f)) {
                failures.push(format!(
                    "{} ep {}: chose '{}', which belongs to another entry ('{}')",
                    case.media, case.episode, path, bad
                ));
            }
        }

        // One real read, so this proves playable bytes and not just a name.
        let session = mgr.session().await.unwrap();
        if let Some(r) = mgr.resolved.lock().await.get(&(MediaKey::anilist(20678), 1)).copied() {
            let handle = session.get(r.torrent_id.into()).unwrap();
            let mut stream = handle.stream(r.file_id).unwrap();
            let mut buf = vec![0u8; 1024 * 1024];
            tokio::time::timeout(std::time::Duration::from_secs(240), stream.read_exact(&mut buf))
                .await
                .expect("timed out reading stream")
                .expect("read failed");
            let mkv = buf[..4] == [0x1A, 0x45, 0xDF, 0xA3];
            let mp4 = &buf[4..8] == b"ftyp";
            assert!(mkv || mp4, "not an mkv or mp4 header: {:02X?}", &buf[..12]);
        }
        let _ = session.stop().await;
        let _ = std::fs::remove_dir_all(&dir);
        assert!(failures.is_empty(), "wrong file chosen:\n  {}", failures.join("\n  "));
    }

    /// Live. `cargo test --lib torrent -- --ignored --nocapture`
    ///
    /// Walk three episodes of one batch and watch what stays selected. The
    /// selection used to be a union that never shrank, so this grew to three
    /// files here and to a whole season pack over an evening -- every one of
    /// them fetched at full speed, long after playback had moved on.
    ///
    /// Drives `try_candidate` rather than `resolve`, because `resolve` races
    /// its top candidates and a single-episode release always prebuffers
    /// faster than a 28-file batch. That race is right for playback and wrong
    /// for this test: it never lets the batch path run.
    #[tokio::test]
    #[ignore]
    async fn live_selection_stays_bounded_across_episodes() {
        let dir = std::env::temp_dir().join("anicat-torrent-selection-test");
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let titles = vec!["Sousou no Frieren".to_string()];
        let http = client();
        let candidates = search::find_candidates(
            &http,
            &titles,
            &[],
            search::ReleaseCriteria {
                episode: 1,
                allow_episodeless: false,
                prefer_dub: false,
                browser_client: false,
                extras: false,
                episode_count: Some(28),
                aired_episodes: Some(28),
            },
            None,
            search::Breadth::Full,
        )
        .await;
        let batch = candidates
            .iter()
            .find(|c| c.name.contains("01-28"))
            .expect("no whole-season batch among the candidates");
        println!("batch: {}", batch.name);

        let session = mgr.session().await.unwrap();
        let alts: Vec<String> = titles.iter().map(|t| search::normalize(t)).collect();
        let mut file_ids = vec![];
        let mut torrent_id = 0usize;
        for episode in 1..=3 {
            let ctx = CandidateContext {
                titles: &titles,
                alts: &alts,
                hint: layout::EntryHint {
                    kind: layout::EntryKind::Tv,
                    season: Some(1),
                    season_at_least: None,
                },
                episode,
                episode_count: Some(28),
                allow_episodeless: false,
                progress_key: (MediaKey::anilist(1), episode),
                resume_fraction: None,
                prefer_dub: false,
                others_remain: false,
            };
            let resolved = mgr
                .try_candidate(&http, &session, batch, &ctx, &std::sync::Mutex::new(None))
                .await
                .unwrap_or_else(|e| panic!("episode {} failed: {}", episode, e));
            torrent_id = resolved.torrent_id;
            let handle = session.get(resolved.torrent_id.into()).unwrap();
            let mut selected: Vec<usize> = handle.only_files().unwrap_or_default().into_iter().collect();
            selected.sort_unstable();
            println!("episode {} -> file {}, selected {:?}", episode, resolved.file_id, selected);
            assert!(
                selected.contains(&resolved.file_id),
                "episode {} is not among the files it selected: {:?}",
                episode, selected
            );
            assert!(
                selected.len() <= SELECTED_FILES_KEPT,
                "episode {} left {} files selected: {:?}",
                episode, selected.len(), selected
            );

            // The episode before this one stays selected -- that is what keeps
            // a preloaded next episode from stealing the pieces mpv is
            // currently reading.
            if let Some(previous) = file_ids.last() {
                assert!(
                    selected.contains(previous),
                    "the episode still playing was dropped: {:?}",
                    selected
                );
            }
            file_ids.push(resolved.file_id);
        }
        assert_ne!(file_ids[0], file_ids[2], "three episodes resolved to one file");

        let handle = session.get(torrent_id.into()).unwrap();
        let selected = handle.only_files().unwrap_or_default();
        assert!(
            !selected.contains(&file_ids[0]),
            "the first episode is still selected after two more: {:?}",
            selected
        );

        let _ = session.stop().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    // Live network + torrent test: resolve an episode and stream real bytes.
    //
    // If this fails instantly with "torrent session init failed: error
    // initializing persistent DHT", the stored DHT state is unusable rather
    // than anything here being wrong — `session()` now falls back to a
    // non-persistent DHT for exactly that case, so seeing it fail here means
    // the fallback regressed.
    #[tokio::test]
    #[ignore]
    async fn live_resolve_and_stream() {
        let dir = std::env::temp_dir().join("anicat-torrent-test");
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let titles = vec!["Sousou no Frieren".to_string()];
        let url = mgr
            .resolve(
                &client(),
                ResolveTarget {
                    media: MediaKey::anilist(154587),
                    episode: 1,
                    titles: &titles,
                    allow_episodeless: false,
                    episode_count: Some(28),
                    aired_episodes: Some(28),
                    browser_client: false,
                    prefer_dub: false,
                    prefer_small: false,
                    chosen_name: None,
                    movie: None,
                    series: None,
                    sibling_titles: &[],
                    entry: layout::EntryHint {
                        kind: layout::EntryKind::Tv,
                        season: Some(1),
                        season_at_least: None,
                    },
                resume_fraction: None,
                remembered: None,
                rejected: &[],
                lacking_audio: &[],
                min_height: None,
                },
                13370,
            )
            .await
            .expect("resolve failed");
        println!("stream url: {}", url);

        // Pull the first 2 MB through the same librqbit stream the HTTP
        // handler uses, including a seek.
        let session = mgr.session().await.unwrap();
        let resolved = *mgr.resolved.lock().await.get(&(MediaKey::anilist(154587), 1)).unwrap();
        let handle = session.get(resolved.torrent_id.into()).unwrap();
        let mut stream = handle.stream(resolved.file_id).unwrap();
        let mut buf = vec![0u8; 2 * 1024 * 1024];
        tokio::time::timeout(std::time::Duration::from_secs(180), stream.read_exact(&mut buf))
            .await
            .expect("timed out reading stream")
            .expect("read failed");
        // Matroska magic: 1A 45 DF A3
        assert_eq!(&buf[..4], &[0x1A, 0x45, 0xDF, 0xA3], "not an mkv header");
        stream.seek(std::io::SeekFrom::Start(1024)).await.unwrap();

        let _ = session.stop().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Live. `cargo test --lib torrent -- --ignored`
    ///
    /// The film counterpart of `live_resolve_and_stream`: proves the whole
    /// cinema path down to real bytes — apibay search, year matching, magnet,
    /// librqbit session, and the file the range endpoint would serve. mpv is
    /// not involved, so this is the strongest check available without a
    /// window on screen.
    #[tokio::test]
    #[ignore]
    async fn live_resolve_and_stream_a_film() {
        let dir = std::env::temp_dir().join("anicat-torrent-film-test");
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let titles = vec!["Dune".to_string()];
        // A cinema id, as the playback path would pass it.
        let media = MediaKey::tmdb_movie(438631);
        let url = mgr
            .resolve(
                &client(),
                ResolveTarget {
                    media,
                    episode: 1,
                    titles: &titles,
                    allow_episodeless: true,
                    episode_count: Some(1),
                    aired_episodes: Some(1),
                    browser_client: false,
                    prefer_dub: false,
                    prefer_small: false,
                    chosen_name: None,
                    movie: Some(cinema::MovieCriteria { year: Some(2021), browser_client: false }),
                    series: None,
                    sibling_titles: &[],
                    entry: layout::EntryHint { kind: layout::EntryKind::Movie, ..Default::default() },
                    resume_fraction: None,
                    remembered: None,
                    rejected: &[],
                    lacking_audio: &[],
                    min_height: None,
                },
                13370,
            )
            .await
            .expect("resolve failed");
        println!("film stream url: {}", url);

        let session = mgr.session().await.unwrap();
        let resolved = *mgr.resolved.lock().await.get(&(media, 1)).unwrap();
        let handle = session.get(resolved.torrent_id.into()).unwrap();
        let mut stream = handle.stream(resolved.file_id).unwrap();
        let mut buf = vec![0u8; 1024 * 1024];
        tokio::time::timeout(std::time::Duration::from_secs(240), stream.read_exact(&mut buf))
            .await
            .expect("timed out reading stream")
            .expect("read failed");
        // Films ship as mkv or mp4; accept either container rather than
        // pinning the test to whichever release happens to win today.
        let mkv = buf[..4] == [0x1A, 0x45, 0xDF, 0xA3];
        let mp4 = &buf[4..8] == b"ftyp";
        assert!(mkv || mp4, "not an mkv or mp4 header: {:02X?}", &buf[..12]);

        let _ = session.stop().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Live. `cargo test --lib torrent -- --ignored`
    ///
    /// The series counterpart: Knaben search, SxxEyy matching, magnet,
    /// session, and real bytes off the stream the range endpoint serves.
    #[tokio::test]
    #[ignore]
    async fn live_resolve_and_stream_an_episode() {
        // These tests are the only way to see the `[resolve]` stage timings
        // without running the whole app; nothing else here initializes a
        // logger, so `--nocapture` would otherwise print none of them.
        let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
            .try_init();
        let dir = std::env::temp_dir().join("anicat-torrent-series-test");
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let titles = vec!["Silo".to_string()];
        let media = MediaKey::tmdb_tv(125988);
        let url = mgr
            .resolve(
                &client(),
                ResolveTarget {
                    media,
                    // Absolute numbering: episode 1 is S01E01 here.
                    episode: 1,
                    titles: &titles,
                    allow_episodeless: false,
                    episode_count: None,
                    aired_episodes: None,
                    browser_client: false,
                    prefer_dub: false,
                    prefer_small: false,
                    chosen_name: None,
                    movie: None,
                    series: Some(series::EpisodeCriteria {
                        season: 1,
                        episode: 1,
                        browser_client: false,
                        year: None,
                    }),
                    entry: Default::default(),
                    sibling_titles: &[],
                    resume_fraction: None,
                    remembered: None,
                    rejected: &[],
                    lacking_audio: &[],
                    min_height: None,
                },
                13370,
            )
            .await
            .expect("resolve failed");
        println!("episode stream url: {}", url);

        let session = mgr.session().await.unwrap();
        let resolved = *mgr.resolved.lock().await.get(&(media, 1)).unwrap();
        let handle = session.get(resolved.torrent_id.into()).unwrap();
        let mut stream = handle.stream(resolved.file_id).unwrap();
        let mut buf = vec![0u8; 1024 * 1024];
        tokio::time::timeout(std::time::Duration::from_secs(240), stream.read_exact(&mut buf))
            .await
            .expect("timed out reading stream")
            .expect("read failed");
        let mkv = buf[..4] == [0x1A, 0x45, 0xDF, 0xA3];
        let mp4 = &buf[4..8] == b"ftyp";
        assert!(mkv || mp4, "not an mkv or mp4 header: {:02X?}", &buf[..12]);

        let _ = session.stop().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Live. `cargo test --lib torrent::tests::live_chivalry -- --ignored --nocapture`
    ///
    /// A stopwatch on the whole nyaa path for one ordinary, finished,
    /// single-cour show — the common case, not the pathological one the other
    /// live tests are built from. `live_resolve_and_stream` proves Frieren
    /// *works*; this one asks how long an average play actually takes, from a
    /// cold cache, with the stage log printing what the time was spent on.
    /// The second `resolve` is the warm in-app path (the `resolved` map hit),
    /// which is what a rewatch or a next-episode press really costs.
    #[tokio::test]
    #[ignore]
    async fn live_chivalry_of_a_failed_knight_resolves_quickly() {
        // These tests are the only way to see the `[resolve]` stage timings
        // without running the whole app; nothing else here initializes a
        // logger, so `--nocapture` would otherwise print none of them.
        let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
            .try_init();
        let dir = std::env::temp_dir().join("anicat-torrent-chivalry-test");
        // Wipe up front as well as at the end: a panic or timeout in an
        // earlier run skips the teardown, and pieces left on disk would make
        // the next "cold" measurement quietly warm.
        let _ = std::fs::remove_dir_all(&dir);
        let mgr = TorrentManager::with_cache_dir(dir.clone());
        let titles = vec![
            "Rakudai Kishi no Cavalry".to_string(),
            "Chivalry of a Failed Knight".to_string(),
        ];
        const EPISODE: i64 = 4;
        let target = || ResolveTarget {
            media: MediaKey::anilist(20977),
            episode: EPISODE,
            titles: &titles,
            allow_episodeless: false,
            episode_count: Some(12),
            aired_episodes: Some(12),
            browser_client: false,
            prefer_dub: false,
            prefer_small: false,
            chosen_name: None,
            movie: None,
            series: None,
            sibling_titles: &[],
            entry: layout::EntryHint {
                kind: layout::EntryKind::Tv,
                season: Some(1),
                season_at_least: None,
            },
                resume_fraction: None,
                remembered: None,
                rejected: &[],
                lacking_audio: &[],
                min_height: None,
        };

        let cold_started = std::time::Instant::now();
        let url = tokio::time::timeout(
            std::time::Duration::from_secs(300),
            mgr.resolve(&client(), target(), 13370),
        )
        .await
        .expect("resolve timed out after 300s")
        .expect("resolve failed");
        let cold_ms = cold_started.elapsed().as_millis();

        // The warm path: same episode again, served out of `resolved`.
        let warm_started = std::time::Instant::now();
        let warm_url = mgr
            .resolve(&client(), target(), 13370)
            .await
            .expect("warm resolve failed");
        let warm_ms = warm_started.elapsed().as_millis();
        assert_eq!(url, warm_url, "the warm resolve returned a different stream");

        println!(
            "chivalry ep{}: cold resolve {}ms, warm resolve {}ms -> {}",
            EPISODE, cold_ms, warm_ms, url
        );

        // The file behind the url has to be this episode, not merely something
        // that played — a fast resolve onto the wrong file is not a win.
        let resolved = *mgr.resolved.lock().await.get(&(MediaKey::anilist(20977), EPISODE)).unwrap();
        let session = mgr.session().await.unwrap();
        let handle = session.get(resolved.torrent_id.into()).unwrap();
        let picked = handle
            .metadata
            .load()
            .as_ref()
            .and_then(|m| m.file_infos.get(resolved.file_id).map(|f| f.relative_filename.display().to_string()))
            .unwrap_or_default();
        println!("chivalry ep{}: picked file '{}'", EPISODE, picked);
        assert!(
            search::filename_matches_episode(&picked, EPISODE),
            "picked file is not episode {}: {}",
            EPISODE,
            picked
        );

        let _ = session.stop().await;
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The titles AniList carries for the fourth cour of Bleach: Thousand-Year
    /// Blood War (id 185874, 10 episodes, still airing). Shared by the live
    /// test below.
    fn bleach_calamity_titles() -> Vec<String> {
        vec![
            "BLEACH: Sennen Kessen-hen - Kashin-tan".to_string(),
            "BLEACH: Thousand-Year Blood War - The Calamity".to_string(),
            "BLEACH: Thousand-Year Blood War Part 4".to_string(),
            "BLEACH: Thousand-Year Blood War The Final Season".to_string(),
            "BLEACH TYBW".to_string(),
        ]
    }

    /// Live. `cargo test --lib torrent::tests::live_bleach -- --ignored --nocapture`
    ///
    /// "Can't find ep 1 for Bleach the Calamity". Every group numbers this
    /// cour by the franchise (41-50) rather than from 1, so the per-episode
    /// queries ask for an episode nothing on Nyaa is named after. Before the
    /// fix: one candidate, an untagged AV1 three-episode pack at score 380
    /// that `layout` then refuses. After: six, all naming episode 41, best at
    /// 381 seeders. Dumps the raw probe so the failure stays visible.
    ///
    /// `aired` is read off the live feed rather than hard-coded: AniList said
    /// 7 of 10 on 2026-09-07 and this cour is still airing, so a constant here
    /// would rot within the week. That is exactly the number the app takes
    /// from `nextAiringEpisode`.
    #[tokio::test]
    #[ignore]
    async fn live_bleach_tybw_fourth_cour_finds_its_first_episode() {
        let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
            .try_init();
        let titles = bleach_calamity_titles();

        // What the indexes actually hold for this entry, before any episode
        // filtering: the raw RSS for the episodeless query, with the matcher's
        // verdict and the episode each name states. This is the evidence the
        // fix runs on, so it is printed whether the assertions pass or not.
        let alts: Vec<String> = titles.iter().map(|t| search::normalize(t)).collect();
        let mut seen: Vec<i64> = vec![];
        for title in ["BLEACH Sennen Kessen-hen - Kashin-tan", "BLEACH Thousand-Year Blood War - The Calamity"] {
            let url = format!(
                "https://nyaa.si/?page=rss&c=1_2&f=0&s=seeders&o=desc&q={}%201080p",
                search::urlencoding_encode(title)
            );
            let body = client().get(&url).send().await.unwrap().text().await.unwrap();
            let item_re = regex_lite::Regex::new(r"(?s)<item>.*?<title>(.*?)</title>").unwrap();
            let norm = search::normalize(title);
            println!("--- probe '{}' ---", title);
            for c in item_re.captures_iter(&body) {
                let name = c[1].trim().to_string();
                let matched = search::title_matches_with_alts(&norm, &name, &alts);
                let ep = search::filename_episode(&name);
                println!("  match={} ep={:?} {}", matched, ep, name);
                if let (true, Some(e)) = (matched, ep) {
                    seen.push(e);
                }
            }
        }
        seen.sort_unstable();
        seen.dedup();
        println!("released episode numbers: {:?}", seen);
        assert!(seen.len() >= 2, "nyaa returned no numbered releases for this cour");
        let first = seen[0];
        assert_eq!(
            seen.last().unwrap() - first + 1,
            seen.len() as i64,
            "the released run has a hole in it; the fix refuses this and so does the assertion"
        );

        let criteria = search::ReleaseCriteria {
            episode: 1,
            allow_episodeless: false,
            prefer_dub: false,
            browser_client: false,
            extras: false,
            // AniList id 185874: ten episodes announced. `aired` is taken from
            // the run above rather than pinned, since the cour is still airing
            // and a constant would rot within the week -- it is the same
            // number the app reads out of `nextAiringEpisode`.
            episode_count: Some(10),
            aired_episodes: Some(seen.len() as i64),
        };
        let cands = search::find_candidates(&client(), &titles, &[], criteria, None, search::Breadth::Full).await;
        println!("candidates for episode 1: {}", cands.len());
        for c in cands.iter().take(10) {
            println!("  score {:5} seeders {:5} batch={} {}", c.score, c.seeders, c.assume_batch, c.name);
        }
        assert!(!cands.is_empty(), "no candidates for episode 1 of the fourth cour");
        let best = &cands[0];
        // Episode 1 of this entry is the first absolute number the groups use
        // (41 on 2026-09-07). A release naming any other one is the wrong
        // episode, which is worse than none.
        assert!(
            search::filename_matches_episode(&best.name, first),
            "best candidate is not the cour's first episode ({}): {}",
            first,
            best.name
        );
    }

    #[test]
    fn episode_parsing() {
        use search::filename_matches_episode;
        assert!(filename_matches_episode("[SubsPlease] Sousou no Frieren - 05 (1080p) [ABCD1234].mkv", 5));
        assert!(filename_matches_episode("Show S01E12 1080p WEBRip.mkv", 12));
        assert!(!filename_matches_episode("[SubsPlease] Sousou no Frieren - 05 (1080p).mkv", 6));
        // resolution/codec noise must not read as an episode
        assert!(!filename_matches_episode("Show (BD 1080p HEVC x265 10bit).mkv", 1080));
    }

    #[tokio::test]
    async fn a_halted_manager_refuses_torrents_until_allowed() {
        let mgr = TorrentManager::new();
        assert!(mgr.check_allowed().is_ok());
        mgr.halt_all().await;
        assert!(mgr.check_allowed().is_err());
        mgr.allow();
        assert!(mgr.check_allowed().is_ok());
    }
}
