import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:json_schema_builder/json_schema_builder.dart';
import 'package:jsontool/jsontool.dart';

import 'core.dart';

// Dalim defines the input shape. Mercury's Freeze additionally binds the
// ordered registry, scope and exact UTF-8 bytes to each dataset revision.
void validateOfflineManifest(Map<String, dynamic> input, Directory schemaDir) {
  final native = readJson('${schemaDir.path}/native-contracts.schema.json');
  _validateSchema(input, {
    r'$defs': native[r'$defs'],
    r'$ref': r'#/$defs/NativeBuildInputV4',
  }, 'v4 buildInput');

  final runtime = input['environment']['runtimeBaseUrl'] as String;
  final uri = Uri.tryParse(runtime);
  if (uri == null ||
      !{'https', 'http'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      RegExp(r'^https?://[^/?#]*@', caseSensitive: false).hasMatch(runtime) ||
      uri.hasQuery ||
      uri.hasFragment ||
      RegExp(r'[\s\\\x00-\x1f\x7f]|%(?![\da-fA-F]{2})').hasMatch(runtime)) {
    fail('Invalid offline dataset Runtime URI');
  }
  final scope = {
    'appId': input['appId'],
    'environment': input['environment']['name'],
    'runtimeBaseUri': runtime,
    'tenantId': input['tenantId'],
  };
  if (int.tryParse(input['appId']) == null ||
      int.tryParse(input['tenantId']) == null) {
    fail('Invalid offline dataset scope IDs');
  }
  final payloadSchemas = readJson(
    '${schemaDir.path}/offline-payloads.schema.json',
  );
  const ids = ['platform.app-shell', 'device.printer-catalog'];
  for (var i = 0; i < ids.length; i++) {
    final seed = input['offlineDatasets'][i];
    if (seed['datasetId'] != ids[i] ||
        !const MapEquality().equals(seed['scope'], scope)) {
      fail('Invalid offline dataset identity or scope for ${ids[i]}');
    }
    final payload = seed['payloadJson'] as String;
    final bytes = utf8.encode(payload);
    if (bytes.length > (i == 0 ? 128 * 1024 : 4 * 1024 * 1024) ||
        digest(bytes) != seed['sha256']) {
      fail('Invalid offline dataset length or sha256 for ${ids[i]}');
    }
    // Both maps are in RFC 8785 key order and contain only strings and 1.
    final identity = {
      'datasetId': ids[i],
      'envelopeVersion': 1,
      'schemaVersion': 1,
      'scope': scope,
      'sha256': seed['sha256'],
    };
    if (digest(utf8.encode(jsonEncode(identity))) != seed['revision']) {
      fail('Invalid offline dataset revision for ${ids[i]}');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      fail('Invalid offline dataset JSON for ${ids[i]}');
    }
    if (i == 0) {
      _validateSchema(decoded, {
        ...payloadSchemas,
        r'$ref': '#/components/schemas/RuntimeShell',
      }, ids[i]);
      _validateShell(decoded['surfaces']);
    } else {
      _validateSchema(decoded, {
        ...payloadSchemas,
        'type': 'object',
        'required': ['models'],
        'additionalProperties': false,
        'properties': {
          'models': {
            'type': 'array',
            'items': {r'$ref': '#/components/schemas/RuntimePrinterModel'},
          },
        },
      }, ids[i]);
      _validateCatalog(decoded['models'], payload);
    }
  }
}

void _validateSchema(dynamic data, Map<String, Object?> schema, String name) {
  final errors = Schema.fromMap(schema).validateSync(data);
  if (errors.isNotEmpty) {
    fail(
      'Invalid $name schema: ${errors.first.error.name} at ${errors.first.path.join(".")}',
    );
  }
}

void _checkOrder(List<dynamic> rows) {
  for (var i = 1; i < rows.length; i++) {
    if ((rows[i]['sortOrder'] ?? 0) > (rows[i - 1]['sortOrder'] ?? 0)) {
      fail('Offline dataset items must be in descending sort order');
    }
  }
}

void _validateShell(List<dynamic> surfaces) {
  const keys = ['APP_BAR', 'PERSONAL_CENTER', 'HOME'];
  if (surfaces.length != keys.length) fail('Incomplete offline shell');
  for (var i = 0; i < keys.length; i++) {
    final surface = surfaces[i];
    final items = surface['items'] as List;
    if (surface['key'] != keys[i] ||
        surface['revision'] < 0 ||
        surface['configured'] != (surface['revision'] > 0) ||
        (!surface['configured'] && items.isNotEmpty)) {
      fail('Invalid offline shell surface');
    }
    _checkOrder(items);
    for (final item in items) {
      if (item['featureKey'] == '' ||
          (keys[i] == 'HOME' && item['tier'] == null)) {
        fail('Invalid offline shell item');
      }
    }
  }
}

// Mercury compares paper configuration as json.RawMessage. Recover its source
// before comparing default rows so arbitrary decimals never compare as doubles.
void _restorePaperConfigurations(JsonReader reader, dynamic decoded) {
  reader.expectObject();
  while (reader.hasNextKey()) {
    final key = reader.nextKey()!;
    switch (key) {
      case 'models' || 'paperTypes' || 'defaultPaperTypes':
        reader.expectArray();
        var index = 0;
        while (reader.hasNext()) {
          _restorePaperConfigurations(reader, decoded[key][index++]);
        }
      case 'configuration':
        decoded[key] = reader.expectAnyValueSource().toString();
      default:
        reader.skipAnyValue();
    }
  }
}

void _validateCatalog(List<dynamic> models, String payload) {
  _restorePaperConfigurations(JsonReader.fromString(payload), {
    'models': models,
  });
  _checkOrder(models);
  for (final model in models) {
    if (['productKey', 'modelName', 'displayName'].any((k) => model[k] == '') ||
        model['connectionModes'] == null ||
        model['defaultConnectionMode'] == null ||
        model['attributes'] == null ||
        model['paperTypes'] == null ||
        model['defaultPaperTypes'] == null) {
      fail('Incomplete offline printer model');
    }
    _checkOrder(model['attributes']);
    for (final attr in model['attributes']) {
      if (attr['attributeKey'] == '') fail('Invalid offline printer attribute');
    }
    final papers = model['paperTypes'] as List;
    _checkOrder(papers);
    for (final paper in papers) {
      if (paper['key'] == '' ||
          (int.tryParse(paper['paperTypeId']) ?? 0) <= 0) {
        fail('Invalid offline paper type');
      }
    }
    final defaults = papers.where((p) => p['isDefault'] == true).toList();
    if (!const DeepCollectionEquality().equals(
      defaults,
      model['defaultPaperTypes'],
    )) {
      fail('Invalid offline default paper types');
    }
  }
}
