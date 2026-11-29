//! The visit log's search structures (RFD 0189): the trigram index, the two-letter path
//! through it, the omnibox seed's `url_stats`, and the page search that reads them.

use rusqlite::types::Value as Sql;
use rusqlite::{OptionalExtension, params, params_from_iter};

use super::{Visit, VisitActor, VisitStore, escape_like};
use crate::entry::HistoryKind;
use crate::error::HistoryError;
use crate::fold::fold;
use crate::query::ActorFilter;
use crate::search_syntax::SearchFilter;

/// The page search's substring index: every three letters of each visit's folded `search` text
/// (FTS5 trigram, rowids only), kept by triggers. A word of three letters or more is found by its
/// trigrams; `LIKE` then tests the few rows they name, so a rare word no longer scans the log.
/// Older daemons keep it current too: their writes fire the same triggers.
pub(super) const VISITS_FTS_SQL: &str = "CREATE VIRTUAL TABLE IF NOT EXISTS visits_fts USING fts5(
       search, content = 'visits', content_rowid = 'id', tokenize = 'trigram',
       detail = none, columnsize = 0);
     CREATE TRIGGER IF NOT EXISTS visits_fts_insert AFTER INSERT ON visits BEGIN
       INSERT INTO visits_fts(rowid, search) VALUES (NEW.id, NEW.search); END;
     CREATE TRIGGER IF NOT EXISTS visits_fts_delete AFTER DELETE ON visits BEGIN
       INSERT INTO visits_fts(visits_fts, rowid, search) VALUES ('delete', OLD.id, OLD.search);
     END;
     CREATE TRIGGER IF NOT EXISTS visits_fts_update AFTER UPDATE OF id, search ON visits BEGIN
       INSERT INTO visits_fts(visits_fts, rowid, search) VALUES ('delete', OLD.id, OLD.search);
       INSERT INTO visits_fts(rowid, search) VALUES (NEW.id, NEW.search); END;";

/// The fewest letters the trigram index can find.
pub(super) const INDEXED_WORD: usize = 3;

/// A two-letter word is found through the trigram index too: every place it occurs is either the
/// first two letters of a trigram, which the index's term list names, or the text's last two
/// letters, which this expression index holds. SQLite keeps it, so older daemons do too.
pub(super) const VISITS_TAIL_SQL: &str =
    "CREATE INDEX IF NOT EXISTS visits_search_tail ON visits(substr(search, -2));";

/// The index's term list (per connection, nothing on disk), read by a two-letter word.
pub(super) const VISITS_VOCAB_SQL: &str = "CREATE VIRTUAL TABLE IF NOT EXISTS temp.visits_fts_vocab USING fts5vocab(main, visits_fts, row);";

/// The newest visits a two-letter word reads before the index. A common one meets its limit
/// here (its term list is long, so reading it would cost more than this); a rare one does not,
/// and the index answers.
pub(super) const SHORT_WORD_WINDOW: i64 = 2048;

