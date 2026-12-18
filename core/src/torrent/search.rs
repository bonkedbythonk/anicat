//! Torrent candidate search: SubsPlease's JSON API first (curated, always
//! 1080p softsub simulcasts), then Nyaa's RSS feed (English-translated
//! category) for everything SubsPlease doesn't cover — batches, older shows,
//! dual-audio releases.

use serde_json::Value;

#[derive(Debug, Clone)]
pub struct Candidate {
    pub name: String,
    /// Magnet link (SubsPlease API) — used when `torrent_url` is absent.
    pub magnet: Option<String>,
    /// Direct .torrent download URL (Nyaa) — preferred: metadata is instant,
    /// no DHT round-trip.
    pub torrent_url: Option<String>,
    pub seeders: u64,
    pub score: i64,
    /// The release name carries no episode number or range at all, and it was
    /// accepted on the assumption that it is a complete-series batch — which is
    /// how most back-catalog BD releases are named ("[Sokudo] Toradora!
    /// [1080p BD AV1][dual audio]" covers all 25 episodes and says so nowhere).
    ///
    /// The assumption is verified later rather than trusted: `try_candidate`
    /// requires a file inside the torrent whose *filename* carries the wanted
    /// episode before it will play one of these, so an untagged single-episode
    /// release can't be mistaken for a batch and played as the wrong episode.
    pub assume_batch: bool,
    /// False where the index reports no swarm and `seeders` is a stand-in
    /// (SubsPlease's API, SeaDex). The ranking still needs a number; the release picker must
    /// not print "50 seeders" for a count nobody measured.
    pub seeders_known: bool,
    /// Total size of the torrent in bytes, where the index lists it (Nyaa,
    /// Knaben, apibay). Shown in the release picker; nothing
    /// ranks on it.
    pub size_bytes: Option<u64>,
}

/// Nyaa writes sizes as "6.6 GiB", "700.0 MiB", "1.2 TiB" (binary units, one
/// decimal). `None` for anything else rather than a guess.
pub(crate) fn parse_size(text: &str) -> Option<u64> {
    let mut parts = text.split_whitespace();
    let value: f64 = parts.next()?.parse().ok()?;
    let unit = match parts.next()? {
        "B" | "Bytes" => 1.0,
        "KiB" => 1024.0,
        "MiB" => 1024.0 * 1024.0,
        "GiB" => 1024.0 * 1024.0 * 1024.0,
        "TiB" => 1024.0 * 1024.0 * 1024.0 * 1024.0,
        _ => return None,
    };
    if !value.is_finite() || value < 0.0 {
        return None;
    }
    Some((value * unit).round() as u64)
}

/// Standard open trackers appended to infohash-only magnets so peers are
/// found even before DHT bootstraps.
pub(crate) const TRACKERS: &[&str] = &[
    "http://nyaa.tracker.wf:7777/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://exodus.desync.com:6969/announce",
    "udp://tracker.torrent.eu.org:451/announce",
];

/// Per-request deadline for an index query (SubsPlease, Nyaa, SeaDex). The
/// shared client carries only a connect timeout, so a host that accepted the
/// connection and then went quiet held the whole search wave, and every
/// resolve behind it, until the kernel gave up on its own.
pub(crate) const INDEX_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// A title as it should be typed into Nyaa's search box: punctuation dropped,
/// words and separators kept.
///
/// Unlike `normalize`, this preserves case and internal hyphens — the query is
/// read by Nyaa's search engine, not by our matcher, and the hyphen carries
/// meaning in the "Title - 05" episode convention.
fn search_query_form(title: &str) -> String {
    title
        .chars()
        .map(|c| if c.is_alphanumeric() || c == '-' { c } else { ' ' })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// The part of a title before its subtitle, when there is one.
///
/// AniList carries the full official title — "Rich Girl Caretaker: I'm Secretly
/// the Caregiver of the Most Popular Girl in This Rich Kid School", 95
/// characters — while release groups name the file after the short form.
/// Nyaa's search ANDs its terms, so querying the full title returns literally
/// nothing: 0 results against 34 for "Rich Girl Caretaker". Splitting on the
/// colon is conservative on purpose; it is where AniList puts the boundary, and
/// it leaves titles that merely contain punctuation ("Fate/stay night") alone.
///
/// `None` when there is no subtitle, when the short form would be a single
/// token (too weak a query to be worth a round-trip), or when the subtitle is
/// short enough to be a sequel or arc identifier rather than a descriptive
/// tail. That last one is the load-bearing condition: a colon separates two
/// very different things, and dropping the wrong one hands back the wrong
/// season.
///
///   "Kaguya-sama wa Kokurasetai: Ultra Romantic"  -> season 3, kept by groups
///   "Kimetsu no Yaiba: Yuukaku-hen"               -> an arc, kept by groups
///   "Sword Art Online: Alicization"               -> a cour, kept by groups
///
/// Truncating those produces a query that matches the *first* season, which
/// has an episode 6 as well, so nothing downstream catches it -- measured live,
/// `Kaguya-sama wa Kokurasetai - 06` (season 1) outranked the Ultra Romantic
/// release the query was actually for. Every one of those identifiers is one to
/// three words, while the descriptive light-novel tails groups do drop run to a
/// dozen and up, so the length of the subtitle separates them cleanly.
const MIN_DROPPABLE_SUBTITLE_WORDS: usize = 6;

pub(crate) fn short_title(title: &str) -> Option<String> {
    let (head, subtitle) = title.split_once(':')?;
    let head = head.trim();
    if head.split_whitespace().count() < 2 {
        return None;
    }
    if subtitle.split_whitespace().count() < MIN_DROPPABLE_SUBTITLE_WORDS {
        return None;
    }
    Some(head.to_string())
}

/// Whether a (normalized) release name actually carries an English dub
/// track, judged from the name itself rather than from what the caller
/// asked for. Used both to score `prefer_dub` matches and to label
/// candidates so a sub-only release never gets tagged "dub" just because
/// dub was the requested preference.
pub fn is_dub_release(name_norm: &str) -> bool {
    // A Director's Cut is a re-edit with no English recording to go with it:
    // "[Anime Time] Date A Live (Season 01+02+03+04 ...) (Director's Cut) [Dual
    // Audio]" says in its own description that seasons 1 and 2 are Japanese
    // only (ffprobe on its episode 3: one track, jpn), while the same uploader's
    // plain pack has English for all four. The label is the pack's, not the
    // season's, so a cut is not offered as a dub; `find_candidates` refunds the
    // penalty when nothing else is, so a cut is still played if it is all there is.
    if is_directors_cut(name_norm) {
        return false;
    }
    name_norm.contains("dual audio")
        || name_norm.contains("english dub")
        || name_norm.contains(" eng dub")
        || name_norm.contains(" dub ")
        || name_norm.ends_with(" dub")
        || name_norm.contains("dubbed")
}

/// "Director's Cut" in a normalized name: the apostrophe has become a space.
pub fn is_directors_cut(name_norm: &str) -> bool {
    name_norm.contains("director s cut") || name_norm.contains("directors cut")
}

/// How far a dub outranks the same show's subs when a dub was asked for.
const DUB_BONUS: i64 = 350;
/// How far every non-dub release sinks when a dub was asked for *and one
/// exists* -- see `find_candidates`, which refunds this when none does.
const NON_DUB_PENALTY: i64 = 500;
/// How far an English-audio-only release sinks when subs were asked for.
/// Larger than the pair above because this one is not a preference between
/// two ways of watching: the wrong one is unwatchable for the viewer who
/// picked subs, so it should surface only when nothing else matched at all.
const DUB_ONLY_PENALTY: i64 = 1000;

/// A release carrying an English audio track and *nothing else* -- dual-audio
/// and multi-audio releases are excluded, since they still contain the
/// Japanese track a sub viewer wants.
pub fn is_dub_only_release(name_norm: &str) -> bool {
    (name_norm.contains("english dub")
        || name_norm.contains(" eng dub")
        || name_norm.contains(" dub ")
        || name_norm.ends_with(" dub")
        || name_norm.contains("dubbed"))
        && !name_norm.contains("dual audio")
        && !name_norm.contains("multi audio")
        && !name_norm.contains("multiple subtitle")
}

pub fn normalize(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { ' ' })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Season-naming variants so "2nd Season" (AniList) still matches "S2"
/// (SubsPlease/most release groups) and vice versa.
fn title_variants(title: &str) -> Vec<String> {
    let mut out = vec![title.to_string()];
    let lower = title.to_lowercase();
    for n in 1..=9u32 {
        for pat in [
            format!("{}nd season", n),
            format!("{}rd season", n),
            format!("{}th season", n),
            format!("{}st season", n),
            format!("season {}", n),
        ] {
            if let Some(pos) = lower.find(&pat) {
                let mut v = title.to_string();
                v.replace_range(pos..pos + pat.len(), &format!("S{}", n));
                out.push(v);
            }
        }
    }
    out
}

/// Split a release name into the chunks release groups actually separate with
/// punctuation: `[group]`, `(notes)`, `alt | title`, `Title - 05`, `A + B`.
///
/// Matching has to happen per-chunk. A release name is not one string of words
/// — it is a title next to a group tag, an episode number, a resolution, and
/// often a second title in another language. Flattening all of that into one
/// token bag (which is what `normalize` alone does) is why a query for
/// "Monster" matched "Re Monster", "Pocket Monsters", "S-Rank Monster no
/// Behemoth" and "Monogatari Series - Off & Monster Season": the word is
/// present in each, just not as the show's name.
fn segments(name: &str, alts: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for part in name.split(['[', ']', '(', ')', '|', '+', '~']) {
        let chunks: Vec<String> = part.split(" - ").map(normalize).filter(|s| !s.is_empty()).collect();
        // " - " separates a title from its episode number, but release groups
        // also use it *inside* a title: "Sword Art Online - Alicization - War
        // of Underworld - 06". Splitting blindly on it produced both halves of
        // one bug. The correct release for a query was missed, because the
        // title it was looking for ("Sword Art Online Alicization") existed
        // only as two adjacent chunks and never as a segment. And a *longer*
        // titled entry was accepted, because "Sword Art Online Alicization" was
        // a whole segment of the War of Underworld release — a different
        // AniList entry, a different cour, with an episode 6 of its own. Same
        // shape for "Kimetsu no Yaiba", which matched both the Yuukaku-hen and
        // the Hashira Geiko-hen arcs.
        //
        // So rejoin the leading chunks that are title material into the one
        // segment the title actually is, and keep the rest as they were. The
        // query then has to account for the whole title, not a prefix of it
        // that happens to land on a dash.
        //
        // Except when the chunk is one of *this media's own* other titles.
        // "[35mm] Koe no Katachi - A Silent Voice" uses the same separator for
        // an alias rather than a continuation, and no property of the text
        // tells the two apart — "A Silent Voice" and "War of Underworld" are
        // both plain title-shaped phrases after a dash. What tells them apart
        // is AniList: the first is this entry's English title, the second
        // belongs to a different entry. So the alias stays its own segment and
        // keeps matching, while an unrecognised continuation is joined.
        let title_len = chunks
            .iter()
            .enumerate()
            .take_while(|(i, c)| is_title_material(c) && (*i == 0 || !alts.iter().any(|a| a == *c)))
            .count();
        if title_len > 1 {
            out.push(chunks[..title_len].join(" "));
            out.extend(chunks[title_len..].iter().cloned());
        } else {
            out.extend(chunks);
        }
    }
    out
}

/// Could this dash-separated chunk be part of the show's name, rather than the
/// episode number, season or format tags that follow it?
///
/// Resolution and codec tags live inside brackets in every naming convention in
/// circulation, so by the time a chunk reaches here the realistic alternatives
/// to "more title" are an episode number, a season, or nothing but noise words.
fn is_title_material(chunk: &str) -> bool {
    let tokens: Vec<&str> = chunk.split(' ').filter(|t| !t.is_empty()).collect();
    if tokens.is_empty() {
        return false;
    }
    if is_pure_season_segment(chunk) {
        return false;
    }
    let first = tokens[0];
    if is_episode_marker(first) || first.chars().all(|c| c.is_ascii_digit()) || is_revised_number(first) {
        return false;
    }
    // Resolution reaches here on the rare unbracketed name.
    if first.len() >= 4 && first.ends_with('p') && first[..first.len() - 1].chars().all(|c| c.is_ascii_digit()) {
        return false;
    }
    tokens.iter().any(|t| !is_ignorable_suffix_token(t))
}

/// "02v2": an episode number with the release's revision glued on. Without
/// this the dash chunk `02v2` counted as more title, was joined onto the
/// show's name, and the whole segment then failed the suffix rule -- every
/// `v2` file of SubsPlease's Genjitsu Shugi Yuusha batch read as not naming
/// the show, so layout kept only the ten files without a revision and
/// refused episode 2.
fn is_revised_number(t: &str) -> bool {
    match t.split_once('v') {
        Some((n, rev)) => {
            !n.is_empty()
                && !rev.is_empty()
                && n.chars().all(|c| c.is_ascii_digit())
                && rev.chars().all(|c| c.is_ascii_digit())
        }
        None => false,
    }
}

/// Tokens that may trail a title without changing which show it is: season and
/// part markers, extras, format and source tags.
///
/// Being generous here is safe. The prefix requirement in `segment_matches` is
/// what rejects an unrelated show, and it does so on the *leading* tokens — a
/// wrong show never fails only on its suffix.
fn is_ignorable_suffix_token(t: &str) -> bool {
    const WORDS: &[&str] = &[
        "s", "season", "seasons", "cour", "part", "pt", "final",
        "ova", "ovas", "oad", "oads", "ona", "onas", "sp", "special", "specials",
        "extra", "extras", "movie", "movies", "film", "gekijouban", "the",
        "short", "shorts", "complete", "series", "collection", "batch", "tv", "bd", "bdrip", "bluray",
        "remastered", "uncensored", "dual", "audio", "multi", "subs", "subbed", "dubbed",
        // Container, codec and source tags. Present for the same reason the
        // format words above are: they trail a title in filenames written
        // without brackets ("Show - OAD_BD720p_10bit.mkv"), where `segments`
        // has no punctuation to split on and so hands the whole tail over as
        // part of the title.
        "mkv", "mp4", "avi", "webm", "m4v", "web", "dl", "webrip", "webdl", "hdtv", "dvd", "dvdrip",
        "x264", "x265", "h264", "h265", "hevc", "avc", "av1", "hi10", "hi10p",
        "flac", "aac", "ac3", "eac3", "opus", "ddp", "truehd", "raw", "eng", "engsub",
    ];
    // Bare numbers and "s01"-style markers: part of how a season is written,
    // never part of which show it is.
    if t.chars().all(|c| c.is_ascii_digit())
        || (t.starts_with('s') && t.len() <= 3 && t[1..].chars().all(|c| c.is_ascii_digit()))
        || WORDS.contains(&t)
    {
        return true;
    }
    // A resolution, with or without a source glued to the front of it:
    // "1080p", "bd720p". Bracketed in most naming conventions, bare in the
    // underscore-separated ones.
    let resolution = |t: &str| {
        t.len() >= 4
            && t.ends_with('p')
            && t[..t.len() - 1].chars().all(|c| c.is_ascii_digit())
    };
    if resolution(t) {
        return true;
    }
    for prefix in ["bd", "hd", "sd"] {
        if let Some(rest) = t.strip_prefix(prefix) {
            if resolution(rest) {
                return true;
            }
        }
    }
    // Bit depth: "10bit", "8bit".
    if let Some(depth) = t.strip_suffix("bit") {
        if !depth.is_empty() && depth.chars().all(|c| c.is_ascii_digit()) {
            return true;
        }
    }
    false
}

/// Does one segment name the queried show? The query must be the segment's
/// complete leading token run, and whatever follows must be season/format
/// noise.
///
/// Anchoring at the start is the whole point: "Re Monster" and "Pocket
/// Monsters" contain "monster" but do not *begin* with it, while every genuine
/// match in the wild does — including the ones that put an alternate title
/// first, since that alternate lands in its own segment.
fn segment_matches(query_norm: &str, segment_norm: &str) -> bool {
    // Compare the titles with their season markers removed, and let
    // `season_of` reconcile the seasons separately. The two sides spell the
    // same season differently — AniList's "Mob Psycho 100 II" against a
    // release's "Mob Psycho 100 S2" — so leaving the marker in the tokens
    // being prefix-compared makes those two look like different shows.
    let query_base = strip_season_marker(query_norm);
    let segment_base = strip_season_marker(segment_norm);
    let q: Vec<&str> = query_base.split(' ').filter(|t| !t.is_empty()).collect();
    let mut s: Vec<&str> = segment_base.split(' ').filter(|t| !t.is_empty()).collect();
    // A title never resumes after its episode number, so everything from the
    // first episode marker on is release metadata by definition.
    //
    // This is what makes the `Title S01E06 1080p CR WEB-DL AAC2.0 H.264` naming
    // convention matchable at all. Groups using it write no separator between
    // the title and the tags, so the whole thing arrives as one segment and the
    // suffix rule below sees "s01e06", "cr", "web", "dl" — none of them
    // ignorable, so the release was rejected outright. The " - " convention was
    // unaffected because `segments` had already split the tags off, which is
    // why this only ever failed for some shows.
    //
    // It cannot loosen the prefix guard: a wrong show fails on the title tokens
    // sitting *before* the episode marker ("Monster" against "Monster Hunter
    // S01E06" still rejects on "hunter").
    if let Some(cut) = s.iter().position(|t| is_episode_marker(t)) {
        s.truncate(cut);
    }
    // The title is compared with the spaces between its words taken out, and
    // must end on a word boundary of the segment. A dash inside a romanized
    // word splits it for `normalize`: Erai-raws writes "Tenkou-saki no Seiso",
    // AniList "Tenkousaki no Seiso", and word-by-word the two never matched,
    // so every Erai-raws release of that show was missing from the pool.
    let wanted: String = q.concat();
    if q.is_empty() {
        return false;
    }
    let mut joined = String::new();
    let mut title_len = None;
    for (i, token) in s.iter().enumerate() {
        joined.push_str(token);
        if joined.len() >= wanted.len() {
            if joined == wanted {
                title_len = Some(i + 1);
            }
            break;
        }
    }
    let Some(title_len) = title_len else { return false };
    let rest = &s[title_len..];
    // A run of two or more numbers is an episode range ("Toradora 01 25") and
    // says nothing about which show this is. A *lone* trailing number is part
    // of the title — "Steins;Gate 0" is a different series from "Steins;Gate",
    // and treating every bare number as noise let the sequel outrank the show
    // that was actually asked for.
    let digits = |t: &str| !t.is_empty() && t.chars().all(|c| c.is_ascii_digit());
    let digit_tokens = rest.iter().filter(|t| digits(t)).count();
    rest.iter().all(|t| {
        if digits(t) {
            digit_tokens >= 2
        } else {
            is_ignorable_suffix_token(t)
        }
    })
}

/// Is this token an episode number in one of the glued forms — "s01e06",
/// "e06", "ep06"? A bare number is deliberately excluded: it is ambiguous with
/// a title's own number ("Steins;Gate 0") and `segment_matches` already has a
/// rule for those.
fn is_episode_marker(t: &str) -> bool {
    let digits_after = |rest: &str| !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit());
    if let Some(rest) = t.strip_prefix("ep") {
        if digits_after(rest) {
            return true;
        }
    }
    if let Some(rest) = t.strip_prefix('e') {
        if digits_after(rest) {
            return true;
        }
    }
    season_episode(t).is_some()
}

/// The (season, episode) pair in an "s01e06" token, if that is what this is.
fn season_episode(t: &str) -> Option<(u32, u32)> {
    // "01x36" states the season as plainly as "s01e36" does.
    let (season, episode) = match t.strip_prefix('s') {
        Some(rest) => rest.split_once('e')?,
        None => t.split_once('x').filter(|(s, e)| s.len() <= 2 && e.len() <= 4)?,
    };
    if season.is_empty() || episode.is_empty() {
        return None;
    }
    if !season.chars().all(|c| c.is_ascii_digit()) || !episode.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    Some((season.parse().ok()?, episode.parse().ok()?))
}

/// Does an unbracketed `Title S01E06 ...` release lead with a title that is
/// none of this entry's own?
///
/// `title_matches_with_alts` lets a release in on any segment, and VARYG puts
/// an alias in parentheses after the title: "MAO S01E06 ... (Maoyuu Maou
/// Yuusha, Multi-Subs)" is the 2026 MAO (AniDB 19469) tagged with the 2013
/// show's name, and it passed as that show for three episodes in a row.
/// Nothing but the name tells the two apart.
///
/// Deliberately narrow: only the no-bracket naming with an `SxxEyy` token,
/// where the words before it are the release's own title. A `[Group] A ~ B
/// (C)` name has no such lead -- the correct "[YURI] Maoyu ~ Archenemy & Hero
/// (Maoyuu Maou Yuusha)" reaches this entry the same way MAO does. The lead
/// may be a whole-word prefix of a title (a subtitle left off) or match it
/// with the apostrophes closed up ("Demon Kings Daughter").
pub(crate) fn leads_with_foreign_title(name: &str, titles: &[String]) -> bool {
    if name.trim_start().starts_with('[') {
        return false;
    }
    let norm = normalize(name);
    let words: Vec<&str> = norm.split(' ').collect();
    let Some(cut) = words.iter().position(|t| season_episode(t).is_some()).filter(|&c| c > 0) else {
        return false;
    };
    let lead = words[..cut].join(" ");
    let lead_flat = lead.replace(' ', "");
    !titles.iter().any(|t| {
        let t = normalize(t);
        let tokens: Vec<&str> = t.split(' ').collect();
        segment_matches(&t, &lead) || (1..=tokens.len()).any(|k| tokens[..k].concat() == lead_flat)
    })
}

/// Does the release's own `SxxEyy` numbering name a season other than the one
/// this entry is known to be?
///
/// `entry_season` is `Some` only when the engine established it: the title
/// states it, or the entry has no TV prequel and is therefore season 1. It is
/// the only thing that can tell "[ToonsHub] The Detective Is Already Dead
/// S02E01 ... (Tantei wa Mou, Shindeiru., Multi-Subs)" -- season 2, with the
/// title this entry's query names sitting in a parenthesised alias that states
/// no season, so the title match read it as season 1 -- from "[AnoZu] Bleach
/// S17E41 ... | Bleach: Thousand-Year Blood War", whose TVDB season number means
/// nothing for an AniList entry that has a prequel and so has no known season.
/// Season 0 is the specials numbering, not a season.
pub(crate) fn names_another_season(name: &str, entry_season: Option<u32>) -> bool {
    let Some(entry) = entry_season else { return false };
    normalize(name)
        .split(' ')
        .find_map(season_episode)
        .is_some_and(|(stated, _)| stated > 0 && stated != entry)
}

/// Is this token a season marker in any of the forms in circulation?
fn is_season_marker(t: &str) -> bool {
    if t == "season" || t == "seasons" || roman_numeral(t).is_some() {
        return true;
    }
    // "s2"/"s02", and Code Geass-style "r2".
    if (t.starts_with('s') || t.starts_with('r'))
        && t.len() <= 3
        && t.len() > 1
        && t[1..].chars().all(|c| c.is_ascii_digit())
    {
        return true;
    }
    // "2nd", "3rd" — normalize keeps the ordinal as one token.
    let digits: String = t.chars().take_while(|c| c.is_ascii_digit()).collect();
    if !digits.is_empty() && digits.len() <= 2 {
        let rest = &t[digits.len()..];
        if matches!(rest, "st" | "nd" | "rd" | "th") {
            return true;
        }
        // A bare trailing number, as in "Ashita no Joe 2". Season 1 and 0 are
        // not markers — absent already means season 1.
        if rest.is_empty() {
            return digits.parse::<u32>().is_ok_and(|n| n >= 2);
        }
    }
    false
}

