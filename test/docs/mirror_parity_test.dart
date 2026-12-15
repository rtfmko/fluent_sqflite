// The three mirrors of the user API offer the same calls with the same named parameters (ROADMAP 0.3): the provider
// (its class and public extensions), the FluentDb statics and the model extensions. Differences on purpose are listed
// below with their reason; an entry that no longer applies fails too.
@Timeout(Duration(minutes: 3))
library;

import 'package:analyzer/dart/element/element.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/api_surface.dart';

void main() {
  late MirrorCalls provider;
  late MirrorCalls trash;
  late MirrorCalls statics;
  late MirrorCalls models;

  /// The FluentDb statics that take models: each needs a model extension call.
  late Set<String> takeModels;

  setUpAll(() async {
    final Map<String, Element> api = exportedElements(await loadLibrary('lib/fluent_sqflite.dart'));
    bool onProvider(ExtensionElement e) => e.extendedType.element?.name == 'FluentProvider';
    bool isModelExtension(ExtensionElement e) => e.library.uri.path.endsWith('utils/fluent_extensions.dart');
    trash = namedCalls(publicMembers(api['FluentTrash']!));
    provider = namedCalls([
      ...publicMembers(api['FluentProvider']!),
      for (final ExtensionElement e in api.values.whereType<ExtensionElement>())
        if (onProvider(e)) ...publicMembers(e),
      ...publicMembers(api['FluentSyncable']!),
    ]);
    final List<MethodElement> dbStatics = [
      for (final Element m in publicMembers(api['FluentDb']!))
        if (m is MethodElement && m.isStatic) m,
    ];
    statics = namedCalls(dbStatics);
    takeModels = {
      for (final MethodElement m in dbStatics)
        if (m.formalParameters.any((p) => p.isRequiredPositional && (p.name == 'item' || p.name == 'items'))) m.name!,
    };
    models = namedCalls([
      for (final ExtensionElement e in api.values.whereType<ExtensionElement>())
        if (isModelExtension(e)) ...publicMembers(e),
    ]);
  });

  test('the mirrors were found', () {
    expect(provider.keys, containsAll(['find', 'save', 'saveAll', 'loadRelations', 'syncWithServer']));
    expect(trash.keys, containsAll(['restore', 'deleteForever']));
    expect(statics.keys, containsAll(['find', 'save', 'init']));
    expect(models.keys, containsAll(['save', 'delete', 'restore', 'attach', 'saveAll']));
    expect(takeModels, containsAll(['save', 'saveAll', 'delete', 'attach', 'findParents']));
  });

  test('FluentDb statics mirror the provider', () {
    final List<String> gaps = parityGaps(statics, provider, extra: {'dbKey'}, mirrorOnly: _staticsOnly, sourceOnly: _providerOnly, ignore: _staticsKnown);
    expect(gaps, isEmpty, reason: 'Give the FluentDb static the same named parameters as the provider call (or list why not):\n${gaps.join('\n')}');
  });

  test('model extensions mirror the FluentDb statics', () {
    // restore / deleteForever have no static: their source is the trash call.
    final MirrorCalls source = {...trash, ...statics};
    // A static needs a model call only when it takes models.
    final Set<String> wanted = {...takeModels, for (final String name in models.keys) _modelAlias[name] ?? name};
    source.removeWhere((name, _) => !wanted.contains(name));
    final List<String> gaps = parityGaps(models, source, alias: _modelAlias, extra: {'dbKey'}, ignore: _modelsKnown);
    expect(gaps, isEmpty, reason: 'Give the model extension the same named parameters as the FluentDb static (or list why not):\n${gaps.join('\n')}');
  });

  group('the parity check', () {
    const MirrorCalls source = {
      'save': {'tag', 'policy = const P()'},
      'find': {'limit'},
    };

    test('accepts equal mirrors, and dbKey where the mirror may add it', () {
      expect(parityGaps(source, source), isEmpty);
      final MirrorCalls keyed = {for (final e in source.entries) e.key: {...e.value, 'dbKey'}};
      expect(parityGaps(keyed, source, extra: {'dbKey'}), isEmpty);
      expect(parityGaps({...keyed, 'find': source['find']!}, source, extra: {'dbKey'}), ['find: missing "dbKey"']);
    });

    test('reports a missing parameter, another default and an extra one', () {
      expect(parityGaps({'save': {'tag', 'policy = const P()'}, 'find': {}}, source), ['find: missing "limit"']);
      expect(parityGaps({'save': {'tag', 'policy = null'}, 'find': {'limit'}}, source), ['save: extra "policy = null"', 'save: missing "policy = const P()"']);
      expect(parityGaps({'save': {...source['save']!, 'account'}, 'find': source['find']!}, source), ['save: extra "account"']);
    });

    test('reports a call missing on either side', () {
      expect(parityGaps({'save': source['save']!}, source), ['find: missing in the mirror']);
      expect(parityGaps({...source, 'drop': {}}, source), ['drop: only in the mirror']);
    });

    test('allow lists work and may not go stale', () {
      expect(parityGaps({'save': source['save']!, 'drop': {}}, source, mirrorOnly: {'drop'}, sourceOnly: {'find'}), isEmpty);
      expect(parityGaps(source, source, ignore: {'find:limit'}, sourceOnly: {'save'}), ['find:limit: allow list entry no longer applies', 'save: allow list entry no longer applies']);
    });

    test('an alias pairs two names', () {
      expect(parityGaps({'refresh': {'limit'}}, source, alias: {'refresh': 'find'}, sourceOnly: {'save'}), isEmpty);
    });
  });
}

