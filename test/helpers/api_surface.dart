// Reads the public surface of a library with the analyzer, for the API snapshot (ROADMAP 0.2) and the mirror parity
// test (0.3). Desktop only: it reads the repository's sources.
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/element/element.dart';

/// The library at [path] (export namespace included, so `show` / `hide` are applied).
Future<LibraryElement> loadLibrary(String path) {
  final String file = File(path).absolute.uri.normalizePath().toFilePath();
  // The repository's own entry files share one analysis context and are resolved once per process: building the context
  // (the package and the SDK) was most of the 80 s of the API snapshot tests. Files outside lib/ (the tests of the
  // snapshot make their own in a temp folder) get a context of their own.
  if (!path.replaceAll('\\', '/').startsWith('lib/')) return _resolve(_context([file]), file);
  _libContext ??= _context([for (final File f in Directory('lib').listSync().whereType<File>()) if (f.path.endsWith('.dart')) f.absolute.uri.normalizePath().toFilePath()]);
  return _cached.putIfAbsent(file, () => _resolve(_libContext!, file));
}

AnalysisContextCollection? _libContext;
final Map<String, Future<LibraryElement>> _cached = {};

AnalysisContextCollection _context(List<String> included) {
  // `flutter test` runs under flutter_tester, so the analyzer cannot find the SDK by itself.
  final String? flutter = Platform.environment['FLUTTER_ROOT'];
  return AnalysisContextCollection(includedPaths: included, sdkPath: flutter == null ? null : '$flutter${Platform.pathSeparator}bin${Platform.pathSeparator}cache${Platform.pathSeparator}dart-sdk');
}

Future<LibraryElement> _resolve(AnalysisContextCollection contexts, String file) async {
  final SomeResolvedLibraryResult result = await contexts.contextFor(file).currentSession.getResolvedLibrary(file);
  return (result as ResolvedLibraryResult).element;
}

bool _public(Element e) => !(e.name ?? '_').startsWith('_') && !e.metadata.hasInternal;

const Set<String> _objectNoise = {'==', 'hashCode', 'toString'};

/// The members a user of [e] can call: its own, and those inherited from private supertypes.
List<Element> publicMembers(Element e) {
  final List<Element> own = switch (e) {
    InterfaceElement() => [
      ...e.constructors,
      ...e.methods,
      ...e.getters,
      ...e.setters,
      for (final supertype in e.allSupertypes)
        if (supertype.element.name?.startsWith('_') ?? false) ...[...supertype.element.methods, ...supertype.element.getters, ...supertype.element.setters],
    ],
    ExtensionElement() => [...e.methods, ...e.getters, ...e.setters],
    _ => const <Element>[],
  };
  // Constructors are named 'new' when unnamed.
  return [for (final Element m in own) if (_public(m) && !_objectNoise.contains(m.name)) m];
}

/// The exported public names of [library], by name.
Map<String, Element> exportedElements(LibraryElement library) => {
  for (final MapEntry<String, Element> e in library.exportNamespace.definedNames2.entries)
    if (_public(e.value)) e.key: e.value,
};

String _line(Element e) => e.displayString().replaceAll(RegExp(r'\s+'), ' ').replaceAll('( ', '(').replaceAll(', )', ')').replaceAll(', }', '}').replaceAll(', ]', ']');

/// The public surface of [library] as text: one block per exported name, members sorted.
String apiSurface(LibraryElement library) {
  final Map<String, Element> exported = exportedElements(library);
  final StringBuffer out = StringBuffer();
  for (final String name in exported.keys.toList()..sort()) {
    final Element e = exported[name]!;
    // A top-level variable is exported as its accessors (`name` and `name=`).
    out.writeln(_line(e));
    final List<String> members = [
      if (e.metadata.hasDeprecated) '@deprecated',
      for (final Element m in publicMembers(e)) '${m.metadata.hasDeprecated ? '@deprecated ' : ''}${_line(m)}',
    ]..sort();
    for (final String m in members) {
      out.writeln('  $m');
    }
  }
  return out.toString();
}

/// What differs between two snapshots, or an empty list: lines with their exported name, `-` gone, `+` new.
List<String> apiDiff(String before, String after) {
  Set<String> lines(String text) {
    String owner = '';
    return {
      for (final String line in text.split('\n'))
        if (line.trim().isNotEmpty) line.startsWith('  ') ? '$owner:: ${line.trim()}' : (owner = line.trim()),
    };
  }

  final Set<String> a = lines(before);
  final Set<String> b = lines(after);
  return [for (final String l in a.difference(b)) '- $l', for (final String l in b.difference(a)) '+ $l'];
}

/// One call of a mirror: its named parameters, each as `name`, `name = default` or `required name`.
typedef MirrorCalls = Map<String, Set<String>>;

/// The named parameters of every method among [members], by method name.
MirrorCalls namedCalls(Iterable<Element> members) => {
  for (final MethodElement m in members.whereType<MethodElement>())
    m.name!: {
      for (final FormalParameterElement p in m.formalParameters)
        if (p.isNamed) p.isRequiredNamed ? 'required ${p.name}' : (p.defaultValueCode == null ? p.name! : '${p.name} = ${p.defaultValueCode}'),
    },
};

/// Compares a [mirror] with the [source] it repeats and returns one line per difference.
///
/// [alias]: mirror name → source name. [mirrorOnly] / [sourceOnly]: calls that exist on one side on purpose.
/// [extra]: parameters every mirrored call takes on top (`dbKey`; a call without it is a gap). [ignore]: known differences, `call:parameter`.
/// Entries of the allow lists that no longer apply are reported too, so the lists cannot rot.
List<String> parityGaps(
  MirrorCalls mirror,
  MirrorCalls source, {
  Map<String, String> alias = const {},
  Set<String> mirrorOnly = const {},
  Set<String> sourceOnly = const {},
  Set<String> extra = const {},
  Set<String> ignore = const {},
}) {
  final List<String> gaps = [];
  final Set<String> used = {};
  final Set<String> matched = {};
  for (final MapEntry<String, Set<String>> call in mirror.entries) {
    final String name = alias[call.key] ?? call.key;
    final Set<String>? wanted = source[name];
    if (wanted == null) {
      if (mirrorOnly.contains(call.key)) {
        used.add(call.key);
      } else {
        gaps.add('${call.key}: only in the mirror');
      }
      continue;
    }
    matched.add(name);
    for (final String p in extra.difference(call.value)) {
      gaps.add('${call.key}: missing "$p"');
    }
    for (final String p in wanted.difference(call.value).difference(extra)) {
      if (!ignore.contains('${call.key}:$p')) gaps.add('${call.key}: missing "$p"');
      used.add('${call.key}:$p');
    }
    for (final String p in call.value.difference(wanted)) {
      if (extra.contains(p)) continue;
      if (!ignore.contains('${call.key}:$p')) gaps.add('${call.key}: extra "$p"');
      used.add('${call.key}:$p');
    }
  }
  for (final String name in source.keys) {
    if (matched.contains(name)) continue;
    if (sourceOnly.contains(name)) {
      used.add(name);
    } else {
      gaps.add('$name: missing in the mirror');
    }
  }
  for (final String entry in {...mirrorOnly, ...sourceOnly, ...ignore}.difference(used)) {
    gaps.add('$entry: allow list entry no longer applies');
  }
  return gaps..sort();
}