/// The title with any trailing season marker removed, so two spellings of the
/// same season compare equal.
fn strip_season_marker(norm: &str) -> String {
    let mut tokens: Vec<&str> = norm.split(' ').filter(|t| !t.is_empty()).collect();
    // Never strip down to nothing: a show really can be named "86".
    while tokens.len() > 1 && is_season_marker(tokens[tokens.len() - 1]) {
        // A bare trailing number preceded by another bare number is an episode
        // range or list ("Chunibyo Lite 1 6", from "1-6"), not a season marker
        // — a real trailing season number stands alone. Popping it left a lone
        // "1" behind, which the caller's "a lone trailing number is part of the
        // title" rule then rejects, so an alias segment naming an OVA/shorts
        // entry by its relative episode range never matched its own title.
        let last = tokens[tokens.len() - 1];
        let prev_is_digit = last.chars().all(|c| c.is_ascii_digit())
            && tokens[tokens.len() - 2].chars().all(|c| c.is_ascii_digit());
        if prev_is_digit {
            break;
        }
        tokens.pop();
    }
    tokens.join(" ")
}

/// Does this release name the queried show, in the queried season?
///
/// The *first* segment naming the show decides the season, rather than any
/// segment that happens to agree. Release groups put the primary title first
/// and alternates after, so the first match is the one that describes this
/// release — checking "does any segment agree" let "[MTBB] K-ON! S2 (BD 1080p)
/// | K-ON!!" answer a season-1 query, because its alternate title normalizes
/// to the season-1 name once punctuation is stripped. That is a wrong-content
/// bug the episode-file check cannot catch: season 2 has an episode 5 too.
#[cfg(test)]
fn title_matches(query_norm: &str, name: &str) -> bool {
    title_matches_with_alts(query_norm, name, &[])
}

/// As `title_matches`, told which other titles belong to the same AniList
/// entry (normalized) so `segments` can recognise an alias.
pub(crate) fn title_matches_with_alts(query_norm: &str, name: &str, alts: &[String]) -> bool {
    let query_season = season_of(query_norm);
    let segs = segments(name, alts);
    let Some(matched) = segs.iter().find(|seg| segment_matches(query_norm, seg)) else {
        return false;
    };

    // A combined pack answers every season it names. "[DB] Kono Oto Tomare! |
    // Kono Oto Tomare!: Sounds of Life (Season 1-2)", the best-seeded release
    // of both seasons, read as season 1 off "season 1 2", so the season 2
    // entry never saw it and streamed from dead swarms or not at all.
    // `layout` picks this season's files inside the pack, or refuses.
    if let Some((first, last)) = batch_season_range(&normalize(name)) {
        if (first..=last).contains(&query_season) {
            return true;
        }
    }

    // Season comes from the matched segment when it states one. When it
    // doesn't, a segment that is *nothing but* a season marker may supply it —
    // "[derp] Mob Psycho 100 - Season 2 (S02) (BD 1080p)" puts the title and
    // the season in different segments, and reading only the matched one
    // called that release season 1.
    //
    // Only a segment carrying an explicit "season"/"S02" word counts. A bare
    // number is an episode ("[G] Show - 25 [1080p]"), and letting that stand in
    // as a season would reject every episode past the first.
    let season = explicit_season(matched)
        .or_else(|| segs.iter().filter(|s| is_pure_season_segment(s)).find_map(|s| explicit_season(s)))
        .unwrap_or(1);
    season == query_season
}

/// The season this text actually states, or `None` when it states none.
///
/// Distinct from `season_of`, which answers 1 for "no marker" — a default that
/// is right for comparing two titles but hides whether anything was said.
pub(crate) fn explicit_season(norm: &str) -> Option<u32> {
    // "s02e06" states its season as plainly as "S2" does, but no word boundary
    // follows the number so none of the patterns below can see it. Reading it
    // is not optional: `segment_matches` now matches this naming, and without
    // this a season-2 release would default to season 1 and satisfy a season-1
    // query — the wrong-content bug the whole season check exists to stop.
    if let Some((season, _)) = norm.split(' ').find_map(season_episode) {
        return Some(season);
    }
    let stated = season_of(norm);
    if stated != 1 {
        return Some(stated);
    }
    // Season 1 stated outright, rather than merely unmarked.
    let re = regex_lite::Regex::new(r"\bs0*1\b|\bseason 0*1\b|\b1st season\b").unwrap();
    re.is_match(norm).then_some(1)
}

/// Words that name a *kind* of release rather than a particular one. Shared
/// by the extras-marker stripping and the sibling check: "OVA" tells you what
/// something is, never which one it is, and a franchise's entries are told
/// apart by the words that are left.
const KIND_WORDS: &[&str] = &[
    "special", "specials", "ova", "ovas", "oad", "oads", "ona", "sp", "extra", "extras",
    "movie", "movies", "film", "season", "seasons", "part",
];

/// Does this release name a *different* entry of the same franchise?
///
/// A franchise's extras all share a title. "Shinmai Maou no Testament
/// Departures" contains "Shinmai Maou no Testament" outright, so a release of
/// Departures matches the OVA entry's title exactly as well as the OVA's own
/// release does — and both are single-file, one-episode releases, so nothing
/// downstream can tell them apart either. Every signal that separates them is
/// in the words the two entries *don't* share.
///
/// So: a release is disowned when it spells out everything that makes a
/// sibling that sibling, and nothing of what makes this entry itself. Kind
/// words are excluded from both sides — "OVA" is what an entry is, never
/// which one — and a sibling whose title adds nothing to this one's (a
/// parent series, say) can't disown anything.
///
/// Best-effort, and silent when it cannot help: AniList's `relations` are one
/// hop, so a franchise's OVAs are often not related to *each other* — the
/// season 1 OVA of this franchise names the two TV seasons and nothing else,
/// which leaves Departures three hops away and invisible here. That is what
/// `names_an_unrelated_extra` covers instead, from the release name alone.
/// Neither is a guarantee; together they cover the shapes seen in the wild.
///
/// `titles` and `siblings` arrive raw; both are normalized here.
pub(crate) fn names_a_sibling(name_norm: &str, titles: &[String], siblings: &[String]) -> bool {
    let content = |t: &str| -> Vec<String> {
        normalize(t)
            .split(' ')
            .filter(|w| !w.is_empty() && !KIND_WORDS.contains(w))
            .map(|w| w.to_string())
            .collect()
    };
    let has = |word: &str| {
        format!(" {} ", name_norm).contains(&format!(" {} ", word))
    };
    let own: Vec<String> = titles.iter().flat_map(|t| content(t)).collect();
    // Only a title of two words or more can vouch for a release. AniList
    // lists "GGO" as a synonym of Sword Art Online II, a spin-off's release
    // ends in "(GGO)", and that one word kept "Sword Art Online Alternative
    // Gun Gale Online" as this entry's: episodes 2 to 4 played the wrong show.
    let vouching: Vec<String> = titles
        .iter()
        .map(|t| content(t))
        .filter(|words| words.len() >= 2)
        .flatten()
        .collect();
    let combined = multi_season_batch(name_norm);
    for sibling in siblings {
        let sib = content(sibling);
        let sibling_only: Vec<&String> = sib.iter().filter(|w| !own.contains(w)).collect();
        if sibling_only.is_empty() || !sibling_only.iter().all(|w| has(w)) {
            continue;
        }
        // A combined-seasons pack names the next season's number beside this
        // one's. "[DB] Kono Oto Tomare! | Kono Oto Tomare!: Sounds of Life
        // (Season 1-2)" spelled out season 2's only extra word, "2", and was
        // dropped as season 2's release, leaving a 1.5 GB-per-episode pack on
        // four peers to stream season 1. `layout` finds this entry's files in
        // such a pack, or refuses and the next release is tried.
        if combined && sibling_only.iter().all(|w| w.chars().all(|c| c.is_ascii_digit())) {
            continue;
        }
        let ours_only: Vec<&String> = vouching.iter().filter(|w| !sib.contains(w)).collect();
        if !ours_only.iter().any(|w| has(w)) {
            return true;
        }
    }
    false
}

/// Does the release spell out a word only this entry's titles use?
///
/// The evidence that a release is *this* extra and not another of the
/// franchise's. Every special of a franchise matches the franchise's title, so
/// the title match proves nothing about which one a release is; what does is a
/// word one of this entry's titles has and no related entry's has ("Amber",
/// "Melancholy", "Kohakuiro" for Spice and Wolf II's OVA). An entry with no
/// such word -- a bare "Show OVA" -- cannot be told from its siblings by name,
/// and neither can an entry with no related titles at all, where every word
/// would count as its own. Both answer false: the caller refuses rather than
/// guesses.
pub(crate) fn names_own_distinctive_word(name_norm: &str, own: &[String], related: &[String]) -> bool {
    if related.is_empty() {
        return false;
    }
    let words = |titles: &[String]| -> Vec<String> {
        titles.iter().flat_map(|t| normalize(t).split(' ').map(str::to_string).collect::<Vec<_>>()).collect()
    };
    let related_words = words(related);
    let padded = format!(" {} ", name_norm);
    words(own).iter().any(|w| {
        w.len() >= 4
            && w.chars().all(|c| c.is_ascii_alphabetic())
            && !KIND_WORDS.contains(&w.as_str())
            && !GENERIC_TITLE_WORDS.contains(&w.as_str())
            && !related_words.contains(w)
            && padded.contains(&format!(" {} ", w))
    })
}

/// Words too common in titles to tell one entry from another.
const GENERIC_TITLE_WORDS: &[&str] = &["edition", "episode", "the", "and", "chapter", "final", "complete"];

/// Nyaa exclusion terms (" -Alternative -Ordinal") for the words that make
/// each related entry that entry. Nyaa's RSS answers one page
/// of 75: "Sword Art Online II 1080p" came back as 75 releases of the Gun
/// Gale Online spin-off, the sibling check rightly threw every one away, and
/// no Sword Art Online II release was left to play. With "-Alternative" the
/// same query lists eleven of them.
///
/// One word per sibling, the first that is its own: the start of a subtitle is
/// what names it, while later words ("Bullet", "Episode") are the kind this
/// entry's own releases use too.
pub(crate) fn sibling_exclusions(siblings: &SiblingTitles<'_>) -> String {
    const MAX_TERMS: usize = 4;
    let own: Vec<String> = siblings
        .own
        .iter()
        .flat_map(|t| normalize(t).split(' ').map(str::to_string).collect::<Vec<_>>())
        .collect();
    let mut terms: Vec<String> = vec![];
    for sibling in siblings.related {
        let word = normalize(sibling)
            .split(' ')
            .find(|w| {
                w.len() >= 4
                    && w.chars().all(|c| c.is_ascii_alphabetic())
                    && !own.iter().any(|o| o == w)
                    && !KIND_WORDS.contains(w)
                    && !GENERIC_TITLE_WORDS.contains(w)
            })
            .map(str::to_string);
        if let Some(word) = word {
            if !terms.contains(&word) {
                terms.push(word);
            }
        }
        if terms.len() == MAX_TERMS {
            break;
        }
    }
    terms.iter().map(|t| format!(" -{}", t)).collect()
}

/// Does this release name an extra that isn't this one, judged from the name
/// alone?
///
/// The companion to `names_a_sibling`, for the (common) case where AniList
/// doesn't relate two OVAs of the same franchise closely enough to know they
/// are different things. A release that qualifies its kind — "- OVA
/// Departures", "Burst Specials" — is naming *which* extra it is, and if that
/// qualifier is a word this entry's own titles never use, it is naming a
/// different one.
///
/// Deliberately narrow. Only a short chunk carrying a kind word counts, and
/// only one unknown word in it: a longer chunk is a title or a tag run
/// ("OAD BD720p 10bit SmoodFlamez" is a group signing its work, not a
/// qualifier), and a chunk that is all kind words and numbers is a pack
/// listing its contents ("Complete Series+OVAs+Specials"), which says nothing
/// about which entry it is.
fn names_an_unrelated_extra(name: &str, titles: &[String]) -> bool {
    const MAX_QUALIFIER_TOKENS: usize = 3;
    // Words that join a pack's contents together rather than naming any of it.
    const GLUE: &[&str] = &["with", "and", "plus", "all", "full", "incl", "including", "only"];
    let own: Vec<String> = titles
        .iter()
        .flat_map(|t| normalize(t).split(' ').map(|w| w.to_string()).collect::<Vec<_>>())
        .filter(|w| !w.is_empty())
        .collect();
    for segment in segments(name, &[]) {
        let tokens: Vec<&str> = segment.split(' ').filter(|t| !t.is_empty()).collect();
        if tokens.len() > MAX_QUALIFIER_TOKENS || !tokens.iter().any(|t| KIND_WORDS.contains(t)) {
            continue;
        }
        let unknown: Vec<&&str> = tokens
            .iter()
            .filter(|t| {
                !KIND_WORDS.contains(*t)
                    && !GLUE.contains(*t)
                    && !is_ignorable_suffix_token(t)
                    && !own.iter().any(|w| w == *t)
            })
            .collect();
        if unknown.len() == 1 {
            return true;
        }
    }
    false
}

/// A normalized title with any trailing "Specials"/"OVA"/"OAD" removed.
///
/// AniList names an extras entry by appending the kind to the parent series
/// ("Shinmai Maou no Testament Burst Specials"). Release groups never do —
/// the word appears in a folder name or a release's own description, not as
/// part of the title they match on — so the two spellings can only recognise
/// each other with the marker gone.
pub(crate) fn strip_extras_marker(norm: &str) -> String {
    const MARKERS: &[&str] = &[
        "special", "specials", "ova", "ovas", "oad", "oads", "sp", "extras", "extra",
    ];
    let mut tokens: Vec<&str> = norm.split(' ').filter(|t| !t.is_empty()).collect();
    while tokens.len() > 1 && MARKERS.contains(tokens.last().unwrap()) {
        tokens.pop();
    }
    tokens.join(" ")
}

/// The season number this entry's own titles state, if any of them state one.
///
/// AniList spells a sequel's season in the title or not at all — "Mob Psycho
/// 100 II" says 2, "Shinmai Maou no Testament Burst" says nothing even though
/// it is season 2. Only the first answer is usable as a season number, which
/// is why this returns `Option` and the caller treats `None` as "unknown"
/// rather than as season 1: inside a combined-seasons batch, guessing 1 for a
/// named sequel selects the previous season's files.
pub fn stated_season(titles: &[String]) -> Option<u32> {
    // A title that is itself a number reads as a season number: "86" parses
    // as season 86, and AniList carries plenty of such titles and synonyms.
    // Nothing in circulation has more than a handful of seasons, so a number
    // out of that range is a title, not a season.
    const MAX_PLAUSIBLE_SEASON: u32 = 20;
    titles
        .iter()
        .find_map(|t| explicit_season(&normalize(t)))
        .filter(|n| *n <= MAX_PLAUSIBLE_SEASON)
}

/// Is this segment purely a season marker, carrying no title of its own?
fn is_pure_season_segment(norm: &str) -> bool {
    let tokens: Vec<&str> = norm.split(' ').filter(|t| !t.is_empty()).collect();
    if tokens.is_empty() {
        return false;
    }
    // Any bare number is allowed *here* — "Season 01" states season one, and
    // the "numbers below 2 aren't season markers" rule exists to stop a
    // trailing title number being read as a season, which is a different
    // question from what follows the word "season".
    let season_word = |t: &str| {
        t == "season"
            || t == "seasons"
            || ((t.starts_with('s') || t.starts_with('r'))
                && t.len() > 1
                && t[1..].chars().all(|c| c.is_ascii_digit()))
    };
    let all_seasonish = tokens
        .iter()
        .all(|t| is_season_marker(t) || t.chars().all(|c| c.is_ascii_digit()));
    // A real season word is required, so a lone episode number can never pass.
    all_seasonish && tokens.iter().any(|t| season_word(t))
}

/// Season number expressed in a normalized title: "s2", "season 2",
/// "2nd season", "r2" (Code Geass-style sequel marker, "R2" = "Rebellion 2").
/// Absent marker means season 1.
pub fn season_of(norm: &str) -> u32 {
    // The ordinal before "season N": in "2nd Season - 01" the number after
    // "season" is the episode, and read first it made every file of DB's and
    // Erai-raws' Kono Oto Tomare 2 packs season 1, so the season 2 entry was
    // refused "episode 1 not found inside torrent".
    for re in [
        r"\bs(\d{1,2})\b",
        r"\b(\d{1,2})(?:st|nd|rd|th) season\b",
        r"\bseason (\d{1,2})\b",
        r"\br(\d{1,2})\b",
    ] {
        if let Some(c) = regex_lite::Regex::new(re).unwrap().captures(norm) {
            if let Ok(n) = c[1].parse() {
                return n;
            }
        }
    }

    // AniList writes sequels the way the official title does — "Mob Psycho 100
    // II", "Ashita no Joe 2" — while release groups write "S2". Reading only
    // the release convention meant the query parsed as season 1 and the
    // release as season 2, so they were rejected as different shows and such a
    // series returned almost no candidates at all.
    //
    // Only the final token counts, and only in a title segment. That is what
    // makes this safe: an episode number ("Toradora - 05") is a segment of its
    // own by the time this sees it, so it can never be read as a season. The
    // two-digit cap keeps "Mob Psycho 100" from claiming season 100.
    let tokens: Vec<&str> = norm.split(' ').filter(|t| !t.is_empty()).collect();
    if let Some(&last) = tokens.last() {
        if let Some(n) = roman_numeral(last) {
            return n;
        }
        // A bare number preceded by another bare number is an episode range or
        // list ("Chunibyo Lite 1 6", from "1-6"), not a season marker — a real
        // trailing season number stands alone. Without this guard, an alias
        // segment naming an OVA/shorts entry by its relative episode range got
        // read as "season 6" and rejected against the query's season 1.
        let prev_is_digit = tokens.len() >= 2 && tokens[tokens.len() - 2].chars().all(|c| c.is_ascii_digit());
        if !prev_is_digit && last.len() <= 2 {
            if let Ok(n) = last.parse::<u32>() {
                // A leading-zero form ("Show 02") is a season the same as "2";
                // a bare 0 is neither.
                if n >= 2 {
                    return n;
                }
            }
        }
    }
    1
}

/// Sequel numbering written as a roman numeral, II through X.
///
/// Deliberately excludes "I": it is a common word and a common initial, and a
/// season-1 marker changes nothing anyway (absent marker already means 1).
fn roman_numeral(t: &str) -> Option<u32> {
    match t {
        "ii" => Some(2),
        "iii" => Some(3),
        "iv" => Some(4),
        "v" => Some(5),
        "vi" => Some(6),
        "vii" => Some(7),
        "viii" => Some(8),
        "ix" => Some(9),
        "x" => Some(10),
        _ => None,
    }
}

/// Does a bracketed chunk contain nothing but an episode range ("01-25")?
///
/// Used to decide whether dropping it would destroy the very thing we're about
/// to look for.
fn is_range_only(inner: &str) -> bool {
    regex_lite::Regex::new(r"^\s*\d{1,4}(?:\.\d)?\s*[-~]\s*\d{1,4}(?:\.\d)?\s*$")
        .unwrap()
        .is_match(inner)
}

/// Strip tokens that look like episode numbers but aren't (resolution, codec,
/// bit depth, years, CRC groups) before trying to parse an episode number.
fn strip_noise(name: &str) -> String {
    let mut s = String::with_capacity(name.len());
    // Drop bracketed groups: [SubsPlease], [B7F32C9A]. Parenthesized chunks
    // stay because episode ranges like (01-28) live in them.
    //
    // Except when the bracket holds a bare range. Release naming doesn't agree
    // on which punctuation wraps the range — "(01-25)" survived while the
    // equally common "[01-25]" was deleted before parse_episode ever saw it,
    // so those releases parsed as having no episode information at all and
    // were rejected. Keep a bracket whose entire contents is a range; drop
    // every other one exactly as before, so group tags and CRC hashes still
    // can't be misread as episode numbers.
    let mut depth: i32 = 0;
    let mut buf = String::new();
    for c in name.chars() {
        match c {
            '[' => {
                depth += 1;
                if depth == 1 {
                    buf.clear();
                }
            }
            ']' => {
                depth = (depth - 1).max(0);
                if depth == 0 && is_range_only(&buf) {
                    s.push(' ');
                    s.push_str(&buf);
                    s.push(' ');
                }
            }
            _ if depth == 0 => s.push(c),
            _ => buf.push(c),
        }
    }
    for pat in [
        r"\d{3,4}[pP]", r"[xXhH]\.?26[45]", r"10.?[bB]it", r"8.?[bB]it",
        r"\b(19|20)\d{2}\b", r"[fF][lL][aA][cC]", r"[aA][aA][cC]2?\.?0?",
        r"[hH][eE][vV][cC]", r"[aA][vV]1\b",
    ] {
        let re = regex_lite::Regex::new(pat).unwrap();
        s = re.replace_all(&s, " ").to_string();
    }
    s
}

/// Parse an episode designation out of a (noise-stripped) release name.
/// Returns (exact_episode, batch_range).
fn parse_episode(name: &str) -> (Option<f64>, Option<(f64, f64)>) {
    // "E039-E058", "EP01-EP12". Checked before everything else: the plain
    // range pattern below can't see it (a letter sits between the dash and the
    // second number), and the single-episode "E05" pattern matches its first
    // half — so a batch covering episodes 39-58 was read as *exactly* episode
    // 39 and rejected for every other episode in its own range.
    // Batch range: "01-28", "01 ~ 28", "(01-10)", "E039-E058".
    //
    // Checked over every adjacent pair of numbers rather than with a single
    // regex sweep. A regex consumes what it matches, so in "86 Eighty-Six Part
    // 2 - 01 ~ 12" it matched "2 - 01" first, failed the a<b test, and then
    // resumed *past* the "01" — leaving the real "01 ~ 12" unreachable. That
    // release fell through to the single-episode rule below, was read as
    // exactly episode 1, and a 49-seeder batch of the whole cour was rejected
    // for every other episode it contains.
    let num_re = regex_lite::Regex::new(r"\d{1,4}(?:\.\d)?").unwrap();
    let nums: Vec<(usize, usize, f64)> = num_re
        .find_iter(name)
        .map(|m| (m.start(), m.end(), m.as_str().parse().unwrap_or(0.0)))
        .collect();
    for pair in nums.windows(2) {
        let (start_a, end_a, a) = pair[0];
        let (start_b, _, b) = pair[1];
        // "(Season 1-2)" names seasons, not episodes 1 and 2: read as a range,
        // the [DB] Kono Oto Tomare pack covering both seasons was offered for
        // episodes 1 and 2 only and dropped for 3 to 13.
        let before = name[..start_a].trim_end().to_ascii_lowercase();
        if before.ends_with("season")
            || before.ends_with("seasons")
            || (before.ends_with('s') && !before[..before.len() - 1].ends_with(|c: char| c.is_ascii_alphabetic()))
        {
            continue;
        }
        let between = &name[end_a..start_b];
        // Only separator characters may sit between the two numbers; the
        // optional letters cover the "E039-E058" / "EP01-EP12" form.
        if !between
            .chars()
            .all(|c| c.is_whitespace() || matches!(c, '-' | '~' | 'e' | 'E' | 'p' | 'P'))
            || !between.contains(['-', '~'])
        {
            continue;
        }
        // A dash with space on both sides is the title/episode separator, not
        // a range: "Ashita no Joe 2 - 07" is episode 7 of season 2, and reading
        // it as the range 2-7 would match five episodes the release lacks.
        // Ranges are written "01-25" or with a tilde.
        let spaced_dash = !between.contains('~')
            && between.starts_with(char::is_whitespace)
            && between.ends_with(char::is_whitespace);
        // `a >= 1` keeps "Steins Gate 0 - 12" from reading as the range 0-12.
        if !spaced_dash && a >= 1.0 && a < b && b - a <= 600.0 && b <= 3000.0 {
            return (None, Some((a, b)));
        }
    }
    // "S01E05"
    if let Some(c) = regex_lite::Regex::new(r"[sS]\d{1,2}[eE](\d{1,4})").unwrap().captures(name) {
        // "S23E01 (E1156)": long runners are cut into TVDB seasons that AniList
        // does not have, and the absolute number beside it is the one AniList
        // uses. Read as episode 1, that One Piece release was the best
        // candidate for One Piece episode 1.
        if let Some(abs) = regex_lite::Regex::new(r"[sS]\d{1,2}[eE]\d{1,4}\s*[(\[][eE][pP]?\s?(\d{1,4})[)\]]")
            .unwrap()
            .captures(name)
        {
            return (abs[1].parse().ok(), None);
        }
        return (c[1].parse().ok(), None);
    }
    // "01x36", the season-by-episode form of TV-style packs. Checked before
    // the dash rule: "Death Note - 01x36 - 1.28.mkv" reads " - 01" as episode
    // 1, every one of that pack's 37 files did, and the largest of them
    // (episode 36) played for episode 1. The leading boundary keeps
    // "1920x1080" out.
    if let Some(c) = regex_lite::Regex::new(r"\b\d{1,2}[xX](\d{1,4})\b").unwrap().captures(name) {
        return (c[1].parse().ok(), None);
    }
    // "Title - 05", "Title - 05v2", "Title - 05.5"
    if let Some(c) = regex_lite::Regex::new(r"\s-\s(\d{1,4}(?:\.\d)?)(?:[vV]\d)?\b").unwrap().captures(name) {
        return (c[1].parse().ok(), None);
    }
    // "E05", "EP05", "Episode 5"
    if let Some(c) = regex_lite::Regex::new(r"\b[eE][pP]?(?:isode)?\.?\s?(\d{1,4})\b").unwrap().captures(name) {
        return (c[1].parse().ok(), None);
    }
    (None, None)
}

