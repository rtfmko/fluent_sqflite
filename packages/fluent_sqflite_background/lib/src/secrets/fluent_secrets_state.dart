// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// Whether the secrets store can be used now (`FluentSecrets.state()` / `FluentSecrets.states`).
enum FluentSecretsState {
  /// The key works: values are read and written.
  ready,

  /// The store has no key: the app has not opened it yet (seen by a background task, which never makes a key). Reads
  /// give null; a task cannot write.
  noKey,

  /// The key provider could not be reached for now (a locked phone before its first unlock, a busy key store). Nothing
  /// is lost; reads give null, writes are refused, the next call tries again. When it never passes (a key store that
  /// stays broken on a device), the app can start over with [FluentSecrets.deleteWholeStore]: a new key and an empty store.
  unavailable,

  /// The key is gone or is another key (a reinstall, a reset key store): the secrets stored before cannot be read. The
  /// app makes a new key itself and goes on; the user signs in again. A task waits for the app's new key.
  keyLost,
}
