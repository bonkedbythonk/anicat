//! Episode downloads for the page: a queue over the engine's
//! `start_episode_download`, which saves one finished episode into the
//! user's Downloads folder and records it in the registry.
//!
//! The queue is the Mac's `DownloadScheduler` again, kept here because the
//! engine starts whatever it is told to at once. At most `LIMIT` run overall
//! and one per title: every episode of a title resolves into the same pack,
//! and only one of its files gets the swarm at a time (the second download
//! of a pack sat at 0.9% for the five minutes the first took, measured on
//! the Mac), so parallel episodes of one title only wait and run into the
//! engine's 10 minute stall limit. A blocked job is skipped, not waited on,
//! so another title still takes the free slot.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anicat_core::ffi::{AnicatEngine, FfiCatalog, FfiDownloadStatus};
use serde::Serialize;

use crate::error::{ApiError, ApiResult};

const LIMIT: usize = 2;

/// Polls with the engine still answering "not started" before the job is
/// failed. The status row is written by a task `start_episode_download`
/// spawns, so the first poll can land before it.
const NOT_STARTED_POLLS: u32 = 15;

type Key = (&'static str, i64, i64);

fn catalog_name(c: FfiCatalog) -> &'static str {
    match c {
        FfiCatalog::Anilist => "anilist",
        FfiCatalog::TmdbMovie => "tmdb_movie",
        FfiCatalog::TmdbTv => "tmdb_tv",
        FfiCatalog::MangaDex => "manga_dex",
    }
}

#[derive(Clone, Debug)]
pub struct Job {
    pub catalog: FfiCatalog,
    pub catalog_id: i64,
    pub episode: i64,
    pub title: String,
    pub prefer_dub: bool,
}

impl Job {
    fn key(&self) -> Key {
        (catalog_name(self.catalog), self.catalog_id, self.episode)
    }

    fn group(&self) -> (&'static str, i64) {
        (catalog_name(self.catalog), self.catalog_id)
    }
}

/// The slot rules, apart from any I/O so they can be tested.
struct Scheduler {
    limit: usize,
    pending: Vec<Job>,
    active: Vec<Job>,
}

impl Scheduler {
    fn new(limit: usize) -> Self {
        Self { limit, pending: vec![], active: vec![] }
    }

    /// False when the episode is already waiting or running.
    fn enqueue(&mut self, job: Job) -> bool {
        let key = job.key();
        if self.active.iter().chain(&self.pending).any(|j| j.key() == key) {
            return false;
        }
        self.pending.push(job);
        true
    }

    /// The next job to start, or None while every slot is taken or every
    /// waiting job's title is already running.
    fn next(&mut self) -> Option<Job> {
        if self.active.len() >= self.limit {
            return None;
        }
        let index = self
            .pending
            .iter()
            .position(|p| !self.active.iter().any(|a| a.group() == p.group()))?;
        let job = self.pending.remove(index);
        self.active.push(job.clone());
        Some(job)
    }

    fn finish(&mut self, key: Key) {
        self.active.retain(|j| j.key() != key);
    }

    fn cancel_pending(&mut self, key: Key) -> bool {
        let before = self.pending.len();
        self.pending.retain(|j| j.key() != key);
        self.pending.len() != before
    }
}

enum State {
    Queued,
    Resolving,
    Downloading(f64),
    Failed(String),
    Done(String),
}

struct Entry {
    job: Job,
    state: State,
}

struct Inner {
    scheduler: Scheduler,
    entries: HashMap<Key, Entry>,
}

pub struct Downloads {
    engine: Arc<AnicatEngine>,
    inner: Mutex<Inner>,
}

/// One row of the Downloads page.
#[derive(Serialize)]
pub struct Row {
    catalog: FfiCatalog,
    catalog_id: i64,
    episode: i64,
    title: Option<String>,
    /// queued, resolving, downloading, failed or done.
    state: &'static str,
    percent: Option<f64>,
    message: Option<String>,
    path: Option<String>,
    bytes: Option<u64>,
}

