// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import '../core/core.dart';
import '../interfaces/interfaces.dart';

/// Marks the table of a provider as holding **one object**: the signed-in profile, the app settings, a session.
///
/// ```dart
/// class ProfileProvider extends FluentProvider<Profile> with FluentSingle<Profile> { ... }
///
/// await profiles.save(Profile(id: 1, name: 'Ann'));
/// await profiles.save(Profile(id: 'srv-9', name: 'Bob')); // replaces Ann: still one row
/// final Profile? me = await profiles.findFirst();
/// ```
///
/// * `save` / `saveAll` replace the stored object, also one with another key: the row is updated in place (never
///   deleted and inserted, so nothing cascades). `saveAll` of several models writes the last one only; the others are
///   reported `skipped` and a `singleExtraModels` warning is published. A model without a key takes the stored key.
/// * The key is not changed while other rows reference the object: the save fails with a [FluentConstraintException]
///   (`foreignKeyViolation`), so nothing is moved or lost.
/// * `update` / `updateOnly` / `patch` with another key, and `insertOnly` while the object is visible, are skipped.
///   `conflictOn` keeps the stored key.
/// * A sync pull does not replace an object with a local change that was not pushed by one with another server key.
/// * The database itself refuses a second row (a unique index), also from raw SQL. Adding the mixin to a table that
///   holds several rows fails the start with `migrationRefused`; no row is deleted.
/// * Reads are unchanged: [FluentRead.findFirst] is the usual one, a `where` still filters.
mixin FluentSingle<T extends FluentStorable> on FluentProvider<T> {}