/// FluentDb statics with no provider call: the database itself, the process (logging, events, queue, sync engine) and
/// the lookups of providers.
const Set<String> _staticsOnly = {
  // Lifecycle and configuration.
  'init', 'isOpen', 'close', 'restart', 'clear', 'deleteDatabases', 'configure', 'setupLogging',
  // Schema and maintenance of a whole database.
  'planMigrations', 'schemaReport', 'purgeArchivedColumns', 'cleanOrphans',
  // Process-wide events, statistics and the queue.
  'onEvent', 'onIssue', 'report', 'engineStats', 'queryStats', 'forgetQueryStats', 'pauseQueue', 'resumeQueue',
  // Account management (dev.6): the accounts themselves, not a table call.
  'signIn', 'signOut', 'switchTo', 'accounts', 'of',
  // Account-level call with no provider counterpart (dev.6 A10).
  'removeAccount', 'moveAccount', 'accountStatus',
  // Spans tables or databases.
  'transaction', 'autoSync', 'runSync',
  // Lookups; `trash` / `withTrash` are getters on the provider.
  'provider', 'providerOf', 'trash', 'withTrash',
};

/// Provider calls with no FluentDb static.
const Set<String> _providerOnly = {
  // Implemented by each provider subclass.
  'fromCacheJson',
};

/// Real gaps of the statics found when the test was written; planned for dev.7
/// (TODO.md, "Mirror parity gaps").
const Set<String> _staticsKnown = {
  'syncWithServer:cancel',
  'watch:coalesce = const Duration(milliseconds: 16)',
  'watchById:coalesce = const Duration(milliseconds: 16)',
  'watchSyncStatus:coalesce = const Duration(milliseconds: 16)',
  'watchValue:coalesce = const Duration(milliseconds: 16)',
  'watchRemote:fetch',
  'watchRemote:required fetch',
  'watchRemote:fetchPage',
};

/// Model calls named differently from their FluentDb static.
const Map<String, String> _modelAlias = {'refresh': 'findById'};

/// Real gaps of the model extensions found when the test was written; planned for dev.7
/// (TODO.md, "Mirror parity gaps").
const Set<String> _modelsKnown = {
  'findParents:includeExpired = false',
  'findParents:policy = const ExecutionPolicy()',
  'findRelated:includeExpired = false',
  'findRelated:policy = const ExecutionPolicy()',
  'refresh:includeExpired = false',
  'refresh:policy = const ExecutionPolicy()',
};
