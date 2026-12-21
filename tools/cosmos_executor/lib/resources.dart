import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'core.dart';

Map<String, String> requiredResources(Map<String, dynamic> spec) {
  final rows = spec['buildInput']?['resources'];
  if (rows is! List) fail('buildInput.resources is missing');
  final result = <String, String>{};
  for (final row in rows) {
    final ref = row['ref'], hash = row['digest'];
    if (ref is! String || hash is! String)
      fail('buildInput.resources ref is invalid');
    if (result.containsKey(ref) && result[ref] != hash)
      fail('frozen ref digest conflict');
    result[ref] = hash;
  }
  return result;
}

File locateResource(File index, String raw) {
  if (raw.isEmpty ||
      raw.contains('://') ||
      raw.contains('\\') ||
      raw.contains('\x00') ||
      raw.split('/').contains('..') ||
      raw.split('/').contains('.'))
    fail('resource index path rejected');
  final requested = File(
    raw.startsWith('/') ? raw : '${index.parent.path}/$raw',
  ).absolute;
  var current = requested.path.startsWith('/') ? '/' : '';
  for (final step in requested.path.split('/').where((s) => s.isNotEmpty)) {
    current = '$current/$step';
    if (FileSystemEntity.isLinkSync(current)) fail('resource symlink rejected');
  }
  final root = index.parent.resolveSymbolicLinksSync(),
      resolved = requested.resolveSymbolicLinksSync();
  if (!resolved.startsWith('$root/'))
    fail('resource file escapes the index directory');
  if (!requested.existsSync()) fail('frozen resource file missing');
  return requested;
}

Map<String, List<int>> verified(
  String indexPath,
  Map<String, String> required,
) {
  final index = File(indexPath);
  if (FileSystemEntity.isLinkSync(indexPath)) fail('resource symlink rejected');
  if (!index.existsSync()) fail('frozen resource index is missing');
  final mapping = readJson(index.path);
  if (mapping is! Map || mapping.values.any((v) => v is! String))
    fail('resource index must map frozen refs to local paths');
  if (mapping.length != required.length ||
      !required.keys.every(mapping.containsKey))
    fail('resource index refs do not match the frozen spec');
  final files = <String, List<int>>{};
  for (final entry in required.entries) {
    final bytes = locateResource(
      index,
      mapping[entry.key] as String,
    ).readAsBytesSync();
    if (digest(bytes) != entry.value)
      fail('frozen resource digest mismatch: ${entry.key}');
    files[entry.key] = bytes;
  }
  return files;
}

void writeResources(
  String path,
  Map<String, List<int>> files, {
  String indexName = 'index.json',
  bool requireEmpty = true,
}) {
  final output = Directory(path);
  output.createSync(recursive: true);
  if (FileSystemEntity.isLinkSync(path) ||
      (requireEmpty && output.listSync().isNotEmpty))
    fail('frozen resource output is not empty');
  final index = <String, String>{};
  for (final entry in files.entries) {
    final name = digest(utf8.encode(entry.key));
    final file = File('$path/$name');
    if (file.existsSync() || FileSystemEntity.isLinkSync(file.path))
      fail('resource output path rejected');
    file.writeAsBytesSync(entry.value);
    index[entry.key] = name;
  }
  writeJson('$path/$indexName', index);
}

const maxBytes = 36 * 1024 * 1024;

Map<String, Map> _packagingRows(
  dynamic payload,
  Map<String, String> studio,
  Set<String> fields,
) {
  if (payload is! List ||
      payload.length != studio.length ||
      payload.length > 512)
    fail('packaging resources do not match the frozen spec');
  final result = <String, Map>{};
  for (final row in payload) {
    if (row is! Map || row.keys.any((key) => !fields.contains(key)))
      fail('packaging resource is invalid');
    final ref = row['ref'];
    if (ref is! String ||
        !studio.containsKey(ref) ||
        studio[ref] != row['digest'])
      fail('packaging resource ref is not in the frozen spec');
    if (![
      'image/png',
      'image/svg+xml',
      'image/webp',
      'application/zip',
    ].contains(row['contentType']))
      fail('packaging resource content type rejected');
    if (result.containsKey(ref)) fail('packaging resource ref repeated');
    result[ref] = row;
  }
  return result;
}

Map<String, List<int>> decodePackaging(
  dynamic payload,
  Map<String, String> studio,
) {
  final rows = _packagingRows(payload, studio, const {
    'ref',
    'digest',
    'contentType',
    'contentBase64',
  });
  final result = <String, List<int>>{};
  var total = 0;
  for (final entry in rows.entries) {
    final ref = entry.key, row = entry.value;
    final encoded = row['contentBase64'];
    if (encoded is! String ||
        encoded.isEmpty ||
        encoded.length > (maxBytes ~/ 3) * 4 + 4 ||
        !RegExp(r'^[A-Za-z0-9+/]*={0,2}$').hasMatch(encoded) ||
        encoded.length % 4 != 0)
      fail('packaging resource payload rejected');
    final bytes = base64Decode(encoded);
    total += bytes.length;
    if (bytes.isEmpty || total > maxBytes)
      fail('packaging resource payload rejected');
    if (digest(bytes) != row['digest'])
      fail('packaging resource digest mismatch: $ref');
    result[ref] = bytes;
  }
  return result;
}

