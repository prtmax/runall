const assert = require('node:assert/strict');
const { execFileSync, spawn } = require('node:child_process');
const { mkdtemp, readFile, rm, writeFile } = require('node:fs/promises');
const { createHash } = require('node:crypto');
const https = require('node:https');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');

const scripts = path.resolve(__dirname, '..');
const partSize = 16 * 1024 * 1024;
const basePath = '/internal/build-runs/900';
const artifactPath = basePath + '/artifact-uploads';
const uploadId = 'opaque+upload/id=';
const signedMarker = 'private-test-signature';
const checksum = (body, algorithm = 'sha256') => createHash(algorithm).update(body).digest('hex');

async function buildSpec(directory, mutate = null, filename = 'spec.json') {
  const fixture = JSON.parse(await readFile(path.join(__dirname, 'fixtures/android-apk-spec.json')));
  if (mutate) mutate(fixture);
  const spec = path.join(directory, filename);
  const bindDigest = async (kind, field) => {
    await writeFile(spec, JSON.stringify(fixture));
    fixture[field] = execFileSync('node', [path.join(scripts, 'lib/native_digest.js'), kind, spec], {
      encoding: 'utf8',
    }).trim();
  };
  await bindDigest('input', 'inputDigest');
  await bindDigest('spec', 'specDigest');
  await writeFile(spec, JSON.stringify(fixture));
  return spec;
}

async function invoke(script, args, env) {
  const child = spawn(path.resolve(scripts, script), args, {
    env,
    stdio: ['ignore', 'pipe', 'pipe'],
    signal: AbortSignal.timeout(45_000),
  });
  let log = '';
  for (const stream of [child.stdout, child.stderr]) {
    stream.setEncoding('utf8').on('data', (chunk) => { log += chunk; });
  }
  const code = await new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', resolve);
  });
  assert.ok(!log.includes(signedMarker), 'the signed PUT URL must stay out of logs');
  assert.ok(!log.includes('fresh-credential-'), 'the refreshed credential must stay out of logs');
  return { code, log };
}