/// Does a filename inside a (batch) torrent carry this episode number?
pub fn filename_matches_episode(name: &str, episode: i64) -> bool {
    filename_episode(name) == Some(episode)
}

/// The episode number a filename states, if it states one.
pub fn filename_episode(name: &str) -> Option<i64> {
    // Underscore is a separator to a good half of the release groups
    // ("Show_-_01_(BD1080p).mkv", "Show - 01_BD720p_10bit.mkv") and a word
    // character to a regex, so the episode patterns below — which all end at a
    // word boundary — could not see a number with one glued to it. Whole packs
    // parsed as having no episode numbers at all because of it.
    let stripped = strip_noise(&name.replace('_', " "));
    match parse_episode(&stripped) {
        (Some(e), _) if e >= 0.0 && e.fract() == 0.0 => Some(e as i64),
        _ => None,
    }
}

/// The season a filename (or, for a batch, its full in-torrent path) states
/// explicitly, if any — "Season 2/[EMBER] ... S02E01 ....mkv" is season 2,
/// "[SubsPlease] Show - 05.mkv" states none. Distinct from `filename_episode`
/// in that an unmarked file means "unknown", not "season 1": a combined
/// "Season 1+2" batch can hold two files that both literally match the same
/// episode number (one per season, differing only by this marker), and
/// treating "no marker" as season 1 would make an actually-season-2 file
/// that happens to lack a tag look like a false conflict with a season-1
/// request instead of the "don't know" it really is.
pub fn filename_season(name: &str) -> Option<u32> {
    explicit_season(&normalize(name))
}

/// Translate a relative episode number into the absolute one a release uses.
///
/// Split cours are numbered two different ways at once. AniList gives "86
/// EIGHTY-SIX Part 2" its own entry with episodes 1-11, while releases continue
/// the series count and ship files 12-23 — so asking a batch for "episode 2"
/// finds nothing and a perfectly good release is discarded.
///
/// Only fires when the evidence is unambiguous. The filenames must state a
/// contiguous run starting above 1 (a release numbering from 1 has no offset,
/// and a genuinely missing episode must stay missing), and that run must be
/// exactly as long as this AniList entry's season.
///
/// The length check is what makes this safe rather than a guess, because a
/// literal filename match is not proof on its own: for a Part 2 numbered 12-23,
/// relative episode 12 *and* absolute file 12 both exist, and they are
/// different episodes. Requiring `episode_count` to equal the run length tells
/// the two apart — a 12-file run answers a 12-episode entry (remap) but not the
/// 23-episode entry for the whole series (don't). An unknown count never
/// remaps.
/// Whether a release name announces multiple seasons bundled into one pack
/// ("Season 1+2+OVA", "S1+S2 Batch"). `absolute_episode`'s split-cour
/// heuristic assumes every file in a numbered run belongs to *this* AniList
/// entry's own season — a combined-seasons pack violates that outright (a
/// 12-file run starting past episode 1 is just as likely to be the *other*
/// season's episodes as a split-cour continuation), so it must never be
/// trusted to remap episode numbers for one.
pub fn multi_season_batch(name_norm: &str) -> bool {
    regex_lite::Regex::new(r"\bseasons?\s+\d{1,2}(?:\s+\d{1,2}){1,}\b")
        .unwrap()
        .is_match(name_norm)
        || regex_lite::Regex::new(r"\bs\d{1,2}\s+s\d{1,2}\b")
            .unwrap()
            .is_match(name_norm)
}

/// The first and last season a combined pack names: "Season 1-2" and
/// "S1+S2" both normalize to two bare numbers, so a range is read from the
/// lowest to the highest. `None` for anything `multi_season_batch` does not
/// recognise.
fn batch_season_range(name_norm: &str) -> Option<(u32, u32)> {
    if !multi_season_batch(name_norm) {
        return None;
    }
    let listed = regex_lite::Regex::new(r"\bseasons?\s+(\d{1,2}(?:\s+\d{1,2})+)\b").unwrap();
    let seasons: Vec<u32> = match listed.captures(name_norm) {
        Some(c) => c[1].split(' ').filter_map(|t| t.parse().ok()).collect(),
        None => regex_lite::Regex::new(r"\bs(\d{1,2})\b")
            .unwrap()
            .captures_iter(name_norm)
            .filter_map(|c| c[1].parse().ok())
            .collect(),
    };
    Some((*seasons.iter().min()?, *seasons.iter().max()?))
}

pub fn absolute_episode(
    filename_episodes: &[i64],
    episode: i64,
    episode_count: Option<i64>,
) -> Option<i64> {
    if filename_episodes.len() < 2 {
        return None;
    }
    let lo = *filename_episodes.iter().min()?;
    let hi = *filename_episodes.iter().max()?;
    let count = hi - lo + 1;
    if count != filename_episodes.len() as i64
        || lo <= 1
        || episode_count != Some(count)
        || episode < 1
        || episode > count
    {
        return None;
    }
    Some(lo + episode - 1)
}

fn minimal_unescape(s: &str) -> String {
    s.replace("&amp;", "&")
        .replace("&#39;", "'")
        .replace("&quot;", "\"")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
}

/// Seeder count above which extra seeders stop improving the score.
const SEEDER_SATURATION: u64 = 400;
/// Scales the seeder curve. Chosen so the maximum bonus stays under
/// `SD_PENALTY`, keeping "1080p beats the same release in 720p" true.
const SEEDER_WEIGHT: f64 = 18.0;
/// At or below this many seeders a swarm is treated as probably dead.
const LOW_SEEDER_THRESHOLD: u64 = 5;
/// Penalty applied below `LOW_SEEDER_THRESHOLD`. Large enough to sink a
/// near-dead release below a healthy one a whole confidence tier down.
const DEAD_SWARM_PENALTY: i64 = 350;
/// Nyaa's "trusted" moderation flag. Worth something, but it speaks to a
/// release's legitimacy, not to whether anyone is still seeding it — it used to
/// be +300, the size of an entire confidence tier, which is how a 2-seeder
/// release outranked one with 52.
const TRUSTED_BONUS: i64 = 100;

/// A magnet's v1 infohash as lowercase hex, whichever of the two encodings
/// it was written in: Nyaa writes 40 hex digits, SubsPlease
/// 32 base32 characters.
pub(crate) fn magnet_infohash(magnet: &str) -> Option<String> {
    let start = magnet.find("xt=urn:btih:")? + "xt=urn:btih:".len();
    let hash: String = magnet[start..].chars().take_while(|c| c.is_ascii_alphanumeric()).collect();
    match hash.len() {
        40 if hash.chars().all(|c| c.is_ascii_hexdigit()) => Some(hash.to_ascii_lowercase()),
        32 => {
            let mut bits: u64 = 0;
            let mut width = 0;
            let mut hex = String::with_capacity(40);
            for c in hash.to_ascii_uppercase().chars() {
                let v = match c {
                    'A'..='Z' => c as u64 - 'A' as u64,
                    '2'..='7' => c as u64 - '2' as u64 + 26,
                    _ => return None,
                };
                bits = (bits << 5) | v;
                width += 5;
                if width >= 8 {
                    width -= 8;
                    hex.push_str(&format!("{:02x}", (bits >> width) & 0xff));
                }
            }
            Some(hex)
        }
        _ => None,
    }
}

/// Build a magnet from a bare infohash, with the standard open trackers
/// appended so peers are found before DHT bootstraps.
pub(crate) fn magnet_from_infohash(infohash: &str) -> String {
    let trackers: String = TRACKERS
        .iter()
        .map(|t| format!("&tr={}", urlencoding_encode(t)))
        .collect();
    format!("magnet:?xt=urn:btih:{}{}", infohash, trackers)
}

/// Score contribution from a swarm's seeder count.
///
/// Square-root rather than linear: the difference between 2 and 20 seeders
/// decides whether a stream plays at all, while the difference between 200 and
/// 400 is invisible to the viewer. A linear `seeders/3` (capped at 100) got
/// this backwards — it was too flat at the low end to separate a dead swarm
/// from a live one, and seeder count is the single strongest predictor of
/// whether a torrent actually starts.
pub(crate) fn seeder_score(seeders: u64) -> i64 {
    ((seeders.min(SEEDER_SATURATION) as f64).sqrt() * SEEDER_WEIGHT) as i64
}

/// Penalty for a film when a numbered series episode was requested.
const FILM_MISMATCH_PENALTY: i64 = 300;
/// Below every batch, so a series' own episodes always outrank a special
/// that happens to share the number.
const SPECIAL_MISMATCH_PENALTY: i64 = 800;
const SPECIAL_WORDS: &[&str] = &["sp", "special", "specials", "ova", "ovas", "oad", "oads"];

/// A 720p release scores this far below the equivalent 1080p one.
///
/// Large enough that the seeder bonus (capped at 100) can never flip the
/// ordering: 1080p is always preferred when it exists, and 720p only surfaces
/// when nothing better matched. Worth having at all because a lot of the back
/// catalog was broadcast in SD — for those shows the 720p BD is the real
/// source and the 1080p is an upscale of it — and because rejecting 720p
/// outright threw away well-seeded releases when the 1080p alternatives were
/// nearly dead.
const SD_PENALTY: i64 = 400;

/// A release that states no resolution, or one under 720p, scores this far
/// below the same name in 1080p: below 720p, and far enough that one naming
/// its episode still ranks under a 1080p pack that names none. These are mostly
/// DVD-era encodes, a last resort when nothing states HD.
const BELOW_720P_PENALTY: i64 = 2 * SD_PENALTY;

/// How far a release whose name advertises a codec no browser can decode is
/// pushed down when the stream is bound for a `<video>` element.
///
/// Sized to dominate every other term rather than merely compete with them: an
/// incompatible release does not play *at all*, so even the best-cased one
/// (exact episode 1000 + trusted 100 + saturated seeders 360 = 1460) must land
/// below the worst-cased compatible alternative that still scores (a bare
/// untagged batch at 300 with no seeder bonus). Anything smaller leaves an
/// inversion where a heavily-seeded AV1 exact match outranks a thin but
/// playable batch.
///
/// Deliberately a penalty and not a rejection. Codec detection is name-based
/// guesswork — `[SubsPlease] Show - 05 (1080p)` states no codec at all — so a
/// false positive must cost a release its rank, never its existence. When
/// nothing compatible matched, a negative-scoring candidate is still the best
/// on offer and still gets tried; scores are only ever compared, never
/// thresholded.
const BROWSER_INCOMPATIBLE_PENALTY: i64 = 1200;

/// Whether a release name advertises a video or audio codec that browsers
/// cannot decode in a `<video>` element.
///
/// Video: HEVC and AV1 have no reliable browser support in Matroska, and
/// 10-bit H.264 (Hi10P — endemic in anime) has none anywhere at all.
/// Audio: E-AC-3, FLAC and DTS all ride along in otherwise-fine H.264 releases
/// and fail on their own.
///
/// Matched against `normalize`d text, which lowercases and turns *every*
/// non-alphanumeric character into a space. So a marker may never contain a dot
/// or a hyphen — `H.265` arrives as `h 265` and `E-AC-3` as `e ac 3`, which is
/// why both spellings appear here as space-separated phrases. (The neighbouring
/// dub check's "dual-audio" is unreachable for exactly this reason.)
///
/// Matched on whole tokens rather than as substrings: `dts` and `av1` are short
/// enough to appear inside unrelated words, and a false positive here costs a
/// release its rank.
pub fn browser_incompatible_codec(name_norm: &str) -> bool {
    const PHRASES: &[&str] = &[
        // Video
        "hevc", "x265", "h265", "h 265", "x 265", "av1",
        "10bit", "10 bit", "hi10", "hi10p",
        // Audio
        "eac3", "eac 3", "e ac 3", "flac", "dts",
    ];
    let padded = format!(" {} ", name_norm);
    if PHRASES.iter().any(|p| padded.contains(&format!(" {p} "))) {
        return true;
    }
    // Dolby Digital Plus carries its channel layout in the same token —
    // "DDP5.1" normalizes to "ddp5 1", so an exact-token match misses it.
    name_norm.split(' ').any(|t| t.starts_with("ddp"))
}

/// A film or series release whose audio is, or may default to, a language
/// other than English. Without it a high-seeded "Rus.Eng" or "ita eng" remux
/// won the pick and played the foreign dub by default. Multi-audio releases
/// that include English are rejected too: which track mpv starts on is the
/// file's choice, not ours.
///
/// Whole tokens of `normalize`d text, which keeps Cyrillic letters and turns
/// "Multi-Subs" into "multi subs" -- a subtitle note, so it passes. Words of
/// the title itself are skipped, or "The French Dispatch" would have no
/// release left to play.
pub(crate) fn foreign_audio_release(name_norm: &str, title_norm: &str) -> bool {
    const TOKENS: &[&str] = &[
        "rus", "russian", "ukr", "mvo", "avo", "dvo", "ita", "italian", "french", "truefrench",
        "vff", "vfq", "vf2", "hindi", "tamil", "telugu", "malayalam", "kannada", "latino",
        "castellano", "spanish", "esp", "spa", "german", "ger", "polish", "pol", "dublado", "kor",
        "korean", "chinese", "chs", "cht", "turkish", "tur", "arabic", "czech", "cze", "nordic",
        "dual", "turko",
    ];
    if name_norm.chars().any(|c| ('\u{0400}'..='\u{04FF}').contains(&c)) {
        return true;
    }
    let tokens: Vec<&str> = name_norm.split(' ').collect();
    tokens.iter().enumerate().any(|(i, t)| {
        (TOKENS.contains(t) && !title_norm.split(' ').any(|w| w == *t))
            || (*t == "multi" && !matches!(tokens.get(i + 1), Some(&"sub" | &"subs")))
    })
}

/// This entry's own titles alongside those of the franchise's other AniList
/// entries. Only read for an extras entry, where the two are the difference
/// between "the OVA" and "the other OVA" — see `names_a_sibling`.
#[derive(Clone, Copy)]
pub struct SiblingTitles<'a> {
    pub own: &'a [String],
    pub related: &'a [String],
}

/// What a release is being scored against. Bundled rather than passed as a
/// fourth and fifth positional `bool`, which had already made call sites read
/// as `(name, q, 13, false, false)`.
///
/// `Eq`/`Hash` exist so `TorrentManager`'s candidate cache can key on the
/// whole struct: copying the fields out into a key of its own means a scoring
/// input added here later escapes the key silently, and the cache starts
/// answering with a pool scored for a different request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ReleaseCriteria {
    pub episode: i64,
    pub allow_episodeless: bool,
    pub prefer_dub: bool,
    /// The stream is bound for a browser `<video>` element rather than mpv.
    /// mpv plays everything here, so this is only ever set for the builtin
    /// player (`AniCatPlayer`), never for an mpv launch.
    pub browser_client: bool,
    /// This AniList entry is an OVA or a specials collection rather than a
    /// TV run. Two things follow: the entry's title carries a kind marker
    /// release names never do, and its episodes are numbered from 1 while a
    /// release numbers the same files as part of one continuous specials
    /// sequence ("S00E03-E08" for the six specials AniList calls 1-6).
    pub extras: bool,
    /// How many episodes this entry has, when known. Only read for `extras`,
    /// where it is what tells a range covering *this* entry apart from one
    /// covering the franchise's other specials.
    pub episode_count: Option<i64>,
    /// How many of this entry's episodes have actually aired, when known.
    /// Deliberately separate from `episode_count`, which everything else
    /// (`absolute_episode`, the extras range rule, `layout`) reads as "how
    /// long is this entry": a currently-airing cour has all ten of those and
    /// only seven of these. Read only by `absolute_offset`, where it is what
    /// makes an inferred offset provable rather than a guess.
    pub aired_episodes: Option<i64>,
}

/// Score a release name against the wanted episode. None = reject.
fn score_release(
    name: &str,
    query_norm: &str,
    alts: &[String],
    siblings: &SiblingTitles<'_>,
    criteria: ReleaseCriteria,
) -> Option<(i64, bool)> {
    let ReleaseCriteria { episode, allow_episodeless, prefer_dub, browser_client, extras, episode_count, aired_episodes: _ } = criteria;
    let name_norm = normalize(name);
    // An extras entry is matched with its kind marker dropped — see
    // `strip_extras_marker`. The Nyaa query itself keeps the word, so this
    // loosens what counts as a hit without widening what is searched for.
    let stripped_query;
    let query_norm = if extras {
        stripped_query = strip_extras_marker(query_norm);
        stripped_query.as_str()
    } else {
        query_norm
    };
    if !title_matches_with_alts(query_norm, name, alts) {
        return None;
    }
    // For an extras entry only: the franchise's other entries share this
    // one's title, so a release of any of them matches it. See
    // `names_a_sibling`.
    // A spin-off or sequel carries this entry's title plus its own words, so
    // it matches for a TV entry just as it does for an extra.
    // A combined pack covering this entry's season names the other seasons
    // too, by their full titles: "[EMBER] Vampire Knight (2008) (Season 1 + 2)
    // ... (Vampire Knight + Vampire Knight: Guilty) (Batch)" spells out
    // "Guilty" and was dropped as season 2's release, leaving a 7-seeder
    // release to stream season 1 over a 24-seeder one. `layout` finds this
    // entry's files in the pack, or refuses and the next release is tried.
    let covering_pack = !extras
        && batch_season_range(&name_norm)
            .is_some_and(|(first, last)| (first..=last).contains(&season_of(query_norm)));
    if (!covering_pack && names_a_sibling(&name_norm, siblings.own, siblings.related))
        || (extras && names_an_unrelated_extra(name, siblings.own))
    {
        return None;
    }
    let hd = name_norm.contains("1080");
    let stated_sd = name_norm.contains("720");
    // Anything else, 480p and DVD included, ranks below every 720p release
    // rather than being dropped. xxxHOLiC (2006) exists only in SD: rejecting
    // a stated 576p or 480p threw away its 83-seeder pack and left one
    // 4-seeder dual-audio release, and the SD-era back catalog that states no
    // resolution at all ("[coldhell] Vampire Knight") is the same case.
    let below_720p = !hd && !stated_sd;
    let stripped = strip_noise(name);
    let (exact, range) = parse_episode(&stripped);
    let ep = episode as f64;
    let mut assume_batch = false;
    let mut score = match (exact, range) {
        (Some(e), _) if (e - ep).abs() < 0.01 => 1000,
        (None, Some((a, b))) if ep >= a && ep <= b => 600,
        // A specials release states the range the *franchise* numbers those
        // files, not the range AniList does: "S00E03-E08" is the six specials
        // this entry calls 1 through 6. Length is what makes the two the same
        // set — a run exactly as long as the entry, holding the episode
        // asked for once it is counted from its own start. Same reasoning as
        // `absolute_episode`, applied to the release name instead of the
        // files inside it, and only where the mismatch is structural.
        (None, Some((a, b)))
            if extras
                && episode_count == Some((b - a + 1.0) as i64)
                && ep >= 1.0
                && ep <= b - a + 1.0 =>
        {
            600
        }
        // The same renumbering for a lone OVA: "Spice and Wolf S00E04 ... |
        // Spice and Wolf II: Wolf and the Amber Melancholy" is the franchise's
        // fourth special and AniList's episode 1 of 1, so the exact-number rule
        // above threw away the only release there is. One episode and an
        // explicit season 0 is what makes the number carry no information
        // about which file is wanted. The title match alone does not say the
        // release is *this* special -- every special of the franchise
        // matches it, and the number used to be what refused the others -- so
        // the name must also carry a word only this entry's titles use.
        (Some(_), _)
            if extras
                && episode_count == Some(1)
                && ep == 1.0
                && name_norm.split(' ').filter_map(season_episode).any(|(season, _)| season == 0)
                && names_own_distinctive_word(&name_norm, siblings.own, siblings.related) =>
        {
            600
        }
        (None, None) if allow_episodeless => 400,
        // No episode information anywhere in the name. Nearly every
        // complete-series BD release is named this way, and rejecting them
        // outright is why a finished show could surface three candidates when
        // the site had a dozen — including its best-seeded ones. Rank them
        // below every release that actually states its episode, and let
        // try_candidate confirm the episode really is inside before playing.
        (None, None) => {
            assume_batch = true;
            300
        }
        _ => return None,
    };
    if below_720p {
        score -= BELOW_720P_PENALTY;
    } else if !hd {
        score -= SD_PENALTY;
    }
    // A film shares its series' name and so matches it legitimately, but it
    // cannot contain "episode 7". Accepting untagged releases brought these
    // into range ("Ashita no Joe Movie 2", "K-ON! the Movie" for a numbered
    // episode), where they cost a candidate slot before try_candidate's
    // filename check rejects them. Rank them last instead. Only when a
    // numbered episode was actually asked for — for a film, allow_episodeless
    // is set and this is exactly the release wanted.
    let looks_like_film = name_norm.contains("movie")
        || name_norm.contains("gekijouban")
        || name_norm.contains(" film");
    if looks_like_film && !allow_episodeless && exact.is_none() {
        score -= FILM_MISMATCH_PENALTY;
    }
    // A numbered special of the same series ("One Piece - SP - Barto's Secret
    // Room - 01") states the number asked for and matches the title, so it
    // scored as a single-episode hit and was the best candidate for One
    // Piece episode 1. Only a single numbered release: a batch named
    // "S1 + OVA" holds the TV episodes too.
    if !extras && exact.is_some() && !query_norm.split(' ').any(|t| SPECIAL_WORDS.contains(&t))
        && name_norm.split(' ').any(|t| SPECIAL_WORDS.contains(&t))
    {
        score -= SPECIAL_MISMATCH_PENALTY;
    }
    if prefer_dub {
        if is_dub_release(&name_norm) {
            score += DUB_BONUS;
        } else {
            // Decisive rather than a nudge: the old +250 bonus was routinely
            // outweighed by a sub-only release with a healthier swarm or a
            // tighter title match, so asking for a dub got one only when the
            // dub happened to be the best release anyway. `find_candidates`
            // gives this back when no dub exists at all, so a dub-less show
            // is ranked as if the preference had never been expressed.
            score -= NON_DUB_PENALTY;
        }
    } else if is_dub_only_release(&name_norm) {
        // The mirror of the above, and the more common complaint: a release
        // that is English-audio-only is not a substitute for the sub that was
        // asked for -- unlike a dual-audio release, which satisfies either
        // preference and is deliberately not penalized here.
        score -= DUB_ONLY_PENALTY;
    }
    if browser_client && browser_incompatible_codec(&name_norm) {
        score -= BROWSER_INCOMPATIBLE_PENALTY;
    }
    Some((score, assume_batch))
}

