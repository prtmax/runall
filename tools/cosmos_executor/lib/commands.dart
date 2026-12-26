import 'dart:io';
import 'dart:math';

import 'aab_manifest.dart';
import 'offline_manifest.dart';
import 'core.dart';
import 'resources.dart';
import 'private_git_dependencies.dart';
import 'plist.dart';

Future<void> runCommand(List<String> args) async {
  if (args.isEmpty) fail('executor command is required');
  final a = args.skip(1).toList();
  switch (args.first) {
    case 'validate-v4':
      validateOfflineManifest(
        readJson(a.single)['buildInput'],
        Directory.fromUri(Platform.script.resolve('../schema/')),
      );
    case 'private-git-dependencies':
      for (final row in privateGitDependencies(Directory(a.single))) {
        stdout.writeln(row);
      }
    case 'needs-studio':
      stdout.writeln(
        requiredResources(readJson(a[0]) as Map<String, dynamic>).keys
                .any((r) => r.startsWith('app-studio/'))
            ? 'yes'
            : 'no',
      );
    case 'package-response':
      final env = Platform.environment;
      final fixture =
          (env['COSMOS_BUILD_PACKAGING_RESOURCES_FILE'] ?? '').isNotEmpty;
      await packageResponse(
        a[0],
        a[1],
        a[2],
        a[3],
        base: fixture ? null : Uri.parse(env['COSMOS_BUILD_SPEC_URL']!),
        runId: a[4],
        credential: env['COSMOS_BUILD_CREDENTIAL'] ?? '',
      );
    case 'stage':
      writeResources(
        a[2],
        verified(
          a[1],
          requiredResources(readJson(a[0]) as Map<String, dynamic>),
        ),
      );
    case 'materialize':
      final index = a[3].isNotEmpty
          ? a[3]
          : '${a[2].isNotEmpty ? a[2] : '${File(a[0]).parent.path}/frozen-resources'}/index.json';
      writeResources(
        a[1],
        verified(
          index,
          requiredResources(readJson(a[0]) as Map<String, dynamic>),
        ),
        indexName: 'resources.json',
      );
    case 'overlay':
      overlay(Directory(a[0]), Directory(a[1]));
    case 'settings':
      settings(a);
    case 'random-password':
      final random = Random.secure();
      stdout.writeln(
        List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join(),
      );
    case 'profile':
      final profile = readPlist(a[0]);
      if (!(profile['TeamIdentifier'] as List<dynamic>? ?? []).contains(a[2]))
        fail('profile team mismatch');
      final appId =
          profile['Entitlements']?['application-identifier'] as String? ?? '';
      if (!_matchesProfileAppId(appId, a[2], a[1]))
        fail('profile bundle id mismatch');
      final expires = profile['ExpirationDate'];
      if (expires is! DateTime) fail('profile expiration missing');
      if (!expires.isAfter(DateTime.now().toUtc())) fail('profile expired');
      if ((profile['Name'] as String? ?? '').toLowerCase().contains('debug'))
        fail('debug profile cannot sign a release IPA');
    case 'app-info':
      final info = readPlist(a[0]);
      final sdk = info['DTSDKName'];
      final platform = info['DTPlatformVersion'];
      if (platform is! String ||
          !RegExp(r'^\d+\.\d+(?:\.\d+)?$').hasMatch(platform) ||
          int.parse(platform.split('.').first) < 27 ||
          sdk != 'iphoneos$platform') {
        fail('expected iOS 27+ device SDK, got $sdk / $platform');
      }
      if (info['CFBundleIdentifier'] != a[1]) fail('app bundle id mismatch');
      if ('${info['CFBundleShortVersionString'] ?? ''}' != a[2])
        fail('app version mismatch');
      if ('${info['CFBundleVersion'] ?? ''}' != a[3])
        fail('app build number mismatch');
      if (a.length > 4 && info['CFBundleDisplayName'] != a[4])
        fail('built app display name mismatch');
    case 'entitlements':
      final entitlements = readPlist(a[0])['Entitlements'];
      if (entitlements is! Map || entitlements.isEmpty)
        fail('profile entitlements missing');
      File(a[1]).writeAsStringSync(encodePlist(entitlements));
    case 'aab-manifest':
      verifyAabManifest(a);
    case 'upload-grant':
      validateGrant(a);
    case 'multipart-upload-grant':
      validateGrant(a, multipart: true);
    case 'multipart-part-grant':
      validateMultipartPartGrant(a);
    default:
      fail('Unknown executor command');
  }
}

void overlay(Directory source, Directory target) {
  if (!source.existsSync() || FileSystemEntity.isLinkSync(source.path))
    fail('Orion release overlay is missing');
  final files = <File>[];
  for (final entity in source.listSync(recursive: true, followLinks: false)) {
    if (entity is Link) fail('overlay symlink rejected');
    if (entity is File) files.add(entity);
  }
  if (files.isEmpty) fail('release overlay is empty');
  for (final file in files) {
    final relative = file.path.substring(source.path.length + 1);
    final dest = File('${target.path}/$relative');
    var parent = dest.parent;
    while (parent.path.length >= target.path.length) {
      if (FileSystemEntity.isLinkSync(parent.path))
        fail('overlay destination symlink rejected');
      parent = parent.parent;
    }
    if (FileSystemEntity.isLinkSync(dest.path))
      fail('overlay destination symlink rejected');
    dest.parent.createSync(recursive: true);
    file.copySync(dest.path);
  }
}

