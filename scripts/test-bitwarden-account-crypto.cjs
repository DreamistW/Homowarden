// Synthetic COSE fixtures for the Bitwarden V2 account response compatibility regression.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT || path.join(
  process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH,
  'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
const root = path.resolve(__dirname, '../entry/src/main/ets');
const cborFile = path.join(root, 'utils/BitwardenCbor.ets');

function load(filename, mocks = {}) {
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {} };
  const requireFake = dependency => {
    if (mocks[dependency]) return mocks[dependency];
    if (dependency === '@kit.ArkTS') return { util: { Base64Helper: class {
      decodeSync(value) { return Uint8Array.from(Buffer.from(value, 'base64')); }
      encodeToStringSync(value) { return Buffer.from(value).toString('base64'); }
    }, TextEncoder: class { encodeInto(value) { return Uint8Array.from(Buffer.from(value, 'utf8')); } },
    TextDecoder: class { decodeToString(value) { return Buffer.from(value).toString('utf8'); } } } };
    if (!dependency.startsWith('.')) throw new Error(`Unexpected dependency ${dependency}`);
    return load(path.resolve(path.dirname(filename), dependency + '.ets'), mocks);
  };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    requireFake, module, module.exports);
  return module.exports;
}

const { BitwardenCbor } = load(cborFile);
const b64 = value => Buffer.from(value).toString('base64');
const keyId = Uint8Array.from({ length: 16 }, (_, index) => index + 1);
const publicKey = new Uint8Array(1312).fill(9);
const privateKey = new Uint8Array(32).fill(4);
const publicDer = Uint8Array.from([0x30, 0x01, 0x02]);
const wrappedPrivate = `7.${Buffer.from([8]).toString('base64')}`;

function fixture(options = {}) {
  const coseAlgorithm = options.coseAlgorithm ?? -48;
  const headerAlgorithm = options.headerAlgorithm ?? -48;
  const verifying = new Map([[1, 7], [2, keyId], [3, coseAlgorithm], [4, [2]], [-1, publicKey]]);
  const wrappedSigning = new Map([[1, 7], [2, keyId], [3, -48], [-1, publicKey], [-2, privateKey]]);
  const signed = (namespace, payload) => {
    const protectedBytes = BitwardenCbor.encode(new Map([[1, headerAlgorithm], [3, 60], [4, keyId], [-80000, namespace]]));
    return b64(BitwardenCbor.encode([protectedBytes, new Map(), payload, new Uint8Array(2420)]));
  };
  const accountKeys = {
    publicKeyEncryptionKeyPair: {
      wrappedPrivateKey: wrappedPrivate, publicKey: b64(publicDer),
      signedPublicKey: signed(1, BitwardenCbor.encode(new Map([
        ['algorithm', 0], ['contentFormat', 0], ['publicKey', publicDer]
      ])))
    },
    signatureKeyPair: {
      wrappedSigningKey: 'wrapped-signing', verifyingKey: b64(BitwardenCbor.encode(verifying)),
      ...(options.signatureAlgorithm === undefined ? {} : { signatureAlgorithm: options.signatureAlgorithm })
    },
    securityState: { securityState: signed(2, BitwardenCbor.encode(new Map([['version', 2]]))), securityVersion: 2 }
  };
  const opened = new Map([
    ['wrapped-signing', BitwardenCbor.encode(wrappedSigning)],
    [wrappedPrivate, Uint8Array.from([0x30, ...new Uint8Array(31).fill(2)])]
  ]);
  const systemCrypto = { async mldsa44Verify() { return true; } };
  const cose = { XAES_GCM: -70010, decodeBase64: value => Uint8Array.from(Buffer.from(value, 'base64')),
    encodeBase64: b64, equal: (left, right) => Buffer.from(left).equals(Buffer.from(right)),
    async openString(value) { assert.ok(opened.has(value), `unexpected wrapped value ${value}`); return opened.get(value); } };
  const crypto = load(path.join(root, 'utils/BitwardenAccountCrypto.ets'), {
    './BitwardenSystemCrypto': { BitwardenSystemCrypto: systemCrypto },
    './CryptoUtil': { CryptoUtil: {} },
    './BitwardenCose': { BitwardenCose: cose }
  }).BitwardenAccountCrypto;
  return { accountKeys, crypto, cose };
}

async function run() {
  const cloud = fixture();
  assert.equal(await cloud.crypto.verifyAccountKeys(cloud.accountKeys, {} ).then(state => state.securityVersion), 2,
    'cloud response without signatureAlgorithm is authenticated by its COSE keys and signatures');

  const vaultwarden = fixture({ signatureAlgorithm: 'MLDSA44' });
  assert.equal((await vaultwarden.crypto.verifyAccountKeys(vaultwarden.accountKeys, {})).securityVersion, 2,
    'Vaultwarden response with the optional algorithm field remains supported');

  const badKeyAlgorithm = fixture({ coseAlgorithm: -8 });
  await assert.rejects(badKeyAlgorithm.crypto.verifyAccountKeys(badKeyAlgorithm.accountKeys, {}),
    /Unsupported account verifying key/);
  const badSign1Algorithm = fixture({ headerAlgorithm: -8 });
  await assert.rejects(badSign1Algorithm.crypto.verifyAccountKeys(badSign1Algorithm.accountKeys, {}),
    /Invalid signed account object headers/);

  const response = { access_token: 'access', refresh_token: 'refresh', expires_in: 3600,
    userDecryptionOptions: { masterPasswordUnlock: { kdf: { kdfType: 0, iterations: 100000 }, salt: 'user@example.invalid',
      masterKeyWrappedUserKey: `7.${Buffer.from([1]).toString('base64')}` } }, accountKeys: cloud.accountKeys };
  const { LoginResponseUtil } = load(path.join(root, 'utils/LoginResponseUtil.ets'));
  assert.equal(LoginResponseUtil.normalize(response, {}, 'user@example.invalid').accountKeys, cloud.accountKeys,
    'login response preflight allows a cloud V2 account without the redundant field');
  response.accountKeys = vaultwarden.accountKeys;
  assert.equal(LoginResponseUtil.normalize(response, {}, 'user@example.invalid').accountKeys, vaultwarden.accountKeys,
    'login response preflight preserves Vaultwarden account metadata');
  console.log('PASS: cloud and Vaultwarden V2 account responses; COSE key and Sign1 algorithm enforcement');
}

run().catch(error => { console.error(error); process.exitCode = 1; });