/// The omnibox seed's sums (`history.visit.summaries`): one row per URL the person visited, its
/// visit count, last visit and the title of its newest titled visit (equal times: the lower id,
/// as the scan it replaced kept; every `SET` reads the row as it was), kept by triggers so a
/// profile open reads `limit` rows instead of the whole log. A delete that takes a URL's last or
/// titled visit only marks the row `stale` (no per-row rescan, so a bulk delete stays linear),
/// as does any update of a visit's URL, title, time or actor; the write that marked them sums the
/// stale URLs again, each once, before it commits ([`URL_STATS_RESUM_SQL`]). A row that is not
/// stale is exact: its last person visit's delete drops it. Older daemons keep it current too:
/// their writes fire the same triggers, and the rows they leave stale [`URL_STATS_READ_SQL`]
/// answers from the log, so `summaries` never writes.
pub(super) const URL_STATS_SQL: &str = "CREATE TABLE IF NOT EXISTS url_stats(
       url TEXT PRIMARY KEY, visits INTEGER NOT NULL, last_ms INTEGER NOT NULL, title TEXT,
       titled_ms INTEGER, titled_id INTEGER, stale INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
     CREATE INDEX IF NOT EXISTS url_stats_last ON url_stats(last_ms);
     CREATE INDEX IF NOT EXISTS url_stats_stale ON url_stats(stale) WHERE stale;
     CREATE TRIGGER IF NOT EXISTS url_stats_insert AFTER INSERT ON visits
       WHEN NEW.actor = 'person' BEGIN
       INSERT INTO url_stats(url, visits, last_ms, title, titled_ms, titled_id)
         VALUES (NEW.url, 1, NEW.visit_time_ms, NEW.title,
                 iif(NEW.title IS NULL, NULL, NEW.visit_time_ms),
                 iif(NEW.title IS NULL, NULL, NEW.id))
         ON CONFLICT(url) DO UPDATE SET visits = visits + 1,
           last_ms = max(last_ms, excluded.last_ms),
           title = iif(excluded.titled_id IS NOT NULL AND (titled_id IS NULL
             OR excluded.titled_ms > titled_ms
             OR (excluded.titled_ms = titled_ms AND excluded.titled_id < titled_id)), excluded.title, title),
           titled_ms = iif(excluded.titled_id IS NOT NULL AND (titled_id IS NULL
             OR excluded.titled_ms > titled_ms
             OR (excluded.titled_ms = titled_ms AND excluded.titled_id < titled_id)), excluded.titled_ms, titled_ms),
           titled_id = iif(excluded.titled_id IS NOT NULL AND (titled_id IS NULL
             OR excluded.titled_ms > titled_ms
             OR (excluded.titled_ms = titled_ms AND excluded.titled_id < titled_id)), excluded.titled_id, titled_id);
     END;
     CREATE TRIGGER IF NOT EXISTS url_stats_delete AFTER DELETE ON visits
       WHEN OLD.actor = 'person' BEGIN
       DELETE FROM url_stats WHERE url = OLD.url AND visits <= 1 AND NOT stale;
       UPDATE url_stats SET visits = visits - 1,
         stale = stale OR OLD.visit_time_ms >= last_ms OR OLD.id IS titled_id WHERE url = OLD.url;
     END;
     CREATE TRIGGER IF NOT EXISTS url_stats_update
       AFTER UPDATE OF id, url, title, visit_time_ms, actor ON visits BEGIN
       UPDATE url_stats SET stale = 1 WHERE url IN (OLD.url, NEW.url);
       INSERT INTO url_stats(url, visits, last_ms, stale)
         SELECT NEW.url, 0, NEW.visit_time_ms, 1 WHERE NEW.actor = 'person'
         ON CONFLICT(url) DO NOTHING;
     END;";

/// Sums the stale (or new) rows of `url_stats` again from the log, then drops URLs left with no
/// visit of the person's.
pub(super) const URL_STATS_RESUM_SQL: &str = "UPDATE url_stats SET
       (visits, last_ms) = (SELECT count(*), coalesce(max(visit_time_ms), 0) FROM visits
         WHERE url = url_stats.url AND actor = 'person'),
       (title, titled_ms, titled_id) = (SELECT title, visit_time_ms, id FROM visits
         WHERE url = url_stats.url AND actor = 'person' AND title IS NOT NULL
         ORDER BY visit_time_ms DESC, id ASC LIMIT 1),
       stale = 0
     WHERE stale;
     DELETE FROM url_stats WHERE visits <= 0;";

/// The omnibox seed's read (`?1`: the limit): the newest exact rows by the last-visit index, plus
/// any stale rows (an older daemon's write, which does not sum again) summed from the log in
/// place, read-only, so a profile open takes no write lock and works inside a caller's
/// transaction. Order and ties as the `GROUP BY` it replaced: last visit, then URL, descending.
pub(super) const URL_STATS_READ_SQL: &str = "SELECT url, title, visits, last_ms FROM (
       SELECT * FROM (SELECT url, title, visits, last_ms FROM url_stats WHERE NOT stale
                      ORDER BY last_ms DESC, url DESC LIMIT ?1)
       UNION ALL
       SELECT * FROM (SELECT s.url AS url,
           (SELECT title FROM visits WHERE url = s.url AND actor = 'person' AND title IS NOT NULL
             ORDER BY visit_time_ms DESC, id ASC LIMIT 1) AS title,
           (SELECT count(*) FROM visits WHERE url = s.url AND actor = 'person') AS visits,
           (SELECT max(visit_time_ms) FROM visits WHERE url = s.url AND actor = 'person') AS last_ms
         FROM url_stats AS s WHERE stale) WHERE visits > 0)
     ORDER BY last_ms DESC, url DESC LIMIT ?1";

/// The omnibox seed's read when no row is stale (`?1`: the limit), by the last-visit index.
pub(super) const URL_STATS_PAGE_SQL: &str =
    "SELECT url, title, visits, last_ms FROM url_stats ORDER BY last_ms DESC, url DESC LIMIT ?1";

/// Sums the rows a write in `transaction` left stale again, before it commits: each stale URL
/// once, by the `visits_url` index (nothing to do, one partial-index probe, when none is).
pub(super) fn settle_url_stats(transaction: &rusqlite::Transaction<'_>) -> rusqlite::Result<()> {
    transaction.execute_batch(URL_STATS_RESUM_SQL)
}

