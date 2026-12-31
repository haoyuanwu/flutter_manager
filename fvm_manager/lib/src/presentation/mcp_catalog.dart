import 'dart:convert';

import 'package:flutter/services.dart';

/// The same closed schemas drive tools/list and direct HTTP requests, including
/// calls from older clients that still advertise retired actions.
class McpCatalog {
  McpCatalog._(this._schemas);

  static const version = 3;
  static const asset = 'codex_skills/flutter-manager-mcp/references/tools.json';
  final Map<String, dynamic> _schemas;

  static Future<McpCatalog> load() async {
    final source = await rootBundle.loadString(asset);
    return McpCatalog._(jsonDecode(source) as Map<String, dynamic>);
  }

  List<String> get commands => _schemas.keys.toList();
  Map<String, dynamic> get actions => {
    for (final entry in _schemas.entries)
      if (entry.value['properties']['action']?['enum'] case final List values)
        entry.key: values,
  };

  void validate(String name, Map<String, dynamic> arguments) {
    final schema = _schemas[name];
    if (schema == null) throw ArgumentError('MCP 未开放此工具：$name');
    _validate(name, schema as Map, arguments);
  }

  void _validate(String path, Map schema, Object? value) {
    final type = schema['type'];
    if (value == null && type is List && type.contains('null')) return;
    final expected = type is List ? type.first : type;
    final valid = switch (expected) {
      'string' => value is String,
      'boolean' => value is bool,
      'integer' => value is int,
      'object' => value is Map<String, dynamic>,
      'array' => value is List,
      _ => false,
    };
    if (!valid) throw ArgumentError('$path 需要 $expected 类型的参数');
    if (value is Map<String, dynamic>) {
      final properties = schema['properties'] as Map;
      for (final field in value.entries) {
        if (!properties.containsKey(field.key)) {
          throw ArgumentError('MCP 未开放参数：$path.${field.key}');
        }
        _validate(
          '$path.${field.key}',
          properties[field.key] as Map,
          field.value,
        );
      }
      for (final key in schema['required'] as List) {
        if (!value.containsKey(key)) throw ArgumentError('缺少参数：$path.$key');
      }
    } else if (value is List) {
      for (final item in value) {
        _validate('$path[]', schema['items'] as Map, item);
      }
    } else if (value is int) {
      final min = schema['minimum'] as int?;
      final max = schema['maximum'] as int?;
      if ((min != null && value < min) || (max != null && value > max)) {
        throw ArgumentError('$path 超出有效范围');
      }
    }
    if (schema['enum'] case final List choices) {
      if (!choices.contains(value)) throw ArgumentError('$path 不在允许范围内');
    }
  }
}
