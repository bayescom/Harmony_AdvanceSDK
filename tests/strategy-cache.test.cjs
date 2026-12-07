const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const { compileFunction } = require('node:vm');
const ts = require(process.env.ADVANCE_TYPESCRIPT_PATH ||
  '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript');
const advance = path.resolve(__dirname, '../advancesdk/src/main/ets/bayes/advance');
const flush = () => new Promise(setImmediate);

function load(name, imports = {}) {
  const filename = path.join(advance, name + '.ets');
  const module = { exports: {} };
  const compiled = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    fileName: filename.replace(/\.ets$/, '.ts'),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  });
  compileFunction(compiled.outputText, ['require', 'module', 'exports'], { filename })(
    (id) => { assert.ok(id in imports, `Unexpected import: ${id}`); return imports[id]; },
    module, module.exports);
  return module.exports;
}

const define = load('define/AdvanceDefine');
const models = load('model/AdvanceNetModel', { '../define/AdvanceDefine': define });
const errors = load('define/AdvanceError');
const constants = load('define/AdvanceConstant');

function policy(id, setting = {}) {
  return models.AdvanceStrategyModel.fromJson({
    code: 200,
    reqid: id,
    abtag: id,
    suppliers: [{ id: '3', priority: 1, imptk: ['https://example.org/?data=' + 'x'.repeat(10000)] }],
    setting: { enable_strategy_cache: 1, parallel_group: [[1]], ...setting }
  });
}

function fixture(t) {
  const cacheDir = fs.mkdtempSync(path.join(os.tmpdir(), 'advance-strategy-'));
  t.after(() => fs.rmSync(cacheDir, { recursive: true, force: true }));

  const fileSystem = {
    OpenMode: { WRITE_ONLY: fs.constants.O_WRONLY, CREATE: fs.constants.O_CREAT, TRUNC: fs.constants.O_TRUNC },
    accessSync: fs.existsSync,
    readTextSync: (file) => fs.readFileSync(file, 'utf8'),
    openSync: (file, mode) => ({ fd: fs.openSync(file, mode) }),
    writeSync: (fd, contents) => fs.writeSync(fd, Buffer.from(contents)),
    closeSync: (file) => fs.closeSync(file.fd),
    renameSync: fs.renameSync,
    unlinkSync: fs.unlinkSync
  };
  const clock = { now: 1000 };
  const setting = { appId: 'app' };
  const log = { BYLog: { printE() {}, error() {} } };
  const time = { systemDateTime: { getTime: () => clock.now } };
  const advanceSetting = { AdvanceSetting: { get: () => setting } };
  const byUtil = { BYUtil: { getReqID: () => 'current-request' } };
  const fileApi = { default: fileSystem };
  const cacheImports = {
    '@ohos.file.fs': fileApi,
    '@kit.ArkTS': { util: { TextEncoder: { create: () => ({ encodeInto: (s) => new TextEncoder().encode(s) }) },
      generateRandomUUID: randomUUID } },
    '@kit.BasicServicesKit': time,
    '../config/AdvanceSetting': advanceSetting,
    '../model/AdvanceNetModel': models,
    '../../basic/BYApp': { BYApp: { getApplicationContext: () => ({ cacheDir }) } },
    '../../basic/BYLog': log,
    '../../basic/cache/BYPreferencesUtil': {},
    '../../basic/util/BYFileUtil': load('../basic/util/BYFileUtil', { '@ohos.file.fs': fileApi, '../BYLog': log })
  };
  const { AdvConfigCacheManager: cache } = load('cache/AdvConfigCacheManager', cacheImports);
  const requests = [];
  const rewardRequests = [];
  const materialReports = [];
  let materialResponse = { code: 1 };
  const network = { default: { shared: () => ({
    getStrategy: (req) => new Promise((resolve, reject) => requests.push({ req, resolve, reject })),
    verifyServerSideRewardedURL: async (url, parameters) => {
      rewardRequests.push({ url, parameters });
      return { code: 1 };
    },
    reportMaterialInspection: async (parameters) => {
      materialReports.push(parameters);
      return materialResponse;
    }
  }) } };
  let bundleInfo = Promise.resolve({ versionName: '1.0' });
  const strategyRequest = load('net/AdvanceStrategyRequest', {
    './AdvanceNetwork': network,
    '@ohos.bundle.bundleManager': { default: { getBundleInfoForSelf: () => bundleInfo, BundleFlag: {} } },
    '@kit.BasicServicesKit': time,
    '../../basic/BYLog': log,
    '../../basic/BYUtil': byUtil,
    '../config/AdvanceSetting': advanceSetting,
    '../core/AdvanceDeviceManager': { AdvanceDeviceManager: { getEncryptedDeviceInfo: async () => '' } },
    '../model/AdvanceNetModel': models,
    '../define/AdvanceError': errors,
    '../define/AdvanceConstant': constants,
    '../core/adn/AdvanceADNManager': {},
    '../core/adn/AdvanceAdapterRepository': { AdvanceAdapterRepository: { allDescriptors: () => [] } }
  });
  const { AdvanceAdBase } = load('core/AdvanceAdBase', {
    '../../basic/BYLog': log,
    '../config/AdvanceSetting': advanceSetting,
    '../define/AdvanceConstant': constants,
    '../define/AdvanceError': errors,
    '../model/AdvanceNetModel': models,
    '../net/AdvanceStrategyRequest': strategyRequest,
    '@kit.ArkTS': {},
    '../net/AdvanceNetwork': network,
    './AdvanceUtil': {},
    '../../basic/BYConstant': {},
    '../define/AdvanceDefine': define,
    '../model/AdvanceAdInfo': load('model/AdvanceAdInfo'),
    './adn/AdvanceADNManager': {},
    './autoLoad/AdvAutoLoadManager': {},
    '@kit.BasicServicesKit': time,
    '@kit.ArkUI': {},
    '../../basic/BYUtil': byUtil,
    '../cache/AdvanceAdCacheManager': {},
    '../../../../../../Index': {},
    '../utils/AdvFrequencyControlManager': { AdvFrequencyControlManager: { consumeRequestQuotaForAdspotId() {} } },
    '../utils/MaterialInspection/AdvMaterialCaptureManager': {},
    '../cache/AdvConfigCacheManager': { AdvConfigCacheManager: cache }
  });
  class TestAd extends AdvanceAdBase {
    results = [];
    done = new Promise((resolve) => { this.finish = resolve; });
    loadStrategyFailed(err) {
      this.results.push({ err });
      this.finish();
    }
    loadSuppliersConcurrently() {
      const data = this.strategyModel;
      this.results.push({ data });
      data.setting.parallel_group.shift();
      data.suppliers[0].isHit = true;
      this.finish();
    }
  }
  return {
    cache, cacheDir, clock, fileSystem, requests, rewardRequests, materialReports,
    setMaterialResponse: (value) => { materialResponse = value; },
    reloadCache: () => load('cache/AdvConfigCacheManager', cacheImports).AdvConfigCacheManager,
    setBundleInfo: (value) => { bundleInfo = value; },
    request(config = { placementId: 'slot' }) {
      const ad = new TestAd(config);
      ad.loadStrategy();
      return { ad, results: ad.results, done: ad.done };
    }
  };
}