async fn search_subsplease(
    client: &reqwest::Client,
    title: &str,
    alts: &[String],
    episode: i64,
    prefer_dub: bool,
) -> Vec<Candidate> {
    let mut out = vec![];
    let url = format!(
        "https://subsplease.org/api/?f=search&tz=UTC&s={}",
        urlencoding_encode(title)
    );
    let resp = match client
        .get(&url)
        .timeout(INDEX_TIMEOUT)
        .send()
        .await
        .and_then(|r| r.error_for_status())
    {
        Ok(r) => r,
        Err(e) => {
            log::warn!("torrent: subsplease search failed: {}", e);
            return out;
        }
    };
    let json: Value = match resp.json().await {
        Ok(j) => j,
        Err(_) => return out,
    };
    let Some(map) = json.as_object() else { return out };
    let query_norm = normalize(title);
    for (_key, item) in map {
        let show = item.get("show").and_then(|v| v.as_str()).unwrap_or("");
        let ep_str = item.get("episode").and_then(|v| v.as_str()).unwrap_or("");
        let show_norm = normalize(show);
        // SubsPlease search is fuzzy; require the whole query in the show name.
        if !title_matches_with_alts(&query_norm, &show_norm, alts) {
            continue;
        }
        // Batch entries look like "01-28", singles like "10" or "10.5".
        let ep = episode as f64;
        let mut score = if let Some((a, b)) = ep_str
            .split_once('-')
            .and_then(|(a, b)| Some((a.trim().parse::<f64>().ok()?, b.trim().parse::<f64>().ok()?)))
        {
            if ep >= a && ep <= b { 1600 } else { continue }
        } else if ep_str.parse::<f64>().map(|e| (e - ep).abs() < 0.01).unwrap_or(false) {
            2000
        } else {
            continue;
        };
        // Prefer exactly-matching show names over longer ones ("Show" vs "Show S2").
        if show_norm == query_norm {
            score += 100;
        }
        if prefer_dub {
            // SubsPlease is sub-only, so it takes the same penalty
            // `score_release` applies to every non-dub release -- and it has
            // to take it here rather than being left alone, because
            // `find_candidates` refunds that penalty across the whole pool
            // when no dub exists anywhere. A candidate that never paid it
            // would collect the refund anyway and end up ranked above the
            // Nyaa releases it was previously tied with.
            score -= NON_DUB_PENALTY;
        }
        let Some(downloads) = item.get("downloads").and_then(|v| v.as_array()) else { continue };
        for d in downloads {
            if d.get("res").and_then(|v| v.as_str()) == Some("1080") {
                if let Some(magnet) = d.get("magnet").and_then(|v| v.as_str()) {
                    out.push(Candidate {
                        name: format!("[SubsPlease] {} - {} (1080p)", show, ep_str),
                        magnet: Some(magnet.to_string()),
                        torrent_url: None,
                        seeders: 50, // not reported by the API; assume healthy
                        seeders_known: false,
                        size_bytes: None,
                        score,
                        // The API states the episode (or range) explicitly, so
                        // there is never anything to assume here.
                        assume_batch: false,
                    });
                }
            }
        }
    }
    out
}

/// Every item of one Nyaa query, unscored (`score` 0), with whether Nyaa
/// marks its uploader trusted.
async fn fetch_nyaa(client: &reqwest::Client, query: &str) -> Vec<(Candidate, bool)> {
    let url = format!(
        "https://nyaa.si/?page=rss&c=1_2&f=0&s=seeders&o=desc&q={}",
        urlencoding_encode(query)
    );
    // A rate-limit or an outage answers with a body that simply has no <item>
    // in it, which is indistinguishable from "this show has no releases" once
    // it reaches the parser — and the symptom, "no streams found", is the same
    // as a genuine miss. Say which one it was, and give a throttled query one
    // more chance before writing the release off: a 429 here doesn't fail a
    // play outright, it quietly shrinks the candidate pool, so the release
    // that wins is whichever survived the throttle rather than the best one.
    let mut body = String::new();
    for attempt in 0..=1 {
        match client.get(&url).timeout(INDEX_TIMEOUT).send().await {
            Ok(r) if r.status() == reqwest::StatusCode::TOO_MANY_REQUESTS && attempt == 0 => {
                tokio::time::sleep(std::time::Duration::from_millis(400)).await;
                continue;
            }
            Ok(r) if !r.status().is_success() => {
                log::warn!("torrent: nyaa search returned HTTP {} for '{}'", r.status(), query);
                return vec![];
            }
            Ok(r) => {
                body = r.text().await.unwrap_or_default();
                break;
            }
            // A timeout or a refused connection on a weak link is not a
            // verdict on the show: the second attempt usually lands once the
            // first has warmed the route, and the alternative is a play that
            // searched with Nyaa's half of the pool missing.
            Err(e) if attempt == 0 && (e.is_timeout() || e.is_connect()) => {
                log::info!("torrent: nyaa search retrying after: {}", e);
                continue;
            }
            Err(e) => {
                log::warn!("torrent: nyaa search failed: {}", e);
                return vec![];
            }
        }
    }
    let item_re = regex_lite::Regex::new(r"(?s)<item>(.*?)</item>").unwrap();
    let field = |item: &str, tag: &str| -> String {
        regex_lite::Regex::new(&format!(r"(?s)<{tag}>(.*?)</{tag}>"))
            .unwrap()
            .captures(item)
            .map(|c| minimal_unescape(c[1].trim()))
            .unwrap_or_default()
    };
    item_re
        .captures_iter(&body)
        .take(40)
        .map(|c| {
            let item = &c[1];
            let torrent_url = field(item, "link");
            let infohash = field(item, "nyaa:infoHash");
            let candidate = Candidate {
                name: field(item, "title"),
                magnet: (!infohash.is_empty()).then(|| magnet_from_infohash(&infohash)),
                torrent_url: (!torrent_url.is_empty()).then_some(torrent_url),
                seeders: field(item, "nyaa:seeders").parse().unwrap_or(0),
                seeders_known: true,
                size_bytes: parse_size(&field(item, "nyaa:size")),
                score: 0,
                assume_batch: false,
            };
            (candidate, field(item, "nyaa:trusted") == "Yes")
        })
        .collect()
}

async fn search_nyaa(
    client: &reqwest::Client,
    query: &str,
    query_title_norm: &str,
    alts: &[String],
    siblings: &SiblingTitles<'_>,
    criteria: ReleaseCriteria,
) -> Vec<Candidate> {
    let mut out = vec![];
    for (mut candidate, trusted) in fetch_nyaa(client, query).await {
        let seeders = candidate.seeders;
        if seeders < 2 {
            continue;
        }
        let Some((mut score, assume_batch)) = score_release(&candidate.name, query_title_norm, alts, siblings, criteria) else {
            continue;
        };
        if trusted {
            score += TRUSTED_BONUS;
        }
        score += seeder_score(seeders);
        // A release nobody is seeding is not a candidate worth spending the
        // startup budget on: try_candidate pays a peer-grace wait and, if any
        // peer does connect, up to the full pre-buffer timeout before giving
        // up — so two of these ahead of a healthy release is most of a minute
        // of the user staring at nothing. Sink them below the healthy ones
        // rather than dropping them, since they are still better than no
        // playback at all when nothing else matched.
        if seeders < LOW_SEEDER_THRESHOLD {
            score -= DEAD_SWARM_PENALTY;
        }
        candidate.score = score;
        candidate.assume_batch = assume_batch;
        out.push(candidate);
    }
    out
}

/// Releases Nyaa lists for these titles with none of `score_release`'s rules
/// applied, best seeded first: for the release picker, so a release the
/// filter wrongly drops can still be chosen by hand. Never for auto-play.
/// `assume_batch` stays clear, so a single-video torrent plays as picked and
/// a pack still has to place the episode through `layout`.
pub async fn unfiltered(client: &reqwest::Client, titles: &[String]) -> Vec<Candidate> {
    let mut queries: Vec<String> = vec![];
    for title in titles {
        for t in std::iter::once(title.clone()).chain(short_title(title)) {
            let q = search_query_form(&t);
            if !q.is_empty() && !queries.iter().any(|e| e.eq_ignore_ascii_case(&q)) {
                queries.push(q);
            }
        }
    }
    // One round: see the concurrency cap in `search_pool`.
    queries.truncate(3);
    let batches = futures_util::future::join_all(queries.iter().map(|q| fetch_nyaa(client, q))).await;
    let found = batches.into_iter().flatten().map(|(c, _)| c).filter(|c| c.seeders > 0).collect();
    let mut all = merge_duplicates(found);
    all.sort_by_key(|c| std::cmp::Reverse(c.seeders));
    all.truncate(40);
    all
}

/// Find ranked torrent candidates for `titles` (AniList romaji/english/
/// synonyms, best first) episode `episode`.
/// How hard to look before answering.
///
/// The two callers want opposite things. The play path wants the *first*
/// releases that will actually play, as fast as possible; the release picker
/// wants everything there is, because the user opened it precisely to see the
/// options the auto-pick passed over.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Breadth {
    /// Stop once the pool holds enough healthy, episode-stating releases to
    /// fill the shortlist `resolve` actually races.
    Fast,
    /// Query every title variant, always.
    Full,
}

/// Candidates of this quality make further querying pointless for the play
/// path: the release names its episode (so no in-torrent verification is
/// needed to know it is the right one), its swarm is above the
/// probably-dead line, and it survived scoring with room to spare -- a
/// browser-incompatible release, penalized by 1200, can never clear this.
fn is_strong(c: &Candidate) -> bool {
    !c.assume_batch && c.seeders >= LOW_SEEDER_THRESHOLD && c.score >= 600
}

/// How many of the pool's candidates `resolve` will ever touch: it slices the
/// top four, races two of them and keeps the other two as sequential
/// fallbacks. Everything past this is a longer list nothing reads.
pub(crate) const SHORTLIST_SIZE: usize = 4;
/// How many *strong* candidates are enough to stop querying. Only the raced
/// pair needs to clear that bar -- see `enough_candidates`, which requires the
/// rest of the shortlist to be merely viable.
const ENOUGH_STRONG_CANDIDATES: usize = 2;

pub async fn find_candidates(
    client: &reqwest::Client,
    titles: &[String],
    related_titles: &[String],
    criteria: ReleaseCriteria,
    entry_season: Option<u32>,
    breadth: Breadth,
) -> Vec<Candidate> {
    // Expand season-naming variants and short forms, keep order, dedupe, cap
    // the fan-out. Each title is followed immediately by its own short form so
    // the cap can never keep a title while dropping the variant of it that
    // works.
    let mut expanded: Vec<String> = vec![];
    for t in titles {
        for v in title_variants(t).into_iter().flat_map(|v| {
            let short = short_title(&v);
            std::iter::once(v).chain(short)
        }) {
            if !v.trim().is_empty() && !expanded.iter().any(|e| normalize(e) == normalize(&v)) {
                expanded.push(v);
            }
        }
    }
    expanded.truncate(4);

    // Every title AniList has for this entry, normalized. Used only to tell an
    // alias apart from a title continuation after a dash — see `segments`.
    // Taken from `titles` rather than `expanded` so the cap above, which exists
    // to bound the number of *searches*, doesn't also narrow what counts as an
    // alias.
    let alts: Vec<String> = titles.iter().map(|t| normalize(t)).collect();
    let siblings = SiblingTitles { own: titles, related: related_titles };

    let all = search_pool(client, &expanded, &alts, &siblings, criteria, entry_season, breadth).await;
    // A release that names this episode outright means the search worked;
    // everything below is the failure path. What is left is either a show with
    // no releases at all or one whose releases number this cour the way the
    // franchise does rather than the way this AniList entry does, and only the
    // second is worth another round-trip.
    //
    // "Names it outright" and not `!assume_batch`: a name parsing as a *range*
    // that happens to span the wanted number also scores, and also arrives
    // with `assume_batch` clear. Trusting that would let a franchise pack
    // listed as "01-13" -- cour one's episodes -- stand in for cour four's
    // episode 1 and suppress the rescue, which is the wrong-content failure
    // this whole path exists to avoid. The cost is that a pool of nothing but
    // range batches now pays for the probe (one Nyaa round, ~700ms) before
    // being handed back unchanged; a pool with no exact match in it was
    // already the weak case.
    if all.iter().any(|c| filename_episode(&c.name) == Some(criteria.episode)) {
        return all;
    }
    let Some(offset) = probe_absolute_offset(client, &expanded, &alts, &siblings, criteria).await
    else {
        return all;
    };
    let absolute = ReleaseCriteria { episode: criteria.episode + offset, ..criteria };
    log::info!(
        "[resolve] torrent search re-running at absolute episode {} (offset {})",
        absolute.episode, offset
    );
    let rescued: Vec<Candidate> = search_pool(client, &expanded, &alts, &siblings, absolute, entry_season, breadth)
        .await
        .into_iter()
        // The offset moved the *search* onto the franchise's numbering; the
        // file-selection side (`layout::select`, via `CandidateContext`) still
        // asks for this entry's own relative episode. That disagreement is
        // harmless for a release that names one episode -- it holds a single
        // video file and layout is never consulted -- and is a wrong-episode
        // bug waiting to happen for a pack, where layout would go looking for
        // a file literally numbered 1. Keep only the former.
        .filter(|c| !c.assume_batch)
        .collect();
    if rescued.is_empty() { all } else { rescued }
}

/// One full search of every index for `criteria`, over titles already expanded
/// into their season variants and short forms.
///
/// Split out of `find_candidates` so the whole wave can be run a second time
/// against a different episode number -- see `probe_absolute_offset`. Nothing
/// here is aware of that; it searches for exactly the episode it is handed.
async fn search_pool(
    client: &reqwest::Client,
    expanded: &[String],
    alts: &[String],
    siblings: &SiblingTitles<'_>,
    criteria: ReleaseCriteria,
    entry_season: Option<u32>,
    breadth: Breadth,
) -> Vec<Candidate> {
    let episode = criteria.episode;
    let prefer_dub = criteria.prefer_dub;
    let mut all: Vec<Candidate> = vec![];

    // The per-episode queries can never legitimately match an untagged
    // release, so they always score with allow_episodeless off regardless of
    // what the caller asked for; only the batch query honours it.
    let single = ReleaseCriteria { allow_episodeless: false, ..criteria };
    // Nyaa queries grouped by title variant rather than flat, because a
    // *round* is the unit of work that can be skipped: the variants are
    // ordered worst-last (AniList romaji/english, then short forms), so once
    // a round has produced enough playable releases the remaining rounds are
    // querying progressively less likely spellings of a title that already
    // worked.
    let mut rounds: Vec<Vec<(String, String, ReleaseCriteria)>> = vec![];
    for title in expanded {
        let norm = normalize(title);
        // Nyaa's own full-text search takes the query literally, so title
        // punctuation narrows it. AniList's romaji is the canonical,
        // punctuated form ("Toradora!"), and searching that verbatim returned
        // roughly half the results that the bare word did -- releases are
        // named without it. Matching is unaffected either way: `norm` still
        // governs what counts as a hit, and normalize() already discards
        // punctuation.
        let q_title = format!("{}{}", search_query_form(title), sibling_exclusions(siblings));
        rounds.push(vec![
            (format!("{} - {:02}", q_title, episode), norm.clone(), single),
            // Nyaa's search is an AND over terms, so the episode has to be
            // spelled the way the release spells it or the query returns
            // nothing at all. "Rich Girl Caretaker - 06" returned 0 items
            // while "Rich Girl Caretaker S01E06" returned 5: every group on
            // that show uses the SxxEyy convention and none uses " - NN".
            (
                format!("{} S{:02}E{:02}", q_title, season_of(&norm), episode),
                norm.clone(),
                single,
            ),
            (format!("{} 1080p", q_title), norm.clone(), criteria),
        ]);
        // The title without its first word, searched but still matched as
        // the whole title. Nyaa searches words literally, so a group that
        // splits that word differently is invisible to the full title:
        // "Tenkousaki no Seiso ... - 10" found no Erai-raws release, whose
        // names say "Tenkou-saki", while the same query without its first
        // word listed 21 of them. Only for a long title, where the words
        // left are still specific to the one show.
        let words: Vec<&str> = q_title.split_whitespace().collect();
        if rounds.len() == 1 && words.len() >= 6 {
            if let Some(round) = rounds.last_mut() {
                round.push((format!("{} {:02}", words[1..].join(" "), episode), norm, single));
            }
        }
    }
    // Last, and so only reached when the rounds above came up short: the bare
    // title and its season pack. A finished show is mostly shared as season
    // packs named with whatever resolution spelling the group liked, and Nyaa
    // matches words literally, so "<title> 1080p" never lists
    // "(1920x1080_Blu-Ray_FLAC)" or "[10bit BD 720p]". Valkyria Chronicles
    // (2009) found nothing at all without the bare title, while those two
    // packs had 15 and 11 seeders (2026-09-23).
    //
    // The bare title alone is not enough once a newer season airs: Nyaa's RSS
    // ignores `s=seeders` and answers the 75 newest items, so "Classroom of
    // the Elite" listed nothing but season 4 episodes and season 1 had two
    // candidates, both wrong (2026-12-06). "Classroom of the Elite S01"
    // listed the Clara and YURASUKA season 1 packs, 49 and 58 seeders.
    let bare: Vec<(String, String, ReleaseCriteria)> = expanded
        .iter()
        .flat_map(|title| {
            let norm = normalize(title);
            let q_title = format!("{}{}", search_query_form(title), sibling_exclusions(siblings));
            [
                (format!("{} S{:02}", q_title, season_of(&norm)), norm.clone(), criteria),
                (q_title, norm, criteria),
            ]
        })
        .collect();
    // At either breadth: the release sheet and the hourly dub check search
    // `Full`, and two more Nyaa rounds on every one of those calls is load
    // Nyaa answers by throttling, which silently shrinks every pool.
    // Four, the concurrency cap below: a title's pack and bare queries stay in
    // one round, and two titles per round keeps the round count it had when
    // only the bare title was asked.
    let bare_from = rounds.len();
    for chunk in bare.chunks(4) {
        rounds.push(chunk.to_vec());
    }
    // Concurrent, but only so far. Measured against the live site, four
    // concurrent Nyaa requests all answer 200 while eight return two 429s and
    // twelve return six. Every throttled query is a silently smaller candidate
    // pool. A round is three queries, so it fits inside that budget whole and
    // no round is ever split across two waves.
    const MAX_CONCURRENT_NYAA_QUERIES: usize = 4;
    debug_assert!(rounds.iter().all(|r| r.len() <= MAX_CONCURRENT_NYAA_QUERIES));

    // One wave across both hosts rather than two phases. These were run one
    // after another -- SubsPlease, then AnimeTosho (since retired), then Nyaa --
    // with each phase's result deciding whether the next ran, which on a cold
    // play meant paying all three round-trips end to end before the first
    // candidate could be tried. Nothing about SubsPlease's answer changes what
    // to ask Nyaa, and the throttling that forces Nyaa into rounds is
    // per-host, so the first round of each belongs in the same wave. Only the
    // *later* Nyaa rounds are conditional, and those are the ones worth
    // skipping: they re-ask progressively less likely spellings of a title the
    // first round already answered.
    let first_wave = std::time::Instant::now();
    let subs_all = futures_util::future::join_all(
        expanded
            .iter()
            .map(|title| search_subsplease(client, title, alts, episode, prefer_dub)),
    );
    let nyaa_first = async {
        match rounds.first() {
            Some(queries) => {
                futures_util::future::join_all(
                    queries
                        .iter()
                        .map(|(q, norm, crit)| search_nyaa(client, q, norm, alts, siblings, *crit)),
                )
                .await
            }
            None => vec![],
        }
    };
    let (subs_batches, nyaa_batches) = tokio::join!(subs_all, nyaa_first);
    for batch in subs_batches.into_iter().chain(nyaa_batches) {
        all.extend(batch);
    }
    let first_wave_ms = first_wave.elapsed().as_millis();
    // Merged before counting, not after: the same release listed by both Nyaa
    // and SubsPlease is one candidate, and counting it twice is how a pool
    // holding a single usable release satisfies a threshold that exists to
    // guarantee fallbacks.
    all = merge_duplicates(all);
    // Out before counting: `try_candidate` refuses every one of them, so a
    // pool they fill only looks full. Classroom of the Elite S1E11 got 12
    // candidates, every one S03E11 or S04E11, which skipped the season-pack
    // round that finds the S01 packs, and the play failed outright (2026-12-08).
    all.retain(|c| !names_another_season(&c.name, entry_season));

    let mut query_count = rounds.first().map(|r| r.len()).unwrap_or(0);
    let later_rounds = std::time::Instant::now();
    for (round, queries) in rounds.iter().enumerate().skip(1) {
        if (breadth == Breadth::Fast || round >= bare_from) && enough_candidates(&all) {
            log::info!(
                "[resolve] torrent search stopping before round {}/{}: {} strong candidates",
                round + 1,
                rounds.len(),
                all.iter().filter(|c| is_strong(c)).count()
            );
            break;
        }
        query_count += queries.len();
        for batch in futures_util::future::join_all(
            queries
                .iter()
                .map(|(q, norm, crit)| search_nyaa(client, q, norm, alts, siblings, *crit)),
        )
        .await
        {
            all.extend(batch);
        }
        all = merge_duplicates(all);
        all.retain(|c| !names_another_season(&c.name, entry_season));
    }
    // The two halves cost very different things: the first wave is one
    // round-trip against both hosts at once, while the rest is Nyaa alone,
    // throttled into chunks of four. Separated because the fix for a slow one
    // is not the fix for a slow other -- fewer title variants versus a
    // different concurrency cap.
    log::info!(
        "[resolve] torrent search titles={} wave1={}ms later_nyaa={}ms queries={} candidates={} strong={}",
        expanded.len(),
        first_wave_ms,
        later_rounds.elapsed().as_millis(),
        query_count,
        all.len(),
        all.iter().filter(|c| is_strong(c)).count()
    );

    // A dub preference is a preference between releases that exist, not a
    // filter. `score_release` sinks every non-dub release by
    // NON_DUB_PENALTY so a dub always wins when there is one -- but on a show
    // with no dub at all that penalty lands on every candidate equally, which
    // changes no ordering and pushes the whole pool under `is_strong`'s
    // absolute bar. Give it back when nothing was preferred over anything.
    if prefer_dub && !all.iter().any(|c| is_dub_release(&normalize(&c.name))) {
        for c in all.iter_mut() {
            c.score += NON_DUB_PENALTY;
        }
    }

    all.sort_by(|a, b| {
        b.score
            .cmp(&a.score)
            .then(b.torrent_url.is_some().cmp(&a.torrent_url.is_some()))
            .then(b.seeders.cmp(&a.seeders))
    });
    all
}