void settings(List<String> a) {
  final defines = readJson(a[0]) as Map<String, dynamic>,
      settings = readJson(a[1]) as Map<String, dynamic>,
      spec = readJson(a[2]);
  final app = spec['buildInput']['app'],
      env = spec['buildInput']['environment'];
  final required = {
    'APP_ENV': env['name'],
    'MERCURY_BASE_URL': env['mercuryBaseUrl'],
    'RUNTIME_BASE_URL': env['runtimeBaseUrl'],
    'RUNTIME_APP_BINDING': '${spec['appId']}',
    'RELEASE_CHANNEL': env['releaseChannel'],
  };
  for (final e in required.entries) {
    if (defines[e.key] != e.value)
      fail('frozen dart define mismatch: ${e.key}');
  }
  final expected = {
    'platform': spec['platform'],
    for (final key in [
      'applicationId',
      'bundleId',
      'displayName',
      'versionName',
      'versionCode',
    ])
      key: app[key],
  };
  for (final e in expected.entries) {
    if (settings[e.key] != e.value) fail('build-settings mismatch: ${e.key}');
  }
  final keys = {
    'FROZEN_APPLICATION_ID': 'applicationId',
    'FROZEN_BUNDLE_ID': 'bundleId',
    'FROZEN_DISPLAY_NAME': 'displayName',
    'FROZEN_VERSION_NAME': 'versionName',
    'FROZEN_VERSION_CODE': 'versionCode',
  };
  File(a[3]).writeAsStringSync(
    '${keys.entries.map((e) => '${e.key}=${quote('${settings[e.value]}')}').join('\n')}\n',
  );
}

void validateGrant(List<String> a, {bool multipart = false}) {
  final grant = readJson(a[0]);
  final size = int.parse(a[4]);
  if (grant['target'] != a[1] ||
      grant['fileName'] != a[2] ||
      grant['contentType'] != a[3]) {
    fail('upload grant does not match the artifact');
  }
  if (grant['byteSize'] != size || grant['sha256'] != a[5]) {
    fail('upload grant size or digest does not match the artifact');
  }
  final key = grant['objectKey'];
  if (key is! String ||
      key.isEmpty ||
      key.startsWith('/') ||
      key.contains('..') ||
      key.contains('\\') ||
      key.contains('://')) {
    fail('upload grant objectKey rejected');
  }
  final status = grant['status'] ?? (multipart ? null : 'authorized');
  if (['verifying', 'verified', 'downloadable'].contains(status)) return;
  if (status != 'authorized') fail('artifact upload status rejected');

  if (multipart) {
    const partSize = 16 * 1024 * 1024;
    final uploadId = grant['uploadId'];
    if (uploadId is! String ||
        uploadId.isEmpty ||
        uploadId.length > 1024 ||
        uploadId.contains(RegExp(r'[\x00-\x1f\x7f]')) ||
        size < 2 * partSize ||
        size > 32 * partSize ||
        grant['partSize'] != partSize ||
        grant['partCount'] != (size + partSize - 1) ~/ partSize ||
        !hasGrantExpiry(grant)) {
      fail('multipart upload layout or session rejected');
    }
    return;
  }

  if ((grant['method'] ?? 'PUT') != 'PUT') {
    fail('upload grant method must be PUT');
  }
  uploadUri(grant['url'] ?? grant['uploadUrl'] ?? grant['presignedUrl']);
}

void validateMultipartPartGrant(List<String> a) {
  final grant = readJson(a[0]);
  final part = int.parse(a[2]);
  final bytes = int.parse(a[3]);
  final headers = grant['headers'];
  if (grant['method'] != 'PUT' ||
      grant['partNumber'] != part ||
      grant['byteSize'] != bytes ||
      headers is! Map ||
      headers.length != 2 ||
      headers['Content-Type'] != 'application/octet-stream' ||
      headers['Content-Length'] != '$bytes' ||
      !hasGrantExpiry(grant)) {
    fail('multipart part grant does not match the requested slice');
  }
  final params = uploadUri(grant['url']).queryParametersAll;
  final uploadIds = params['uploadId'];
  final partNumbers = params['partNumber'];
  if (uploadIds == null ||
      uploadIds.length != 1 ||
      uploadIds.single != a[1] ||
      partNumbers == null ||
      partNumbers.length != 1 ||
      partNumbers.single != '$part') {
    fail('multipart URL is not scoped to the requested part');
  }
}

bool hasGrantExpiry(dynamic grant) =>
    grant['expiresAt'] is String &&
    DateTime.tryParse(grant['expiresAt'] as String) != null;

Uri uploadUri(dynamic value) {
  final url = value is String ? Uri.tryParse(value) : null;
  if (url == null ||
      url.scheme != 'https' ||
      url.host.isEmpty ||
      url.authority.contains('@') ||
      url.hasFragment) {
    fail('upload URL must be https without credentials or fragments');
  }
  return url;
}

bool _matchesProfileAppId(String appId, String teamId, String bundleId) {
  if (appId == '$teamId.$bundleId' || appId == '$teamId.*') return true;
  if (appId.startsWith('$teamId.') && appId.endsWith('.*')) {
    final prefix = appId.substring(teamId.length + 1, appId.length - 2);
    return prefix.isNotEmpty && bundleId.startsWith('$prefix.');
  }
  return false;
}