async function fixtureServer(directory) {
  const key = path.join(directory, 'key.pem');
  const cert = path.join(directory, 'cert.pem');
  execFileSync('openssl', [
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=127.0.0.1',
    '-addext', 'subjectAltName=IP:127.0.0.1', '-keyout', key, '-out', cert,
  ], { stdio: 'ignore' });

  let plan;
  let origin;
  let requests;
  let errors;
  let credentials;
  let puts;
  let assembled;
  let active;
  let peak;
  let firstWindow;
  let firstWindowReady;
  const server = https.createServer({ key: await readFile(key), cert: await readFile(cert) });
  const json = (res, status, body = {}) => {
    res.writeHead(status, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(body));
  };

  async function serve(req, res) {
    const url = new URL(req.url, origin);
    const { pathname } = url;
    const auth = req.headers.authorization;
    if (pathname.startsWith('/storage/')) {
      assert.equal(req.method, 'PUT');
      assert.equal(auth, undefined, 'Mercury credentials must never reach OSS');
      assert.equal(req.headers.expect, undefined, 'the runner must disable 100-continue');
      assert.equal(url.searchParams.get('signature'), signedMarker);
      const part = Number(url.searchParams.get('partNumber'));
      const length = part ? Math.min(partSize, plan.artifact.length - (part - 1) * partSize) : plan.artifact.length;
      const received = [];
      assert.equal(Number(req.headers['content-length']), length);
      assert.equal(req.headers['content-type'], part ? 'application/octet-stream' : plan.contentType);
      if (part) assert.equal(url.searchParams.get('uploadId'), uploadId);
      const hash = createHash('md5');
      for await (const chunk of req) {
        hash.update(chunk);
        if (plan.bundle) received.push(chunk);
      }
      const checksumExpected = hash.digest('hex');
      if (plan.bundle) {
        plan.bundle[part ? part - 1 : 0] = Buffer.concat(received);
        plan.partHashes.set(part, checksumExpected);
      } else {
        assert.equal(checksumExpected, plan.partHashes.get(part), 'part must be the exact file slice');
      }
      requests.push({ pathname, part });
      const attempt = (puts.get(part) ?? 0) + 1;
      puts.set(part, attempt);
      active++;
      peak = Math.max(active, peak);
      try {
        // Hold the first responses until all three workers have sent bytes.
        if (plan.mode === 'recover' && attempt === 1) {
          if (active === 3) firstWindowReady();
          let timeout;
          try {
            await Promise.race([
              firstWindow,
              new Promise((_, reject) => {
                timeout = setTimeout(() => reject(new Error('multipart workers did not overlap')), 10_000);
              }),
            ]);
          } finally {
            clearTimeout(timeout);
          }
        } else {
          await delay(60);
        }
        if (plan.mode === 'recover' && part === 2 && attempt === 1) {
          req.socket.destroy();
          return;
        }
        if (plan.mode === 'recover' && part === 2 && attempt === 2) return json(res, 403);
        if (plan.mode === 'abort' && part === 2) return json(res, 400);
        if (plan.mode === 'exhaust' && part === 2) return json(res, 503);
        res.writeHead(200, { ETag: '"' + checksumExpected + '"' });
        res.end();
      } finally {
        active--;
      }
      return;
    }

    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = chunks.length ? JSON.parse(Buffer.concat(chunks)) : null;
    requests.push({ pathname, auth, body });
    if (pathname === '/oidc') {
      assert.equal(auth, 'bearer test-oidc-request');
      assert.equal(url.searchParams.get('audience'), 'cosmos-build');
      return json(res, 200, { value: 'github-assertion-' + (credentials + 1) });
    }
    if (pathname === '/exchange') {
      assert.deepEqual(body, { runId: '900', githubOidcToken: 'github-assertion-' + (credentials + 1) });
      return json(res, 200, { accessToken: 'fresh-credential-' + ++credentials });
    }

    assert.equal(req.method, 'POST');
    if (plan.reject === pathname) return json(res, 401);
    if (plan.forbid === pathname) return json(res, 403);
    if (plan.refreshAt.has(pathname) && auth === 'Bearer expired-credential') {
      return json(res, 401);
    }
    assert.match(auth, /^Bearer (expired-credential|fresh-credential-\d+)$/);
    if (pathname === basePath + '/events') return json(res, 200);
    if (pathname === basePath + '/sign-results') return json(res, 200);
    if (pathname === artifactPath || pathname === artifactPath + '/multipart') {
      if (plan.bundle) {
        plan.artifact = { length: body.byteSize };
        plan.partHashes = new Map();
      } else {
        const target = plan.target ?? 'apk';
        assert.deepEqual(body, {
          target, fileName: `app.${target}`, contentType: plan.contentType,
          byteSize: plan.artifact.length, sha256: checksum(plan.artifact),
        });
      }
      plan.metadata = body;
      const grant = { ...body, objectKey: `native/900/${body.target}/${body.fileName}`, status: plan.status ?? 'authorized' };
      if (grant.status !== 'authorized') return json(res, 200, grant);
      if (pathname.endsWith('/multipart')) {
        return json(res, 200, {
          ...grant, uploadId, partSize, partCount: Math.ceil(body.byteSize / partSize),
          expiresAt: '2099-01-01T00:00:00Z',
        });
      }
      const url = plan.mode === 'insecure' ? origin.replace('https:', 'http:') : origin;
      return json(res, 200, { ...grant, method: 'PUT', url: url + '/storage/legacy?signature=' + signedMarker,
        headers: { 'Content-Type': plan.contentType, 'Content-Length': String(body.byteSize) } });
    }
    if (pathname === artifactPath + '/apk/multipart/parts') {
      assert.equal(body.uploadId, uploadId);
      assert.ok(body.partNumber >= 1 && body.partNumber <= Math.ceil(plan.artifact.length / partSize));
      const length = Math.min(partSize, plan.artifact.length - (body.partNumber - 1) * partSize);
      const query = new URLSearchParams({ uploadId, partNumber: body.partNumber, signature: signedMarker });
      return json(res, 200, {
        method: 'PUT', partNumber: body.partNumber, byteSize: length, expiresAt: '2099-01-01T00:00:00Z',
        url: origin + '/storage/part?' + query,
        headers: {
          'Content-Type': 'application/octet-stream',
          'Content-Length': String(length + (plan.mode === 'bad-grant' && body.partNumber === 2 ? 1 : 0)),
        },
      });
    }
    if (pathname === artifactPath + '/apk/multipart/complete') {
      assert.equal(active, 0, 'complete must wait for every upload');
      assert.equal(body.uploadId, uploadId);
      if (plan.sessionOnly && body.fileName) {
        return json(res, 422, { status: 422, errors: [{ path: 'body.fileName', reason: 'unexpected property' }] });
      }
      assert.deepEqual(body, { ...(plan.sessionOnly ? {} : plan.metadata), uploadId, parts: body.parts });
      assert.deepEqual(body.parts, [...plan.partHashes].filter(([n]) => n > 0).sort(([left], [right]) => left - right)
        .map(([partNumber, hash]) => ({ partNumber, etag: '"' + hash + '"' })));
      const alreadyAssembled = assembled;
      assembled = true;
      return json(res, plan.mode === 'recover' && !alreadyAssembled ? 503 : 200);
    }
    if (pathname === artifactPath + '/apk/multipart/abort') {
      assert.equal(active, 0, 'abort must wait for outstanding PUTs');
      assert.deepEqual(body, { uploadId });
      return json(res, 200, { status: 'aborted' });
    }
    if (pathname === `${artifactPath}/${plan.metadata?.target}/complete`) {
      assert.equal(puts.get(0), 1);
      assert.deepEqual(body, { ...plan.metadata, status: 'authorized', objectKey: `native/900/${body.target}/${body.fileName}` });
      return json(res, 200);
    }
    assert.fail('unexpected request ' + pathname);
  }

  server.on('request', (req, res) => {
    serve(req, res).catch((error) => {
      errors.push(error);
      if (!res.headersSent) json(res, 500);
      else res.destroy();
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  origin = 'https://127.0.0.1:' + server.address().port;

  return {
    env: {
      ...process.env,
      GITHUB_ACTIONS: 'false',
      COSMOS_BUILD_RESOLVED_BASE_URL: '',
      COSMOS_BUILD_ARTIFACT_UPLOAD_URL: origin + '/internal',
      COSMOS_BUILD_CALLBACK_URL: origin + '/internal',
      COSMOS_BUILD_AUTH_EXCHANGE_URL: origin + '/exchange',
      COSMOS_BUILD_CREDENTIAL: 'expired-credential',
      COSMOS_BUILD_OIDC_TOKEN: 'stale-inherited-oidc',
      ACTIONS_ID_TOKEN_REQUEST_URL: origin + '/oidc?initial=1',
      ACTIONS_ID_TOKEN_REQUEST_TOKEN: 'test-oidc-request',
      BUILD_RUN_ID: '900',
      CURL_CA_BUNDLE: cert,
      NO_PROXY: '127.0.0.1',
    },
    reset(options) {
      plan = { refreshAt: new Set(), contentType: 'application/vnd.android.package-archive', ...options };
      if (plan.artifact) {
        plan.partHashes = new Map([[0, checksum(plan.artifact, 'md5')]]);
        for (let i = 0; i * partSize < plan.artifact.length; i++) {
          plan.partHashes.set(i + 1, checksum(plan.artifact.subarray(i * partSize, (i + 1) * partSize), 'md5'));
        }
      }
      requests = [];
      errors = [];
      credentials = active = peak = 0;
      puts = new Map();
      assembled = false;
      firstWindow = new Promise((resolve) => { firstWindowReady = resolve; });
    },
    result() {
      if (errors.length) throw errors[0];
      return { requests, credentials, puts, peak };
    },
    close() {
      return new Promise((resolve) => server.close(resolve));
    },
  };
}

async function main() {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'runall-upload-'));
  let server;
  try {
    server = await fixtureServer(directory);
    const spec = await buildSpec(directory);
    const sourceCommit = 'a'.repeat(40);
    await writeFile(path.join(directory, 'source-commit'), sourceCommit);
    const artifactPathOnDisk = path.join(directory, 'app.apk');
    const large = Buffer.concat([Buffer.alloc(partSize, 11), Buffer.alloc(partSize, 17), Buffer.alloc(57, 42)]);
    const small = Buffer.from('small signed APK');
    const upload = async (options) => {
      await writeFile(artifactPathOnDisk, options.artifact);
      server.reset(options);
      const result = await invoke('upload-artifacts', ['--spec', spec, '--artifact', artifactPathOnDisk, '--target', 'apk', '--raw'], server.env);
      return { ...result, ...server.result() };
    };
    const complete = artifactPath + '/apk/multipart/complete';
    const abort = artifactPath + '/apk/multipart/abort';
    const events = basePath + '/events';
    const calls = (result, pathname) => result.requests.filter((request) => request.pathname === pathname);

    let result = await upload({ artifact: large, mode: 'recover', refreshAt: new Set([complete]) });
    assert.equal(result.code, 0, result.log);
    assert.deepEqual([...result.puts.entries()].sort(), [[1, 1], [2, 3], [3, 1]]);
    assert.equal(result.peak, 3, 'upload must use three parallel workers');
    assert.equal(calls(result, complete).length, 3, 'expired token plus ambiguous assembly should retry the same manifest');
    assert.deepEqual(calls(result, complete).map(({ body }) => body), Array(3).fill(calls(result, complete)[0].body));
    assert.equal(calls(result, abort).length, 0);
    assert.equal(result.credentials, 1);

    for (const [mode, expectedAttempts] of [['abort', 1], ['exhaust', 4], ['bad-grant', undefined]]) {
      result = await upload({ artifact: large, mode, refreshAt: new Set([abort]) });
      assert.notEqual(result.code, 0, mode + '\n' + result.log);
      assert.equal(result.puts.get(2), expectedAttempts);
      assert.equal(calls(result, complete).length, 0);
      assert.deepEqual(calls(result, abort).map(({ auth }) => auth), ['Bearer expired-credential', 'Bearer fresh-credential-1']);
    }

    result = await upload({ artifact: small, refreshAt: new Set([artifactPath + '/apk/complete']) });
    assert.equal(result.code, 0, result.log);
    assert.deepEqual([...result.puts.entries()], [[0, 1]]);
    assert.equal(calls(result, artifactPath + '/multipart').length, 0);
    assert.equal(result.credentials, 1);

    result = await upload({ artifact: small, mode: 'insecure' });
    assert.notEqual(result.code, 0);
    assert.equal(result.puts.size, 0);

    for (const status of ['verifying', 'rejected']) {
      result = await upload({ artifact: large, status });
      assert.equal(result.code === 0, status === 'verifying', result.log);
      assert.equal(result.puts.size, 0);
      assert.equal(calls(result, abort).length, 0);
    }

    for (const target of ['apk', 'aab', 'ipa']) {
      const fileName = `app.${target}`;
      const file = path.join(directory, fileName);
      const raw = target === 'apk' ? large : small;
      const certSha256 = 'ab'.repeat(32);
      const args = ['--spec', spec, '--artifact', file, '--target', target];
      const contentType = target === 'apk' ? 'application/vnd.android.package-archive' : 'application/octet-stream';
      await writeFile(file, small);
      server.reset({ target, artifact: small, contentType });
      result = await invoke('upload-artifacts', args, server.env);
      assert.notEqual(result.code, 0, 'missing receipt must not silently enable raw mode');
      assert.equal(server.result().requests.length, 0);
      result = await invoke('upload-artifacts', [...args, '--raw'], server.env);
      assert.equal(result.code, 0, result.log);
      assert.equal(calls(server.result(), `${artifactPath}/${target}/complete`).length, 1);
      await writeFile(file, raw);
      const bundle = [];
      server.reset({ bundle, contentType: 'application/zip', sessionOnly: target === 'apk' });
      const sign = await invoke('/bin/bash', ['-c',
        'source "$1"; report_sign_result "$2" com.example.native 1.0.0 1 "$3" "$4"',
        'sign', path.join(scripts, 'lib/common.sh'), target, certSha256, file], server.env);
      assert.equal(sign.code, 0, sign.log);
      const receipt = calls(server.result(), basePath + '/sign-results')[0].body;
      assert.deepEqual(receipt, { target, packageName: 'com.example.native', versionName: '1.0.0',
        versionCode: 1, certSha256, byteSize: raw.length, sha256: checksum(raw) });
      result = await invoke('upload-artifacts', args, server.env);
      const outcome = server.result();
      assert.equal(result.code, 0, result.log);
      const bytes = Buffer.concat(bundle);
      const endpoint = target === 'apk' ? artifactPath + '/multipart' : artifactPath;
      const metadata = { target, fileName: fileName + '.zip', contentType: 'application/zip',
        byteSize: bytes.length, sha256: checksum(bytes) };
      assert.deepEqual(calls(outcome, endpoint)[0].body, metadata);
      if (target === 'apk') {
        const completions = calls(outcome, complete);
        assert.equal(completions.length, 2);
        assert.deepEqual(completions[0].body, { ...metadata, ...completions[1].body });
      } else {
        assert.equal(calls(outcome, `${artifactPath}/${target}/complete`).length, 1);
      }
      const zip = file + '.zip';
      await writeFile(zip, bytes);
      assert.equal(execFileSync('unzip', ['-Z1', zip], { encoding: 'utf8' }), `manifest.yml\n${fileName}\n`);
      assert.deepEqual(execFileSync('unzip', ['-p', zip, fileName], { maxBuffer: raw.length + 1024 }), raw);
      const manifest = JSON.parse(execFileSync('unzip', ['-p', zip, 'manifest.yml']));
      assert.ok(Number.isFinite(Date.parse(manifest.createdAt)));
      assert.deepEqual(manifest, { schemaVersion: 1, sourceCommit, platform: target === 'ipa' ? 'ios' : 'android',
        packageName: receipt.packageName, versionName: receipt.versionName, buildNumber: '1',
        buildRunId: '900', createdAt: manifest.createdAt, artifacts: [{ target, path: fileName, fileName,
          contentType,
          byteSize: raw.length, sha256: receipt.sha256, signing: { certSha256 } }] });
      server.reset({});
      result = await invoke('upload-artifacts', [...args, '--file-name', `../${fileName}`], server.env);
      assert.notEqual(result.code, 0);
      result = await invoke('upload-artifacts', [...args, '--file-name', `a..b.${target}`], server.env);
      assert.notEqual(result.code, 0);
      result = await invoke('upload-artifacts', [...args, '--file-name', `${'a'.repeat(248)}.${target}`], server.env);
      assert.notEqual(result.code, 0);
      await writeFile(file, 'changed');
      result = await invoke('upload-artifacts', args, server.env);
      assert.notEqual(result.code, 0);
      assert.equal(server.result().requests.length, 0);
    }

    const mercuryFilePattern = /^[A-Za-z0-9._-]{1,255}$/;
    for (const [target, diskName, platform] of [
      ['apk', 'app-release.apk', 'android'],
      ['aab', 'app-release.aab', 'android'],
      ['ipa', 'Runner.ipa', 'ios'],
    ]) {
      const appSpec = await buildSpec(directory, (fixture) => {
        fixture.platform = platform;
        fixture.targets = [target];
        fixture.appCode = 'vividprint';
        fixture.buildInput.app.versionName = '0.0.2';
      }, `spec-${target}-appcode.json`);
      const file = path.join(directory, diskName);
      const raw = Buffer.from(`signed-${target}-vividprint`);
      const certSha256 = 'cd'.repeat(32);
      const contentType = target === 'apk' ? 'application/vnd.android.package-archive' : 'application/octet-stream';
      const expectedInner = `vividprint-0.0.2.${target}`;
      const expectedArchive = `${expectedInner}.zip`;
      assert.match(expectedArchive, mercuryFilePattern);
      assert.ok(!expectedArchive.includes('..'));
      await writeFile(file, raw);
      const bundle = [];
      server.reset({ bundle, contentType: 'application/zip' });
      const sign = await invoke('/bin/bash', ['-c',
        'source "$1"; report_sign_result "$2" com.example.native 0.0.2 1 "$3" "$4"',
        'sign', path.join(scripts, 'lib/common.sh'), target, certSha256, file], server.env);
      assert.equal(sign.code, 0, sign.log);
      const receipt = calls(server.result(), basePath + '/sign-results')[0].body;
      result = await invoke('upload-artifacts', ['--spec', appSpec, '--artifact', file, '--target', target], server.env);
      const outcome = server.result();
      assert.equal(result.code, 0, result.log);
      const bytes = Buffer.concat(bundle);
      const metadata = { target, fileName: expectedArchive, contentType: 'application/zip',
        byteSize: bytes.length, sha256: checksum(bytes) };
      assert.deepEqual(calls(outcome, artifactPath)[0].body, metadata);
      assert.equal(calls(outcome, `${artifactPath}/${target}/complete`).length, 1);
      const zip = path.join(directory, expectedArchive);
      await writeFile(zip, bytes);
      assert.equal(execFileSync('unzip', ['-Z1', zip], { encoding: 'utf8' }), `manifest.yml\n${expectedInner}\n`);
      assert.deepEqual(execFileSync('unzip', ['-p', zip, expectedInner], { maxBuffer: raw.length + 1024 }), raw);
      const manifest = JSON.parse(execFileSync('unzip', ['-p', zip, 'manifest.yml']));
      assert.ok(Number.isFinite(Date.parse(manifest.createdAt)));
      assert.deepEqual(manifest, { schemaVersion: 1, sourceCommit, platform,
        packageName: receipt.packageName, versionName: '0.0.2', buildNumber: '1',
        buildRunId: '900', createdAt: manifest.createdAt, artifacts: [{ target, path: expectedInner,
          fileName: expectedInner, contentType, byteSize: raw.length, sha256: receipt.sha256,
          signing: { certSha256 } }] });
    }

    const sanitizedCases = [
      {
        name: 'sanitized-slug',
        mutate: (f) => { f.appCode = ' ../Vivid Print..Pro/ '; f.buildInput.app.versionName = '0.0.2+9'; },
        versionName: '0.0.2+9',
        expectedInner: 'vivid-print.pro-0.0.2-9.apk',
      },
      {
        name: 'long-appcode',
        mutate: (f) => { f.appCode = 'A'.repeat(280); f.buildInput.app.versionName = '1.2.3'; },
        versionName: '1.2.3',
        expectedInner: `${'a'.repeat(241)}-1.2.3.apk`,
      },
      {
        name: 'unsanitizable-fallback',
        mutate: (f) => { f.appCode = '!!!...'; f.buildInput.app.versionName = '1.2.3'; },
        versionName: '1.2.3',
        expectedInner: 'app-release.apk',
      },
      {
        name: 'appkey-fallback',
        mutate: (f) => { f.appKey = 'Label_Studio'; f.buildInput.app.versionName = '2.0.0'; },
        versionName: '2.0.0',
        expectedInner: 'label_studio-2.0.0.apk',
      },
    ];
    for (const testCase of sanitizedCases) {
      const caseSpec = await buildSpec(directory, testCase.mutate, `spec-${testCase.name}.json`);
      const file = path.join(directory, 'app-release.apk');
      const raw = Buffer.from(`signed-${testCase.name}`);
      const certSha256 = 'ef'.repeat(32);
      await writeFile(file, raw);
      const bundle = [];
      server.reset({ bundle, contentType: 'application/zip' });
      const sign = await invoke('/bin/bash', ['-c',
        'source "$1"; report_sign_result apk com.example.native "$2" 1 "$3" "$4"',
        'sign', path.join(scripts, 'lib/common.sh'), testCase.versionName, certSha256, file], server.env);
      assert.equal(sign.code, 0, sign.log);
      result = await invoke('upload-artifacts', ['--spec', caseSpec, '--artifact', file, '--target', 'apk'], server.env);
      const outcome = server.result();
      assert.equal(result.code, 0, result.log);
      const uploadedName = calls(outcome, artifactPath)[0].body.fileName;
      assert.equal(uploadedName, `${testCase.expectedInner}.zip`, testCase.name);
      assert.match(uploadedName, mercuryFilePattern);
      assert.ok(!uploadedName.includes('..'));
      const zip = path.join(directory, `${testCase.name}.zip`);
      await writeFile(zip, Buffer.concat(bundle));
      assert.equal(execFileSync('unzip', ['-Z1', zip], { encoding: 'utf8' }), `manifest.yml\n${testCase.expectedInner}\n`);
      const manifest = JSON.parse(execFileSync('unzip', ['-p', zip, 'manifest.yml']));
      assert.equal(manifest.artifacts[0].path, testCase.expectedInner);
      assert.equal(manifest.artifacts[0].fileName, testCase.expectedInner);
      assert.equal(manifest.artifacts[0].sha256, checksum(raw));
    }

    const overrideSpec = await buildSpec(directory, (f) => {
      f.appCode = 'vividprint';
      f.buildInput.app.versionName = '0.0.2';
    }, 'spec-override.json');
    const overrideFile = path.join(directory, 'app-release.apk');
    const overrideRaw = Buffer.from('signed-override-apk');
    await writeFile(overrideFile, overrideRaw);
    const overrideBundle = [];
    server.reset({ bundle: overrideBundle, contentType: 'application/zip' });
    const overrideSign = await invoke('/bin/bash', ['-c',
      'source "$1"; report_sign_result apk com.example.native 0.0.2 1 "$2" "$3"',
      'sign', path.join(scripts, 'lib/common.sh'), 'ab'.repeat(32), overrideFile], server.env);
    assert.equal(overrideSign.code, 0, overrideSign.log);
    result = await invoke('upload-artifacts', ['--spec', overrideSpec, '--artifact', overrideFile, '--target', 'apk', '--file-name', 'custom-override.apk'], server.env);
    assert.equal(result.code, 0, result.log);
    assert.equal(calls(server.result(), artifactPath)[0].body.fileName, 'custom-override.apk.zip');

    for (const status of ['succeeded', 'failed']) {
      server.reset({ refreshAt: new Set([events]) });
      result = await invoke('report-result', ['--phase', 'finalize', '--status', status, '--run-id', '900'], server.env);
      assert.equal(result.code, 0, result.log);
      const callbacks = calls(server.result(), events);
      assert.deepEqual(callbacks.map(({ auth }) => auth), ['Bearer expired-credential', 'Bearer fresh-credential-1']);
      assert.deepEqual(callbacks.map(({ body }) => body.status), [status, status]);
    }
    for (const [options, expectedRequests, exchanges] of [[{ reject: events }, 2, 1], [{ forbid: events }, 1, 0]]) {
      server.reset(options);
      result = await invoke('report-result', ['--phase', 'finalize', '--status', 'failed'], server.env);
      assert.notEqual(result.code, 0, result.log);
      const outcome = server.result();
      assert.equal(calls(outcome, events).length, expectedRequests);
      assert.equal(outcome.credentials, exchanges);
    }
    console.log('artifact upload contracts passed: legacy PUT, multipart retry and abort, and finalize OIDC refresh');
  } finally {
    if (server) await server.close();
    await rm(directory, { recursive: true, force: true });
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
