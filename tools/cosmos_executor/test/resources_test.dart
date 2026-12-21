import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:cosmos_executor/core.dart';
import 'package:cosmos_executor/resources.dart';
import 'package:cosmos_executor/plist.dart';

void main() {
  test(
    'packaging exact set, digest, strict fields and base64 are verified',
    () {
      final bytes = utf8.encode('frozen');
      final hash = digest(bytes);
      final row = {
        'ref': 'app-studio/icon',
        'digest': hash,
        'contentType': 'image/png',
        'contentBase64': base64Encode(bytes),
      };
      expect(decodePackaging([row], {'app-studio/icon': hash}), {
        'app-studio/icon': bytes,
      });
      for (final invalid in [
        <dynamic>[],
        [row, row],
        [
          {...row, 'password': 'not-allowed'},
        ],
        [
          {...row, 'contentBase64': 'bad%'},
        ],
        [
          {...row, 'digest': '0' * 64},
        ],
        [
          {...row, 'contentType': 'text/plain'},
        ],
      ]) {
        expect(
          () => decodePackaging(invalid, {'app-studio/icon': hash}),
          throwsFormatException,
        );
      }
    },
  );
  test('descriptor download validates URL, redirect, size, retry and bytes', () async {
    final bytes = [0, 1, 2, 255, 4];
    final hash = digest(bytes);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var redirect = false;
    var transportFailure = false;
    var wrongBytes = false;
    server.listen((request) async {
      if (transportFailure) {
        transportFailure = false;
        final socket = await request.response.detachSocket();
        socket.destroy();
        return;
      }
      if (wrongBytes) {
        wrongBytes = false;
        request.response.add([9, 8, 7, 6, 5]);
        await request.response.close();
        return;
      }
      if (redirect) {
        request.response.statusCode = HttpStatus.movedTemporarily;
        request.response.headers.set(HttpHeaders.locationHeader, '/other');
        redirect = false;
        await request.response.close();
        return;
      }
      request.response.add(bytes);
      await request.response.close();
    });
    addTearDown(server.close);
    final captureServer = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    var captureRequests = 0;
    captureServer.listen((request) async {
      captureRequests++;
      await request.response.close();
    });
    addTearDown(captureServer.close);
    final base = Uri.parse(
      'http://127.0.0.1:${server.port}/internal/build-runs',
    );
    Map<String, dynamic> descriptor({int size = 5, String? digestValue}) => {
      'ref': 'app-studio/icon',
      'digest': digestValue ?? hash,
      'contentType': 'image/png',
      'size': size,
      'url':
          '/internal/build-runs/9/packaging-resources/$hash?ref=app-studio%2Ficon',
    };
    expect(
      await downloadPackaging(
        [descriptor()],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      {'app-studio/icon': bytes},
    );
    final prefixedBase = Uri.parse(
      'http://127.0.0.1:${server.port}/api/v1/runtime/internal/build-runs',
    );
    expect(
      await downloadPackaging(
        [
          {
            ...descriptor(),
            'url':
                '${prefixedBase.path}/9/packaging-resources/$hash?ref=app-studio%2Ficon',
          },
        ],
        {'app-studio/icon': hash},
        prefixedBase,
        '9',
        'credential',
      ),
      {'app-studio/icon': bytes},
    );
    await expectLater(
      downloadPackaging(
        [
          {
            ...descriptor(),
            'url':
                'http://127.0.0.1:${captureServer.port}/unexpected/$hash?ref=app-studio%2Ficon',
          },
        ],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      throwsFormatException,
    );
    expect(captureRequests, 0);
    await expectLater(
      downloadPackaging(
        [
          {...descriptor(), 'url': '/unexpected/$hash?ref=app-studio%2Ficon'},
        ],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      throwsFormatException,
    );
    await expectLater(
      downloadPackaging(
        [descriptor(size: 36 * 1024 * 1024 + 1)],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      throwsFormatException,
    );
    await expectLater(
      downloadPackaging(
        [descriptor(digestValue: '0' * 64)],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      throwsFormatException,
    );
    redirect = true;
    await expectLater(
      downloadPackaging(
        [descriptor()],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      throwsFormatException,
    );
    expect(
      (await downloadPackaging(
        [descriptor()],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ))['app-studio/icon'],
      bytes,
    );
    wrongBytes = true;
    await expectLater(
      downloadPackaging(
        [descriptor()],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ),
      throwsFormatException,
    );
    transportFailure = true;
    expect(
      (await downloadPackaging(
        [descriptor()],
        {'app-studio/icon': hash},
        base,
        '9',
        'credential',
      ))['app-studio/icon'],
      bytes,
    );
  });
  test('index cannot escape or traverse symlinks and verifies exact refs', () {
    final temp = Directory.systemTemp.createTempSync('runall-resource-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final file = File('${temp.path}/data')..writeAsStringSync('frozen');
    final hash = digest(file.readAsBytesSync());
    final index = '${temp.path}/index.json';
    writeJson(index, {'r': 'data'});
    expect(verified(index, {'r': hash})['r'], file.readAsBytesSync());
    for (final path in ['../data', 'http://example.test', 'bad\\path']) {
      writeJson(index, {'r': path});
      expect(() => verified(index, {'r': hash}), throwsFormatException);
    }
    Link('${temp.path}/link').createSync(file.path);
    writeJson(index, {'r': 'link'});
    expect(() => verified(index, {'r': hash}), throwsFormatException);
    writeJson(index, {'extra': 'data'});
    expect(() => verified(index, {'r': hash}), throwsFormatException);
    expect(
      () => requiredResources({
        'buildInput': {
          'resources': [
            {'ref': 'r', 'digest': 'a'},
            {'ref': 'r', 'digest': 'b'},
          ],
        },
      }),
      throwsFormatException,
    );
  });
  test(
    'staging writes content-addressed names and refuses nonempty destination',
    () {
      final temp = Directory.systemTemp.createTempSync('runall-stage-');
      addTearDown(() => temp.deleteSync(recursive: true));
      writeResources('${temp.path}/out', {
        'opaque/ref': [1, 2, 3],
      });
      final mapping =
          readJson('${temp.path}/out/index.json') as Map<String, dynamic>;
      expect(mapping['opaque/ref'], digest(utf8.encode('opaque/ref')));
      expect(
        () => writeResources('${temp.path}/out', {}),
        throwsFormatException,
      );
    },
  );
  test('plist preserves profile dates, entitlement arrays, flags and data', () {
    final original = {
      'date': DateTime.utc(2030),
      'Entitlements': {
        'groups': <dynamic>['one', 'two'],
        'enabled': true,
        'count': 2,
      },
    };
    expect(decodePlist(encodePlist(original)), original);
  });
}