/// What a release adds to this AniList entry's own episode numbering, read off
/// the numbers the releases themselves state.
///
/// A cour split off into its own AniList entry is numbered twice: AniList gives
/// "BLEACH: Sennen Kessen-hen - Kashin-tan" (id 185874) episodes 1-10 while
/// every group on Nyaa continues the franchise's count, so its first episode
/// ships as 41. Nothing is named "- 01", so the per-episode queries return zero
/// items and the entry has no candidates at all. Measured 2026-09-07: one
/// untagged AV1 pack, score 380, which `layout` then refuses.
///
///   [ToonsHub] BLEACH Thousand-Year Blood War S01E41 1080p CR WEB-DL ...
///   [AnoZu] Bleach S17E41 ... | Bleach: Thousand-Year Blood War - The Calamity
///   [Doomdos] - BLEACH_ Thousand-Year Blood War - The Calamity - 41 [1080p ...]
///   [Lazier] Bleach Thousand-Year Blood War - 41 (WEB 1080p EAC3) | ...
///
/// Sister to `absolute_episode`, which does the same job for the files inside
/// one pack, and guarded the same way: the stated numbers must form a
/// contiguous run, that run must be exactly as long as this entry has *aired*,
/// and it must start past this entry's own last episode. The length check is
/// what makes `lo` trustworthy rather than a guess. Nyaa's feed is ordered by
/// seeders and read up to a cap, so a busy title can hand back a sample with
/// the earliest episode missing -- and a sample of 42..47 for a cour with 7
/// episodes out is 6 long, not 7, so it is refused instead of shifting every
/// episode by one.
///
/// `aired` rather than `episode_count` because AniList publishes the whole
/// cour's length as soon as it is announced: this entry says 10 episodes while
/// 7 exist. Comparing against 10 would refuse every airing cour, which is
/// exactly when a viewer hits this.
pub fn absolute_offset(
    stated: &[i64],
    episode_count: Option<i64>,
    aired: Option<i64>,
) -> Option<i64> {
    let (count, aired) = (episode_count?, aired?);
    // Two numbers is the least that can establish a run at all; one release
    // stating a number says nothing about where the run begins.
    if aired < 2 || aired > count {
        return None;
    }
    let mut nums: Vec<i64> = stated.to_vec();
    nums.sort_unstable();
    nums.dedup();
    let (&lo, &hi) = (nums.first()?, nums.last()?);
    if hi - lo + 1 != nums.len() as i64 || nums.len() as i64 != aired {
        return None;
    }
    // The run has to start past everything this entry numbers itself, or the
    // two readings of it are indistinguishable -- the same ambiguity
    // `absolute_episode` refuses on: for a 12-episode Part 2 shipped as
    // 12-23, relative episode 12 and absolute release 12 both exist and are
    // different episodes. Costs the fix a franchise whose earlier cour is
    // shorter than this one; that is the case where the evidence genuinely
    // does not say, and guessing it plays the wrong episode.
    if lo <= count {
        return None;
    }
    Some(lo - 1)
}

/// Ask each title variant what episode numbers its releases actually carry,
/// and infer the offset from them.
///
/// One extra Nyaa query per variant, and only ever on the path that was about
/// to answer "no streams found" -- the episodeless query is the one form that
/// cannot come back empty just because the episode is spelled differently, so
/// it is the only one worth re-asking. Runs against every variant at once
/// because the romaji and English spellings return different subsets of the
/// same releases (measured: 19 items for "Kashin-tan", 25 for "The Calamity",
/// both covering 41-47), and the union is what has to be contiguous.
async fn probe_absolute_offset(
    client: &reqwest::Client,
    expanded: &[String],
    alts: &[String],
    siblings: &SiblingTitles<'_>,
    criteria: ReleaseCriteria,
) -> Option<i64> {
    // An OVA/specials entry is numbered against its franchise's specials
    // sequence, which `ReleaseCriteria::extras` and `strip_extras_marker`
    // already handle; a film has no episode number to shift at all.
    if criteria.extras || criteria.allow_episodeless {
        return None;
    }
    // Nothing to verify an inferred run against, so nothing this could find
    // would be more than a guess. Checked up front rather than left to
    // `absolute_offset`, which is only reached after the queries are paid for.
    if criteria.episode_count.is_none() || criteria.aired_episodes.is_none() {
        return None;
    }
    let stated: Vec<i64> = futures_util::future::join_all(expanded.iter().map(|title| {
        let query = format!("{} 1080p", search_query_form(title));
        let norm = normalize(title);
        async move { stated_episodes(client, &query, &norm, alts, siblings).await }
    }))
    .await
    .into_iter()
    .flatten()
    .collect();
    let offset = absolute_offset(&stated, criteria.episode_count, criteria.aired_episodes)?;
    // The episode asked for has to land inside the run the releases actually
    // cover; an offset says nothing about an episode that has not aired.
    let absolute = criteria.episode + offset;
    stated.contains(&absolute).then_some(offset)
}

/// The episode numbers stated by releases that name this entry, ignoring which
/// episode was asked for.
///
/// Deliberately not `search_nyaa` with a loosened filter: `score_release`
/// rejects a wrong-episode release and a wrong-*show* release identically, and
/// the whole question here is which of the two happened.
async fn stated_episodes(
    client: &reqwest::Client,
    query: &str,
    query_title_norm: &str,
    alts: &[String],
    siblings: &SiblingTitles<'_>,
) -> Vec<i64> {
    let url = format!(
        "https://nyaa.si/?page=rss&c=1_2&f=0&s=seeders&o=desc&q={}",
        urlencoding_encode(query)
    );
    let Ok(resp) = client.get(&url).timeout(INDEX_TIMEOUT).send().await else { return vec![] };
    if !resp.status().is_success() {
        log::warn!("torrent: nyaa numbering probe returned HTTP {} for '{}'", resp.status(), query);
        return vec![];
    }
    let Ok(body) = resp.text().await else { return vec![] };
    let item_re = regex_lite::Regex::new(r"(?s)<item>(.*?)</item>").unwrap();
    let title_re = regex_lite::Regex::new(r"(?s)<title>(.*?)</title>").unwrap();
    let mut out = vec![];
    for c in item_re.captures_iter(&body).take(40) {
        let Some(name) = title_re.captures(&c[1]).map(|t| minimal_unescape(t[1].trim())) else {
            continue;
        };
        if !title_matches_with_alts(query_title_norm, &name, alts)
            || names_a_sibling(&normalize(&name), siblings.own, siblings.related)
        {
            continue;
        }
        if let Some(ep) = filename_episode(&name) {
            out.push(ep);
        }
    }
    out
}

/// Collapse the several listings of one release into one candidate.
///
/// Nyaa, SubsPlease and SeaDex often list the same release -- and the
/// listings are not interchangeable. Their seeder counts come from separate
/// sources, and Nyaa's own `trusted` flag adds a bonus the other copies never
/// get, so the scores differ and a
/// score-ordered `retain` would keep whichever copy happened to win and throw
/// away whatever the other one knew. Keep the best score, the best-known
/// swarm, and any direct `.torrent` URL either of them had -- that last one
/// is the reason to keep it whichever listing carried it, since it skips the DHT
/// metadata round-trip a magnet costs on the play path.
///
/// Listings are matched by infohash first and by name second. SubsPlease's
/// own API names a release "[SubsPlease] Show - 03 (1080p)" while Nyaa lists
/// the same torrent as "... (1080p) [674ED301].mkv", so by name alone the
/// API's copy -- magnet only, and a swarm it never reports -- ranked first on
/// its assumed 50 seeders, next to a Nyaa copy that knew both the real count
/// and a `.torrent` URL (Buddy Daddies 03, 2026-09-23).
fn merge_duplicates(candidates: Vec<Candidate>) -> Vec<Candidate> {
    let mut out: Vec<Candidate> = Vec::with_capacity(candidates.len());
    let mut index: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    for mut c in candidates {
        let name_key = normalize(&c.name);
        let hash_key = c.magnet.as_deref().and_then(magnet_infohash).map(|h| format!("btih:{h}"));
        let found = hash_key.as_ref().and_then(|k| index.get(k)).or_else(|| index.get(&name_key)).copied();
        match found {
            Some(i) => {
                let kept: &mut Candidate = &mut out[i];
                // A count some tracker reported beats one an index assumed.
                // The assumed one never paid the dead-swarm penalty either,
                // so it pays it here when the real count turns out that low.
                if c.seeders_known && !kept.seeders_known {
                    if kept.seeders >= LOW_SEEDER_THRESHOLD && c.seeders < LOW_SEEDER_THRESHOLD {
                        kept.score -= DEAD_SWARM_PENALTY;
                    }
                    kept.seeders = c.seeders;
                    kept.seeders_known = true;
                } else if kept.seeders_known && !c.seeders_known {
                    if c.seeders >= LOW_SEEDER_THRESHOLD && kept.seeders < LOW_SEEDER_THRESHOLD {
                        c.score -= DEAD_SWARM_PENALTY;
                    }
                } else {
                    kept.seeders = kept.seeders.max(c.seeders);
                }
                kept.score = kept.score.max(c.score);
                if kept.size_bytes.is_none() {
                    kept.size_bytes = c.size_bytes;
                }
                if kept.torrent_url.is_none() {
                    kept.torrent_url = c.torrent_url;
                }
                if kept.magnet.is_none() {
                    kept.magnet = c.magnet;
                }
                // Only one of the two listings needs to have named the episode
                // for the pair to stop being a guess.
                kept.assume_batch = kept.assume_batch && c.assume_batch;
                // Either spelling of this release now leads here: a third
                // listing may share only the name of the second.
                index.entry(name_key).or_insert(i);
                if let Some(k) = hash_key {
                    index.entry(k).or_insert(i);
                }
            }
            None => {
                index.insert(name_key, out.len());
                if let Some(k) = hash_key {
                    index.insert(k, out.len());
                }
                out.push(c);
            }
        }
    }
    out
}

/// For a download, the smallest release that is still as good a match,
/// first. Streaming takes the best-ranked release, which is SubsPlease's
/// 1080p H.264 at 1.4 GB an episode; the same episodes came as 587 MB (Frieren
/// S2 05) and 225 MB (Buddy Daddies 03) in 1080p HEVC, and 715 MB in 720p
/// (2026-09-23), which on a phone is most of its storage per season.
///
/// Absolute rather than "within so many points of the best": SubsPlease's API
/// scores on its own 2000 scale, so nothing from Nyaa is ever near it. What
/// qualifies is a named episode (not a guessed pack, whose size is the whole
/// pack), a swarm measured at twice the dead line, a known size, and the same
/// sub/dub kind as the top pick. A 720p release keeps its place despite
/// `SD_PENALTY`; dub-only, specials and wrong-kind releases fall under 600.
/// AV1 is left out: the smallest Frieren S2 05 was an AV1 encode, which only
/// the newest iPhones decode in hardware, and in software it costs battery
/// on every episode. Everything else keeps its order behind them.
pub(crate) fn prefer_smaller(candidates: &mut Vec<Candidate>) {
    let want_dub = candidates.first().is_some_and(|c| is_dub_release(&normalize(&c.name)));
    let eligible = |c: &Candidate| {
        !c.assume_batch
            && c.score >= 600
            && c.seeders_known
            && c.seeders >= 2 * LOW_SEEDER_THRESHOLD
            && c.size_bytes.is_some()
            && is_dub_release(&normalize(&c.name)) == want_dub
            && !normalize(&c.name).split(' ').any(|t| t == "av1")
    };
    let (mut small, rest): (Vec<Candidate>, Vec<Candidate>) =
        std::mem::take(candidates).into_iter().partition(eligible);
    small.sort_by_key(|c| c.size_bytes.unwrap_or(u64::MAX));
    small.extend(rest);
    *candidates = small;
}

/// A named episode on a thin swarm yields to a pack with a real one.
///
/// Ranking puts any release that names its episode far above any pack, and
/// seeders only add a capped square-root bonus on top, so a single episode with
/// 5 seeders beat a dual-audio BD pack with 73 (Genjitsu Shugi Yuusha ep 2,
/// 2026-10-23: 2100 against 453). The 5-seeder swarm held one live peer that
/// stalled for minutes at a time and the episode never buffered; picking the
/// pack by hand loaded in 1.2s. Only swapped when the top pick is at or below
/// the dead line and the alternative is four times past it, so a normal show
/// keeps its order. The alternative still has to have scored as a plausible
/// match (a wrong-audio or special release sits far below 300) and is not a
/// remux, whose per-episode size a thin connection cannot stream. The pack is
/// still checked for the episode by `try_candidate`, and the old top pick stays
/// as the fallback behind it.
pub(crate) fn prefer_healthy_swarm(candidates: &mut Vec<Candidate>) {
    let thin = candidates
        .first()
        .is_some_and(|c| c.seeders_known && c.seeders <= LOW_SEEDER_THRESHOLD);
    if !thin {
        return;
    }
    let healthy = candidates
        .iter()
        .enumerate()
        .skip(1)
        .filter(|(_, c)| {
            c.seeders_known
                && c.seeders >= 4 * LOW_SEEDER_THRESHOLD
                && c.score >= 300
                && !normalize(&c.name).split(' ').any(|t| t == "remux")
        })
        .max_by_key(|(_, c)| (c.seeders, c.score))
        .map(|(i, _)| i);
    if let Some(i) = healthy {
        let pick = candidates.remove(i);
        candidates.insert(0, pick);
    }
}

/// A candidate `resolve` would actually be willing to spend startup budget
/// on: its swarm is above the probably-dead line and it scored well enough to
/// be a plausible match, without the stricter "names its own episode" bar
/// `is_strong` sets.
fn is_viable(c: &Candidate) -> bool {
    c.seeders >= LOW_SEEDER_THRESHOLD && c.score >= 400
}

/// Whether the pool already holds everything `resolve` can reach, so further
/// querying would only lengthen a list nothing will read.
///
/// Two bars, because `resolve` needs two different things. It races the top
/// two candidates, so at least that many have to be *strong* -- a pair of
/// near-dead guesses racing each other is not a head start. And it keeps two
/// more as sequential fallbacks, so the shortlist it slices has to be full;
/// those two only ever get tried after the raced pair failed, which is
/// exactly when being picky about them stops being worth another round-trip
/// to Nyaa.
///
/// Counting distinct releases matters here: before `merge_duplicates` existed
/// the same release listed by two indexes counted twice, so a pool that could
/// only ever race one thing satisfied a threshold meant to guarantee three
/// more behind it.
fn enough_candidates(all: &[Candidate]) -> bool {
    all.iter().filter(|c| is_strong(c)).count() >= ENOUGH_STRONG_CANDIDATES
        && all.iter().filter(|c| is_viable(c)).count() >= SHORTLIST_SIZE
}

pub(crate) fn urlencoding_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len() * 3);
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            b' ' => out.push_str("%20"),
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

/// The tallest resolution a release name states ("1080p", "[480p]",
/// "1920x1080"), or `None` when it states none. Many BD and WEB names do not.
pub(crate) fn stated_height(name: &str) -> Option<u32> {
    static RE: std::sync::LazyLock<regex_lite::Regex> = std::sync::LazyLock::new(|| {
        regex_lite::Regex::new(r"(?i)(?:^|[^0-9])(?:\d{3,4}x(\d{3,4})(?:[^0-9a-z]|$)|(\d{3,4})[pi](?:[^a-z]|$))").unwrap()
    });
    RE.captures_iter(name)
        .filter_map(|c| c.get(1).or(c.get(2))?.as_str().parse::<u32>().ok())
        .filter(|h| (240..=4320).contains(h))
        .max()
}

