// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.
// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_db.dart';

// Owns the per-database provider index of `FluentDb` (lookup by model type, provider type and table name).

/// Providers of one database, indexed for O(1) lookups by model type, provider type and table name.
class _FluentProviderIndex {
  final Map<Type, List<FluentProvider>> _byModel = {};
  final Map<Type, List<FluentProvider>> _byProvider = {};
  final Map<String, FluentProvider> _byTable = {};
  final List<FluentProvider> _all = [];

  /// All providers of the database, each exactly once, in registration order.
  List<FluentProvider> get all => List.unmodifiable(_all);

  /// Every provider storing the model type [type] (several when one model lives in several tables).
  List<FluentProvider> allByModel(Type type) => List.unmodifiable(_byModel[type] ?? const <FluentProvider>[]);

  /// Every provider whose runtime type is [type] (several when one provider class serves several tables).
  List<FluentProvider> allByProvider(Type type) => List.unmodifiable(_byProvider[type] ?? const <FluentProvider>[]);

  /// The provider of [table], if registered.
  FluentProvider? byTable(String table) => _byTable[table];

  /// Whether a provider here matches the one criterion given; no copy is made (every call by class asks once other
  /// spaces exist).
  bool _has({Type? model, Type? provider, String? table}) =>
      model != null ? _byModel.containsKey(model) : (provider != null ? _byProvider.containsKey(provider) : _byTable.containsKey(table));

  /// A copy with the same providers.
  _FluentProviderIndex _copy() {
    final _FluentProviderIndex copy = _FluentProviderIndex();
    _all.forEach(copy._add);
    return copy;
  }

  /// Adds [provider]; `false` when this instance is registered already (nothing changes then).
  bool _add(FluentProvider provider) {
    if (_all.any((p) => identical(p, provider))) return false;
    _byModel.putIfAbsent(provider.modelType, () => []).add(provider);
    _byProvider.putIfAbsent(provider.runtimeType, () => []).add(provider);
    _byTable[provider.tableName] = provider;
    _all.add(provider);
    return true;
  }
}