test('a cold request saves a reusable strategy for its placement', async (t) => {
  const f = fixture(t);
  const config = { placementId: 'slot' };
  const load = f.request(config);
  config.placementId = 'other-slot';
  await flush();
  assert.deepEqual(load.results, []);
  assert.equal(f.requests[0].req.appid, 'app');
  assert.equal(f.requests[0].req.adspotid, 'slot');
  f.requests[0].resolve(policy('live'));
  await load.done;
  assert.equal(load.results.length, 1);
  assert.equal(load.results[0].err, undefined);
  const data = load.results[0].data;
  const cache = f.reloadCache();
  const cached = cache.strategyForAdspot('slot');
  assert.equal(cached.abtag, 'live');
  assert.deepEqual(cached.setting.parallel_group, [[1]]);
  assert.equal(cached.suppliers[0].isHit, false);
  assert.equal(cached.suppliers[0].imptk[0], data.suppliers[0].imptk[0]);
  assert.equal(cache.strategyForAdspot('other-slot'), undefined);
});

test('material inspection reports the current request ID and the cached ad ID separately', async (t) => {
  const f = fixture(t);
  const cached = policy('cached-strategy-id');
  cached.suppliers[0].sdk_id = 'source';
  cached.suppliers[0].adspotid = 'channel-slot';
  f.cache.cacheStrategy('slot', cached);
  const config = { placementId: 'slot' };
  const load = f.request(config);
  const supplier = load.results[0].data.suppliers[0];
  supplier.cachedReqId = 'cached-ad-id';
  config.reqId = 'changed-after-load';

  const urls = ['https://example.org/material.png'];
  assert.equal(await load.ad.reportMaterialInspection(supplier, 'sample', urls, 1700000000000), undefined);
  assert.deepEqual(f.materialReports, [{
    appid: 'app',
    sdk_version: constants.AdvanceConstant.ADV_SDK_VERSION_NAME,
    placement_id: 'slot',
    adn_channel_id: '3',
    adn_source_id: 'source',
    adn_adspot_id: 'channel-slot',
    request_id: 'current-request',
    cached_reqid: 'cached-ad-id',
    sample_id: 'sample',
    exposure_timestamp: 1700000000000,
    image_urls: urls
  }]);
  f.setMaterialResponse({ code: 3, msg: 'invalid inspection sample' });
  const businessError = await load.ad.reportMaterialInspection(supplier, 'sample', urls, 1700000000000);
  assert.deepEqual(businessError, new errors.AdvanceError(3, 'invalid inspection sample'));
  const transportError = new errors.AdvanceError(503, 'unavailable');
  f.setMaterialResponse(Promise.reject(transportError));
  assert.equal(await load.ad.reportMaterialInspection(supplier, 'sample', urls, 1700000000000), transportError);
  await flush();
  f.requests[0].resolve(policy('refresh'));
  await flush();
});

