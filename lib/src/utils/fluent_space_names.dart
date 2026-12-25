// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// The space a database belongs to, by its name inside the library: a database of `FluentSpace('acme')` is named
/// `acme/<name>` there (its file is `<folder>/acme/<name>.db`), one of the app has its plain name and the space `''`.
/// Everything the library keeps per database is kept per space by that name alone. A name an app or a package gives
/// never holds a `/` (it is refused as a file name).
String fluentSpaceOf(String dbName) {
  final int end = dbName.indexOf('/');
  return end < 0 ? '' : dbName.substring(0, end);
}