typedef _Resource = ({Uri uri, int size, String hash});

Future<Map<String, List<int>>> downloadPackaging(
  dynamic payload,
  Map<String, String> studio,
  Uri base,
  String runId,
  String credential,
) async {
  final path = base.path.replaceFirst(RegExp(r'/$'), '');
  if (!['https', 'http'].contains(base.scheme) ||
      base.host.isEmpty ||
      base.userInfo.isNotEmpty ||
      base.hasQuery ||
      base.hasFragment ||
      !path.endsWith('/internal/build-runs') ||
      credential.isEmpty ||
      !RegExp(r'^[1-9][0-9]{0,18}$').hasMatch(runId)) {
    fail('invalid packaging request configuration');
  }
  final rows = _packagingRows(payload, studio, const {
    'ref',
    'digest',
    'contentType',
    'size',
    'url',
  });
  final resources = <String, _Resource>{};
  var remaining = maxBytes;
  for (final entry in rows.entries) {
    final ref = entry.key, row = entry.value;
    final hash = studio[ref]!;
    final size = row['size'], url = row['url'];
    if (size is! int || size <= 0 || size > remaining)
      fail('packaging resource size rejected');
    remaining -= size;
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) || url is! String)
      fail('invalid packaging descriptor');
    final suffix = '/$runId/packaging-resources/$hash';
    final route = url.split('?').first;
    final target = base.replace(
      path: '$path$suffix',
      queryParameters: {'ref': ref},
    );
    final internal = '/internal/build-runs$suffix';
    if (![
          internal,
          target.path,
          '${base.origin}$internal',
          '${base.origin}${target.path}',
        ].contains(route) ||
        url.contains('#') ||
        !url.startsWith('$route?ref=') ||
        url.contains('&') ||
        Uri.decodeQueryComponent(url.substring(route.length + 5)) != ref) {
      fail('packaging resource URL rejected');
    }
    resources[ref] = (uri: target, size: size, hash: hash);
  }
  return {
    for (final entry in resources.entries)
      entry.key: await _download(entry.value, credential),
  };
}

Future<List<int>> _download(_Resource resource, String credential) async {
  for (var attempt = 1; attempt <= 3; attempt++) {
    final client = HttpClient()..autoUncompress = false;
    try {
      return await _readResource(
        client,
        resource,
        credential,
      ).timeout(const Duration(seconds: 30));
    } catch (error) {
      if (error is! SocketException &&
          error is! HttpException &&
          error is! TimeoutException)
        rethrow;
    } finally {
      client.close(force: true);
    }
    if (attempt < 3)
      await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
  }
  fail('packaging resource transport failed');
}

Future<List<int>> _readResource(
  HttpClient client,
  _Resource resource,
  String credential,
) async {
  final request = await client.getUrl(resource.uri);
  request.followRedirects = false;
  request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $credential');
  request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
  final response = await request.close();
  if (response.statusCode != HttpStatus.ok)
    fail('packaging resource HTTP ${response.statusCode}');
  if (response.contentLength != -1 && response.contentLength != resource.size)
    fail('packaging resource size mismatch');
  final bytes = Uint8List(resource.size);
  var offset = 0;
  await for (final chunk in response) {
    if (chunk.length > bytes.length - offset)
      fail('packaging resource size exceeded');
    bytes.setRange(offset, offset + chunk.length, chunk);
    offset += chunk.length;
  }
  if (offset != bytes.length) fail('packaging resource size mismatch');
  if (digest(bytes) != resource.hash)
    fail('packaging resource digest mismatch');
  return bytes;
}

Future<void> packageResponse(
  String specPath,
  String responsePath,
  String output,
  String legacyIndex, {
  Uri? base,
  String runId = '',
  String credential = '',
}) async {
  final required = requiredResources(
    readJson(specPath) as Map<String, dynamic>,
  );
  final studio = Map<String, String>.fromEntries(
    required.entries.where((e) => e.key.startsWith('app-studio/')),
  );
  final legacy = Map<String, String>.fromEntries(
    required.entries.where((e) => !e.key.startsWith('app-studio/')),
  );
  if (studio.isEmpty) fail('spec has no App Studio resources');
  final payload = readJson(responsePath);
  final files = base == null
      ? decodePackaging(payload, studio)
      : await downloadPackaging(payload, studio, base, runId, credential);
  if (legacy.isNotEmpty) {
    if (legacyIndex.isEmpty)
      fail('authorized frozen resource index is missing');
    files.addAll(verified(legacyIndex, legacy));
  }
  writeResources(output, files);
}
