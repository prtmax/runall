import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  const iosSigner = '177743a1872eced8e432c5c01e8d179824ab2b2c';
  test('both iOS callers use the hosted Xcode 27 signer and SDK gate', () {
    final root = Directory.current.parent.parent.path;
    for (final caller in ['android-build', 'cosmos-build-prod']) {
      final workflow = loadYaml(
        File('$root/.github/workflows/$caller.yml').readAsStringSync(),
      ) as YamlMap;
      final inputs = workflow['on']['workflow_dispatch']['inputs'];
      expect(inputs['macos_runner']['default'], 'xcode-27');
      final build = workflow['jobs']['build-ios'];
      expect(build['runs-on'], r"${{ inputs.macos_runner || 'xcode-27' }}");
      final steps = build['steps'] as YamlList;
      expect(
        steps.map((dynamic step) => step['run']),
        contains('bash scripts/check-ios-toolchain'),
      );
      expect(
        workflow['jobs']['sign-ios']['uses'],
        'prtmax/runall/.github/workflows/reusable-sign-ios.yml@$iosSigner',
      );
    }
  });
  test(
    'every runtime job checks out executor tools at the active run revision',
    () {
      final root = Directory.current.parent.parent.path;
      var checkouts = 0;
      for (final file in Directory(
        '$root/.github/workflows',
      ).listSync().whereType<File>()) {
        final workflow = loadYaml(file.readAsStringSync()) as YamlMap;
        if (file.path.endsWith('contract-tests.yml')) continue;
        for (final job
            in (workflow['jobs'] as YamlMap).values.cast<YamlMap>()) {
          if (job['steps'] == null) continue;
          final checkout = (job['steps'] as YamlList)
              .cast<YamlMap>()
              .firstWhere(
                (step) => (step['uses'] as String? ?? '').startsWith(
                  'actions/checkout@',
                ),
              );
          final settings = checkout['with'] as YamlMap;
          expect(settings['repository'], 'prtmax/runall');
          expect(settings['persist-credentials'], false);
          expect(settings.containsKey('ref'), false, reason: file.path);
          checkouts++;
        }
      }
      expect(checkouts, 9);
    },
  );
  test(
    'prepare emits per-platform matrices and finalizers isolate item failure',
    () {
      final root = Directory.current.parent.parent.path;
      final prepare = loadYaml(
        File('$root/.github/workflows/reusable-prepare.yml').readAsStringSync(),
      ) as YamlMap;
      final call = prepare['on']['workflow_call'];
      expect(call['inputs']['build_run_ids']['required'], false);
      expect(
        (call['outputs'] as YamlMap).keys,
        containsAll(['has_android', 'has_ios', 'android_matrix', 'ios_matrix']),
      );
      for (final platform in ['android', 'ios']) {
        final sign = loadYaml(
          File('$root/.github/workflows/reusable-sign-$platform.yml')
              .readAsStringSync(),
        ) as YamlMap;
        final steps = sign['jobs']['sign-$platform']['steps'] as YamlList;
        final exchange = steps.indexWhere(
          (dynamic step) =>
              (step['name'] as String? ?? '').startsWith('Exchange OIDC'),
        );
        final unsigned = steps.indexWhere(
          (dynamic step) =>
              step['with']?['name'] == r'unsigned-${{ inputs.build_run_id }}',
        );
        expect(exchange, lessThan(unsigned));
        expect(steps[unsigned]['continue-on-error'], isNull);
        final finalize = File(
          '$root/.github/workflows/reusable-finalize-$platform.yml',
        ).readAsStringSync();
        expect(finalize, contains("if: steps.signed.outcome == 'success'"));
        expect(finalize, contains('./scripts/verify-artifact-set'));
        expect(
          finalize,
          isNot(contains("inputs.upstream_result == 'success'")),
        );
      }
    },
  );

  test('finalize requires every requested signed artifact', () async {
    final root = Directory.current.parent.parent.path;
    final temp = Directory.systemTemp.createTempSync('signed-check');
    try {
      final spec = File('${temp.path}/spec.json')
        ..writeAsStringSync('{"targets":["apk","aab"]}');
      final signed = Directory('${temp.path}/signed')..createSync();
      Future<int> verify() async => (await Process.run('bash', [
        '$root/scripts/verify-artifact-set',
        spec.path,
        signed.path,
      ])).exitCode;
      expect(await verify(), isNot(0));
      File('${signed.path}/app.apk').writeAsStringSync('apk');
      expect(await verify(), isNot(0));
      File('${signed.path}/app.aab').writeAsStringSync('aab');
      expect(await verify(), 0);
      File('${signed.path}/second.apk').writeAsStringSync('ambiguous');
      expect(await verify(), isNot(0));
      spec.writeAsStringSync('{"targets":[]}');
      expect(await verify(), isNot(0));
    } finally {
      temp.deleteSync(recursive: true);
    }
  });
  test('caller fans out bounded independent platform matrices with shared sources', () {
    final root = Directory.current.parent.parent.path;
    final workflow = loadYaml(
      File('$root/.github/workflows/android-build.yml').readAsStringSync(),
    ) as YamlMap;
    expect(
      workflow['on']['workflow_dispatch']['inputs']['build_run_ids']['required'],
      false,
    );
    const reusableRevision = '6566112744a9b8476d7be05db778117a36c8e3a7';
    final jobs = workflow['jobs'] as YamlMap;
    expect(
      jobs['prepare']['uses'],
      'prtmax/runall/.github/workflows/reusable-prepare.yml@$reusableRevision',
    );
    for (final platform in ['android', 'ios']) {
      for (final stage in ['build', 'sign', 'finalize']) {
        final job = jobs['$stage-$platform'];
        expect(job['strategy']['fail-fast'], false);
        expect(job['strategy']['max-parallel'], platform == 'android' ? 4 : 2);
        expect(
          job['strategy']['matrix']['item'],
          contains('fromJson(needs.prepare.outputs.' + platform + '_matrix)'),
        );
        expect(job['if'], contains('!cancelled()'));
        expect(job['if'], isNot(contains('needs.sign-')));
        if (stage != 'build') {
          expect(
            job['with']['build_run_id'],
            r'${{ matrix.item.build_run_id }}',
          );
          expect(
            job['uses'],
            endsWith(stage == 'sign' && platform == 'ios'
                ? '@$iosSigner'
                : '@$reusableRevision'),
          );
        } else {
          final steps = job['steps'] as YamlList;
          expect(
            steps
                .where(
                  (dynamic step) => (step['uses'] as String? ?? '').startsWith(
                    'actions/cache@',
                  ),
                )
                .length,
            greaterThanOrEqualTo(2),
          );
          expect(
            steps.any(
              (dynamic step) =>
                  step['with']?['name'] ==
                  r'source-workspace-${{ matrix.item.source_sha }}',
            ),
            true,
          );
        }
      }
    }
  });
  test(
    'artifact upload uses a JavaScript action with runner runtime credentials',
    () {
      final root = Directory.current.parent.parent.path;
      final workflow = loadYaml(
        File('$root/.github/workflows/reusable-prepare.yml').readAsStringSync(),
      ) as YamlMap;
      final steps = workflow['jobs']['prepare']['steps'] as YamlList;
      final upload = steps.firstWhere(
        (dynamic step) =>
            step['name'] ==
            'Upload per-run inputs and shared source workspaces',
      );
      expect(upload['uses'], './tools/artifact_upload');
      expect(
        upload['run'],
        isNull,
        reason: 'Shell steps do not receive the artifact runtime credentials',
      );
      expect(upload['with']['manifest'], 'prepared/uploads.json');
      final action = loadYaml(
        File('$root/tools/artifact_upload/action.yml').readAsStringSync(),
      ) as YamlMap;
      expect(action['runs']['using'], 'node24');
      expect(action['runs']['main'], 'upload.cjs');
      expect(action['inputs']['manifest']['required'], true);
    },
  );
}
