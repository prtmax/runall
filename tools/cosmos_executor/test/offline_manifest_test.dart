import 'dart:convert';
import 'dart:io';

import 'package:cosmos_executor/core.dart';
import 'package:cosmos_executor/offline_manifest.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

void main() {
  final schemas = Directory('schema');
  late Json input;
  late Json shell;
  late Json catalog;
  setUp(() {
    input = readJson(
      '../../scripts/tests/fixtures/build-v4.json',
    )['buildInput'];
    shell = input['offlineDatasets'][0];
    catalog = input['offlineDatasets'][1];
  });
  void validate() => validateOfflineManifest(input, schemas);
  void rejected() => expect(validate, throwsFormatException);

  test(
    'Dalim golden includes opaque decimal and unsafe JS integer literals',
    () {
      final raw = catalog['payloadJson'];
      expect(raw, contains('9007199254740993,0.01234567890123456789'));
      validate();
      expect(catalog['payloadJson'], raw);
    },
  );

  for (final field in [
    'surfaces',
    'homeSeed',
    'printerCatalog',
    'unexpected',
  ]) {
    test('reject mixed or unknown v4 field $field even if null', () {
      input[field] = null;
      rejected();
    });
  }
  for (final field in [
    'schemaVersion',
    'source',
    'app',
    'appearance',
    'nativePermissions',
    'offlineDatasets',
  ]) {
    test('reject missing input field $field', () {
      input.remove(field);
      rejected();
    });
  }
  test('check shared nested Dalim definitions', () {
    input['source']['catalogDigest'] = 'bad';
    rejected();
  });
  test('closed nested object', () {
    input['environment']['extra'] = 1;
    rejected();
  });
  for (final value in [
    null,
    {},
    [],
    [1],
  ]) {
    test('reject non-manifest $value', () {
      input['offlineDatasets'] = value;
      rejected();
    });
  }
  test('reject duplicate, reversed or extra registered datasets', () {
    for (final invalid in [
      [shell, shell],
      [catalog, shell],
      [shell, catalog, catalog],
    ]) {
      input['offlineDatasets'] = invalid;
      rejected();
    }
  });
  for (final field in [
    'datasetId',
    'envelopeVersion',
    'schemaVersion',
    'scope',
    'revision',
    'sha256',
    'payloadJson',
  ]) {
    test('require envelope field $field', () {
      catalog.remove(field);
      rejected();
    });
  }
  for (final entry in {
    'datasetId': 'unknown',
    'envelopeVersion': '1',
    'schemaVersion': 2,
    'scope': [],
    'revision': 'abc',
    'sha256': 'F' * 64,
    'payloadJson': {},
    'extra': true,
  }.entries) {
    test('reject malformed envelope ${entry.key}', () {
      catalog[entry.key] = entry.value;
      rejected();
    });
  }
  for (final entry in {
    'tenantId': '123',
    'appId': '123',
    'environment': 'production',
    'runtimeBaseUri': 'https://runtime.example.test/other',
    'subjectId': 'user',
    'extra': 'value',
  }.entries) {
    test(
      'reject foreign or extra scope ${entry.key} even with a matching revision',
      () {
        catalog['scope'][entry.key] = entry.value;
        _bind(catalog);
        rejected();
      },
    );
  }
  for (final id in ['0', '01', '-1', '9223372036854775808', 911]) {
    test('reject invalid bound ID $id', () {
      input['appId'] = id;
      for (final e in [shell, catalog]) {
        e['scope']['appId'] = id;
        _bind(e);
      }
      rejected();
    });
  }
  test('reject unknown environment even when scopes match', () {
    input['environment']['name'] = 'qa';
    for (final e in [shell, catalog]) {
      e['scope']['environment'] = 'qa';
      _bind(e);
    }
    rejected();
  });
  for (final url in [
    'https://u@host/p',
    'https://@host/p',
    'https://host/p?',
    'https://host/p#',
    '/relative',
    'ftp://host',
    'https:///path',
    ' https://host',
    'https://host/%GG',
  ]) {
    test('reject invalid Runtime URI $url even when scopes match', () {
      input['environment']['runtimeBaseUrl'] = url;
      for (final e in [shell, catalog]) {
        e['scope']['runtimeBaseUri'] = url;
        _bind(e);
      }
      rejected();
    });
  }
  test('bind exact bytes including insignificant JSON whitespace', () {
    shell['payloadJson'] += ' ';
    rejected();
    shell['sha256'] = digest(utf8.encode(shell['payloadJson']));
    rejected();
    _bind(shell);
    validate();
  });

  test('enforce both UTF-8 byte budgets at their exact boundaries', () {
    for (final (seed, size) in [
      (shell, 128 * 1024),
      (catalog, 4 * 1024 * 1024),
    ]) {
      final raw = seed['payloadJson'] as String;
      // Use multibyte content so a character-count check would accept overflow.
      final prefix = raw.replaceFirst('{', '{ ');
      final localized = prefix.replaceFirst(
        seed == shell ? 'Home' : 'Offline Printer',
        '🖨',
      );
      seed['payloadJson'] =
          localized + ' ' * (size - utf8.encode(localized).length);
      _bind(seed);
      validate();
      seed['payloadJson'] += ' ';
      _bind(seed);
      rejected();
      seed['payloadJson'] = raw;
      _bind(seed);
    }
  });

  test('compare raw default paper configuration without rounding decimals', () {
    const config = '"feed":0.012345678901234567891';
    catalog['payloadJson'] = (catalog['payloadJson'] as String).replaceAll(
      '"feed":true',
      config,
    );
    _bind(catalog);
    validate();
    catalog['payloadJson'] = (catalog['payloadJson'] as String).replaceFirst(
      config,
      '${config}1',
    );
    _bind(catalog);
    rejected();
  });

  for (final raw in ['not JSON', 'null', '[]', '{}', '{"models":null}']) {
    test('reject invalid catalog payload with valid hashes $raw', () {
      catalog['payloadJson'] = raw;
      _bind(catalog);
      rejected();
    });
  }
  for (final entry in <String, void Function(dynamic)>{
    'missing surface': (p) => p['surfaces'].removeLast(),
    'wrong order': (p) => p['surfaces'][0]['key'] = 'HOME',
    'configured mismatch': (p) => p['surfaces'][1]['revision'] = 1,
    'unexpected items': (p) =>
        p['surfaces'][1]['items'] = p['surfaces'][0]['items'],
    'missing HOME tier': (p) =>
        p['surfaces'][2]['items'] = p['surfaces'][0]['items'],
    'unknown field': (p) => p['surfaces'][0]['extra'] = null,
    'ascending items': (p) => p['surfaces'][0]['items'].add({
      ...p['surfaces'][0]['items'][0],
      'sortOrder': 3,
    }),
  }.entries) {
    test('validate frozen shell: ${entry.key}', () {
      final payload = jsonDecode(shell['payloadJson']);
      entry.value(payload);
      shell['payloadJson'] = jsonEncode(payload);
      _bind(shell);
      rejected();
    });
  }
  for (final entry in <String, void Function(dynamic)>{
    'missing modes': (m) => m.remove('connectionModes'),
    'missing attributes': (m) => m.remove('attributes'),
    'empty model name': (m) => m['modelName'] = '',
    'missing raw value': (m) => m['attributes'][0].remove('value'),
    'ascending attributes': (m) => m['attributes'][1]['sortOrder'] = 100,
    'invalid paper ID': (m) => m['paperTypes'][0]['paperTypeId'] = '0',
    'foreign default': (m) => m['defaultPaperTypes'][0]['key'] = 'foreign',
    'missing default': (m) => m['defaultPaperTypes'] = [],
  }.entries) {
    test('validate frozen catalog: ${entry.key}', () {
      final payload = jsonDecode(catalog['payloadJson']);
      entry.value(payload['models'][0]);
      catalog['payloadJson'] = jsonEncode(payload);
      _bind(catalog);
      rejected();
    });
  }
}

// Re-sign deliberate mutations to exercise schema/identity checks independently.
void _bind(Json e) {
  e['sha256'] = digest(utf8.encode(e['payloadJson']));
  final scope = e['scope'] as Map;
  final keys = scope.keys.cast<String>().toList()..sort();
  e['revision'] = digest(
    utf8.encode(
      jsonEncode({
        'datasetId': e['datasetId'],
        'envelopeVersion': e['envelopeVersion'],
        'schemaVersion': e['schemaVersion'],
        'scope': {for (final k in keys) k: scope[k]},
        'sha256': e['sha256'],
      }),
    ),
  );
}