/// Builds `url_stats` for a log from before it, in two passes over the log.
pub(super) const URL_STATS_BUILD_SQL: &str = "INSERT INTO url_stats(url, visits, last_ms)
       SELECT url, count(*), max(visit_time_ms) FROM visits WHERE actor = 'person' GROUP BY url;
     UPDATE url_stats SET title = t.title, titled_ms = t.visit_time_ms, titled_id = t.id
       FROM (SELECT url, title, visit_time_ms, id, row_number() OVER
               (PARTITION BY url ORDER BY visit_time_ms DESC, id ASC) AS n
             FROM visits WHERE actor = 'person' AND title IS NOT NULL) AS t
       WHERE t.url = url_stats.url AND t.n = 1;";

/// The most index hits that drive a search. Past it the words are common, so the newest-first
/// scan meets its limit early and stays the faster plan.
pub(super) const INDEX_DRIVE_CAP: i64 = 2048;

impl VisitStore {
    /// The trigram expression of `filter`'s words of [`INDEXED_WORD`] letters or more, when the
    /// index names at most `cap` visits for it: every row holding all the words is among them.
    pub(super) fn index_drive(
        &self,
        filter: &SearchFilter<HistoryKind>,
        cap: i64,
    ) -> Result<Option<String>, HistoryError> {
        let mut trigrams = Vec::new();
        for word in &filter.words {
            let letters: Vec<char> = fold(word).chars().collect();
            for window in letters.windows(INDEXED_WORD) {
                let trigram: String = window.iter().collect();
                if !trigrams.contains(&trigram) {
                    trigrams.push(trigram);
                }
            }
        }
        if trigrams.is_empty() {
            return Ok(None);
        }
        // One single-token phrase per trigram (`detail = none` keeps no positions); `LIKE` then
        // tests the order.
        let expression = trigrams
            .iter()
            .map(|trigram| format!("\"{}\"", trigram.replace('"', "\"\"")))
            .collect::<Vec<_>>()
            .join(" AND ");
        let hits: i64 = self.connection.prepare_cached(
            "SELECT count(*) FROM (SELECT 1 FROM visits_fts WHERE visits_fts MATCH ?1 LIMIT ?2)",
        )?
        .query_row(params![expression, cap.saturating_add(1)], |row| row.get(0))?;
        Ok((hits <= cap).then_some(expression))
    }

    /// The two-letter word of `filter` (folded, ASCII) whose index candidates are fewest, as
    /// the `MATCH` expression of the trigrams it starts (`None`: no trigram starts it) and the
    /// word, when they name at most `cap` visits. ASCII only: the trigram tokenizer's case fold
    /// leaves ASCII as the `search` text's fold wrote it, so the term list holds it as is.
    pub(super) fn short_drive(
        &self,
        filter: &SearchFilter<HistoryKind>,
        cap: i64,
    ) -> Result<Option<(Option<String>, String)>, HistoryError> {
        let mut best: Option<(i64, Option<String>, String)> = None;
        for word in &filter.words {
            let word = fold(word);
            if word.chars().count() != 2 || !word.is_ascii() {
                continue;
            }
            let terms: Vec<(String, i64)> = self
                .connection
                .prepare_cached(
                    "SELECT term, doc FROM temp.visits_fts_vocab \
                     WHERE term >= ?1 AND term <= ?1 || char(1114111) AND substr(term, 1, 2) = ?1",
                )?
                .query_map(params![word], |row| Ok((row.get(0)?, row.get(1)?)))?
                .collect::<Result<_, _>>()?;
            let tail: i64 = self
                .connection
                .prepare_cached(
                    "SELECT count(*) FROM (SELECT 1 FROM visits WHERE substr(search, -2) = ?1 LIMIT ?2)",
                )?
                .query_row(params![word, cap.saturating_add(1)], |row| row.get(0))?;
            let candidates = terms.iter().fold(tail, |sum, (_, docs)| sum.saturating_add(*docs));
            if candidates > cap || best.as_ref().is_some_and(|(fewest, ..)| *fewest <= candidates) {
                continue;
            }
            let expression = (!terms.is_empty()).then(|| {
                terms
                    .iter()
                    .map(|(term, _)| format!("\"{}\"", term.replace('"', "\"\"")))
                    .collect::<Vec<_>>()
                    .join(" OR ")
            });
            best = Some((candidates, expression, word));
        }
        Ok(best.map(|(_, expression, word)| (expression, word)))
    }

    pub(super) fn visits_matching_capped(
        &self,
        filter: &SearchFilter<HistoryKind>,
        limit: usize,
        actor_filter: ActorFilter,
        cap: i64,
    ) -> Result<Vec<Visit>, HistoryError> {
        self.visits_matching_tuned(filter, limit, actor_filter, cap, SHORT_WORD_WINDOW)
    }