test('a cache hit starts immediately, uses the current ID for rewards, and refreshes once', async (t) => {
  const f = fixture(t);
  const cached = policy('cached');
  cached.server_reward = { url: 'https://example.org/reward', name: 'coin', count: 1 };
  f.cache.cacheStrategy('slot', cached);
  let finishBundleInfo;
  f.setBundleInfo(new Promise((resolve) => { finishBundleInfo = resolve; }));
  const config = { placementId: 'slot' };
  const load = f.request(config);
  assert.equal(f.requests.length, 0);
  assert.equal(load.results.length, 1);
  const strategy = load.results[0].data;
  assert.equal(strategy.abtag, 'cached');

  config.reqId = 'changed-after-load';
  const rewardInfo = await new Promise((resolve, reject) => {
    load.ad.verifyRewardVideo(undefined, strategy.suppliers[0], 'slot', (info, err) => {
      if (err) reject(err);
      else resolve(info);
    });
  });
  assert.equal(rewardInfo.rewardAmount, 1);
  assert.equal(f.rewardRequests[0].parameters.trans_id, 'current-request');

  finishBundleInfo({ versionName: '1.0' });
  await flush();
  assert.equal(f.requests[0].req.reqid, 'current-request');
  f.requests[0].resolve(policy('refresh'));
  await flush();
  assert.equal(load.results.length, 1);
  assert.equal(f.cache.strategyForAdspot('slot').abtag, 'refresh');
});

test('refresh errors, disabled caching, and strategies without channels leave a valid cache intact', async (t) => {
  const f = fixture(t);
  f.cache.cacheStrategy('slot', policy('cached', { strategy_cache_duration: 1 }));
  f.clock.now += 500;
  const results = [
    (request) => request.reject(new Error('offline')),
    (request) => request.resolve(policy('disabled', { enable_strategy_cache: 0 })),
    (request) => request.resolve(models.AdvanceStrategyModel.fromJson({ code: 200, suppliers: [],
      setting: { enable_strategy_cache: 1 } }))
  ];
  for (const complete of results) {
    const load = f.request();
    await load.done;
    await flush();
    complete(f.requests.at(-1));
    await flush();
    assert.equal(load.results.length, 1);
    assert.equal(load.results[0].data.abtag, 'cached');
    assert.equal(f.cache.strategyForAdspot('slot').abtag, 'cached');
  }

  f.clock.now += 500;
  const expired = f.request();
  await flush();
  assert.deepEqual(expired.results, []);
  assert.deepEqual(fs.readdirSync(f.cacheDir), []);
  f.requests.at(-1).reject(new Error('offline'));
  await expired.done;
  assert.equal(expired.results.length, 1);
  assert.equal(expired.results[0].err.code, errors.ADV_ERR_NET_EXCEPTION);
});

test('missing or zero duration defaults to 24 hours for each placement', (t) => {
  const f = fixture(t);
  f.cache.cacheStrategy('slot/1', policy('missing duration'));
  f.cache.cacheStrategy('part:slot/1', policy('zero duration', { strategy_cache_duration: 0 }));
  f.clock.now += 86400000 - 1;
  assert.equal(f.cache.strategyForAdspot('part:slot/1').abtag, 'zero duration');
  assert.equal(f.cache.strategyForAdspot('slot/1').abtag, 'missing duration');
  f.clock.now++;
  assert.equal(f.cache.strategyForAdspot('slot/1'), undefined);
  assert.equal(f.cache.strategyForAdspot('part:slot/1'), undefined);
  assert.deepEqual(fs.readdirSync(f.cacheDir), []);
});

test('a partial write preserves the previous strategy and a corrupt file is removed on read', (t) => {
  const f = fixture(t);
  f.cache.cacheStrategy('slot', policy('cached'));
  const files = fs.readdirSync(f.cacheDir);
  f.fileSystem.writeSync = (fd, contents) => fs.writeSync(fd, Buffer.from(contents).subarray(0, 1));
  f.cache.cacheStrategy('slot', policy('partial write'));
  assert.deepEqual(fs.readdirSync(f.cacheDir), files);
  assert.equal(f.cache.strategyForAdspot('slot').abtag, 'cached');
  fs.writeFileSync(path.join(f.cacheDir, files[0]), '{');
  assert.equal(f.cache.strategyForAdspot('slot'), undefined);
  assert.deepEqual(fs.readdirSync(f.cacheDir), []);
});
