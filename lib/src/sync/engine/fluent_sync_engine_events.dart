// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns the event routes: taking outbox entries, sending them and storing the answers.

extension _FluentSyncEngineEvents on FluentSyncEngine {
  // ---------------------------------------------------------------------------------------------------------------
  // Event routes: entries of the outbox
  // ---------------------------------------------------------------------------------------------------------------

  /// Event routes that follow each other in the setup, run together by one scheduler: at most `concurrency` calls of a
  /// route and `maxConcurrency` in all are in flight; entries of one row (and the routes named in `after`) still go one
  /// after the other (the query never takes an entry whose row has an earlier one waiting or in flight). Each answer
  /// is stored as it arrives. A failed call (no answer, 5xx, 429) is about its entry; [_failuresInARow] of a route stop
  /// that route, several routes without an answer stop the run. A stopped run, the budget, a stop or a handover start no
  /// new call; calls in flight end first (never abandoned).
  Future<Map<_Route, ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})>> _runEventGroup(List<_Route> group, _Connection net, {required bool force, int? deadline}) async {
    final Map<_Route, ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})> out = {
      for (final _Route r in group) r: (sent: 0, failed: 0, dead: 0, pulled: 0, failure: null, error: null),
    };
    await _releaseChildEntries(group.first.db);
    // The window decides whether a route sends now; once it does, everything that may go goes in this run.
    final List<_Route> eligible = [];
    for (final _Route r in group) {
      if (_FluentSyncEngineAccounts._ruled(r) && !await _askUnmetered()) {
        r.held = (await _eventWindow(r, r.route as FluentEventRoute<FluentStorable>, FluentClock.millis)).count;
        continue;
      }
      r.held = -1;
      if (force) {
        eligible.add(r);
        continue;
      }
      final int now = FluentClock.millis;
      final ({int count, int oldest, int newest}) w = await _eventWindow(r, r.route as FluentEventRoute<FluentStorable>, now);
      if (w.count > 0 && FluentSyncEngine._due(r.route.window, w.count, w.oldest, w.newest, now)) eligible.add(r);
    }
    if (eligible.isEmpty) return out;
    final Map<_Route, int> inFlight = {for (final _Route r in eligible) r: 0};
    final Set<_Route> done = {}; // routes that stop for this run (a pause, an error of the callback, a failing server)
    final Map<_Route, int> inARow = {};
    // Routes with nothing more to take in this run (a take returned fewer than it asked for). A route whose `after`
    // routes of this group still send waits for them: its entries are held by those routes row by row, and looking
    // them over after every finished call grew with the queue (stress: 3 210 takes of 12 ms for 10 000 held entries).
    // Each row's order is kept either way; the route sends right after the routes it waits for, in the same run.
    final Set<_Route> drained = {};
    // The same for a route with entries that wait for a parent row another route of this group sends.
    final Map<_Route, List<_Route>> parents = {};
    for (final _Route r in eligible) {
      final List<_Route> above = [for (final _Route o in eligible) if (r.route.waitForParents && o.route.waitForParents && o.db == r.db && r.provider.isBelow(o.provider)) o];
      if (above.isEmpty) continue;
      if (await r.provider.bookkeeping((ex) => _waitingForParent(ex, r.provider.tableName, r.route.name), write: false) > 0) parents[r] = above;
    }
    bool waitsFor(_Route r) {
      final List<String> after = (r.route as FluentEventRoute<FluentStorable>).after;
      final List<_Route>? above = parents[r];
      if (after.isEmpty && above == null) return false;
      for (final _Route o in eligible) {
        if ((after.contains(o.route.name) || (above?.contains(o) ?? false)) && (inFlight[o]! > 0 || (!drained.contains(o) && !done.contains(o)))) return true;
      }
      return false;
    }
    final int maxAll = math.max(1, setup.maxConcurrency);
    final String db = group.first.db;
    _sending = group.first.provider;
    int total = 0;
    bool halt = false;
    Completer<void> finished = Completer<void>();
    // Answers not stored yet: stored together, one transaction per database (a kill before that leaves the entries
    // leased: they go again with the same keys).
    final List<_Answer> answered = [];
    Future<void> store() async {
      if (answered.isEmpty) return;
      final List<_Answer> now = [...answered];
      answered.clear();
      for (final MapEntry<_Route, ({int sent, int failed, int dead})> c in (await _storeAnswers(now)).entries) {
        final ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) o = out[c.key]!;
        out[c.key] = (sent: o.sent + c.value.sent, failed: o.failed + c.value.failed, dead: o.dead + c.value.dead, pulled: 0, failure: o.failure, error: o.error);
      }
    }

    try {
      for (int round = 0; round < 1000000; round++) {
        // The claim first: answers that come in meanwhile are stored before new calls start (progress counts them).
        if (!halt && round > 0 && await _mustYield(db)) halt = true;
        await store();
        if (!halt && (_stopped || (deadline != null && FluentClock.millis >= deadline))) halt = true;
        bool launched = false;
        if (!halt) {
          for (final _Route r in eligible) {
            if (r.gone || done.contains(r) || drained.contains(r) || halt || waitsFor(r)) continue;
            final FluentEventRoute<FluentStorable> route = r.route as FluentEventRoute<FluentStorable>;
            final int free = math.min(math.max(1, route.concurrency) - inFlight[r]!, maxAll - total);
            if (free <= 0) continue;
            if (_FluentSyncEngineAccounts._ruled(r) && !await _askUnmetered()) {
              done.add(r); // the network changed during the run
              continue;
            }
            // The free slots of the route in one query, split into calls of `send.max` entries.
            final List<Map<String, Object?>> leased = await _take(r, route, force: force, limit: free * route.send.max);
            if (leased.length < free * route.send.max) drained.add(r);
            // Calls of `send.max` entries; an entry tried before goes alone: a call that failed as a whole says
            // nothing about which entry broke it, so one bad entry never makes the others of its batch dead.
            final List<List<Map<String, Object?>>> calls = [];
            List<Map<String, Object?>> batch = [];
            for (final Map<String, Object?> t in leased) {
              // One with files goes alone too: they may take long, and an error of one is about that entry only.
              if (route.send.max > 1 && ((t['attempts']! as int) > 1 || FluentFilesInternals.inPayload(t['payload']))) {
                calls.add([t]);
              } else {
                batch.add(t);
                if (batch.length == route.send.max) {
                  calls.add(batch);
                  batch = [];
                }
              }
            }
            if (batch.isNotEmpty) calls.add(batch);
            int c = 0;
            for (; c < calls.length && c < free && !halt && !done.contains(r); c++) {
              final List<Map<String, Object?>> taken = calls[c];
              inFlight[r] = inFlight[r]! + 1;
              total++;
              launched = true;
              _progressCall(route.name, 1);
              unawaited(_send(r, route, taken, deadline).then((_Answer a) {
                answered.add(a);
                _progressAnswered();
                if (a.abandoned) {
                  halt = true;
                } else if ((a.failure != null && a.failure != _Failure.auth && a.failure != _Failure.client) || (a.results?.any((x) => x.kind == FluentSendOutcome.retryLater) ?? false)) {
                  _retryLater = true;
                }
                final ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) o = out[r]!;
                if (a.abandoned) {
                  // no answer to learn from
                } else if (a.failure == _Failure.network) {
                  net.lost(r);
                  if (net.down) halt = true; // every route would fail the same way
                } else if (a.failure != _Failure.other) {
                  net.answer();
                }
                final Duration? wait = a.throttled;
                if (wait != null) _watch?.wait(wait);
                if (wait != null) r.throttledUntil = math.max(r.throttledUntil, FluentClock.millis + wait.inMilliseconds);
                _Failure? f;
                if (a.abandoned) {
                  // the entry goes back untouched, the route did not fail
                } else if (a.failure == _Failure.auth || a.failure == _Failure.other) {
                  f = a.failure;
                } else if (a.failure == _Failure.network || a.failure == _Failure.server || wait != null) {
                  // About this entry, until the route fails several times in a row: then its server is the problem.
                  inARow[r] = (inARow[r] ?? 0) + 1;
                  if (inARow[r]! >= _failuresInARow) f = a.failure ?? _Failure.server;
                } else {
                  inARow[r] = 0;
                }
                if (f != null) done.add(r);
                out[r] = (sent: o.sent, failed: o.failed, dead: o.dead, pulled: 0, failure: o.failure ?? f, error: o.error ?? (a.abandoned ? null : a.text));
                inFlight[r] = inFlight[r]! - 1;
                total--;
                drained.remove(r); // its next entries of these rows may go now
                if (!finished.isCompleted) finished.complete();
              }));
            }
            // A call that ended while these were leased stopped the run or the route (or more calls than free slots):
            // they go back, untried.
            if (c < calls.length) {
              drained.remove(r);
              await _unlease(r, [for (final List<Map<String, Object?>> rest in calls.sublist(c)) for (final Map<String, Object?> t in rest) t['id']! as int]);
            }
          }
        }
        if (total == 0) {
          if ((!launched || halt) && answered.isEmpty) break;
          continue;
        }
        await finished.future;
        finished = Completer<void>();
      }
    } catch (_) {
      // A failing take / claim / store (a busy file in a worker): the calls in flight still answer and their outcome is
      // stored before the error goes on; otherwise their entries stay leased and are sent again when the lease ends.
      halt = true;
      while (total > 0) {
        await finished.future;
        finished = Completer<void>();
      }
      try {
        await store();
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:store'); // the leases run out: sent again later
      }
      rethrow;
    } finally {
      _sending = null;
    }
    await store();
    return out;
  }

  /// Entries that waited for a row of a state route in [db] go on once the server has it.
  Future<void> _releaseChildEntries(String db) async {
    final FluentProvider<FluentStorable>? book = _books[db];
    if (book == null) return;
    final List<Map<String, Object?>> waited = await book.bookkeeping((ex) => ex.rawQuery("SELECT DISTINCT tbl FROM $_waits WHERE route = ''"), write: false);
    for (final Map<String, Object?> t in waited) {
      for (final FluentProvider<FluentStorable> p in FluentDbInternals.providersOf(db)) {
        if (p.tableName == t['tbl'] && p is FluentSyncable) await p.releaseChildEntries();
      }
    }
  }

  /// Leases the next due entries of [route] (at most [limit]): the first entry of each row, only when the routes it
  /// waits for have nothing earlier for that row, not taken by a live lease of another sync.
  Future<List<Map<String, Object?>>> _take(_Route r, FluentEventRoute<FluentStorable> route, {required bool force, required int limit}) {
    final String table = r.provider.tableName;
    // A worker renews the leases of its calls ([_renewLeases]); the app's hold for the whole call.
    final int lease = runner == FluentSyncRunner.worker ? _leaseFor.inMilliseconds : math.max(setup.leaseFor.inMilliseconds, 60000);
    return r.provider.bookkeeping((ex) async {
      final int now = FluentClock.millis;
      // syncNow ignores the backoff of failed entries; a background run trying again within one wake-up keeps it.
      final int dueBy = force && !(_watch?.again ?? false) ? (1 << 62) : now;
      final String waitsFor = route.after.isEmpty
          ? ''
          : " AND NOT EXISTS (SELECT 1 FROM $_outbox a WHERE a.kind = 'event' AND a.row_key = o.row_key AND a.route IN (${List.filled(route.after.length, '?').join(', ')}) "
                "AND a.tbl = ? AND a.id < o.id AND a.status IN ('pending', 'sending', 'failed', 'dead'))";
      // The first entry of a row only (an earlier one waiting, in flight or refused holds it), not tried in this run.
      final String head =
          "NOT EXISTS (SELECT 1 FROM $_outbox p WHERE p.tbl = o.tbl AND p.kind = 'event' AND p.route = o.route AND p.row_key = o.row_key AND p.id < o.id "
          "AND p.status IN ('pending', 'sending', 'failed', 'dead'))$waitsFor AND (o.run_id IS NULL OR o.run_id <> ?) AND NOT ${fluentEntryWaits('o')}";
      // Retries that are due (and leases of a killed sync that ran out) first, from their own index; then the waiting
      // entries in queue order from theirs: neither query passes sent entries or retries that are not due.
      final List<Map<String, Object?>> due = [
        ...await ex.rawQuery(
        "SELECT id FROM $_outbox o WHERE o.tbl = ? AND o.kind = 'event' AND o.route = ? AND o.status IN ('failed', 'sending') "
        "AND ((o.status = 'failed' AND (o.next_attempt_at IS NULL OR o.next_attempt_at <= ?)) OR (o.status = 'sending' AND o.lease_until < ?)) "
        'AND $head ORDER BY o.id LIMIT $limit',
        [table, route.name, dueBy, now, ...route.after, if (route.after.isNotEmpty) table, _runId],
        ),
      ];
      if (due.length < limit) {
        due.addAll(await ex.rawQuery(
          "SELECT id FROM $_outbox o WHERE o.tbl = ? AND o.kind = 'event' AND o.route = ? AND o.status = 'pending' AND $head ORDER BY o.id LIMIT ${limit - due.length}",
          [table, route.name, ...route.after, if (route.after.isNotEmpty) table, _runId],
        ));
      }
      if (due.isEmpty) return const <Map<String, Object?>>[];
      final List<int> ids = [for (final Map<String, Object?> d in due) d['id']! as int]..sort();
      final String marks = List.filled(ids.length, '?').join(', ');
      await ex.rawUpdate(
        // A lease that ran out: the call of a killed sync may have reached the server ([_outcomes], `version`).
        "UPDATE $_outbox SET version = CASE WHEN status = 'sending' THEN 1 ELSE version END, status = 'sending', lease_owner = ?, lease_until = ?, attempts = attempts + 1, last_attempt_at = ?, run_id = ? "
        "WHERE id IN ($marks) AND (status IN ('pending', 'failed') OR lease_until < ?)",
        [owner, now + lease, now, _runId, ...ids, now],
      );
      return FluentOutboxCore.outboxRows(ex, "WHERE id IN ($marks) AND lease_owner = ? AND status = 'sending' ORDER BY id", [...ids, owner]);
    }, write: true);
  }

  /// Gives back leased entries that were not sent: waiting again (their try does not count; they may go later in
  /// this run).
  Future<void> _unlease(_Route r, List<int> ids) async {
    if (ids.isEmpty) return;
    try {
      await r.provider.bookkeeping(
        (ex) => ex.rawUpdate(
          "UPDATE $_outbox SET status = CASE WHEN next_attempt_at IS NULL THEN 'pending' ELSE 'failed' END, attempts = attempts - 1, lease_owner = NULL, lease_until = NULL, run_id = NULL "
          "WHERE id IN (${List.filled(ids.length, '?').join(', ')}) AND lease_owner = ? AND status = 'sending'",
          [...ids, owner],
        ),
        write: true,
      );
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:unlease'); // the leases run out: sent again later
    }
  }

  /// One call of [route] with the leased entries [taken] (the network part; [_storeAnswers] stores it).
  ///
  /// Files of an entry go first. When the run has to stop between two of them, the entry goes back to the queue: an answer
  /// without entries.
  Future<_Answer> _send(_Route r, FluentEventRoute<FluentStorable> route, List<Map<String, Object?>> taken, int? deadline) async {
    List<FluentSendResult>? results;
    Object? error;
    StackTrace? stack;
    try {
      if (taken.any((t) => FluentFilesInternals.inPayload(t['payload']))) {
        final List<Map<String, Object?>>? ready = await _orAbandoned(_sendFiles(r, route, taken, deadline));
        if (ready == null) {
          await _unlease(r, [for (final Map<String, Object?> t in taken) t['id']! as int]);
          return _Answer(r, route, const [], const [], null, null, null, null, FluentClock.millis);
        }
        taken = ready;
      }
      results = await _orAbandoned<List<FluentSendResult>>(FluentNetworkGate.pass(() => route.sendRecords(taken, r.provider)));
      if (results.length != taken.length) {
        error = FluentSyncException('The send callback of route "${route.name}" answered ${results.length} result(s) for ${taken.length} entries.', hint: 'Return one FluentSendResult per entry, in the order given.');
        results = null;
      }
    } catch (e, st) {
      error = e;
      stack = st;
    }
    // Never throws (the app's error may: a `toString` that throws would leave the call in flight forever).
    return _Answer(r, route, taken, results, error, stack, error == null ? null : _classify(error), error == null ? null : FluentLog.redactError(error), FluentClock.millis);
  }

  /// Sends the files of the entries [taken] the server lacks and returns the entries with the server's names in place of
  /// the files; `null` when the run has to stop first. A deletion needs no files. Fails with the error of the upload.
  Future<List<Map<String, Object?>>?> _sendFiles(_Route r, FluentEventRoute<FluentStorable> route, List<Map<String, Object?>> taken, int? deadline) async {
    final Future<String> Function(FluentUpload upload)? onUpload = route.onUpload;
    final List<Map<String, Object?>> out = [];
    bool called = false;
    for (final Map<String, Object?> t in taken) {
      final Object? payload = t['payload'];
      if (payload is! String || !FluentFilesInternals.inPayload(payload)) {
        out.add(t);
        continue;
      }
      ({String payload, Set<String> open}) row = await r.provider.resolvePayload(payload);
      final Object key = r.provider.rowKeyOf(t['row_key']! as String);
      if (row.open.isNotEmpty && t['op'] != 'delete' && onUpload != null) {
        for (final String name in row.open) {
          if (called && (_stopped || _handedOver.contains(r.db) || (deadline != null && FluentClock.millis >= deadline) || (_FluentSyncEngineAccounts._ruled(r) && !await _askUnmetered()))) return null;
          called = true;
          if (await r.provider.uploadFile(name, key, onUpload, FluentNetworkGate.pass)) r.files++;
          _watch?.moved(progress: true);
        }
        row = await r.provider.resolvePayload(payload);
      } else if (row.open.isNotEmpty && t['op'] != 'delete') {
        FluentLog.issue(
          FluentIssueKind.syncFailed,
          'Route "${route.name}" sends rows of "${r.provider.tableName}" that hold files (keepFile), but has no onUpload: send gets the text of the file, which means nothing to a server.',
          table: r.provider.tableName,
          subject: '${route.name}:onUpload',
          tag: 'sync:${route.name}',
          hint: 'Pass onUpload to the route. It sends one file and returns its URL or id. Ignore this when the route does not send that field.',
        );
      }
      // The row itself, when it still names them; also without an upload in this call: a run killed after the upload did not get here.
      if (t['op'] != 'delete') await r.provider.resolveFiles(key);
      out.add({...t, 'payload': row.payload});
    }
    return out;
  }

  /// Stores the outcome of every entry of [answers]: one transaction per database. Returns the counts per route.
  Future<Map<_Route, ({int sent, int failed, int dead})>> _storeAnswers(List<_Answer> answers) async {
    final Map<_Route, ({int sent, int failed, int dead})> counts = {};
    final Map<String, List<_Answer>> byDb = {};
    for (final _Answer a in answers) {
      (byDb[a.r.db] ??= []).add(a);
    }
    for (final List<_Answer> group in byDb.values) {
      final Map<_Answer, ({int sent, int failed, int dead})> each = {};
      try {
        await FluentBusyWait.storing(() => group.first.r.provider.bookkeeping((ex) async {
          final Batch b = ex.batch();
          for (final _Answer a in group) {
            each[a] = _outcomes(b, a);
          }
          await b.commit(noResult: true);
        }, write: true));
      } catch (e, st) {
        // Not stored (a closing database): the leases run out and the entries go again, with the same keys.
        FluentLog.report(e, stackTrace: st, tag: 'sync:store');
        for (final _Answer a in group) {
          counts[a.r] = (sent: counts[a.r]?.sent ?? 0, failed: (counts[a.r]?.failed ?? 0) + a.taken.length, dead: counts[a.r]?.dead ?? 0);
        }
        continue;
      }
      int sent = 0, failed = 0, dead = 0;
      for (final _Answer a in group) {
        final ({int sent, int failed, int dead}) c = each[a]!;
        final ({int sent, int failed, int dead}) o = counts[a.r] ?? (sent: 0, failed: 0, dead: 0);
        counts[a.r] = (sent: o.sent + c.sent, failed: o.failed + c.failed, dead: o.dead + c.dead);
        sent += c.sent;
        failed += c.failed;
        dead += c.dead;
        if (!a.abandoned) _afterCall(a.r, a.route, a.taken, a.results, a.error, a.stack);
      }
      _progressDone(sent, failed, dead); // one step per stored batch
    }
    return counts;
  }

  /// The statements that store the outcome of every entry of [a] (into [b]) and their counts.
  ///
  /// A success is always stored: the server has the change, whoever holds the entry now. Any other outcome only while
  /// the entry is still leased by this engine: a late error must not undo what another executor sent meanwhile.
  ///
  /// `version` 1 of an event entry says that a try ended without a clear answer: the server may have the change, so it is
  /// never merged with later ones or dropped with its row, also after it was refused or set back to waiting.
  ({int sent, int failed, int dead}) _outcomes(Batch b, _Answer a) {
    int sent = 0, failed = 0, dead = 0;
    final int at = a.at;
    final _Failure? failure = a.failure;
    final String? text = a.text;
    final FluentEventRoute<FluentStorable> route = a.route;
    const String mine = "id = ? AND lease_owner = ? AND status = 'sending'";
    for (int i = 0; i < a.taken.length; i++) {
      final Map<String, Object?> t = a.taken[i];
      final int id = t['id']! as int;
      final FluentSendResult? res = a.results?[i];
      final int attempts = t['attempts']! as int;
      final int created = t['created_at'] as int? ?? 0;
      if (res != null && res.kind == FluentSendOutcome.sent) {
        b.rawUpdate(
          "UPDATE $_outbox SET status = 'sent', sent_at = ?, waited_ms = ?, last_error = NULL, lease_owner = NULL, lease_until = NULL, next_attempt_at = NULL WHERE id = ?",
          [at, created > 0 ? math.max(0, at - created) : null, id],
        );
        sent++;
      } else if (a.abandoned) {
        // The worker was stopped: tried (the server may have it), due at once, the try does not count.
        b.rawUpdate("UPDATE $_outbox SET version = 1, status = 'failed', attempts = attempts - 1, next_attempt_at = ?, lease_owner = NULL, lease_until = NULL WHERE $mine", [at, id, owner]);
        continue;
      } else if ((res != null && res.kind == FluentSendOutcome.rejected) || (failure == _Failure.client && a.taken.length == 1) || (res == null && failure != _Failure.auth && failure != _Failure.network && attempts >= route.maxAttempts && a.taken.length == 1) ||
          (res != null && res.kind == FluentSendOutcome.retryLater && attempts >= route.maxAttempts)) {
        final bool answered = res != null || failure == _Failure.client;
        b.rawUpdate("UPDATE $_outbox SET ${answered ? '' : 'version = 1, '}status = 'dead', last_error = ?, lease_owner = NULL, lease_until = NULL WHERE $mine", [res?.reason ?? text ?? 'out of attempts', id, owner]);
        dead++;
      } else if (failure == _Failure.auth) {
        // Not the entry's fault: it waits for the route to be allowed again, the try does not count.
        b.rawUpdate("UPDATE $_outbox SET status = 'pending', attempts = attempts - 1, last_error = ?, lease_owner = NULL, lease_until = NULL WHERE $mine", [text, id, owner]);
        failed++;
      } else if (failure == _Failure.network) {
        // No answer: not the entry's fault either (a phone without a connection must never make entries dead), so the
        // try does not count; it waits about 30 s, then the wait for the network decides.
        b.rawUpdate(
          "UPDATE $_outbox SET version = 1, status = 'failed', attempts = attempts - 1, last_error = ?, next_attempt_at = ?, lease_owner = NULL, lease_until = NULL WHERE $mine",
          [text, at + fluentRetryDelay(const Duration(seconds: 30), 0).inMilliseconds, id, owner],
        );
        failed++;
      } else {
        final Duration? asked = res?.after;
        final Duration wait = asked != null ? _serverWait(asked) : fluentRetryDelay(const Duration(seconds: 5), attempts - 1);
        _watch?.wait(wait);
        b.rawUpdate(
          "UPDATE $_outbox SET ${res != null ? '' : 'version = 1, '}status = 'failed', last_error = ?, next_attempt_at = ?, lease_owner = NULL, lease_until = NULL WHERE $mine",
          [text ?? 'the server asked to try later', at + wait.inMilliseconds, id, owner],
        );
        failed++;
      }
      final int keep = setup.keepAttempts;
      if (keep > 0) {
        final String outcome = res?.kind.name ?? (failure == _Failure.auth ? 'paused' : 'failed');
        final String? why = res?.kind == FluentSendOutcome.rejected ? res?.reason : (res == null ? text : null);
        b.rawInsert('INSERT INTO $_attemptsTable (entry_id, at, outcome, error, runner) VALUES (?, ?, ?, ?, ?)', [id, at, outcome, why, runner.name]);
        b.rawDelete('DELETE FROM $_attemptsTable WHERE entry_id = ? AND rowid NOT IN (SELECT rowid FROM $_attemptsTable WHERE entry_id = ? ORDER BY at DESC, rowid DESC LIMIT $keep)', [id, id]);
      }
    }
    return (sent: sent, failed: failed, dead: dead);
  }

  /// After one call of an event route: the failure goes to `onError` (the original error) and to the log (once per
  /// run and route), refused entries too; with `logEntries` every entry's outcome is logged.
  void _afterCall(_Route r, FluentEventRoute<FluentStorable> route, List<Map<String, Object?>> taken, List<FluentSendResult>? results, Object? error, StackTrace? stack) {
    List<FluentOutboxEntry<Object?>> entriesOf(Iterable<Map<String, Object?>> rows) => [for (final Map<String, Object?> t in rows) FluentOutboxEntry<Object?>.fromRecord(t, r.provider)];
    if (error != null) {
      _reportError(r, error, stack, entriesOf(taken));
    } else if (results != null) {
      final List<Map<String, Object?>> refused = [for (int i = 0; i < taken.length; i++) if (results[i].kind == FluentSendOutcome.rejected) taken[i]];
      if (refused.isNotEmpty) {
        final String reasons = {for (int i = 0; i < taken.length; i++) if (results[i].kind == FluentSendOutcome.rejected) results[i].reason ?? 'refused'}.join('; ');
        _reportError(
          r,
          FluentSyncException(
            'The server refused ${refused.length} entr${refused.length == 1 ? 'y' : 'ies'} of route "${route.name}": $reasons',
            hint: 'They are dead now: fix the data or the server, then FluentAutoSync.retry(entry) / retryFailed(), or discard(entry).',
          ),
          null,
          entriesOf(refused),
        );
      }
    }
    if (setup.logEntries) {
      for (int i = 0; i < taken.length; i++) {
        final String outcome = error != null ? 'error ${FluentLog.redactError(error)}' : (results?[i].kind.name ?? 'no answer');
        FluentLog.debug('Entry #${taken[i]['id']} of route "${route.name}" (${r.provider.tableName}, key ${taken[i]['entry_key']}): $outcome', tag: 'sync:${route.name}');
      }
    }
  }

  /// Hands a failed call to `onError` and logs it (a warning, once per run and route).
  void _reportError(_Route r, Object error, StackTrace? stack, List<FluentOutboxEntry<Object?>> entries) {
    final String route = r.route.name;
    final bool worker = runner == FluentSyncRunner.worker;
    FluentLog.issue(
      FluentIssueKind.syncFailed,
      'Route "$route" failed${worker ? ' in a background worker' : ''}: ${FluentLog.redactError(error)}',
      table: r.provider.tableName,
      subject: route,
      tag: 'sync:$route',
      hint: worker
          ? 'Callbacks of a background worker run in their own isolate, without the app\'s objects: create the HTTP client '
                'and read the token inside the call (from storage), never from app state. Nothing was lost; it is sent again.'
          : 'Nothing was lost: the entries are sent again (see FluentAutoSync.entries for each one\'s error).',
      error: error,
      stackTrace: stack,
    );
    _callback('onError', () => setup.onError?.call(FluentSyncError(route: route, table: r.provider.tableName, runner: runner, error: error, stackTrace: stack, entries: entries, account: r.provider.account)));
  }

  /// Runs an app callback of the setup; what it throws is reported, never stops the sync.
  void _callback(String name, void Function() f) {
    try {
      f();
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:$name');
    }
  }

  /// Entries of an event route that wait for a parent the server does not have.
  static Future<int> _waitingForParent(DatabaseExecutor ex, String table, String route) async =>
      Sqflite.firstIntValue(await ex.rawQuery(
        "SELECT COUNT(DISTINCT o.id) FROM $_waits b JOIN $_outbox o ON o.id = b.entry_id WHERE o.tbl = ? AND o.route = ? AND o.status IN ('pending', 'failed') AND ${fluentEntryWaits('o')}",
        [table, route],
      )) ?? 0;

  /// Waiting entries of an event route that may go now: how many, the oldest and newest change.
  Future<({int count, int oldest, int newest})> _eventWindow(_Route r, FluentEventRoute<FluentStorable> route, int now) async {
    final String t = r.provider.tableName;
    return r.provider.bookkeeping((ex) async {
      // Counts from the partial indexes; the oldest / newest change are the first / last entry in queue order.
      final int pending = Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending'", [t, route.name])) ?? 0;
      final int blocked = await _waitingForParent(ex, t, route.name);
      final List<Map<String, Object?>> retry = await ex.rawQuery(
        "SELECT COUNT(*) AS n, MIN(created_at) AS o, MAX(created_at) AS m FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status IN ('failed', 'sending') "
        "AND ((status = 'failed' AND (next_attempt_at IS NULL OR next_attempt_at <= ?)) OR (status = 'sending' AND lease_until < ?))",
        [t, route.name, now, now],
      );
      int oldest = retry.first['o'] as int? ?? 0, newest = retry.first['m'] as int? ?? 0;
      if (pending > 0) {
        Future<int> at(String order) async => (await ex.rawQuery(
              "SELECT created_at FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending' ORDER BY id $order LIMIT 1",
              [t, route.name],
            )).firstOrNull?['created_at'] as int? ?? 0;
        final int first = await at('ASC'), last = await at('DESC');
        oldest = oldest == 0 ? first : math.min(oldest, first);
        newest = math.max(newest, last);
      }
      return (count: math.max(0, pending + (retry.first['n'] as int? ?? 0) - blocked), oldest: oldest, newest: newest);
    }, write: false);
  }

  /// What waits, fails and is refused over all routes, from the partial indexes (no scan of the outbox): the start of a
  /// run and the status use it; `stats()` is the full report.
  Future<({int pending, int failed, int dead, int blocked, int unmetered})> _quickCounts() async {
    int pending = 0, failed = 0, dead = 0, blocked = 0, unmetered = 0;
    for (final _Route r in _routes) {
      if (r.gone) continue;
      final String t = r.provider.tableName;
      if (r.route is FluentStateRoute) {
        final FluentPendingWindow w = await r.provider.pendingWindow();
        pending += w.count + w.blocked;
        if (_unmetered == false && _FluentSyncEngineAccounts._ruled(r)) unmetered += w.count + w.blocked;
        blocked += w.blocked;
        dead += w.rejected;
        continue;
      }
      final String route = r.route.name;
      final List<int> n = await r.provider.bookkeeping((ex) async => [
        Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending'", [t, route])) ?? 0,
        Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status IN ('failed', 'sending')", [t, route])) ?? 0,
        Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'dead'", [t, route])) ?? 0,
        await _waitingForParent(ex, t, route),
      ], write: false);
      pending += n[0] + n[1];
      if (_unmetered == false && _FluentSyncEngineAccounts._ruled(r)) unmetered += n[0] + n[1];
      failed += n[1];
      dead += n[2];
      blocked += n[3];
    }
    return (pending: pending, failed: failed, dead: dead, blocked: blocked, unmetered: unmetered);
  }

  /// The class of a sync error, through its causes.
  static _Failure _classify(Object? error) {
    Object? e = error;
    for (int i = 0; i < 8 && e != null; i++) {
      if (e is FluentException && e.code == FluentErrorCode.fileMissing) return _Failure.client;
      if (e is FluentSyncException && e.statusCode != null) {
        final int s = e.statusCode!;
        if (s == 401 || s == 403) return _Failure.auth;
        if (s == 408 || s == 429 || s >= 500) return _Failure.server;
        if (s >= 400) return _Failure.client;
      }
      if (fluentIsNoAnswer(e)) return _Failure.network;
      e = e is FluentException ? e.cause : null;
    }
    return _Failure.other;
  }
}
