//! Finding releases for episodes of a series.
//!
//! Sits beside `cinema` (films) and `search` (anime) rather than inside
//! either. A film has no episodes; anime numbers them absolutely and with
//! fansub conventions this shares none of. Western TV is named `Title.SxxEyy`
//! almost without exception, which makes the matching simpler than either —
//! but only once the season and episode are known, which is the work below.
//!
//! The source is Knaben rather than apibay. That was measured, not assumed:
//! apibay's per-episode TV results run to single-digit seeders and mostly
//! XviD, and season packs for recent shows are absent entirely, while the same
//! queries on Knaben return 1080p WEB-DL with 20-90 seeders. Films stay on
//! apibay, which is verified and serves them well.

use serde::Deserialize;

use super::search::{
    browser_incompatible_codec, foreign_audio_release, normalize, seeder_score, Candidate,
};

const KNABEN_URL: &str = "https://api.knaben.org/v1";

/// Knaben's category tree puts television under 2000000, with 2001000 for HD.
/// Filtering here is cheaper than letting a film with a similar name reach the
/// scorer.
const CATEGORY_TV: i64 = 2_000_000;

#[derive(Debug, Clone, Copy)]
pub struct EpisodeCriteria {
    pub season: u32,
    pub episode: u32,
    /// The stream is bound for a browser `<video>` rather than mpv. Worth more
    /// here than anywhere else: TV releases skew heavily to x265, and the
    /// highest-seeded result for a given episode is frequently a MeGusta HEVC
    /// encode the browser cannot play.
    pub browser_client: bool,
    /// The year TMDB says the show first aired. Two shows can share a title
    /// outright: "Dark Matter" is a 2015 Syfy series and a 2024 Apple one,
    /// and the 2024 releases are all named `Dark.Matter.2024.SxxEyy` and
    /// outseed the 2015 ones tenfold, so without the year every episode of
    /// the 2015 show played the 2024 one -- every alternative in the picker
    /// too.
    pub year: Option<i32>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct KnabenHit {
    title: String,
    #[serde(default)]
    magnet_url: Option<String>,
    #[serde(default)]
    hash: Option<String>,
    #[serde(default)]
    seeders: Option<u64>,
    #[serde(default)]
    bytes: Option<u64>,
    #[serde(default)]
    category_id: Vec<i64>,
}

#[derive(Debug, Deserialize)]
struct KnabenResponse {
    #[serde(default)]
    hits: Vec<KnabenHit>,
}

/// True when the release name opens with the wanted series title.
///
/// The same anchoring the film matcher uses, and for the same reason: a name
/// containing every word of the title somewhere can be a different show
/// entirely. "Breaking Bad" pulls back "The Bad Guys Breaking In" from a plain
/// word-containment check.
fn title_matches(title_norm: &str, name_norm: &str) -> bool {
    after_title(title_norm, name_norm).is_some()
}

/// What follows the series title in a release name, or `None` when the name
/// does not open with the title.
fn after_title(title_norm: &str, name_norm: &str) -> Option<String> {
    let strip_article = |s: &str| -> String {
        for article in ["the ", "a ", "an "] {
            if let Some(rest) = s.strip_prefix(article) {
                return rest.to_string();
            }
        }
        s.to_string()
    };
    let title = strip_article(title_norm);
    let name = strip_article(name_norm);
    if title.is_empty() {
        return None;
    }
    let rest = name.strip_prefix(&title)?;
    (rest.is_empty() || rest.starts_with(' ')).then(|| rest.trim_start().to_string())
}

/// The year a release puts straight after the series title.
///
/// Scene naming disambiguates a reused title exactly there
/// (`Dark.Matter.2024.S01E01`, `Dark Matter (2015) Season 1`). Only that
/// slot is read: an episode title further on can hold any number.
fn stated_year(title_norm: &str, name_norm: &str) -> Option<i32> {
    let rest = after_title(title_norm, name_norm)?;
    let first = rest.split(' ').next()?;
    if first.len() != 4 {
        return None;
    }
    let n: i32 = first.parse().ok()?;
    ((1900..=2100).contains(&n)).then_some(n)
}

/// True when the name states a year and it is not the show's. A name with no
/// year says nothing either way: the older of two same-named shows is
/// usually released without one.
fn contradicts_year(title_norm: &str, name_norm: &str, year: Option<i32>) -> bool {
    match (year, stated_year(title_norm, name_norm)) {
        (Some(want), Some(found)) => want != found,
        _ => false,
    }
}

/// Whether a remembered release belongs to another show of the same name.
/// The remembered path plays a stored name without scoring it, so a winner
/// stored before the year was checked would otherwise replay forever.
pub fn remembered_is_other_show(name: &str, titles: &[String], criteria: EpisodeCriteria) -> bool {
    let name_norm = normalize(name);
    titles.iter().any(|t| contradicts_year(&normalize(t), &name_norm, criteria.year))
}

/// Whether a name carries this exact season and episode.
///
/// `normalize` has already collapsed punctuation, so `S01E01`, `s01.e01` and
/// `S01 E01` all arrive as `s01e01` or `s01 e01`. Both spellings are checked;
/// `1x01`, which a minority of releases use, is checked too.
fn names_this_episode(name_norm: &str, season: u32, episode: u32) -> bool {
    let forms = [
        format!("s{:02}e{:02}", season, episode),
        format!("s{:02} e{:02}", season, episode),
        format!("{}x{:02}", season, episode),
    ];
    forms.iter().any(|f| name_norm.contains(f.as_str()))
}

/// Whether a name looks like a whole-season pack rather than one episode.
///
/// A pack is usable: the shared candidate loop already picks the right file
/// out of a multi-file torrent by filename. It is preferred *less* than an
/// exact episode match, because it is a far larger download for one episode.
fn names_this_season_pack(name_norm: &str, season: u32) -> bool {
    if names_any_episode(name_norm) {
        return false;
    }
    let forms = [
        format!("s{:02}", season),
        format!("season {}", season),
        format!("season {:02}", season),
    ];
    forms.iter().any(|f| name_norm.contains(f.as_str()))
}

/// Whether a name carries any SxxEyy marker at all, used to tell a season pack
/// apart from a single episode of that season.
fn names_any_episode(name_norm: &str) -> bool {
    let bytes: Vec<char> = name_norm.chars().collect();
    bytes.windows(6).any(|w| {
        w[0] == 's'
            && w[1].is_ascii_digit()
            && w[2].is_ascii_digit()
            && w[3] == 'e'
            && w[4].is_ascii_digit()
            && w[5].is_ascii_digit()
    })
}

/// Score a release for one episode. `None` rejects it.
fn score_episode(name: &str, title_norm: &str, criteria: EpisodeCriteria) -> Option<(i64, bool)> {
    let name_norm = normalize(name);
    if !title_matches(title_norm, &name_norm) || foreign_audio_release(&name_norm, title_norm) {
        return None;
    }
    if contradicts_year(title_norm, &name_norm, criteria.year) {
        return None;
    }

    let exact = names_this_episode(&name_norm, criteria.season, criteria.episode);
    let pack = !exact && names_this_season_pack(&name_norm, criteria.season);
    if !exact && !pack {
        return None;
    }

    if criteria.browser_client && browser_incompatible_codec(&name_norm) {
        return None;
    }

    let mut score = if exact { 200 } else { 60 };

    // Worth more than any quality tier, as in the film scorer: a name with no
    // year may still be the other show (`Dark.Matter.S02E03-04...ATVP` is the
    // 2024 one), while one stating the right year cannot be.
    if criteria.year.is_some() && stated_year(title_norm, &name_norm) == criteria.year {
        score += 150;
    }

    if name_norm.contains("1080") {
        score += 100;
    } else if name_norm.contains("720") {
        score += 60;
    } else if name_norm.contains("2160") || name_norm.contains("4k") {
        score += 30;
    } else {
        // No resolution in the name is usually an old SD rip.
        score -= 40;
    }

    if name_norm.contains("web dl") || name_norm.contains("webdl") {
        score += 40;
    } else if name_norm.contains("bluray") || name_norm.contains("blu ray") {
        score += 35;
    } else if name_norm.contains("webrip") {
        score += 25;
    } else if name_norm.contains("hdtv") {
        score += 10;
    }

    // Ancient codecs that signal an old, small, low-quality rip even when the
    // name claims a resolution.
    if name_norm.contains("xvid") || name_norm.contains("divx") {
        score -= 120;
    }

    Some((score, pack))
}

/// `None` means the request itself failed and says nothing about whether the
/// episode has releases -- see the identical reasoning on `cinema::
/// query_apibay`. The caller only falls back to a season-pack query in the
/// `Some(vec)` case, so a dead Knaben doesn't cost two full timeouts.
async fn query_knaben(client: &reqwest::Client, query: &str) -> Option<Vec<KnabenHit>> {
    let body = serde_json::json!({
        "query": query,
        "order_by": "seeders",
        "order_direction": "desc",
        "size": 50,
        "hide_unsafe": true,
    });
    // Same reasoning as the apibay call in torrent/cinema.rs: this client is
    // the shared, deliberately-untimed streaming client, wrong for a search
    // a spinner is waiting on.
    let response = match client
        .post(KNABEN_URL)
        .json(&body)
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .await
    {
        Ok(r) => r,
        Err(e) => {
            log::warn!("series: knaben search failed for '{}': {}", query, e);
            return None;
        }
    };
    if !response.status().is_success() {
        log::warn!("series: knaben returned HTTP {} for '{}'", response.status(), query);
        return None;
    }
    match response.json::<KnabenResponse>().await {
        Ok(r) => Some(r.hits),
        Err(e) => {
            log::warn!("series: knaben response did not parse: {}", e);
            None
        }
    }
}

fn collect(hits: Vec<KnabenHit>, title_norm: &str, criteria: EpisodeCriteria) -> Vec<Candidate> {
    let mut out = vec![];
    for hit in hits {
        // A film with a similar name can otherwise reach the scorer.
        if !hit.category_id.is_empty() && !hit.category_id.iter().any(|c| *c / 1_000_000 == CATEGORY_TV / 1_000_000) {
            continue;
        }
        let Some((score, pack)) = score_episode(&hit.title, title_norm, criteria) else {
            continue;
        };
        // Knaben omits `seeders` on some rows rather than sending zero, and a
        // release with no seeders is unplayable either way.
        let seeders = hit.seeders.unwrap_or(0);
        if seeders == 0 {
            continue;
        }
        let magnet = hit
            .magnet_url
            .or_else(|| hit.hash.as_ref().map(|h| super::search::magnet_from_infohash(h)));
        let Some(magnet) = magnet else { continue };
        out.push(Candidate {
            name: hit.title,
            magnet: Some(magnet),
            torrent_url: None,
            seeders,
            seeders_known: true,
            size_bytes: hit.bytes,
            score: score + seeder_score(seeders),
            // A season pack holds many episodes, so the shared loop has to
            // pick the file by name rather than taking the only video.
            assume_batch: pack,
        });
    }
    out
}

/// Find releases for one episode of a series.
pub async fn find_episode_candidates(
    client: &reqwest::Client,
    titles: &[String],
    criteria: EpisodeCriteria,
) -> Vec<Candidate> {
    let mut all: Vec<Candidate> = vec![];

    for title in titles.iter().take(2) {
        let title_norm = normalize(title);
        if title_norm.is_empty() {
            continue;
        }

        // The episode marker belongs in the query: Knaben ranks by relevance
        // over a large corpus, and a bare series title returns every episode
        // of every season before the wanted one.
        let episode_query = format!("{} S{:02}E{:02}", title, criteria.season, criteria.episode);
        let first_pass = query_knaben(client, &episode_query).await;
        let reached_server = first_pass.is_some();
        if let Some(hits) = first_pass {
            all.extend(collect(hits, &title_norm, criteria));
        }

        // Season packs only if Knaben was reached and no single episode
        // turned up -- or none stated the show's year, which is all a
        // year-less name can offer for the older of two same-named shows:
        // 2015 Dark Matter S01E01 had two 1-2 seeder year-less episodes
        // while `Dark Matter (2015) Season 1` sat at 125 seeders. Packs cost a much larger download for one episode, so
        // they are a fallback rather than a parallel source -- and not
        // retried after a network failure, for the same reason the film
        // search doesn't retry apibay.
        let dated = criteria.year.is_some()
            && all.iter().any(|c| stated_year(&title_norm, &normalize(&c.name)) == criteria.year);
        if (all.is_empty() || (criteria.year.is_some() && !dated)) && reached_server {
            let pack_query = format!("{} S{:02}", title, criteria.season);
            if let Some(hits) = query_knaben(client, &pack_query).await {
                all.extend(collect(hits, &title_norm, criteria));
            }
        }

        if !all.is_empty() {
            break;
        }
    }

    all.sort_by(|a, b| b.score.cmp(&a.score).then(b.seeders.cmp(&a.seeders)));
    let mut seen = std::collections::HashSet::new();
    all.retain(|c| seen.insert(normalize(&c.name)));
    all
}

#[cfg(test)]
mod tests {
    use super::*;