/// Whether a release fails a resolution floor: it states a height under `min`,
/// or states none. A name that states none is no proof of HD: "Vampire Knight
/// (Complete Series) [Dual Audio]" came down at 720x406 (measured with
/// ffprobe) after a stated-only floor let it through.
pub(crate) fn lacks_height(name: &str, min: u32) -> bool {
    !stated_height(name).is_some_and(|h| h >= min)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// No franchise relations known — how every pre-existing assertion here
    /// was written, and what the sibling check degrades to when AniList has
    /// nothing to say about an entry's relatives.
    pub(super) const NO_SIBLINGS: SiblingTitles<'static> = SiblingTitles { own: &[], related: &[] };

    #[test]
    fn nyaa_sizes_are_read_in_binary_units_and_nonsense_is_none() {
        assert_eq!(parse_size("6.6 GiB"), Some(7_086_696_038));
        assert_eq!(parse_size("700.0 MiB"), Some(734_003_200));
        assert_eq!(parse_size("1.2 TiB"), Some(1_319_413_953_331));
        assert_eq!(parse_size("512 Bytes"), Some(512));
        assert_eq!(parse_size(""), None);
        assert_eq!(parse_size("6.6"), None);
        assert_eq!(parse_size("6.6 GB"), None);
        assert_eq!(parse_size("big GiB"), None);
    }

    fn candidate(score: i64, seeders: u64, assume_batch: bool) -> Candidate {
        Candidate {
            name: "release".into(),
            magnet: None,
            torrent_url: None,
            seeders,
            score,
            assume_batch,
            seeders_known: true,
            size_bytes: None,
        }
    }

    #[test]
    fn height_floor_reads_the_stated_resolution() {
        let lacks = |n: &str| lacks_height(n, 1080);
        assert!(lacks("[Erai-raws] Vampire Knight - 01 ~ 13 [480p]"));
        assert!(lacks("[Group] Show - 05 [720p][HEVC]"));
        assert!(lacks("Show S01E05 576p WEB"));
        assert!(!lacks("[Group] Show - 05 (1080p)"));
        assert!(!lacks("[GHOST] Vampire Knight (BD 1080p HEVC)"));
        assert!(!lacks("Show S01 2160p UHD BluRay"));
        assert!(!lacks("Show 1920x1080 x264"));
        assert!(lacks("Show 1280x720 x264"));
        assert!(!lacks("[Group] Show [1080p][720p]"));
        // States nothing: not proof of HD (the measured 720x406 case).
        assert!(lacks("Vampire Knight (Complete Series) [Dual Audio]"));
        assert!(lacks("[coldhell] Vampire Knight"));
        assert!(lacks("[Group] Show [BD 10bit x265 FLAC]"));
        assert_eq!(stated_height("[Group] Show - 480 [HEVC]"), None);
    }

    fn named(name: &str, score: i64, seeders: u64) -> Candidate {
        Candidate { name: name.into(), ..candidate(score, seeders, false) }
    }

    #[test]
    fn a_thin_single_episode_yields_to_a_pack_with_a_real_swarm() {
        let mut pool = vec![
            named("[SubsPlease] Show - 02 (1080p)", 2100, 5),
            named("[Erai-raws] Show - 02 [1080p]", 1140, 5),
            named("[EMBER] Show (Season 1) [BDRip] [1080p Dual Audio HEVC 10 bits] (Batch)", 453, 73),
            named("[neoHEVC] Show [BD 1080p x265 HEVC AAC] [Dual Audio]", 378, 19),
        ];
        prefer_healthy_swarm(&mut pool);
        assert!(pool[0].name.starts_with("[EMBER]"));
        assert!(pool[1].name.starts_with("[SubsPlease]"), "the old top pick stays as the fallback");
    }

    #[test]
    fn a_healthy_top_pick_keeps_its_place() {
        let mut pool = vec![
            named("[SubsPlease] Show - 02 (1080p)", 2100, 40),
            named("[EMBER] Show (Batch)", 453, 500),
        ];
        prefer_healthy_swarm(&mut pool);
        assert!(pool[0].name.starts_with("[SubsPlease]"));
    }

    #[test]
    fn a_remux_or_a_poor_match_is_never_the_healthy_alternative() {
        let mut pool = vec![
            named("[SubsPlease] Show - 02 (1080p)", 2100, 3),
            named("[TTGA] Show [BD Remux] [1080p Dual Audio TrueHD AVC] (Batch)", 359, 90),
            named("Show English Dub 1080p", -900, 200),
        ];
        prefer_healthy_swarm(&mut pool);
        assert!(pool[0].name.starts_with("[SubsPlease]"));
    }

    /// The releases Nyaa carried for the fourth cour of Bleach: Thousand-Year
    /// Blood War on 2026-09-07, one per group and one per episode that had
    /// aired. AniList calls this entry (id 185874) episodes 1-10; every one of
    /// these numbers the same episodes 41-47.
    const BLEACH_CALAMITY_RELEASES: &[&str] = &[
        "[ToonsHub] BLEACH Thousand-Year Blood War S01E41 1080p CR WEB-DL AAC2.0 H.264 (BLEACH: Sennen Kessen-hen - Kashin-tan, Multi-Subs)",
        "[AnoZu] Bleach S17E42 1080p CR WEB-DL AAC 2.0 H.264 | Bleach: Thousand-Year Blood War - The Calamity | Bleach: Sennen Kessen-hen - Kashin-tan",
        "[Lazier] Bleach Thousand-Year Blood War - 43 (WEB 1080p EAC3) | Bleach: Thousand-Year Blood War - The Calamity | Bleach: Sennen Kessen Hen - Kashin Tan",
        "[Doomdos] - BLEACH Thousand-Year Blood War - The Calamity - 44 [1080p IQ WEB-DL]",
        "BLEACH Thousand Year Blood War S04E45 DEFEND YOU 1080p CR WEB-DL AAC2.0 H.264-VARYG (Bleach: Sennen Kessen-hen - Kashin-tan, Multi-Subs)",
        "[ToonsHub] Bleach Thousand-Year Blood War S01E46 1080p BILI WEB-DL AAC2.0 H.265 (BLEACH: Sennen Kessen-hen - Kashin-tan, Multi-Subs)",
        "[AnoZu] Bleach S17E47 1080p CR WEB-DL AAC 2.0 H.264 | Bleach: Thousand-Year Blood War - The Calamity | Bleach: Sennen Kessen-hen - Kashin-tan",
    ];

    fn stated(names: &[&str]) -> Vec<i64> {
        names.iter().filter_map(|n| filename_episode(n)).collect()
    }

    /// The bug: asking for episode 1 of a cour whose releases all start at 41
    /// found nothing, because nothing on Nyaa is named "- 01".
    #[test]
    fn a_cour_numbered_by_its_franchise_maps_its_first_episode_onto_the_release_number() {
        let nums = stated(BLEACH_CALAMITY_RELEASES);
        assert_eq!(nums, vec![41, 42, 43, 44, 45, 46, 47], "release numbering misread");
        // 10 announced, 7 aired.
        assert_eq!(absolute_offset(&nums, Some(10), Some(7)), Some(40));
    }

    /// Every listing of every episode arrives, so the same number shows up
    /// several times -- that must not make the run look longer than it is.
    #[test]
    fn duplicate_listings_of_one_episode_do_not_lengthen_the_run() {
        let mut nums = stated(BLEACH_CALAMITY_RELEASES);
        nums.extend(stated(BLEACH_CALAMITY_RELEASES));
        assert_eq!(absolute_offset(&nums, Some(10), Some(7)), Some(40));
    }

    /// The wrong-episode hazard this is guarded against. Nyaa's feed is
    /// ordered by seeders and read up to a cap, so a busy title can hand back
    /// a sample the first episode has fallen out of. Taking its minimum would
    /// shift every episode by one and play episode 2 for a request for
    /// episode 1; the run being one short of what has aired says so.
    #[test]
    fn a_sample_missing_the_first_episode_is_refused_rather_than_shifted() {
        let nums: Vec<i64> = stated(BLEACH_CALAMITY_RELEASES).into_iter().filter(|e| *e != 41).collect();
        assert_eq!(nums.len(), 6);
        assert_eq!(absolute_offset(&nums, Some(10), Some(7)), None);
    }

    /// A gap in the middle is the same evidence problem: whatever produced it
    /// could equally have eaten the start of the run.
    #[test]
    fn a_run_with_a_hole_in_it_is_refused() {
        assert_eq!(absolute_offset(&[41, 42, 44, 45, 46, 47, 48], Some(10), Some(7)), None);
    }

    /// The ordinary case, and the one that must never move: a cour whose
    /// releases are numbered from 1 like AniList numbers it. "Sword Art
    /// Online: Alicization - War of Underworld" is a sequel cour of a
    /// 24-episode predecessor and is still shipped as 01-12.
    #[test]
    fn a_cour_numbered_from_one_gets_no_offset() {
        let nums: Vec<i64> = (1..=12).collect();
        assert_eq!(absolute_offset(&nums, Some(12), Some(12)), None);
    }

    /// Without an aired count there is nothing to measure the run against, and
    /// the announced length is not a substitute: this entry says 10 while
    /// seven episodes exist, so comparing against it refuses every cour that
    /// is still airing -- which is when a viewer meets this.
    #[test]
    fn an_unknown_or_mismatched_aired_count_refuses() {
        let nums = stated(BLEACH_CALAMITY_RELEASES);
        assert_eq!(absolute_offset(&nums, Some(10), None), None);
        assert_eq!(absolute_offset(&nums, None, Some(7)), None);
        assert_eq!(absolute_offset(&nums, Some(10), Some(10)), None);
    }

    /// One release stating one number establishes nothing about where the run
    /// begins.
    #[test]
    fn a_single_stated_episode_establishes_no_run() {
        assert_eq!(absolute_offset(&[41], Some(10), Some(1)), None);
    }

    /// What `find_candidates` tests the pool against before deciding the
    /// search failed. A pack listed as a range spans the number without naming
    /// it, and `score_release` clears `assume_batch` for it either way -- so
    /// reading the range as "episode 1 was found" would let a cour-one pack
    /// suppress the rescue for cour four and play the wrong episode.
    #[test]
    fn a_range_batch_does_not_name_the_episode_it_spans() {
        assert_eq!(filename_episode("[Judas] Bleach Sennen Kessen-hen (01-13) [1080p]"), None);
        assert_eq!(filename_episode("[SubsPlease] Sousou no Frieren - 01-28 (1080p)"), None);
        assert_eq!(filename_episode("[SubsPlease] Sousou no Frieren - 01 (1080p)"), Some(1));
    }

    /// The exact shape that made this necessary: AnimeTosho and Nyaa both
    /// list one release, their tracker scrapes disagree about the swarm, and
    /// only one of the two listings knows a direct `.torrent` URL.
    #[test]
    fn one_release_listed_by_two_indexes_keeps_what_each_of_them_knew() {
        let from_tosho = Candidate {
            name: "[ASW] Some Show - 05 [1080p]".into(),
            magnet: Some("magnet:?xt=urn:btih:abc".into()),
            torrent_url: Some("https://storage.animetosho.org/torrent/abc.torrent".into()),
            seeders: 40,
            score: 700,
            assume_batch: false,
            seeders_known: true,
            size_bytes: Some(1_468_006_400),
        };
        // Nyaa scores the same release higher (its `trusted` flag is worth
        // TRUSTED_BONUS, which AnimeTosho's copy never gets) and reports a
        // different swarm -- so a score-ordered dedupe would keep this one and
        // throw the `.torrent` URL away with the other.
        let from_nyaa = Candidate {
            name: "[ASW] Some Show - 05 [1080p]".into(),
            magnet: Some("magnet:?xt=urn:btih:abc".into()),
            torrent_url: None,
            seeders: 55,
            score: 800,
            assume_batch: false,
            seeders_known: true,
            size_bytes: None,
        };

        let merged = merge_duplicates(vec![from_tosho, from_nyaa]);

        assert_eq!(merged.len(), 1, "the same release must not be raced twice");
        assert_eq!(merged[0].score, 800);
        // The size only AnimeTosho listed survives the merge too.
        assert_eq!(merged[0].size_bytes, Some(1_468_006_400));
        assert_eq!(merged[0].seeders, 55);
        assert!(
            merged[0].torrent_url.is_some(),
            "the direct .torrent URL is the whole reason to keep the mirrored listing"
        );
    }

    /// SubsPlease's magnets spell the hash in base32; Nyaa's in hex.
    #[test]
    fn a_magnet_hash_reads_the_same_in_either_encoding() {
        let base32 = "magnet:?xt=urn:btih:YQJP5F5HPNCG7IIWGEDTL4SESUERQGUR&dn=x&tr=udp";
        let hex = "magnet:?xt=urn:btih:C412FE97A77B446FA116310735F2449509181A91&tr=udp";
        assert_eq!(magnet_infohash(base32).as_deref(), Some("c412fe97a77b446fa116310735f2449509181a91"));
        assert_eq!(magnet_infohash(hex), magnet_infohash(base32));
        assert_eq!(magnet_infohash("magnet:?xt=urn:btih:abc"), None);
    }

    /// Buddy Daddies 03 on 2026-09-23: the API's copy ranked first on a
    /// swarm nobody measured, beside Nyaa's copy of the same torrent.
    #[test]
    fn the_same_torrent_under_two_names_is_one_candidate_with_the_measured_swarm() {
        let from_api = Candidate {
            name: "[SubsPlease] Buddy Daddies - 03 (1080p)".into(),
            magnet: Some("magnet:?xt=urn:btih:YQJP5F5HPNCG7IIWGEDTL4SESUERQGUR&dn=x".into()),
            torrent_url: None,
            seeders_known: false,
            ..candidate(2100, 50, false)
        };
        let from_nyaa = Candidate {
            name: "[SubsPlease] Buddy Daddies - 03 (1080p) [674ED301].mkv".into(),
            magnet: Some(magnet_from_infohash("c412fe97a77b446fa116310735f2449509181a91")),
            torrent_url: Some("https://nyaa.si/download/1.torrent".into()),
            ..candidate(1169, 15, false)
        };
        let merged = merge_duplicates(vec![from_api.clone(), from_nyaa]);
        assert_eq!(merged.len(), 1);
        assert_eq!(merged[0].seeders, 15);
        assert!(merged[0].seeders_known);
        assert!(merged[0].torrent_url.is_some(), "the .torrent skips the DHT metadata fetch");
        assert_eq!(merged[0].score, 2100);

        // Measured nearly dead: the assumed-healthy score pays the penalty.
        let dead = Candidate {
            name: "[SubsPlease] Buddy Daddies - 03 (1080p) [674ED301].mkv".into(),
            magnet: Some(magnet_from_infohash("c412fe97a77b446fa116310735f2449509181a91")),
            ..candidate(700, 2, false)
        };
        let merged = merge_duplicates(vec![from_api.clone(), dead.clone()]);
        assert_eq!(merged[0].seeders, 2);
        assert_eq!(merged[0].score, 2100 - DEAD_SWARM_PENALTY);
        // Order does not matter.
        let merged = merge_duplicates(vec![dead, from_api]);
        assert_eq!(merged[0].seeders, 2);
        assert_eq!(merged[0].score, 2100 - DEAD_SWARM_PENALTY);
    }

    /// Frieren S2 05 as Nyaa listed it on 2026-09-23.
    #[test]
    fn a_download_takes_the_smallest_release_that_is_as_good_a_match() {
        let listed = |name: &str, score: i64, seeders: u64, mib: u64| Candidate {
            name: name.into(),
            size_bytes: Some(mib * 1_048_576),
            ..candidate(score, seeders, false)
        };
        let mut pool = vec![
            listed("[SubsPlease] Sousou no Frieren S2 - 05 (1080p)", 2100, 710, 1434),
            listed("[Erai-raws] Sousou no Frieren 2nd Season - 05 [1080p CR WEB-DL AVC AAC]", 1250, 242, 1434),
            listed("[ASW] Sousou no Frieren S2 - 05 [1080p HEVC x265 10Bit][AAC]", 1190, 116, 587),
            listed("[SubsPlease] Sousou no Frieren S2 - 05 (720p)", 760, 86, 715),
            // A dub-only release scores under 600 and never jumps the queue.
            listed("[Yameii] Frieren - S02E05 [English Dub] [CR WEB-DL 1080p]", 250, 79, 300),
            // Nor does a nearly dead swarm, however small.
            listed("[Raze] Sousou no Frieren S2 - 05 x265 10bit 1080p", 1000, 1, 200),
            // Nor AV1, which older phones decode in software.
            listed("[Ironclad] Sousou no Frieren 2nd Season - S02E05 [WEB.1080p.AV1]", 1100, 35, 441),
        ];
        prefer_smaller(&mut pool);
        let names: Vec<&str> = pool.iter().map(|c| c.name.as_str()).collect();
        assert!(names[0].starts_with("[ASW]"));
        assert!(names[1].contains("(720p)"));
        assert!(names[2].starts_with("[SubsPlease] Sousou no Frieren S2 - 05 (1080p)"));
        assert!(names[4].starts_with("[Yameii]"), "the rest keep their order: {names:?}");
    }

    /// A batch assumption is a guess about a name; one listing naming its
    /// episode settles it for the release, not just for that listing.
    #[test]
    fn a_listing_that_names_its_episode_settles_the_batch_guess_for_both() {
        let guessed = Candidate { name: "release".into(), ..candidate(700, 30, true) };
        let stated = Candidate { name: "release".into(), ..candidate(650, 30, false) };
        let merged = merge_duplicates(vec![guessed, stated]);
        assert_eq!(merged.len(), 1);
        assert!(!merged[0].assume_batch);
    }

    /// The pool has to hold everything `resolve` can reach -- the two it races
    /// plus the two it keeps as sequential fallbacks -- before more querying
    /// is pointless. Stopping earlier trades the fallbacks for a round-trip,
    /// and a swarm that turns out to be dead then has nothing behind it.
    #[test]
    fn the_early_stop_leaves_resolve_its_fallbacks() {
        let strong = || candidate(700, 30, false);
        // Merely viable: reachable as a fallback, not worth racing.
        let viable = || candidate(450, 30, true);
        // Two strong ones to race, but nothing behind them if both swarms
        // turn out to be dead.
        assert!(!enough_candidates(&[strong(), strong()]));
        // Four reachable candidates, two of them worth racing: the shortlist
        // `resolve` slices is full and another Nyaa round would only lengthen
        // a list it never reads.
        assert!(enough_candidates(&[strong(), strong(), viable(), viable()]));
        // A full shortlist of guesses is not a head start.
        assert!(!enough_candidates(&[strong(), viable(), viable(), viable()]));
        // A near-dead swarm is reachable but not worth counting on: it is the
        // case `resolve` pays a whole pre-buffer timeout to discover.
        assert!(!enough_candidates(&[strong(), strong(), candidate(700, 1, false), candidate(100, 30, false)]));
    }

    /// Asking for a dub must not sink a show that has none below the bars
    /// that decide whether the search stops and whether a release is worth
    /// racing -- the penalty exists to order dubs above subs, and with no dub
    /// present it lands on every candidate equally and orders nothing.
    #[test]
    fn a_dub_preference_costs_nothing_on_a_show_with_no_dub() {
        let subs_only = "[ASW] Some Show - 05 [1080p]";
        let siblings = NO_SIBLINGS;
        let alts: Vec<String> = vec![normalize("some show")];
        let crit = |prefer_dub: bool| ReleaseCriteria {
            episode: 5,
            allow_episodeless: false,
            prefer_dub,
            browser_client: false,
            extras: false,
            episode_count: None,
            aired_episodes: None,
        };
        let scored = |prefer_dub: bool| {
            score_release(subs_only, &normalize("some show"), &alts, &siblings, crit(prefer_dub))
                .expect("the release matches the title either way")
                .0
        };
        assert_eq!(
            scored(true) + NON_DUB_PENALTY,
            scored(false),
            "the whole difference must be the refundable penalty, so find_candidates can undo it"
        );
    }

    /// The pair that played Japanese under a dub preference: two Anime Time
    /// packs of Date A Live, both named "Dual Audio". The Director's Cut one
    /// says in its description that seasons 1 and 2 are Japanese only (and
    /// ffprobe on its episode 3 agreed); the plain one is dual for all four.
    /// The cut raced the plain pack and won on its swarm.
    #[test]
    fn a_directors_cut_is_not_a_dub_and_ranks_below_the_plain_dual_audio_pack() {
        let cut = "[Anime Time] Date A Live (Season 01+02+03+04 + Movie + OVAs) (Director's Cut) [BD] [Dual Audio][1080p][HEVC 10bit x265][AAC][Eng Sub]";
        let plain = "[Anime Time] Date A Live (Season 01+02+03+04+Movie+OVAs) [BD] [Dual Audio][1080p][HEVC 10bit x265][AAC][Eng Sub]";
        assert!(is_directors_cut(&normalize(cut)));
        assert!(!is_directors_cut(&normalize(plain)));
        assert!(!is_dub_release(&normalize(cut)));
        assert!(is_dub_release(&normalize(plain)));
        assert!(is_directors_cut(&normalize("Show Directors Cut 1080p")));

        let alts: Vec<String> = vec![normalize("date a live")];
        let scored = |name: &str, prefer_dub: bool| {
            score_release(name, &normalize("date a live"), &alts, &NO_SIBLINGS, crit(3, false, prefer_dub))
                .expect("both packs name the show")
                .0
        };
        assert!(
            scored(plain, true) > scored(cut, true) + DUB_BONUS,
            "a dub preference must put the plain pack clear of the cut"
        );
        // Subs viewers are unaffected: neither is penalized for the other.
        assert_eq!(scored(plain, false), scored(cut, false));
    }

    /// The mirror case, and the one that actually reached a viewer: a
    /// dub-only release is not a substitute for the sub that was asked for,
    /// while a dual-audio release satisfies either preference.
    #[test]
    fn an_english_only_release_is_not_offered_to_someone_watching_subbed() {
        assert!(is_dub_only_release(&normalize("[Yameii] Some Show - 05 [English Dub]")));
        assert!(is_dub_only_release(&normalize("Some.Show.S01E05.DUBBED.1080p")));
        assert!(!is_dub_only_release(&normalize("[EMBER] Some Show S01E05 [Dual Audio]")));
        assert!(!is_dub_only_release(&normalize("[ASW] Some Show - 05 [1080p]")));
        // Still counts as a dub for someone who asked for one.
        assert!(is_dub_release(&normalize("[Yameii] Some Show - 05 [English Dub]")));
        assert!(is_dub_release(&normalize("[EMBER] Some Show S01E05 [Dual Audio]")));
    }

    #[test]
    fn only_healthy_episode_stating_releases_stop_the_search_early() {
        // Exact episode, well seeded: the case the early exit exists for.
        assert!(is_strong(&candidate(1000, 50, false)));
        // Exactly on both bars.
        assert!(is_strong(&candidate(600, LOW_SEEDER_THRESHOLD, false)));
        // A release whose episode is only an assumption is not evidence the
        // search is done — try_candidate may yet reject it for not containing
        // the episode at all.
        assert!(!is_strong(&candidate(1400, 50, true)));
        // Below the probably-dead seeder line: it would cost the peer grace
        // and pre-buffer budget before failing, which is what the remaining
        // rounds exist to avoid.
        assert!(!is_strong(&candidate(1400, LOW_SEEDER_THRESHOLD - 1, false)));
        // Browser-incompatible: penalized by 1200, so even a saturated exact
        // match lands far under the bar and can never end the search.
        assert!(!is_strong(&candidate(
            1000 + TRUSTED_BONUS + seeder_score(400) - BROWSER_INCOMPATIBLE_PENALTY,
            400,
            false
        )));
    }

    /// Criteria for an mpv-bound resolve, which is what every pre-existing
    /// ordering assertion below was written against — mpv decodes everything,
    /// so no codec penalty applies and the tiers behave as they always did.
    fn crit(episode: i64, allow_episodeless: bool, prefer_dub: bool) -> ReleaseCriteria {
        ReleaseCriteria {
            episode,
            allow_episodeless,
            prefer_dub,
            browser_client: false,
            extras: false,
            episode_count: None,
            aired_episodes: None,
        }
    }

    /// The same, bound for a browser `<video>` element.
    fn crit_browser(episode: i64, allow_episodeless: bool, prefer_dub: bool) -> ReleaseCriteria {
        ReleaseCriteria {
            episode,
            allow_episodeless,
            prefer_dub,
            browser_client: true,
            extras: false,
            episode_count: None,
            aired_episodes: None,
        }
    }

    #[test]
    fn ova_and_shorts_aliases_match_their_own_relative_episode_range() {
        // A batch release naming an OVA/shorts entry by an absolute S00E11-E16
        // range, with the recognisable alias buried in a pipe-separated title
        // and trailed by its own relative episode range "1-6" (from "1-6").
        // Regression coverage for two bugs found together: `season_of` read a
        // trailing "1 6" pair as "season 6" (only the second of two adjacent
        // bare numbers is ever a season), and `strip_season_marker` popped
        // that same trailing "6" off an alias segment, leaving a lone "1"
        // that the title/episode-range heuristic then rejected on its own.
        let name = "[uba] Love, Chunibyo & Other Delusions! - S00E11-E16 - Heart Throb Lite Shorts (BD Remux 1080p AVC FLAC 2.0) | Chuunibyou demo Koi ga Shitai! Ren Lite | Chunibyo Lite! 1-6";
        assert!(title_matches(&normalize("Chunibyo Lite"), name));
        assert!(title_matches(&normalize("Heart Throb Lite"), name));
        assert!(title_matches(&normalize("Chuunibyou demo Koi ga Shitai! Ren Lite"), name));
    }

    #[test]
    fn browser_codec_markers_are_detected() {
        for name in [
            "[Judas] Show [BD 1080p][HEVC x265 10bit][Dual-Audio]",
            "[Sokudo] Toradora! [1080p BD AV1][dual audio]",
            "[NH] Show - Season 2 (WEB 1080p x265 10-bit)",
            "Show S02 1080p CR WEB-DL MULTi EAC3 H 264",
            "[Group] Show [BD 1080p FLAC]",
            "[Group] Show [1080p Hi10P]",
        ] {
            assert!(
                browser_incompatible_codec(&normalize(name)),
                "should be flagged as browser-incompatible: {}",
                name
            );
        }
        for name in [
            "[SubsPlease] Sousou no Frieren - 05 (1080p) [ABCD1234]",
            "[Erai-raws] Toradora - 01 ~ 25 [1080p]",
            "Show S02E10 1080p CR WEB-DL AAC2.0 H 264-VARYG",
        ] {
            assert!(
                !browser_incompatible_codec(&normalize(name)),
                "should be treated as playable: {}",
                name
            );
        }
        // normalize() maps every non-alphanumeric character to a space, so a
        // marker containing a dot or a hyphen can never match. These two are
        // the forms that only appear punctuated in the wild.
        for name in [
            "[Grp] Show - 05 [1080p H.265]",
            "Show S02E10 1080p WEB-DL E-AC-3 H 264-VARYG",
            "[Grp] Show - 05 [1080p x264 DDP5.1]",
            "[Grp] Show (BD 1080p DTS-HD MA)",
        ] {
            assert!(
                browser_incompatible_codec(&normalize(name)),
                "punctuated marker must survive normalize(): {}",
                name
            );
        }
    }

    #[test]
    fn browser_client_sinks_incompatible_release_below_compatible_batch() {
        let q = normalize("Toradora");
        // Best case for the incompatible release (exact episode) against the
        // worst case for the compatible one (an untagged batch, lowest tier),
        // plus the largest bonuses the incompatible one could pick up. Even
        // then it must lose, or a phone gets handed a stream it cannot decode.
        let (av1_exact, _) =
            score_release("[Grp] Toradora - 13 [1080p AV1]", &q, &[], &NO_SIBLINGS, crit_browser(13, false, false)).unwrap();
        let (h264_batch, _) =
            score_release("[Grp] Toradora [1080p BD]", &q, &[], &NO_SIBLINGS, crit_browser(13, false, false)).unwrap();
        assert!(
            av1_exact + TRUSTED_BONUS + seeder_score(SEEDER_SATURATION) < h264_batch,
            "AV1 exact ({}) must sink below H.264 batch ({}) even fully bonused",
            av1_exact,
            h264_batch
        );
    }

    #[test]
    fn mpv_client_is_unaffected_by_codec() {
        // mpv decodes all of these, so the penalty must not apply and the
        // exact-episode tier must still win.
        let q = normalize("Toradora");
        let (av1_exact, _) =
            score_release("[Grp] Toradora - 13 [1080p AV1]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        let (h264_exact, _) =
            score_release("[Grp] Toradora - 13 [1080p]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        assert_eq!(av1_exact, h264_exact);
    }

    #[test]
    fn browser_penalty_never_rejects_outright() {
        // When nothing compatible exists, the incompatible release is still
        // the best on offer and must remain selectable — scores are compared,
        // never thresholded.
        let q = normalize("Toradora");
        assert!(
            score_release("[Grp] Toradora - 13 [1080p HEVC 10bit]", &q, &[], &NO_SIBLINGS, crit_browser(13, false, false))
                .is_some()
        );
    }

    #[test]
    fn season1_query_rejects_r2_release() {
        // "Code Geass" (S1 query, no marker) must not match a season-2
        // ("R2") release just because the episode number lines up — R1/R2
        // is Code Geass fansub shorthand for "Rebellion 1/2", not caught by
        // the S2/"season 2"/"2nd season" patterns alone.
        // Raw names, not normalized ones: `title_matches` segments on the
        // punctuation release groups use, which normalize() flattens away.
        let query = normalize("Code Geass");
        assert!(title_matches(&query, "Code Geass - 11 [Group] 1080p"));
        assert!(!title_matches(&query, "Code Geass R2 - 11 [Group] 1080p"));
    }

    /// Real release names observed on nyaa.si, kept as a regression set.
    /// Title matching is the highest-blast-radius rule in this file: too loose
    /// and you watch the wrong show, too strict and a show stops working
    /// entirely, and neither shows up until someone presses play.
    #[test]
    fn a_one_word_title_does_not_match_unrelated_shows() {
        let q = normalize("Monster");
        // Every one of these outranked the real 2004 series, because the word
        // is present in each — just not as the show's name.
        for wrong in [
            "[SubsPlease] Monogatari Series - Off & Monster Season - 03 (1080p)",
            "[SubsPlease] Re Monster - 03v2 (1080p) [F6A81A26].mkv",
            "[Erai-raws] S-Rank Monster no -Behemoth- dakedo, Neko to Machigawarete - 03 [1080p]",
            "[Erai-raws] Re-Monster - 03 [1080p][Multiple Subtitle]",
            "[Group] Pocket Monsters - 03 [1080p]",
            "[Group] Monster Musume no Iru Nichijou - 03 [1080p]",
        ] {
            assert!(!title_matches(&q, wrong), "must not match: {}", wrong);
        }
        for right in [
            "[Group] Monster - 03 [1080p]",
            "[Group] Monster (01-74) [1080p] (Batch)",
            "[Group] Monster [BD 1080p][Dual Audio]",
        ] {
            assert!(title_matches(&q, right), "must match: {}", right);
        }
    }

    /// The "Rich Girl Caretaker" case: every group on the show writes
    /// `Title SxxEyy 1080p CR WEB-DL ...` with no separator between the title
    /// and the tags, so the release name arrives as a single segment and used
    /// to be rejected wholesale.
    #[test]
    fn glued_sxxeyy_naming_matches_and_still_respects_the_season() {
        let q = normalize("Rich Girl Caretaker");
        for right in [
            "[ToonsHub] Rich Girl Caretaker S01E06 1080p CR WEB-DL AAC2.0 H.264 (Multi-Subs)",
            "[BlackRose] Rich Girl Caretaker - S01E06 (WEB 1080p HEVC 10-bit EAC-3) | Saijo no Osewa",
            "Rich Girl Caretaker S01E06 1080p CR WEB-DL AAC2.0 H.264-VARYG (Multi-Subs)",
        ] {
            assert!(title_matches(&q, right), "must match: {}", right);
        }
        // The season still has to line up. Nothing else in the name states it,
        // so if `s02e06` isn't read as season 2 this release answers a
        // season-1 query and the user watches the wrong show.
        assert!(!title_matches(&q, "[ToonsHub] Rich Girl Caretaker S02E06 1080p WEB-DL"));
        // And a different show is still a different show: the episode marker
        // ends the title, it does not excuse the tokens ahead of it.
        assert!(!title_matches(&normalize("Monster"), "[G] Monster Hunter S01E06 1080p WEB-DL"));
    }

    #[test]
    fn a_subtitled_title_yields_the_short_form_release_groups_use() {
        assert_eq!(
            short_title("Rich Girl Caretaker: I'm Secretly the Caregiver of the Most Popular Girl"),
            Some("Rich Girl Caretaker".to_string())
        );
        // No subtitle, nothing to shorten.
        assert_eq!(short_title("Sousou no Frieren"), None);
        // A one-word head is too weak a query to spend a round-trip on.
        assert_eq!(
            short_title("Monster: A Subtitle Long Enough To Otherwise Qualify Here"),
            None
        );
        // A short subtitle names a sequel, arc or cour, and release groups keep
        // it. Dropping it would query the first season, which has the same
        // episode numbers and would silently win.
        for sequel in [
            "Kaguya-sama wa Kokurasetai: Ultra Romantic",
            "Kimetsu no Yaiba: Yuukaku-hen",
            "Sword Art Online: Alicization",
            "Fate/stay night: Unlimited Blade Works",
        ] {
            assert_eq!(short_title(sequel), None, "must not shorten: {}", sequel);
        }
    }

    /// A dash inside a title, which release groups use as freely as they use
    /// one before the episode number. Splitting on it blindly broke both
    /// directions at once: the queried entry went unfound because its title
    /// only ever existed as two adjacent chunks, and a longer-titled entry --
    /// a different cour, with its own episode 6 -- was accepted in its place.
    #[test]
    fn a_dash_inside_a_title_neither_hides_it_nor_matches_a_longer_one() {
        let alicization = normalize("Sword Art Online: Alicization");
        let war = normalize("Sword Art Online: Alicization - War of Underworld");

        let a_release = "[HorribleSubs] Sword Art Online - Alicization - 06 [1080p].mkv";
        let w_release = "[HorribleSubs] Sword Art Online - Alicization - War of Underworld - 06 [1080p].mkv";
        let w_release_glued = "[Erai-raws] Sword Art Online Alicization - War of Underworld 2nd Season - 06 [1080p]";

        assert!(title_matches(&alicization, a_release));
        assert!(!title_matches(&alicization, w_release));
        assert!(!title_matches(&alicization, w_release_glued));
        assert!(title_matches(&war, w_release));
        assert!(!title_matches(&war, a_release));

        // Same shape one franchise over: the arcs are separate AniList entries
        // and a query for the first season must not take one of them.
        let s1 = normalize("Kimetsu no Yaiba");
        for arc in [
            "[SubsPlease] Kimetsu no Yaiba - Yuukaku-hen - 06 (1080p)",
            "[SubsPlease] Kimetsu no Yaiba - Hashira Geiko-hen - 06 (1080p) [A994EC11].mkv",
        ] {
            assert!(!title_matches(&s1, arc), "must not match: {}", arc);
        }
        assert!(title_matches(
            &normalize("Kimetsu no Yaiba: Yuukaku-hen"),
            "[SubsPlease] Kimetsu no Yaiba - Yuukaku-hen - 06 (1080p)"
        ));
    }

    #[test]
    fn alternate_titles_and_suffixes_still_match() {
        // Anchoring the query at a segment start must not break the many
        // legitimate namings that put something else first, or trail the title
        // with season/format noise.
        let k = normalize("Koe no Katachi");
        for name in [
            "[Judas] Koe no Katachi (A Silent Voice) [BD 1080p][HEVC x265 10bit][Dual-Audio]",
            "[Okay-Subs] A Silent Voice (BD 1080p) | Koe no Katachi",
        ] {
            assert!(title_matches(&k, name), "must match: {}", name);
        }
        // A dash before the English title is an alias, not a continuation, and
        // only AniList knows which — with the entry's other titles in hand it
        // matches; without them the release is (correctly) treated as naming a
        // longer title than the query.
        let aliased = "[35mm] Koe no Katachi - A Silent Voice [1080p] [B9471AD7].mkv";
        let alts = vec![normalize("Koe no Katachi"), normalize("A Silent Voice")];
        assert!(title_matches_with_alts(&k, aliased, &alts));
        assert!(!title_matches(&k, aliased));

        let t = normalize("Toradora!");
        for name in [
            "[Erai-raws] Toradora - 01 ~ 25 [1080p][Multiple Subtitle]",
            "[Sokudo] Toradora! [1080p BD AV1][dual audio]",
            "[DragsterPS] Toradora! S01 [1080p] [English-Japanese Audio] [Multi-Subs]",
        ] {
            assert!(title_matches(&t, name), "must match: {}", name);
        }

        let f = normalize("Fate/Zero");
        for name in [
            "[HorribleSubs] Fate Zero (01-25) [1080p] (Batch)",
            "[MiniMTBB] Fate/Zero (BD 1080p)",
            "[Tenrai-Sensei] Fate Zero + OVAs + Fate Remix I, Ii [BD][1080p][HEVC 10bit]",
        ] {
            assert!(title_matches(&f, name), "must match: {}", name);
        }

        let ko = normalize("K-On!");
        assert!(title_matches(&ko, "[Anime Time] K-On! [Complete Series] (Season 01 + Season 02 + Movie)"));
        assert!(title_matches(&ko, "[MTBB] K-ON! S1 (BD 1080p)"));
    }

    #[test]
    fn roman_and_bare_numeral_sequels_line_up_with_release_naming() {
        // AniList writes "Mob Psycho 100 II"; release groups write "S2". Both
        // must resolve to the same season or the show returns no candidates.
        assert_eq!(season_of(&normalize("Mob Psycho 100 II")), 2);
        assert_eq!(season_of(&normalize("Mob Psycho 100 S2")), 2);
        assert_eq!(season_of(&normalize("Ashita no Joe 2")), 2);
        // A three-digit number in a title is not a season.
        assert_eq!(season_of(&normalize("Mob Psycho 100")), 1);
        // Nor is a season-1 marker, explicit or absent.
        assert_eq!(season_of(&normalize("Toradora")), 1);

        let q = normalize("Mob Psycho 100 II");
        assert!(title_matches(&q, "[SubsPlease] Mob Psycho 100 S2 - 05 (1080p)"));
        assert!(title_matches(&q, "[Group] Mob Psycho 100 II - 05 [1080p]"));
        // Title and season in separate segments: the season still counts.
        assert!(title_matches(&q, "[derp] Mob Psycho 100 - Season 2 (S02) (BD 1080p HEVC Opus)"));
        // Season 1 must not answer a season 2 query.
        assert!(!title_matches(&q, "[Group] Mob Psycho 100 - 05 [1080p]"));
        assert!(!title_matches(&q, "[derp] Mob Psycho 100 - Season 1 (S01) (BD 1080p)"));
    }

    #[test]
    fn a_numbered_sequel_is_not_the_same_show() {
        // "Steins;Gate 0" is a different series, not a season of "Steins;Gate",
        // and it outranked the real show for every episode query.
        let q = normalize("Steins;Gate");
        assert!(!title_matches(&q, "[HorribleSubs] Steins Gate 0 - 12 [1080p].mkv"));
        assert!(title_matches(&q, "[HorribleSubs] Steins;Gate - 12 [1080p].mkv"));
        assert!(title_matches(&q, "[Group] Steins;Gate (01-24) [1080p]"));
        // The reverse query must find its own show and not the original.
        let z = normalize("Steins;Gate 0");
        assert!(title_matches(&z, "[HorribleSubs] Steins Gate 0 - 12 [1080p].mkv"));
    }

    #[test]
    fn an_alternate_title_cannot_override_the_primary_ones_season() {
        // K-On!! (season 2) normalizes to the same tokens as K-On! (season 1)
        // once punctuation is gone, so a season-2 release carrying it as an
        // alternate title answered a season-1 query — and the episode-file
        // check cannot catch that, since season 2 has an episode 5 as well.
        let q = normalize("K-On!");
        assert!(!title_matches(&q, "[MTBB] K-ON! S2 (BD 1080p) | K-ON!!"));
        assert!(title_matches(&q, "[MTBB] K-ON! S1 (BD 1080p)"));
        // An alternate title still works when the primary doesn't match.
        let k = normalize("Koe no Katachi");
        assert!(title_matches(&k, "[Okay-Subs] A Silent Voice (BD 1080p) | Koe no Katachi"));
    }

    #[test]
    fn an_episode_number_is_never_read_as_a_season() {
        // The trailing-digit rule is only safe because segmentation puts the
        // episode in a segment of its own before season_of ever sees it — and
        // because a lone number can never stand in as a season segment, which
        // would otherwise reject every episode past the first.
        let q = normalize("Toradora");
        assert!(title_matches(&q, "[Group] Toradora - 05 [1080p]"));
        assert!(title_matches(&q, "[Group] Toradora - 12 [1080p]"));
        assert!(title_matches(&q, "[Group] Toradora - 25 [1080p]"));
        assert!(!is_pure_season_segment("25"));
        assert!(is_pure_season_segment("season 2"));
        assert!(is_pure_season_segment("s02"));
        let f = normalize("Sousou no Frieren");
        assert!(title_matches(&f, "[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv"));
    }

    #[test]
    fn a_film_ranks_below_the_series_for_a_numbered_episode() {
        // A film shares the series name and matches legitimately, but cannot
        // contain episode 5 — it should not consume a candidate slot ahead of
        // releases that can.
        let q = normalize("K-On!");
        let (film, _) = score_release("[MTBB] K-ON! the Movie (2011) (BD 1080p)", &q, &[], &NO_SIBLINGS, crit(5, false, false)).unwrap();
        let (series, _) = score_release("[MTBB] K-ON! S1 (BD 1080p)", &q, &[], &NO_SIBLINGS, crit(5, false, false)).unwrap();
        assert!(series > film);
        // For an actual film lookup (allow_episodeless), no penalty applies.
        let kk = normalize("Koe no Katachi");
        let (movie_ok, _) = score_release("[Judas] Koe no Katachi (A Silent Voice) [BD 1080p]", &kk, &[], &NO_SIBLINGS, crit(1, true, false)).unwrap();
        assert!(movie_ok > 0);
    }

    #[test]
    fn e_prefixed_ranges_parse_as_ranges_not_as_their_first_episode() {
        // A BD batch split into parts is routinely labelled this way. Read as
        // an exact episode it matched only its own first episode and was
        // rejected for the other nineteen it actually contains.
        let s = strip_noise("[sam] Hunter x Hunter (2011) Season 1 (S01) (E039-E058) (BD 1080p)");
        assert_eq!(parse_episode(&s).1, Some((39.0, 58.0)));
        assert_eq!(parse_episode(&strip_noise("[G] Show (EP01-EP12) [1080p]")).1, Some((1.0, 12.0)));
        // A single episode marker must still read as exact, not as a range.
        assert_eq!(parse_episode(&strip_noise("[G] Show E05 [1080p]")).0, Some(5.0));
        assert_eq!(parse_episode(&strip_noise("Show S01E12 1080p WEBRip.mkv")).0, Some(12.0));
    }

    #[test]
    fn a_range_is_found_past_an_earlier_false_positive() {
        // Observed live: this 49-seeder batch of the whole cour was parsed as
        // *exactly* episode 1, because "Part 2 - 01" matches the range pattern
        // before the real "01 ~ 12" does, fails a<b, and used to end the search.
        let s = strip_noise("[Erai-raws] 86 Eighty-Six Part 2 - 01 ~ 12 [1080p][BATCH][Multiple Subtitle]");
        assert_eq!(parse_episode(&s), (None, Some((1.0, 12.0))));
        let q = normalize("86: Eighty Six Part 2");
        for ep in [1, 2, 7, 12] {
            assert!(
                score_release(
                    "[Erai-raws] 86 Eighty-Six Part 2 - 01 ~ 12 [1080p][BATCH][Multiple Subtitle]",
                    &q, &[], &NO_SIBLINGS, crit(ep, false, false)).is_some(),
                "episode {} must match the batch containing it", ep
            );
        }
        // Outside the stated range it must still be rejected.
        assert!(score_release(
            "[Erai-raws] 86 Eighty-Six Part 2 - 01 ~ 12 [1080p][BATCH]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).is_none());
    }

    #[test]
    fn absolute_numbering_maps_a_split_cour_episode_to_its_file() {
        // "86 Part 2" is a 12-episode AniList entry shipped as files 12-23.
        let files: Vec<i64> = (12..=23).collect();
        let n = Some(12);
        assert_eq!(absolute_episode(&files, 1, n), Some(12));
        assert_eq!(absolute_episode(&files, 2, n), Some(13));
        // The case a literal filename match gets wrong: file "12" exists, but
        // it is this entry's episode 1, not its episode 12.
        assert_eq!(absolute_episode(&files, 12, n), Some(23));
        // Past the end of the season there is nothing to map to.
        assert_eq!(absolute_episode(&files, 13, n), None);

        // Same files, but the entry is the whole 23-episode series: this is a
        // partial batch, not an absolutely-numbered cour, so episode numbers
        // must be taken at face value.
        assert_eq!(absolute_episode(&files, 12, Some(23)), None);
        // An unknown episode count is never enough to justify remapping.
        assert_eq!(absolute_episode(&files, 2, None), None);

        // A release numbering from 1 has no offset, so a missing episode has to
        // stay missing rather than silently resolving to the wrong file.
        let from_one: Vec<i64> = (1..=12).collect();
        assert_eq!(absolute_episode(&from_one, 20, n), None);
        // Gaps mean the run isn't a clean season; refuse to guess.
        assert_eq!(absolute_episode(&[12, 13, 15, 16], 2, Some(4)), None);
        assert_eq!(absolute_episode(&[12], 1, Some(1)), None);
    }

    #[test]
    fn filename_season_reads_the_explicit_marker_and_nothing_else() {
        // The two files that actually collided in the EMBER batch: same
        // literal episode number, disambiguated only by folder + SxxExx tag.
        assert_eq!(
            filename_season("Season 1/[EMBER] Shinmai Maou no Testament - S01E01.mkv"),
            Some(1)
        );
        assert_eq!(
            filename_season("Season 2/[EMBER] Shinmai Maou no Testament - S02E01.mkv"),
            Some(2)
        );
        // No marker at all means "unknown", not "season 1" — a file like
        // this must never be excluded just for lacking a tag.
        assert_eq!(filename_season("[SubsPlease] Frieren - 05 (1080p).mkv"), None);
    }

    #[test]
    fn multi_season_batch_flags_combined_season_packs() {
        // The exact release that mapped season 1 episode 1 to season 2's
        // episode 1: a 12-episode-per-season show packed as one torrent,
        // whose files happen to number 13-24 for season 2 — a span that
        // coincidentally matches season 1's own episode_count of 12, so
        // absolute_episode would otherwise misfire on it.
        let name = normalize(
            "[EMBER] The Testament of Sister New Devil (2015-2016) (Season 1+2+OVA) (Uncensored) [BDRip] [1080p Dual Audio HEVC 10 bits] (Shinmai Maou no Testament)",
        );
        assert!(multi_season_batch(&name));
        assert!(multi_season_batch(&normalize("Show S1+S2 Batch [1080p]")));

        // A normal single-season release must not be flagged.
        assert!(!multi_season_batch(&normalize("[Chihiro] Shinmai Maou no Testament [Blu-ray 1080p Hi10P FLAC]")));
        assert!(!multi_season_batch(&normalize("Show Season 2 [1080p][BATCH]")));
    }

    #[test]
    fn a_bracketed_range_survives_noise_stripping() {
        // Release naming doesn't agree on which punctuation wraps the range.
        // "(01-25)" always parsed; "[01-25]" was deleted with the group tags
        // before parse_episode saw it, so the release read as episode-less.
        assert_eq!(parse_episode(&strip_noise("[Grp] Toradora! [BD 1080p][01-25]")).1, Some((1.0, 25.0)));
        assert_eq!(parse_episode(&strip_noise("[Grp] Toradora! (01-25) [1080p]")).1, Some((1.0, 25.0)));
        // Group tags and CRC hashes still must not read as episode numbers.
        assert_eq!(parse_episode(&strip_noise("[SubsPlease] Show [1080p][B7F32C9A].mkv")), (None, None));
    }

    #[test]
    fn an_untagged_batch_is_accepted_but_ranked_below_explicit_ones() {
        let q = normalize("Toradora");
        // The shape most back-catalog BD releases use: no episode info at all.
        // Rejecting these is what left a finished show with three candidates
        // when the site had a dozen.
        let (untagged, assume_batch) =
            score_release("[Sokudo] Toradora! [1080p BD AV1][dual audio]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        assert!(assume_batch);
        let (explicit, explicit_batch) =
            score_release("[Erai-raws] Toradora - 01 ~ 25 [1080p]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        assert!(!explicit_batch);
        assert!(explicit > untagged, "a release that states its range must outrank an assumed one");
    }

    #[test]
    fn seven_twenty_is_accepted_but_never_outranks_ten_eighty() {
        let q = normalize("Toradora");
        let (hd, _) = score_release("[Erai-raws] Toradora - 01 ~ 25 [1080p]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        let (sd, _) = score_release("[Erai-raws] Toradora - 01 ~ 25 [720p]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        assert!(sd < hd);
        // The seeder bonus saturates below SD_PENALTY, so it can never promote
        // a 720p release over the same release in 1080p.
        assert!(
            seeder_score(SEEDER_SATURATION) < SD_PENALTY,
            "SD_PENALTY must exceed the maximum seeder bonus"
        );
        assert!(sd + seeder_score(SEEDER_SATURATION) < hd);
        // Below 720p ranks under 720p even with a saturated swarm, but stays.
        let (low, _) = score_release("[Grp] Toradora - 01 ~ 25 [480p DVD]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        assert!(low + seeder_score(SEEDER_SATURATION) < sd);
    }

    /// Vampire Knight (AniList 3457, 13 episodes; sibling "Vampire Knight:
    /// Guilty") had one surviving release, a 7-seeder GHOST encode, while the
    /// best-seeded packs were dropped: the combined packs for naming the
    /// sibling, and the SD-era batches for stating no resolution. Names are
    /// Nyaa's as listed on 2026-12-02 (TTGA's in full).
    #[test]
    fn vampire_knight_back_catalog_batches_are_candidates() {
        let own = vec!["Vampire Knight".to_string()];
        let related = vec!["Vampire Knight: Guilty".to_string()];
        let siblings = SiblingTitles { own: &own, related: &related };
        let q = normalize("Vampire Knight");
        let score = |name: &str, allow_episodeless: bool| {
            let criteria = ReleaseCriteria { episode_count: Some(13), aired_episodes: Some(13), ..crit(1, allow_episodeless, false) };
            score_release(name, &q, &[], &siblings, criteria).map(|(s, _)| s)
        };
        let ghost = "[GHOST] Vampire Knight (BD 1080p HEVC 10bit Dual Audio AC3)";
        let ember = "[EMBER] Vampire Knight (2008) (Season 1 + 2) [BDRip] [1080p Dual Audio HEVC 10 bits DD] (Vampire Knight + Vampire Knight: Guilty) (Batch)";
        let ttga = "[TTGA] Vampire Knight (2008) (Season 1 + 2) [BD Remux] [1080i Dual Audio DTS-HD MA AVC] (Vampire Knight + Vampire Knight: Guilty)";
        let unstated = [
            "Vampire Knight (Complete Series) [Dual Audio]",
            "[coldhell] Vampire Knight",
            "[Exiled-Destiny] Vampire Knight [Dual Audio]",
        ];
        for allow in [false, true] {
            let g = score(ghost, allow).unwrap();
            // The combined packs score as the 1080p batches they are.
            assert_eq!(score(ember, allow), Some(g));
            assert_eq!(score(ttga, allow), Some(g));
            for name in unstated {
                let s = score(name, allow).unwrap_or_else(|| panic!("{name} rejected"));
                // Below any 1080p or 720p release of the same shape, even
                // with a saturated swarm against a dead one.
                assert!(s + seeder_score(SEEDER_SATURATION) < g - SD_PENALTY, "{name}: {s}");
            }
            // Still rejected: the sibling's own releases.
            for name in [
                "[Exiled-Destiny] Vampire Knight Guilty [Dual Audio]",
                "[Erai-raws] Vampire Knight Guilty - 01 ~ 13 [480p][Multiple Subtitle]",
                "[DeadFish] Vampire Knight Guilty- Batch [DVD][480p][MP4][AAC]",
                "[UQW] Vampire Knight꞉ Guilty [BDRip 720p HEVC-YUV420P10 FLAC]",
            ] {
                assert_eq!(score(name, allow), None, "{name}");
            }
        }
        // The owner's case: with real seeders the 24-seeder EMBER pack now
        // outranks the 7-seeder GHOST release that won by default.
        assert!(score(ember, false).unwrap() + seeder_score(24) > score(ghost, false).unwrap() + seeder_score(7));
        // A combined pack that does not cover this entry's season is still
        // rejected.
        assert_eq!(score("[Grp] Vampire Knight (Season 2 + 3) [1080p] (Vampire Knight: Guilty + Vampire Knight: Third)", false), None);
    }

    #[test]
    fn seeder_score_separates_dead_swarms_from_live_ones() {
        // The low end is what decides whether a stream plays, so that is where
        // the curve has to be steep. The old linear seeders/3 gave 2 and 20
        // seeders a 6-point spread — noise against a 300-point tier gap.
        assert!(seeder_score(20) - seeder_score(2) > 50);
        // The high end is where it should stop mattering.
        assert!(seeder_score(400) - seeder_score(200) < 110);
        assert_eq!(seeder_score(0), 0);
        // Saturates rather than growing without bound.
        assert_eq!(seeder_score(SEEDER_SATURATION), seeder_score(SEEDER_SATURATION * 10));
    }

    #[test]
    fn a_healthy_assumed_batch_outranks_a_near_dead_explicit_one() {
        // The Toradora case: a 2-seeder release that names its episode range
        // used to beat a 52-seeder BD batch that doesn't, because the range
        // tier plus the trusted flag together outweighed everything about
        // whether either would actually download.
        let q = normalize("Toradora");
        let (dead_base, _) =
            score_release("[HorribleSubs] Toradora! (DUB) (01-25) [1080p] (Batch)", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        let dead = dead_base + TRUSTED_BONUS + seeder_score(2) - DEAD_SWARM_PENALTY;

        let (live_base, assumed) =
            score_release("[Sokudo] Toradora! [1080p BD AV1][dual audio]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        let live = live_base + seeder_score(52);

        assert!(assumed);
        assert!(live > dead, "healthy batch {} must outrank near-dead {}", live, dead);
    }

    #[test]
    fn a_healthy_exact_episode_still_wins_outright() {
        // Reweighting viability must not let a batch displace a healthy
        // release that names the exact episode — that ordering is correctness,
        // not preference.
        let q = normalize("Show");
        let (exact, _) = score_release("[Grp] Show - 13 [1080p]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        let (batch, _) = score_release("[Grp] Show [1080p BD]", &q, &[], &NO_SIBLINGS, crit(13, false, false)).unwrap();
        assert!(exact + seeder_score(20) > batch + seeder_score(SEEDER_SATURATION));
    }

    #[test]
    fn search_query_drops_punctuation_but_keeps_words_and_hyphens() {
        // AniList's romaji is the punctuated form, and Nyaa's search takes the
        // query literally — "Toradora!" returned about half what "Toradora" did.
        assert_eq!(search_query_form("Toradora!"), "Toradora");
        assert_eq!(search_query_form("Fate/Zero"), "Fate Zero");
        assert_eq!(search_query_form("Re:Zero kara Hajimeru"), "Re Zero kara Hajimeru");
        // The hyphen carries meaning in the "Title - 05" convention.
        assert_eq!(search_query_form("Kimetsu-no-Yaiba"), "Kimetsu-no-Yaiba");
    }

    #[test]
    fn r2_query_matches_r2_release_only() {
        let query = normalize("Code Geass R2");
        assert!(title_matches(&query, "Code Geass R2 - 11 [Group] 1080p"));
        assert!(!title_matches(&query, "Code Geass - 11 [Group] 1080p"));
    }
}



#[cfg(test)]
mod extras_tests {
    use super::*;

    /// The two real specials releases for "The Testament of Sister New Devil",
    /// scored against the two real AniList specials entries. Each release
    /// states the range the *franchise* numbers its specials by ("S00E03-E08",
    /// "S00E09-E13") while AniList numbers each collection from 1, so a
    /// literal range check rejects every episode of both.
    /// The franchise's other AniList entries, as `relations` hands them back.
    const FRANCHISE: &[&str] = &[
        "Shinmai Maou no Testament",
        "Shinmai Maou no Testament Burst",
        "Shinmai Maou no Testament Specials",
        "Shinmai Maou no Testament Burst Specials",
        "Shinmai Maou no Testament Departures",
        "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou",
    ];

    #[test]
    fn a_release_that_qualifies_its_ova_names_which_ova_it_is() {
        // AniList relates the season 1 OVA to the two TV seasons and to
        // nothing else, so Departures is three hops away and `names_a_sibling`
        // cannot see it. The release name can: "- OVA Departures" says which
        // OVA it is, in a word this entry's titles never use.
        let own: Vec<String> = vec![
            "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou".into(),
            "Shinmai Maou no Testament OVA".into(),
        ];
        assert!(names_an_unrelated_extra(
            "[Anime Time] The Testament Of Sister New Devil (Shinmai Maou no Testament) - OVA Departures [1080p][HEVC 10bit x265][AAC][Multi-Subs].mkv",
            &own
        ));

        // Everything that legitimately carries this OVA must survive. A pack
        // listing its contents ("Season 1+2+OVA", "Complete Series+OVAs+
        // Specials") names no particular extra; a group signing an
        // underscore-separated name ("OAD_BD720p_10bit_SmoodFlamez") is not
        // qualifying anything; and a release of this OVA itself qualifies it
        // with words the entry does use.
        for name in [
            "[EMBER] The Testament of Sister New Devil (2015-2016) (Season 1+2+OVA) (Uncensored) [BDRip] [1080p Dual Audio HEVC 10 bits] (Shinmai Maou no Testament)",
            "[DB] Shinmai Maou no Testament | The Testament of Sister New Devil (Complete Series+OVAs+Specials) (Uncensored) [Dual Audio 10bit BD1080p][HEVC-x265]",
            "Shinmai Maou no Testament Complete Batch  Seasons 1+2 With OVAS+OAD_(BD720p_10bit_SmoodFlamez)",
            "[BKC] Shinmai Maou no Testament OVA | The Testament of Sister New Devil OVA (BD 1080p x264 Hi10P FLAC Dual Audio)",
            "The Testament of Sister New Devil (Shinmai Maou no Testament) (2015) 01-12 + OVA [BD 1080p Hi10P AAC dual-audio][kuchikirukia]",
        ] {
            assert!(!names_an_unrelated_extra(name, &own), "disowned its own release: {}", name);
        }

        // And the Departures entry keeps the release the OVA entry gave up.
        let departures: Vec<String> = vec![
            "Shinmai Maou no Testament Departures".into(),
            "The Testament of Sister New Devil DEPARTURES".into(),
        ];
        assert!(!names_an_unrelated_extra(
            "[Anime Time] The Testament Of Sister New Devil (Shinmai Maou no Testament) - OVA Departures [1080p][HEVC 10bit x265][AAC][Multi-Subs].mkv",
            &departures
        ));
    }

    #[test]
    fn a_release_of_a_sibling_ova_is_not_this_ova() {
        // Every one-episode extra of this franchise is a single-file release
        // whose name contains the series title, so all of them match the OVA
        // entry's title and none of them can be told apart by episode number
        // — there is only ever episode 1. What separates them is the word
        // the other entry owns and this one doesn't.
        let own: Vec<String> = vec![
            "Shinmai Maou no Testament: Toujou Basara no Hard Sweet na Nichijou".into(),
            "Shinmai Maou no Testament OVA".into(),
        ];
        let related: Vec<String> = FRANCHISE.iter().map(|t| t.to_string()).collect();
        let departures = normalize(
            "[Anime Time] The Testament Of Sister New Devil (Shinmai Maou no Testament) - OVA Departures [1080p][HEVC 10bit x265][AAC][Multi-Subs].mkv",
        );
        assert!(names_a_sibling(&departures, &own, &related), "Departures is a different entry");
        let burst_ova = normalize("[Nep_Blanc] Shinmai Maou No Testament BURST OVA [1080p] [x265] [10Bit] [Subbed]");
        assert!(names_a_sibling(&burst_ova, &own, &related), "the Burst OVA is a different entry");

        // This entry's own releases, and the franchise packs that contain it,
        // must survive: "OVAs" and "Specials" say what a pack holds, not
        // which entry it is.
        let ember = normalize(
            "[EMBER] The Testament of Sister New Devil (2015-2016) (Season 1+2+OVA) (Uncensored) [BDRip] [1080p Dual Audio HEVC 10 bits] (Shinmai Maou no Testament)",
        );
        assert!(!names_a_sibling(&ember, &own, &related));
        let db = normalize(
            "[DB] Shinmai Maou no Testament | The Testament of Sister New Devil (Complete Series+OVAs+Specials) (Uncensored) [Dual Audio 10bit BD1080p][HEVC-x265]",
        );
        assert!(!names_a_sibling(&db, &own, &related));
        let own_ova = normalize("[BKC] Shinmai Maou no Testament OVA | The Testament of Sister New Devil OVA (BD 1080p x264 Hi10P FLAC Dual Audio)");
        assert!(!names_a_sibling(&own_ova, &own, &related));

        // And the Departures entry itself must keep its own release.
        let departures_own: Vec<String> = vec![
            "Shinmai Maou no Testament Departures".into(),
            "The Testament of Sister New Devil DEPARTURES".into(),
        ];
        assert!(!names_a_sibling(&departures, &departures_own, &related));
    }

    #[test]
    fn a_combined_seasons_pack_answers_each_season_it_names() {
        let pack = "[DB] Kono Oto Tomare! | Kono Oto Tomare!: Sounds of Life (Season 1-2) [Dual Audio 10bit BD1080p][HEVC-x265]";
        for query in ["Kono Oto Tomare! 2", "Kono Oto Tomare!: Sounds of Life Season 2", "Kono Oto Tomare!"] {
            assert!(title_matches(&normalize(query), pack), "{query}");
        }
        assert!(!title_matches(&normalize("Kono Oto Tomare! 3"), pack));
        assert!(title_matches(&normalize("Show 2"), "Show S1+S2 Batch [1080p]"));
        assert!(!title_matches(&normalize("Show 2"), "Show Season 1 [1080p]"));
    }

    #[test]
    fn a_combined_seasons_pack_is_not_the_next_seasons_release() {
        let own: Vec<String> = ["Kono Oto Tomare!", "Kono Oto Tomare!: Sounds of Life", "Stop at this Sound!"].iter().map(|t| t.to_string()).collect();
        let related: Vec<String> = ["Kono Oto Tomare! 2", "Kono Oto Tomare!: Sounds of Life Season 2", "Stop at this Sound! 2"].iter().map(|t| t.to_string()).collect();
        let pack = normalize("[DB] Kono Oto Tomare! | Kono Oto Tomare!: Sounds of Life (Season 1-2) [Dual Audio 10bit BD1080p][HEVC-x265]");
        assert!(!names_a_sibling(&pack, &own, &related));
        // Season 2's own release is still season 2's.
        let s2 = normalize("[DB] Kono Oto Tomare! 2nd Season | Kono Oto Tomare!: Sounds of Life Season 2 [Dual Audio 10bit BD1080p][HEVC-x265]");
        assert!(names_a_sibling(&s2, &own, &related));
        // Nor is its season range an episode range.
        assert_eq!(parse_episode(&strip_noise("[DB] Kono Oto Tomare! | Kono Oto Tomare!: Sounds of Life (Season 1-2) [Dual Audio 10bit BD1080p][HEVC-x265]")).1, None);
        assert_eq!(parse_episode(&strip_noise("Show S1-2 [1080p]")).1, None);
        assert_eq!(parse_episode(&strip_noise("[Grp] Toradora! (01-25) [1080p]")).1, Some((1.0, 25.0)));
    }

    #[test]
    fn a_specials_release_answers_an_entry_that_numbers_from_one() {
        const KUROMII: &str = "[SCY-Kuromii] The Testament of Sister New Devil (2015) - S00E03-E08 - Specials (BD 1080p x264 10-bit Hi10P FLAC 2.0) | Shinmai Maou no Testament: Loli Ero Succubus Maria no Characommentary Tsuki Hizou Eizou";
        const BURST_SP: &str = "[SCY] The Testament of Sister New Devil (2015) - S00E09-E13 - Burst Specials (BD 1080p x264 10-bit Hi10P FLAC 2.0) | Shinmai Maou no Testament Burst Specials";
        let crit = |episode: i64, count: i64| ReleaseCriteria {
            episode,
            allow_episodeless: false,
            prefer_dub: false,
            browser_client: false,
            extras: true,
            episode_count: Some(count),
            aired_episodes: Some(count),
        };
        // Scored as the real entries are: with their own titles, which is
        // what `names_an_unrelated_extra` reads to tell "Burst Specials" from
        // "Specials".
        let own_s: Vec<String> = vec![
            "Shinmai Maou no Testament Specials".into(),
            "The Testament of Sister New Devil Specials".into(),
        ];
        let own_b: Vec<String> = vec![
            "Shinmai Maou no Testament Burst Specials".into(),
            "The Testament of Sister New Devil BURST Specials".into(),
        ];
        let sib_s = SiblingTitles { own: &own_s, related: &[] };
        let sib_b = SiblingTitles { own: &own_b, related: &[] };
        let q = normalize("The Testament of Sister New Devil Specials");
        assert!(score_release(KUROMII, &q, &[], &sib_s, crit(1, 6)).is_some(), "six-special entry, episode 1");
        assert!(score_release(KUROMII, &q, &[], &sib_s, crit(6, 6)).is_some(), "six-special entry, episode 6");
        // The other collection is five long *and* qualifies itself as Burst's,
        // a word this entry's titles never use — either one disowns it.
        assert!(score_release(BURST_SP, &q, &[], &sib_s, crit(1, 6)).is_none(), "wrong collection");
        // The Burst collection is reached by its romaji title rather than its
        // English one: the release names the entry as "Shinmai Maou no
        // Testament Burst Specials" in its alias tail and never spells out
        // "The Testament of Sister New Devil BURST" there. Both titles are
        // searched for every entry, so one of them landing is enough — which
        // is also why matching stays anchored rather than being loosened
        // until every spelling hits.
        let qb = normalize("Shinmai Maou no Testament Burst Specials");
        assert!(score_release(BURST_SP, &qb, &[], &sib_b, crit(1, 5)).is_some(), "five-special entry");
        assert!(score_release(KUROMII, &qb, &[], &sib_b, crit(1, 5)).is_none(), "the other collection");
    }

    #[test]
    fn a_single_ova_release_numbered_in_the_specials_sequence_answers_a_one_episode_entry() {
        // The only release of "Wolf and the Amber Melancholy" on Nyaa. It calls
        // the OVA S00E04 -- fourth in the franchise's specials -- and the entry
        // is AniList's episode 1 of 1.
        const WSE: &str = "[WSE] Spice and Wolf S00E04 (BD 1080p x264 Hi10P FLAC) [Dual Audio] | Spice and Wolf II: Wolf and the Amber Melancholy | Ookami to Koushinryou II: Ookami to Kohakuiro no Yuuutsu | OVA | Episode 0";
        let crit = ReleaseCriteria {
            episode: 1,
            allow_episodeless: false,
            prefer_dub: false,
            browser_client: false,
            extras: true,
            episode_count: Some(1),
            aired_episodes: Some(1),
        };
        let own: Vec<String> = vec![
            "Spice and Wolf II: Wolf and the Amber Melancholy".into(),
            "Ookami to Koushinryou II: Ookami to Kohakuiro no Yuuutsu".into(),
            "Spice and Wolf II OVA Chapter 0".into(),
        ];
        let related: Vec<String> = vec![
            "Spice and Wolf".into(),
            "Ookami to Koushinryou".into(),
            "Spice and Wolf II".into(),
            "Ookami to Koushinryou II".into(),
        ];
        let sib = SiblingTitles { own: &own, related: &related };
        for title in ["Spice and Wolf II: Wolf and the Amber Melancholy", "Ookami to Koushinryou II: Ookami to Kohakuiro no Yuuutsu"] {
            let q = normalize(title);
            assert!(score_release(WSE, &q, &[], &sib, crit).is_some(), "{title}");
        }
        // Refuse rather than guess: with no related titles every word would
        // look like this entry's own, and nothing then separates it from a
        // sibling.
        let no_related = SiblingTitles { own: &own, related: &[] };
        let q = normalize("Spice and Wolf II: Wolf and the Amber Melancholy");
        assert!(score_release(WSE, &q, &[], &no_related, crit).is_none(), "no related titles");
        // A bare "Show OVA" entry shares every word with its franchise, so
        // another special's single S00 release must not be taken for it: the
        // title matches either way and the number used to be what refused it.
        const OTHER_SPECIAL: &str = "[Grp] Spice and Wolf - S00E02 (BD 1080p x264 FLAC)";
        let bare_own: Vec<String> = vec!["Spice and Wolf OVA".into()];
        let bare_related: Vec<String> = vec!["Spice and Wolf".into()];
        let bare = SiblingTitles { own: &bare_own, related: &bare_related };
        let q = normalize("Spice and Wolf OVA");
        assert!(score_release(OTHER_SPECIAL, &q, &[], &bare, crit).is_none(), "an entry with nothing of its own");
        // A TV entry asking for episode 1 must still not take it.
        let tv = ReleaseCriteria { extras: false, episode_count: Some(12), aired_episodes: Some(12), ..crit };
        let q = normalize("Spice and Wolf");
        let tv_sib = SiblingTitles { own: &[], related: &own };
        assert!(score_release(WSE, &q, &[], &tv_sib, tv).is_none());
    }

    #[test]
    fn an_absolute_number_beside_a_tvdb_season_is_the_episode() {
        assert_eq!(filename_episode("[AK4NE] One Piece - S23E01 (E1156) (WEB-Enc 1080p AV1 OPUS) [9DC89D53]"), Some(1156));
        assert_eq!(filename_episode("[EMBER] Some Show S01E05 (1080p) [Dual Audio]"), Some(5));
    }

    #[test]
    fn a_numbered_special_is_not_the_series_episode() {
        let q = normalize("ONE PIECE");
        let sib = SiblingTitles { own: &[], related: &[] };
        let special = score_release("[Judas] One Piece - SP - Barto`s Secret Room - 01 [1080p][HEVC x265 10bit][Multi-Subs] (Weekly)", &q, &[], &sib, ReleaseCriteria { episode: 1, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None }).unwrap().0;
        let batch = score_release("[Anime Time] One Piece (Season 01) East Blue (Fixed) [1080p][HEVC 10bit x265][AAC] [Dual Audio][Eng Sub]", &q, &[], &sib, ReleaseCriteria { episode: 1, allow_episodeless: false, prefer_dub: false, browser_client: false, extras: false, episode_count: None, aired_episodes: None }).unwrap().0;
        assert!(special < batch, "special {} batch {}", special, batch);
    }

    #[test]
    fn a_spin_off_is_not_the_series_a_short_synonym_shares() {
        let own: Vec<String> = vec!["Sword Art Online II".into(), "SAO2".into(), "GGO".into()];
        let related: Vec<String> = vec![
            "Sword Art Online".into(),
            "Sword Art Online: Ordinal Scale".into(),
            "Sword Art Online Alternative: Gun Gale Online".into(),
        ];
        let spin_off = normalize("Sword.Art.Online.Alternative.Gun.Gale.Online.S01.1080p.BluRay.Dual-Audio.Opus.2.0.x265-YURASUKA (GGO)");
        assert!(names_a_sibling(&spin_off, &own, &related));
        let own_release = normalize("[Erai-raws] Sword Art Online II - 01 ~ 24 [1080p][Multiple Subtitle]");
        assert!(!names_a_sibling(&own_release, &own, &related));
    }

    #[test]
    fn nyaa_queries_exclude_what_names_a_related_entry() {
        let own: Vec<String> = vec!["Sword Art Online II".into(), "SAO2".into(), "GGO".into()];
        let related: Vec<String> = vec![
            "Sword Art Online: Extra Edition".into(),
            "Sword Art Online: Ordinal Scale".into(),
            "Sword Art Online".into(),
            "Sword Art Online Alternative: Gun Gale Online".into(),
        ];
        let sib = SiblingTitles { own: &own, related: &related };
        assert_eq!(sibling_exclusions(&sib), " -ordinal -alternative");
        assert_eq!(sibling_exclusions(&SiblingTitles { own: &own, related: &[] }), "");
    }

    #[test]
    fn a_dash_inside_a_romanized_word_still_matches() {
        let q = normalize("Tenkousaki no Seiso Karen na Bishoujo ga, Mukashi Danshi to Omotte Issho ni Asonda Osananajimi datta Ken");
        let alts = vec![q.clone()];
        let erai = "[Erai-raws] Tenkou-saki no Seiso Karen na Bishoujo ga, Mukashi Danshi to Omotte Issho ni Asonda Osananajimi Datta Ken - 10 [1080p CR WEBRip HEVC AAC][MultiSub][D986D143]";
        assert!(title_matches_with_alts(&q, erai, &alts));
        // And the other way round, and never across a word boundary.
        assert!(title_matches_with_alts(&normalize("Tenkou-saki no Seiso"), "[G] Tenkousaki no Seiso - 01 [1080p]", &[]));
        assert!(!title_matches_with_alts(&normalize("Monster"), "[G] Monsters - 01 [1080p]", &[]));
        assert!(!title_matches_with_alts(&normalize("Re Monster"), "[G] Remonsterland - 01 [1080p]", &[]));
    }

    #[test]
    fn a_release_stating_another_season_than_the_known_one_is_named() {
        let toons = "[ToonsHub] The Detective Is Already Dead S02E01 1080p CR WEB-DL AAC2.0 H.264 (Tantei wa Mou, Shindeiru., Multi-Subs)";
        assert!(names_another_season(toons, Some(1)));
        assert!(!names_another_season(toons, Some(2)));
        // No known season: TVDB numbering ("S17E41" for Thousand-Year Blood
        // War, an entry with a prequel) is not evidence of anything.
        let bleach = "[AnoZu] Bleach S17E41 1080p DSNP WEB-DL AAC 2.0 H.264 | Bleach: Thousand-Year Blood War - The Calamity";
        assert!(!names_another_season(bleach, None));
        assert!(!names_another_season("[SubsPlease] Tantei wa Mou, Shindeiru. - 01 (1080p)", Some(1)));
        assert!(!names_another_season("[SeaDex] YURASUKA", Some(1)));
        assert!(!names_another_season("[SCY] Show - S00E03-E08 - Specials (BD 1080p)", Some(1)));
    }

    #[test]
    fn a_release_of_another_show_carrying_this_title_as_an_alias_is_foreign() {
        let maoyu: Vec<String> = vec!["Maoyuu Maou Yuusha".into(), "Maoyu: Archenemy & Hero".into(), "Maoyu Maou Yusha".into()];
        // MAO (2026) tagged by VARYG with the 2013 show's name: all four play
        // as episodes of anilist:14833 today.
        for name in [
            "MAO S01E06 Memories of That Day 1080p BILI WEB-DL AAC2.0 H 264-VARYG (Maoyuu Maou Yuusha, Multi-Subs)",
            "MAO S01E06 Memories of That Day 1080p DSNP WEB-DL AAC2.0 H 264-VARYG (Maoyuu Maou Yuusha, Multi-Subs)",
            "MAO S01E08 Hyakka 1080p DSNP WEB-DL AAC2.0 H 264-VARYG (Maoyuu Maou Yuusha, Multi-Subs)",
        ] {
            assert!(title_matches_with_alts(&normalize(&maoyu[0]), name, &[]), "{name} is in the pool");
            assert!(leads_with_foreign_title(name, &maoyu), "{name}");
        }
        // Releases of this entry, and the shapes that reach it through an
        // alias legitimately.
        for name in [
            "[Anime Time] Maoyu Archenemy & Hero (Season 1) [BD][1080p][HEVC 10bit x265][AAC][Eng Sub] [Batch] Maoyuu Maou Yuusha",
            "[HorribleSubs] Maoyuu Maou Yuusha - 05 [1080p].mkv",
            "[YURI] Maoyu ~ Archenemy & Hero (Maoyuu Maou Yuusha) [BD 1080p x264 10bit FLAC]",
            "Maoyuu Maou Yuusha S01E05 1080p WEB-DL AAC2.0 H 264-GRP",
        ] {
            assert!(!leads_with_foreign_title(name, &maoyu), "{name}");
        }
    }

    #[test]
    fn a_scene_title_that_only_differs_in_punctuation_or_a_subtitle_is_not_foreign() {
        let kind: Vec<String> = vec!["Maou no Musume wa Yasashi Sugiru!!".into(), "The Demon King's Daughter is Too Kind!!".into()];
        assert!(!leads_with_foreign_title(
            "The Demon Kings Daughter is Too Kind S01E06 1080p CR WEB-DL AAC2.0 H 264-VARYG (Maou no Musume wa Yasashi Sugiru!!, Multi-Subs)",
            &kind
        ));
        // A subtitle left off the front of a longer English title.
        let long: Vec<String> = vec!["Roll Over and Die: I Was Exiled from the Hero Party".into()];
        assert!(!leads_with_foreign_title("ROLL OVER AND DIE S01E06 An Ordinary Life 1080p CR WEB-DL AAC2.0 H 264-VARYG", &long));
        // No SxxEyy token, nothing to read a lead from.
        assert!(!leads_with_foreign_title("MAO 06 1080p", &["Maoyuu Maou Yuusha".into()]));
    }
}