impl Downloads {
    pub fn new(engine: Arc<AnicatEngine>) -> Arc<Self> {
        Arc::new(Self {
            engine,
            inner: Mutex::new(Inner { scheduler: Scheduler::new(LIMIT), entries: HashMap::new() }),
        })
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Queues every episode that is not already downloaded, waiting or
    /// running; a failed one is queued again. Returns how many were added.
    pub async fn enqueue(self: &Arc<Self>, jobs: Vec<Job>) -> ApiResult<usize> {
        let engine = self.engine.clone();
        let have = tokio::task::spawn_blocking(move || engine.downloaded_episodes())
            .await
            .map_err(|e| ApiError::internal(e.to_string()))??;
        let mut added = 0;
        {
            let mut inner = self.lock();
            for job in jobs {
                let key = job.key();
                if have.iter().any(|r| catalog_name(r.catalog) == key.0 && r.catalog_id == key.1 && r.episode_number == key.2) {
                    continue;
                }
                if matches!(inner.entries.get(&key), Some(Entry { state: State::Failed(_), .. })) {
                    inner.entries.remove(&key);
                }
                if inner.scheduler.enqueue(job.clone()) {
                    inner.entries.insert(key, Entry { job, state: State::Queued });
                    added += 1;
                }
            }
        }
        self.pump();
        Ok(added)
    }

    /// Starts every job the slot rules allow.
    fn pump(self: &Arc<Self>) {
        loop {
            let job = {
                let mut inner = self.lock();
                let Some(job) = inner.scheduler.next() else { return };
                if let Some(e) = inner.entries.get_mut(&job.key()) {
                    e.state = State::Resolving;
                }
                job
            };
            let me = self.clone();
            tokio::spawn(async move { me.run(job).await });
        }
    }

    fn set(&self, key: Key, state: State) {
        if let Some(e) = self.lock().entries.get_mut(&key) {
            e.state = state;
        }
    }

    async fn run(self: Arc<Self>, job: Job) {
        let key = job.key();
        let started = self
            .engine
            .start_episode_download(job.catalog, job.catalog_id, job.episode, Some(job.title.clone()), job.prefer_dub, false)
            .await;
        match started {
            Err(e) => self.set(key, State::Failed(e.to_string())),
            Ok(()) => {
                let mut not_started = 0;
                loop {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    match self.engine.episode_download_status(job.catalog, job.catalog_id, job.episode).await {
                        FfiDownloadStatus::Downloading { percent } => self.set(key, State::Downloading(percent)),
                        FfiDownloadStatus::Done { path } => {
                            self.set(key, State::Done(path));
                            break;
                        }
                        FfiDownloadStatus::Failed { message } => {
                            self.set(key, State::Failed(message));
                            break;
                        }
                        FfiDownloadStatus::NotStarted => {
                            not_started += 1;
                            if not_started >= NOT_STARTED_POLLS {
                                self.set(key, State::Failed("the engine lost track of this download".into()));
                                break;
                            }
                        }
                    }
                }
            }
        }
        self.lock().scheduler.finish(key);
        self.pump();
    }

    /// Everything the page shows: this session's queue, running and failed
    /// jobs, then the finished files the registry knows about.
    pub async fn list(&self) -> ApiResult<Vec<Row>> {
        let engine = self.engine.clone();
        let done = tokio::task::spawn_blocking(move || engine.downloaded_episodes())
            .await
            .map_err(|e| ApiError::internal(e.to_string()))??;
        let mut rows: Vec<Row> = vec![];
        {
            let inner = self.lock();
            for (key, e) in &inner.entries {
                // The registry row is written a moment after the engine
                // reports Done; either source may be first.
                let state = match &e.state {
                    State::Queued => ("queued", None, None, None),
                    State::Resolving => ("resolving", None, None, None),
                    State::Downloading(p) => ("downloading", Some(*p), None, None),
                    State::Failed(m) => ("failed", None, Some(m.clone()), None),
                    State::Done(p) => {
                        if done.iter().any(|r| catalog_name(r.catalog) == key.0 && r.catalog_id == key.1 && r.episode_number == key.2) {
                            continue;
                        }
                        ("done", None, None, Some(p.clone()))
                    }
                };
                rows.push(Row {
                    catalog: e.job.catalog,
                    catalog_id: e.job.catalog_id,
                    episode: e.job.episode,
                    title: Some(e.job.title.clone()),
                    state: state.0,
                    percent: state.1,
                    message: state.2,
                    path: state.3,
                    bytes: None,
                });
            }
        }
        rows.sort_by_key(|r| (r.catalog_id, r.episode));
        rows.extend(done.into_iter().map(|r| Row {
            catalog: r.catalog,
            catalog_id: r.catalog_id,
            episode: r.episode_number,
            title: r.title,
            state: "done",
            percent: None,
            message: None,
            path: Some(r.path),
            bytes: Some(r.bytes),
        }));
        Ok(rows)
    }

    /// Drops a queued, failed or finished download; a running one cannot be
    /// stopped, the engine has no way to cancel it. `delete_file` also
    /// removes the finished copy from the Downloads folder.
    pub async fn remove(&self, catalog: FfiCatalog, catalog_id: i64, episode: i64, delete_file: bool) -> ApiResult<()> {
        let key = (catalog_name(catalog), catalog_id, episode);
        {
            let mut inner = self.lock();
            if matches!(
                inner.entries.get(&key),
                Some(Entry { state: State::Resolving | State::Downloading(_), .. })
            ) {
                return Err(ApiError::bad_request("a download in progress cannot be stopped"));
            }
            inner.scheduler.cancel_pending(key);
            inner.entries.remove(&key);
        }
        let engine = self.engine.clone();
        tokio::task::spawn_blocking(move || engine.remove_downloaded_episode(catalog, catalog_id, episode, delete_file))
            .await
            .map_err(|e| ApiError::internal(e.to_string()))??;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn job(id: i64, episode: i64) -> Job {
        Job { catalog: FfiCatalog::Anilist, catalog_id: id, episode, title: format!("t{id}"), prefer_dub: false }
    }

    #[test]
    fn one_per_title_and_two_overall() {
        let mut s = Scheduler::new(2);
        for ep in 1..=3 {
            assert!(s.enqueue(job(1, ep)));
        }
        assert!(s.enqueue(job(2, 1)));
        assert!(s.enqueue(job(3, 1)));
        assert_eq!(s.next().map(|j| (j.catalog_id, j.episode)), Some((1, 1)));
        // Episodes 2 and 3 of title 1 are skipped, not waited on.
        assert_eq!(s.next().map(|j| (j.catalog_id, j.episode)), Some((2, 1)));
        assert!(s.next().is_none(), "both slots are taken");
        s.finish(job(1, 1).key());
        assert_eq!(s.next().map(|j| (j.catalog_id, j.episode)), Some((1, 2)));
    }

    #[test]
    fn the_same_episode_is_queued_once() {
        let mut s = Scheduler::new(2);
        assert!(s.enqueue(job(1, 1)));
        assert!(!s.enqueue(job(1, 1)));
        s.next();
        assert!(!s.enqueue(job(1, 1)), "running counts too");
    }

    #[test]
    fn a_film_and_an_anime_sharing_an_id_are_different_downloads() {
        let mut s = Scheduler::new(2);
        let mut film = job(1, 1);
        film.catalog = FfiCatalog::TmdbMovie;
        assert!(s.enqueue(job(1, 1)));
        assert!(s.enqueue(film));
        assert!(s.next().is_some());
        assert!(s.next().is_some());
    }

    #[test]
    fn cancelling_a_pending_job_frees_its_title() {
        let mut s = Scheduler::new(2);
        s.enqueue(job(1, 1));
        s.enqueue(job(1, 2));
        s.next();
        assert!(s.cancel_pending(job(1, 2).key()));
        assert!(!s.cancel_pending(job(1, 1).key()), "a running job is not pending");
        s.finish(job(1, 1).key());
        assert!(s.next().is_none());
    }
}
