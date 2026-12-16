// fluent_sqflite example: a REST → cache → list app.
//
// * `Article` is a model with timestamps; `ArticleProvider` stores it and maps big lists in a background isolate.
// * The list shows the cache at once and refreshes it from the (fake) API with `watchRemote`.
// * "Load more" pages with `findPage` (keyset pagination: stable while rows are added).
// * The benchmark screen runs `FluentBenchmark.run()` — use it on a real phone.
import 'dart:async';
import 'dart:math';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_benchmark/fluent_sqflite_benchmark.dart';
import 'package:flutter/material.dart';

// ---------------------------------------------------------------------------------------------------------------------
// Model and provider
// ---------------------------------------------------------------------------------------------------------------------

class Article extends FluentStorable with FluentTimestamps {
  Article({this.id, required this.title, required this.likes, this.read = false});

  final int? id;
  final String title;
  final int likes;
  final bool read;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'likes': likes, 'read': read};

  /// Builds an article from a stored row. Static, so big lists can be mapped in a background isolate.
  static Article fromJson(Map<String, dynamic> json) =>
      Article(id: json['id'] as int?, title: json['title'] as String, likes: json['likes'] as int, read: json['read'] as bool);
}

class ArticleProvider extends FluentProvider<Article> {
  @override
  String get tableName => 'articles';

  @override
  Article get modelSample => Article(title: '', likes: 0);

  @override
  Article fromJson(Map<String, dynamic> json) => Article.fromJson(json);

  @override
  Article Function(Map<String, dynamic> json)? get isolateFromJson => Article.fromJson;
}

enum AppDb implements FluentDbKey {
  main;

  @override
  String get dbName => name;
}

/// A fake REST API: in a real app this is an HTTP call returning parsed JSON.
Future<FluentRemoteResponse<Article>> fetchArticles() async {
  await Future<void>.delayed(const Duration(milliseconds: 600));
  final Random random = Random();
  return FluentRemoteResponse([for (int i = 1; i <= 200; i++) Article(id: i, title: 'Article #$i', likes: random.nextInt(500))]);
}

// ---------------------------------------------------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------------------------------------------------

final ArticleProvider articles = ArticleProvider();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FluentDb.setupLogging(level: FluentLogLevel.info);
  await FluentDb.init([FluentGroup(dbKey: AppDb.main, providerList: [articles])]);
  runApp(const ExampleApp());
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'fluent_sqflite example',
    theme: ThemeData(colorSchemeSeed: Colors.indigo),
    home: const HomeScreen(),
  );
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(_tab == 0 ? 'Articles' : 'Benchmark')),
    body: _tab == 0 ? const ArticlesScreen() : const BenchmarkScreen(),
    bottomNavigationBar: NavigationBar(
      selectedIndex: _tab,
      onDestinationSelected: (i) => setState(() => _tab = i),
      destinations: const [
        NavigationDestination(icon: Icon(Icons.list), label: 'Articles'),
        NavigationDestination(icon: Icon(Icons.speed), label: 'Benchmark'),
      ],
    ),
  );
}

// ---------------------------------------------------------------------------------------------------------------------
// REST → cache → list, paged with findPage
// ---------------------------------------------------------------------------------------------------------------------

class ArticlesScreen extends StatefulWidget {
  const ArticlesScreen({super.key});

  @override
  State<ArticlesScreen> createState() => _ArticlesScreenState();
}

class _ArticlesScreenState extends State<ArticlesScreen> {
  static const int _pageSize = 30;

  final List<Article> _items = [];
  FluentCursor? _next;
  bool _loading = false;
  String _status = 'Loading…';
  StreamSubscription<FluentRemoteEvent<Article>>? _sync;

  @override
  void initState() {
    super.initState();
    // Cache first, then the server; the fetched rows are stored and the first page is reloaded.
    _sync = articles.watchRemote(fetch: fetchArticles, keepWatching: false).listen((event) {
      setState(() => _status = event.hasError ? 'Error: ${event.error}' : event.phase.name);
      if (event.isFresh) _reload();
    }, onError: (Object e) => setState(() => _status = 'Error: $e'));
    _reload();
  }

  @override
  void dispose() {
    _sync?.cancel();
    super.dispose();
  }

  Future<void> _reload() async {
    final FluentPage<Article> first = await articles.findPage(orderBy: 'likes', descending: true, limit: _pageSize);
    if (!mounted) return;
    setState(() {
      _items
        ..clear()
        ..addAll(first.items);
      _next = first.next;
    });
  }

  Future<void> _loadMore() async {
    if (_loading || _next == null) return;
    setState(() => _loading = true);
    final FluentPage<Article> page = await articles.findPage(orderBy: 'likes', descending: true, limit: _pageSize, after: _next);
    if (!mounted) return;
    setState(() {
      _items.addAll(page.items);
      _next = page.next;
      _loading = false;
    });
  }

  Future<void> _toggleRead(Article a) async {
    await articles.updateById(a.id, {'read': !a.read});
    await _reload();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Padding(padding: const EdgeInsets.all(8), child: Text('Sync: $_status · ${_items.length} shown')),
      Expanded(
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.metrics.pixels > n.metrics.maxScrollExtent - 300) _loadMore();
            return false;
          },
          child: ListView.builder(
            itemCount: _items.length + (_next == null ? 0 : 1),
            itemBuilder: (context, i) {
              if (i == _items.length) return const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()));
              final Article a = _items[i];
              return ListTile(
                title: Text(a.title, style: TextStyle(color: a.read ? Colors.grey : null)),
                subtitle: Text('${a.likes} likes${a.updatedAt == null ? '' : ' · updated ${a.updatedAt}'}'),
                trailing: Icon(a.read ? Icons.check_circle : Icons.circle_outlined),
                onTap: () => _toggleRead(a),
              );
            },
          ),
        ),
      ),
    ],
  );
}

// ---------------------------------------------------------------------------------------------------------------------
// On-device benchmark
// ---------------------------------------------------------------------------------------------------------------------

class BenchmarkScreen extends StatefulWidget {
  const BenchmarkScreen({super.key});

  @override
  State<BenchmarkScreen> createState() => _BenchmarkScreenState();
}

class _BenchmarkScreenState extends State<BenchmarkScreen> {
  String _report = 'Run it in release or profile mode on a real phone for meaningful numbers.';
  bool _running = false;

  Future<void> _run() async {
    setState(() => _running = true);
    final String report = await FluentBenchmark.run();
    debugPrint(report);
    if (!mounted) return;
    setState(() {
      _report = report;
      _running = false;
    });
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton.icon(onPressed: _running ? null : _run, icon: const Icon(Icons.play_arrow), label: Text(_running ? 'Running…' : 'Run benchmark')),
        const SizedBox(height: 16),
        if (_running) const LinearProgressIndicator(),
        Expanded(child: SingleChildScrollView(child: SelectableText(_report, style: const TextStyle(fontFamily: 'monospace')))),
      ],
    ),
  );
}