    fn crit(season: u32, episode: u32) -> EpisodeCriteria {
        EpisodeCriteria { season, episode, browser_client: false, year: None }
    }

    fn crit_year(season: u32, episode: u32, year: i32) -> EpisodeCriteria {
        EpisodeCriteria { year: Some(year), ..crit(season, episode) }
    }

    #[test]
    fn a_same_named_show_from_another_year_is_rejected() {
        let t = normalize("Dark Matter");
        let old = crit_year(1, 1, 2015);
        assert!(score_episode("Dark Matter 2024 S01E01 1080p WEB H264-SuccessfulCrab", &t, old).is_none());
        assert!(score_episode("Dark.Matter.S01E01.HDTV.x264-KILLERS", &t, old).is_some());
        assert!(score_episode("Dark Matter (2015) Season 1 S01 1080p BluRay x265", &t, old).is_some());
        let new = crit_year(1, 1, 2024);
        assert!(score_episode("Dark Matter (2015) Season 1 S01 1080p BluRay x265", &t, new).is_none());
        assert!(score_episode("Dark Matter 2024 S01E01 1080p WEB H264-SuccessfulCrab", &t, new).is_some());
    }

    #[test]
    fn the_stated_year_outranks_a_year_less_name() {
        let t = normalize("Dark Matter");
        let new = crit_year(1, 1, 2024);
        let (dated, _) = score_episode("Dark.Matter.2024.S01E01.720p.WEB.x264", &t, new).unwrap();
        let (bare, _) = score_episode("Dark.Matter.S01E01.1080p.WEB-DL.x264", &t, new).unwrap();
        assert!(dated > bare);
    }

