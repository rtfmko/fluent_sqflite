// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// Several signed-in users: declarations, account handles, status and moves.
/// Import it next to `package:fluent_sqflite/fluent_sqflite.dart`.
library;

export 'src/internal.dart'
    show
        FluentAccountsConfig, FluentAccount, FluentAccountState, FluentAccountStatus, FluentAccountDb,
        FluentAccountGroup, FluentAccountData, FluentStartAccount, FluentStartAccountId, FluentMoveConflicts,
        FluentMoveReport, FluentDrainReport;
