// Tables of the offline tests: a basket with owned lines, and notes that hang under each other.
import 'package:fluent_sqflite/src/internal.dart';

class Basket extends FluentStorable with FluentRelations {
  Basket({this.id, required this.name, this.lines});

  final int? id;
  final String name;
  final List<Line>? lines;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Basket, Line>('lines', (b) => b.lines)];
}

class Line extends FluentStorable {
  Line({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Leaf extends FluentStorable with FluentRelations {
  Leaf({this.id, required this.name, this.parent});

  final int? id;
  final String name;
  final Leaf? parent;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.one<Leaf, Leaf>('parent', (l) => l.parent)];
}

Basket _basket(Map<String, dynamic> j) => Basket(id: j['id'] as int?, name: j['name'] as String);
Line _line(Map<String, dynamic> j) => Line(id: j['id'] as int?, title: j['title'] as String);

class Baskets extends FluentProvider<Basket> {
  @override
  String get tableName => 'baskets';
  @override
  Basket get modelSample => Basket(name: '');
  @override
  Basket fromJson(Map<String, dynamic> json) => _basket(json);
}

class Lines extends FluentProvider<Line> {
  @override
  String get tableName => 'lines';
  @override
  Line get modelSample => Line(title: '');
  @override
  Line fromJson(Map<String, dynamic> json) => _line(json);
}

class SyncedBaskets extends FluentProvider<Basket> with FluentSyncable<Basket> {
  @override
  String get tableName => 'baskets';
  @override
  Basket get modelSample => Basket(name: '');
  @override
  Basket fromJson(Map<String, dynamic> json) => _basket(json);
}

class SyncedLines extends FluentProvider<Line> with FluentSyncable<Line> {
  @override
  String get tableName => 'lines';
  @override
  Line get modelSample => Line(title: '');
  @override
  Line fromJson(Map<String, dynamic> json) => _line(json);
}

class Leaves extends FluentProvider<Leaf> with FluentSyncable<Leaf> {
  @override
  String get tableName => 'leaves';
  @override
  Leaf get modelSample => Leaf(name: '');
  @override
  Leaf fromJson(Map<String, dynamic> json) => Leaf(id: json['id'] as int?, name: json['name'] as String);
}

class EventLeaves extends FluentProvider<Leaf> {
  @override
  String get tableName => 'leaves';
  @override
  Leaf get modelSample => Leaf(name: '');
  @override
  Leaf fromJson(Map<String, dynamic> json) => Leaf(id: json['id'] as int?, name: json['name'] as String);
}