    #[test]
    fn a_number_in_the_episode_title_is_not_a_year() {
        let t = normalize("Dark Matter");
        assert!(score_episode("Dark.Matter.S01E01.Year.2024.1080p.WEB", &t, crit_year(1, 1, 2015)).is_some());
    }

    #[test]
    fn a_remembered_release_of_the_other_show_is_disowned() {
        let titles = vec!["Dark Matter".to_string()];
        assert!(remembered_is_other_show("Dark.Matter.2024.S01E01.WEB.x264-TORRENTGALAXY", &titles, crit_year(1, 1, 2015)));
        assert!(!remembered_is_other_show("Dark.Matter.S01E01.HDTV.x264-KILLERS", &titles, crit_year(1, 1, 2015)));
    }

    #[test]
    fn a_different_show_containing_the_title_words_is_rejected() {
        // Observed live: this is what a "Breaking Bad" search returns first.
        let t = normalize("Breaking Bad");
        assert!(score_episode("The Bad Guys Breaking In S01E01 XviD-AFG", &t, crit(1, 1)).is_none());
        assert!(score_episode("Breaking.Bad.S01E01.Pilot.1080p.BluRay", &t, crit(1, 1)).is_some());
    }

    #[test]
    fn a_release_that_may_play_a_foreign_dub_is_rejected() {
        let t = normalize("Breaking Bad");
        assert!(score_episode("Breaking.Bad.S01E01.1080p.BluRay.REMUX.Rus.Eng", &t, crit(1, 1)).is_none());
        assert!(score_episode("Breaking Bad S01E01 Во все тяжкие 1080p", &t, crit(1, 1)).is_none());
        assert!(score_episode("Breaking.Bad.S01E01.MULTi.1080p.WEB-DL", &t, crit(1, 1)).is_none());
        assert!(score_episode("Breaking.Bad.S01E01.1080p.WEB-DL.Multi-Subs", &t, crit(1, 1)).is_some());
        assert!(score_episode("Breaking.Bad.S01E01.1080p.BluRay.x264", &t, crit(1, 1)).is_some());
    }

