// 转译真实 ArkTS VaultDelta，覆盖完整快照增量合并与不安全回退边界。
// Run: node scripts/test-vault-delta.cjs [path-to-typescript]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const { test } = require('node:test');
const sdkRoot = process.env.DEVECO_CLI_CLT_PATH || process.env.DEVECO_CLI_STUDIO_PATH;
const tsPath = process.argv[2] || process.env.HOMOWARDEN_TYPESCRIPT ||
  (sdkRoot && path.join(sdkRoot, 'sdk/default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'));
assert.ok(tsPath, '请提供 TypeScript 模块路径或配置 DevEco CLI SDK 环境变量');
const ts = require(tsPath);
const root = path.resolve(__dirname, '../entry/src/main/ets');

/** 转译加载真实 ArkTS 类，保持测试只依赖 Node 与 DevEco 自带 TypeScript。 */
function load(name) {
  const filename = path.join(root, name + '.ets');
  const module = { exports: {} };
  const output = ts.transpileModule(fs.readFileSync(filename, 'utf8'), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const requireFake = dependency => {
    assert.ok(dependency.startsWith('.'), `Unexpected dependency: ${dependency}`);
    return load(path.relative(root, path.resolve(path.dirname(filename), dependency)));
  };
  vm.runInThisContext(`(function(require,module,exports){${output}\n})`, { filename })(
    requireFake, module, module.exports);
  return module.exports;
}

const { VaultDelta } = load('utils/VaultDelta');
const cipher = (id, extra = {}) => ({ id, type: 1, name: `name-${id}`, favorite: false, edit: true,
  folderId: null, organizationId: null, creationDate: '2026-01-01', revisionDate: '2026-02-02',
  deletedDate: null, notes: null, login: { username: `user-${id}`, password: `encrypted-${id}`,
    passwordRevisionDate: null, totp: null, uris: [] }, card: null, identity: null, secureNote: null,
  reprompt: 0, ...extra });
const snapshot = (ciphers = [], extra = {}) => ({ ciphers, folders: [], ...extra });
const capture = value => VaultDelta.capture(value);

test('5000 条完整快照只输出变化个人项并识别删除', () => {
  const before = Array.from({ length: 5000 }, (_, i) => cipher(`item-${i}`));
  const after = before.map(item => structuredClone(item));
  after[124].name = 'renamed';
  after[124].revisionDate = before[124].revisionDate;
  after.push(cipher('new-item'));
  after.splice(4999, 1);
  const plan = capture(snapshot(after)).diff(capture(snapshot(before)));
  assert.equal(plan.upserts.length, 2);
  assert.deepEqual(plan.upserts.map(item => item.id), ['item-124', 'new-item']);
  assert.deepEqual(plan.removedIds, ['item-4999']);
  assert.equal(plan.unchangedIds.size, 4998);
  assert.equal(plan.foldersChanged, false);
});

test('完整条目序列化比较权限和 revisionDate', () => {
  const before = cipher('same');
  const permissionChanged = { ...before, permissions: { delete: true } };
  assert.deepEqual(capture(snapshot([permissionChanged])).diff(capture(snapshot([before]))).upserts,
    [permissionChanged]);
  const revisionChanged = { ...before, revisionDate: '2026-02-03' };
  assert.deepEqual(capture(snapshot([revisionChanged])).diff(capture(snapshot([before]))).upserts,
    [revisionChanged]);
});

test('同 revisionDate 的重命名仍被发现，且捕获不改写输入', () => {
  const before = cipher('rename');
  const renamed = { ...before, name: 'changed', revisionDate: before.revisionDate };
  const input = snapshot([renamed]);
  const original = JSON.stringify(input);
  const plan = capture(input).diff(capture(snapshot([before])));
  assert.equal(plan.upserts[0], renamed);
  assert.equal(JSON.stringify(input), original);
});

test('重复 ID 直接拒绝，缺少完整条目或文件夹时回退全量', () => {
  assert.throws(() => capture(snapshot([cipher('duplicate'), cipher('duplicate')])),
    /vault_sync_response_invalid/);
  assert.equal(capture({ ciphers: [cipher('x')] }).diff(capture(snapshot([cipher('x')]))), null);
  assert.equal(capture({ folders: [] }).diff(capture(snapshot([]))), null);
});

test('组织条目任何变化、增加删除或个人组织切换都回退全量', () => {
  const org = cipher('org-item', { organizationId: 'org-a', key: 'wrapped-key', permissions: { delete: false } });
  const changed = { ...org, name: 'changed' };
  assert.equal(capture(snapshot([changed])).diff(capture(snapshot([org]))), null);
  assert.equal(capture(snapshot([])).diff(capture(snapshot([org]))), null);
  assert.equal(capture(snapshot([cipher('org-item')])).diff(capture(snapshot([org]))), null);
  assert.equal(capture(snapshot([org, cipher('new-org', { organizationId: 'org-a' })]))
    .diff(capture(snapshot([org]))), null);
});

test('组织密钥、成员、集合、策略及账户解密身份变化回退全量', () => {
  const base = snapshot([cipher('personal')], { profile: { id: 'user-a', email: 'a@example.test',
    organizationsNew: [{ id: 'org-a', key: 'wrapped-a', status: 2 }] }, collections: [], policies: [],
    policiesNew: [], userDecryption: { hasMasterPassword: true,
      masterPasswordUnlock: { masterKeyWrappedUserKey: 'wrapped-user' } } });
  const changes = [
    { profile: { ...base.profile, id: 'user-b' } },
    { profile: { ...base.profile, organizationsNew: [{ id: 'org-a', key: 'wrapped-b', status: 2 }] } },
    { collections: [{ id: 'collection', organizationId: 'org-a', name: 'wrapped-name' }] },
    { policies: [{ id: 'policy', enabled: true }] },
    { userDecryption: { hasMasterPassword: false } }
  ];
  for (const change of changes) {
    const next = { ...base, ...change };
    assert.equal(capture(next).diff(capture(base)), null);
  }
  const dateOnly = { ...base, profile: { ...base.profile, lastLoginDate: 'later', revisionDate: 'later' } };
  assert.ok(capture(dateOnly).diff(capture(base)), '账户日期变化不应阻止安全个人差异');
});

test('文件夹仅标记独立变化，不影响个人条目差异', () => {
  const before = snapshot([cipher('same')], { folders: [{ id: 'folder', name: 'wrapped-old' }] });
  const next = snapshot([cipher('same')], { folders: [{ id: 'folder', name: 'wrapped-new' }] });
  const plan = capture(next).diff(capture(before));
  assert.deepEqual(plan.upserts, []);
  assert.deepEqual(plan.removedIds, []);
  assert.equal(plan.foldersChanged, true);
});

const sha256 = async text => crypto.createHash('sha256').update(text, 'utf8').digest('base64');

test('摘要索引序列化往返后可作基线，索引不包含原始密文或上下文', async () => {
  const base = snapshot([cipher('persisted')], { profile: { id: 'user-a', key: 'wrapped-profile' },
    folders: [{ id: 'folder', name: 'wrapped-folder' }] });
  const live = capture(base);
  const index = await live.buildIndex(sha256);
  const serialized = JSON.stringify({ version: 1, index });
  assert.ok(!serialized.includes('encrypted-persisted'));
  assert.ok(!serialized.includes('wrapped-profile'));
  assert.ok(!serialized.includes('wrapped-folder'));
  const restored = VaultDelta.restore(JSON.parse(serialized).index);
  assert.ok(restored);
  const next = snapshot([{ ...cipher('persisted'), name: 'new name' }], { profile: base.profile,
    folders: base.folders });
  const nextLive = capture(next);
  await nextLive.buildIndex(sha256);
  const plan = nextLive.diff(restored);
  assert.deepEqual(plan.upserts.map(item => item.id), ['persisted']);
  assert.deepEqual(plan.removedIds, []);
});

test('摘要索引拒绝结构损坏、额外字段、重复 ID 和无效 SHA256 Base64', async () => {
  const index = await capture(snapshot([cipher('valid')])).buildIndex(sha256);
  assert.equal(VaultDelta.restore(null), null);
  assert.equal(VaultDelta.restore({ ...index, unexpected: true }), null);
  assert.equal(VaultDelta.restore({ ...index, ciphers: [...index.ciphers,
    { ...index.ciphers[0] }] }), null);
  assert.equal(VaultDelta.restore({ ...index, contextDigest: 'not-a-digest' }), null);
  assert.equal(VaultDelta.restore({ ...index, ciphers: [{ ...index.ciphers[0], organization: 1 }] }), null);
});

test('摘要模式支持 5000 条快照的个人新增删除，序列化索引小于 750KB', async () => {
  const before = Array.from({ length: 5000 }, (_, i) => cipher(`item-${i}`));
  const after = before.map(item => structuredClone(item));
  after[124].name = 'renamed';
  after.push(cipher('new-item'));
  after.splice(4999, 1);
  const beforeIndex = await capture(snapshot(before)).buildIndex(sha256);
  const restored = VaultDelta.restore(JSON.parse(JSON.stringify(beforeIndex)));
  assert.ok(restored);
  const current = capture(snapshot(after));
  await current.buildIndex(sha256);
  const plan = current.diff(restored);
  assert.deepEqual(plan.upserts.map(item => item.id), ['item-124', 'new-item']);
  assert.deepEqual(plan.removedIds, ['item-4999']);
  assert.equal(plan.unchangedIds.size, 4998);
  assert.ok(Buffer.byteLength(JSON.stringify(beforeIndex), 'utf8') < 750 * 1024);
});

test('摘要模式捕捉同 revisionDate 内容变化并对组织变化回退全量', async () => {
  const original = cipher('same-time');
  const baseline = VaultDelta.restore(await capture(snapshot([original])).buildIndex(sha256));
  const renamed = { ...original, name: 'renamed', revisionDate: original.revisionDate };
  const current = capture(snapshot([renamed]));
  await current.buildIndex(sha256);
  assert.deepEqual(current.diff(baseline).upserts, [renamed]);

  const org = cipher('org', { organizationId: 'org-a', key: 'wrapped-a' });
  const orgBaseline = VaultDelta.restore(await capture(snapshot([org])).buildIndex(sha256));
  const orgChanged = capture(snapshot([{ ...org, key: 'wrapped-b' }]));
  await orgChanged.buildIndex(sha256);
  assert.equal(orgChanged.diff(orgBaseline), null);
  const switched = capture(snapshot([cipher('org')]));
  await switched.buildIndex(sha256);
  assert.equal(switched.diff(orgBaseline), null);
});