    pub(super) fn visits_matching_tuned(
        &self,
        filter: &SearchFilter<HistoryKind>,
        limit: usize,
        actor_filter: ActorFilter,
        cap: i64,
        window: i64,
    ) -> Result<Vec<Visit>, HistoryError> {
        let columns = "v.id, v.url, v.title, v.visit_time_ms, v.tab, v.actor, v.session_id, v.uid";
        // A rare word: the index's few hits drive the query (`CROSS JOIN` keeps that order), and
        // the same `LIKE` filters below decide. A common one: the newest-first scan.
        if let Some(expression) = self.index_drive(filter, cap)? {
            let sql = format!(
                "SELECT {columns} FROM visits_fts CROSS JOIN visits v ON v.id = visits_fts.rowid \
                 WHERE visits_fts MATCH ? AND v.visit_time_ms >= ?"
            );
            return self.run_filtered(
                sql,
                vec![Sql::Text(expression)],
                filter,
                limit,
                actor_filter,
            );
        }
        let scan = || {
            let sql = format!("SELECT {columns} FROM visits v WHERE v.visit_time_ms >= ?");
            self.run_filtered(sql, Vec::new(), filter, limit, actor_filter)
        };
        let short = filter.words.iter().any(|word| {
            let word = fold(word);
            word.chars().count() == 2 && word.is_ascii()
        });
        if !short || cap < 0 {
            return scan();
        }
        // Two letters at most: the newest `window` visits first (every visit at or after the
        // window's oldest time, so ties stay in). Their matches are the newest of the log's; when
        // they fill the limit, they are the answer.
        if window > 0 {
            let oldest: Option<i64> = self
                .connection
                .prepare_cached(
                    "SELECT visit_time_ms FROM visits ORDER BY visit_time_ms DESC LIMIT 1 OFFSET ?1",
                )?
                .query_row(params![window - 1], |row| row.get(0))
                .optional()?;
            let Some(oldest) = oldest else { return scan() };
            let sql = format!(
                "SELECT {columns} FROM visits v WHERE v.visit_time_ms >= ? AND v.visit_time_ms >= ?"
            );
            let newest =
                self.run_filtered(sql, vec![Sql::Integer(oldest)], filter, limit, actor_filter)?;
            if newest.len() >= limit {
                return Ok(newest);
            }
        }
        let Some((expression, word)) = self.short_drive(filter, cap)? else { return scan() };
        let mut bindings = Vec::new();
        let candidates = match expression {
            Some(expression) => {
                bindings.push(Sql::Text(expression));
                "SELECT rowid FROM visits_fts WHERE visits_fts MATCH ? \
                 UNION SELECT id FROM visits WHERE substr(search, -2) = ?"
            }
            None => "SELECT id FROM visits WHERE substr(search, -2) = ?",
        };
        bindings.push(Sql::Text(word));
        let sql = format!(
            "SELECT {columns} FROM visits v WHERE v.id IN ({candidates}) AND v.visit_time_ms >= ?"
        );
        self.run_filtered(sql, bindings, filter, limit, actor_filter)
    }

    /// Runs `sql` (its `?`s bound by `bindings`, then `after_ms`) with `filter`'s time, word,
    /// actor and limit conditions, newest first.
    pub(super) fn run_filtered(
        &self,
        mut sql: String,
        mut bindings: Vec<Sql>,
        filter: &SearchFilter<HistoryKind>,
        limit: usize,
        actor_filter: ActorFilter,
    ) -> Result<Vec<Visit>, HistoryError> {
        bindings.push(Sql::Integer(filter.after_ms.unwrap_or(0)));
        if let Some(before) = filter.before_ms {
            sql.push_str(" AND v.visit_time_ms < ?");
            bindings.push(Sql::Integer(before));
        }
        // The `search` column is folded, so the words are too.
        for word in &filter.words {
            sql.push_str(" AND v.search LIKE ? ESCAPE '\\'");
            bindings.push(Sql::Text(format!("%{}%", escape_like(&fold(word)))));
        }
        for word in &filter.excluded {
            sql.push_str(" AND v.search NOT LIKE ? ESCAPE '\\'");
            bindings.push(Sql::Text(format!("%{}%", escape_like(&fold(word)))));
        }
        match actor_filter {
            ActorFilter::Mine => sql.push_str(" AND v.actor = 'person'"),
            ActorFilter::Agents => sql.push_str(" AND v.actor = 'agent'"),
            ActorFilter::All => {}
        }
        sql.push_str(" ORDER BY v.visit_time_ms DESC, v.id DESC LIMIT ?");
        bindings.push(Sql::Integer(i64::try_from(limit).unwrap_or(i64::MAX)));
        let mut statement = self.connection.prepare(&sql)?;
        let rows = statement.query_map(params_from_iter(bindings), |row| {
            Ok(Visit {
                id: row.get(0)?,
                url: row.get(1)?,
                title: row.get(2)?,
                at_ms: row.get(3)?,
                tab: row.get(4)?,
                actor: VisitActor::from_db(row.get(5)?, row.get(6)?),
                uid: row.get(7)?,
            })
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }
}