    #[test]
    fn only_the_wanted_episode_matches() {
        let t = normalize("Silo");
        assert!(score_episode("Silo S01E01 1080p WEB-DL", &t, crit(1, 1)).is_some());
        assert!(score_episode("Silo S01E02 1080p WEB-DL", &t, crit(1, 1)).is_none());
        assert!(score_episode("Silo S02E01 1080p WEB-DL", &t, crit(1, 1)).is_none());
    }

    #[test]
    fn the_other_episode_spellings_are_understood() {
        let t = normalize("Silo");
        assert!(score_episode("Silo.S01.E01.1080p.WEB-DL", &t, crit(1, 1)).is_some());
        assert!(score_episode("Silo 1x01 1080p", &t, crit(1, 1)).is_some());
    }

    #[test]
    fn a_season_pack_is_usable_but_loses_to_the_episode_itself() {
        let t = normalize("Silo");
        let (pack_score, is_pack) = score_episode("Silo S01 1080p WEB-DL", &t, crit(1, 3)).unwrap();
        let (exact_score, exact_is_pack) =
            score_episode("Silo S01E03 1080p WEB-DL", &t, crit(1, 3)).unwrap();
        assert!(is_pack);
        assert!(!exact_is_pack);
        assert!(exact_score > pack_score);
    }

    #[test]
    fn a_pack_for_another_season_is_not_a_match() {
        let t = normalize("Silo");
        assert!(score_episode("Silo S02 1080p WEB-DL", &t, crit(1, 3)).is_none());
    }

    #[test]
    fn an_ancient_rip_loses_to_a_modern_one() {
        let t = normalize("Silo");
        let (xvid, _) = score_episode("Silo S01E01 XviD-AFG", &t, crit(1, 1)).unwrap();
        let (web, _) = score_episode("Silo S01E01 1080p WEB-DL", &t, crit(1, 1)).unwrap();
        assert!(web > xvid);
    }

    #[test]
    fn a_browser_client_refuses_the_hevc_encode_that_usually_ranks_first() {
        let t = normalize("Silo");
        let browser = EpisodeCriteria { season: 1, episode: 1, browser_client: true, year: None };
        // The highest-seeded result for many episodes is exactly this shape.
        assert!(score_episode("Silo S01E01 1080p HEVC x265-MeGusta", &t, browser).is_none());
        assert!(score_episode("Silo S01E01 1080p WEB-DL H 264-NTb", &t, browser).is_some());
    }

    /// Live. `cargo test --lib torrent -- --ignored`
    #[tokio::test]
    #[ignore]
    async fn a_real_episode_search_returns_the_right_show_at_hd() {
        let client = reqwest::Client::builder().user_agent("Anicat/5.0").build().unwrap();
        let found =
            find_episode_candidates(&client, &["Silo".to_string()], crit(1, 1)).await;
        assert!(!found.is_empty(), "no candidates for Silo S01E01");
        let best = normalize(&found[0].name);
        assert!(best.starts_with("silo"), "best is not Silo: {}", found[0].name);
        assert!(
            names_this_episode(&best, 1, 1) || names_this_season_pack(&best, 1),
            "best carries neither the episode nor the season: {}",
            found[0].name
        );
    }

    /// Live. Two shows named "Dark Matter"; the 2024 one outseeds the 2015
    /// one on every episode.
    #[tokio::test]
    #[ignore]
    async fn a_real_search_keeps_to_the_show_of_the_right_year() {
        let client = reqwest::Client::builder().user_agent("Anicat/5.0").build().unwrap();
        let titles = ["Dark Matter".to_string()];
        let old = find_episode_candidates(&client, &titles, crit_year(1, 1, 2015)).await;
        assert!(!old.is_empty(), "no candidates for 2015 Dark Matter S01E01");
        for c in &old {
            assert!(!normalize(&c.name).contains("2024"), "2024 show offered for 2015: {}", c.name);
        }
        println!("2015 best: {}", old[0].name);
        let new = find_episode_candidates(&client, &titles, crit_year(1, 1, 2024)).await;
        assert!(normalize(&new[0].name).starts_with("dark matter 2024"), "2024 best: {}", new[0].name);
    }

    /// Live. The case that motivated anchoring the title match.
    #[tokio::test]
    #[ignore]
    async fn a_real_search_does_not_return_a_different_show() {
        let client = reqwest::Client::builder().user_agent("Anicat/5.0").build().unwrap();
        let found =
            find_episode_candidates(&client, &["Breaking Bad".to_string()], crit(1, 1)).await;
        assert!(!found.is_empty(), "no candidates for Breaking Bad S01E01");
        for c in found.iter().take(5) {
            assert!(
                normalize(&c.name).starts_with("breaking bad"),
                "wrong show in the top 5: {}",
                c.name
            );
        }
    }
}
