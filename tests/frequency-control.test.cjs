const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const { compileFunction } = require('node:vm');
const ts = require(process.env.ADVANCE_TYPESCRIPT_PATH ||
  '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript');
const advance = path.resolve(__dirname, '../advancesdk/src/main/ets/bayes/advance');

function load(name, imports = {}) {
  const filename = path.join(advance, name + '.ets');
  const module = { exports: {} };
  const compiled = ts.transpileModule(readFileSync(filename, 'utf8'), {
    fileName: filename.replace(/\.ets$/, '.ts'),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  });
  compileFunction(compiled.outputText, ['require', 'module', 'exports'], { filename })(
    (id) => { assert.ok(id in imports, `Unexpected import: ${id}`); return imports[id]; },
    module, module.exports);
  return module.exports;
}

const errors = load('define/AdvanceError');
const models = load('model/AdvanceNetModel', { '../define/AdvanceDefine': load('define/AdvanceDefine') });

function fixture() {
  const values = new Map();
  const setting = { appId: 'app' };
  const clock = { now: new Date(2026, 10, 24, 12).getTime(), configReadDelay: 0 };
  const time = { systemDateTime: { getTime: () => clock.now } };
  const advanceSetting = { AdvanceSetting: { get: () => setting } };
  const log = { BYLog: { printE() {} } };
  const prefKey = (name, key) => JSON.stringify([name, key]);
  const preferences = { BYPreferencesUtil: {
    getStringSync(key, fallback = '', name = 'default') {
      if (name === 'default') {
        clock.now += clock.configReadDelay;
      }
      return values.get(prefKey(name, key)) ?? fallback;
    },
    putSync: (key, value, name = 'default') => values.set(prefKey(name, key), value)
  } };
  const configCache = load('cache/AdvConfigCacheManager', {
    '@ohos.file.fs': {},
    '@kit.ArkTS': {},
    '@kit.BasicServicesKit': time,
    '../config/AdvanceSetting': advanceSetting,
    '../model/AdvanceNetModel': models,
    '../../basic/BYApp': {},
    '../../basic/BYLog': log,
    '../../basic/cache/BYPreferencesUtil': preferences,
    '../../basic/util/BYFileUtil': {}
  });
  const reloadManager = () => load('utils/AdvFrequencyControlManager', {
    '@kit.BasicServicesKit': time,
    '../../basic/BYLog': log,
    '../../basic/cache/BYPreferencesUtil': preferences,
    '../cache/AdvConfigCacheManager': configCache,
    '../config/AdvanceSetting': advanceSetting,
    '../define/AdvanceError': errors
  }).AdvFrequencyControlManager;
  return {
    manager: reloadManager(),
    reloadManager,
    setting,
    clock,
    frequencyRecords: () => [...values].filter(([key]) => JSON.parse(key)[0] === 'AdvFrequencyControl')
      .map(([, value]) => JSON.parse(value)),
    setAdspots: (configs) => configCache.AdvConfigCacheManager.cacheSDKConfig({ adspot_configs: configs })
  };
}

function assertLimited(error, code) {
  assert.ok(error instanceof errors.AdvanceError);
  assert.equal(error.code, String(code));
}

test('a display check initializes the daily record for a valid identifier', () => {
  const { manager, frequencyRecords } = fixture();
  assert.equal(manager.canDisplayAdForAdspotId(''), undefined);
  assert.equal(manager.canDisplayAdForSupplier(new models.AdvanceSupplierModel()), undefined);
  assert.deepEqual(frequencyRecords(), []);

  assert.equal(manager.canDisplayAdForAdspotId('slot'), undefined);
  const supplier = models.AdvanceSupplierModel.fromJson({ sdk_id: 'source' });
  assert.equal(manager.canDisplayAdForSupplier(supplier), undefined);
  const initial = {
    dayIdentifier: '2026-11-24', requestCount: 0, impressionCount: 0, clickCount: 0, lastRequestTimestamp: 0
  };
  assert.deepEqual(frequencyRecords(), [initial, initial]);
});

test('request interval uses the time after reading config and allows a clock rollback', () => {
  const { manager, clock, setAdspots, frequencyRecords } = fixture();
  setAdspots({ slot: { req_interval: 1000 } });
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  clock.now += 999;
  clock.configReadDelay = 1;
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  assert.equal(frequencyRecords()[0].lastRequestTimestamp, clock.now);

  clock.configReadDelay = 0;
  clock.now -= 500;
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  assert.equal(frequencyRecords()[0].lastRequestTimestamp, clock.now);
});

test('adspot requests enforce the exact interval and rejected requests consume no quota', () => {
  const { manager, clock, setAdspots } = fixture();
  setAdspots({ slot: { req_limit: 2, req_interval: 1000 } });
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  clock.now += 999;
  assertLimited(manager.consumeRequestQuotaForAdspotId('slot'), 9502);
  clock.now++;
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  assertLimited(manager.consumeRequestQuotaForAdspotId('slot'), 9501);
  assert.equal(manager.canDisplayAdForAdspotId('slot'), undefined);
});

test('adspot counts are available when limits arrive later and can be looked up by adspot_id', () => {
  const { manager, setAdspots } = fixture();
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  manager.recordValidImpressionForAdspotId('shown');
  manager.recordClickForAdspotId('clicked');
  manager.recordClickForAdspotId('shown');
  setAdspots({
    serverKey: { adspot_id: 'slot', req_limit: 1 },
    shown: { imp_limit: 1, click_limit: 1 },
    clicked: { click_limit: 1 }
  });
  assertLimited(manager.consumeRequestQuotaForAdspotId('slot'), 9501);
  assertLimited(manager.canDisplayAdForAdspotId('shown'), 9503);
  assertLimited(manager.consumeRequestQuotaForAdspotId('shown'), 9503);
  assertLimited(manager.canDisplayAdForAdspotId('clicked'), 9504);
});

test('preload consumes daily adspot requests and preserves the last normal request time', () => {
  const { manager, clock, setAdspots } = fixture();
  setAdspots({ slot: { req_limit: 3, req_interval: 1000, imp_limit: 1 } });
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  manager.recordValidImpressionForAdspotId('slot');
  clock.now += 500;
  assert.equal(manager.consumePreloadRequestCountForAdspotId('slot'), undefined);
  assertLimited(manager.consumeRequestQuotaForAdspotId('slot'), 9503);
  setAdspots({ slot: { req_limit: 3, req_interval: 1000 } });
  clock.now += 500;
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  assertLimited(manager.consumePreloadRequestCountForAdspotId('slot'), 9501);
});

test('local midnight resets daily counts and retains the persisted request interval', () => {
  const { manager, reloadManager, clock, setAdspots } = fixture();
  const midnight = new Date(2026, 10, 25).getTime();
  clock.now = midnight - 200;
  setAdspots({ slot: { req_limit: 1, req_interval: 400, imp_limit: 1, click_limit: 1 } });
  assert.equal(manager.consumeRequestQuotaForAdspotId('slot'), undefined);
  manager.recordValidImpressionForAdspotId('slot');
  manager.recordClickForAdspotId('slot');
  assertLimited(manager.canDisplayAdForAdspotId('slot'), 9503);

  clock.now = midnight;
  const reloaded = reloadManager();
  assert.equal(reloaded.canDisplayAdForAdspotId('slot'), undefined);
  assertLimited(reloaded.consumeRequestQuotaForAdspotId('slot'), 9502);
  clock.now += 200;
  assert.equal(reloaded.consumeRequestQuotaForAdspotId('slot'), undefined);
  assertLimited(reloaded.consumeRequestQuotaForAdspotId('slot'), 9501);
});

test('supplier limits survive strategy decoding and cached ads only check display quotas', () => {
  const { manager } = fixture();
  const model = models.AdvanceStrategyModel.fromJson({
    code: 200,
    suppliers: [{ sdk_id: 'source', request_limit: {
      device_daily_req_limit: 2, device_daily_imp_limit: 1, device_daily_click_limit: 1,
      device_request_interval: 1000
    } }]
  });
  const cachedModel = models.AdvanceStrategyModel.fromJson(JSON.parse(JSON.stringify(model)));
  const supplier = cachedModel.suppliers[0];
  assert.ok(model.suppliers[0].request_limit instanceof models.AdvanceSupplierRequestLimit);
  assert.ok(supplier.request_limit instanceof models.AdvanceSupplierRequestLimit);
  assert.equal(manager.consumeRequestQuotaForSupplier(supplier, false), undefined);
  assert.equal(manager.consumeRequestQuotaForSupplier(supplier, true), undefined);
  assertLimited(manager.consumeRequestQuotaForSupplier(supplier, false), 9506);

  manager.recordClickForSupplier(supplier);
  assertLimited(manager.canDisplayAdForSupplier(supplier), 9508);
  assertLimited(manager.consumeRequestQuotaForSupplier(supplier, true), 9508);
  manager.recordValidImpressionForSupplier(supplier);
  assertLimited(manager.consumeRequestQuotaForSupplier(supplier, true), 9507);

  assert.equal(manager.consumePreloadRequestCountForSupplier(supplier, true), undefined);
  assert.equal(manager.consumePreloadRequestCountForSupplier(supplier, false), undefined);
  assertLimited(manager.consumePreloadRequestCountForSupplier(supplier, false), 9505);
});

test('quota checks are synchronous and isolate AppIds and adspot and supplier keys', async () => {
  const { manager, reloadManager, setting, setAdspots } = fixture();
  setAdspots({ 'same-id': { req_limit: 1 } });
  const supplier = models.AdvanceSupplierModel.fromJson({ sdk_id: 'same-id' });
  const limitedSupplier = models.AdvanceSupplierModel.fromJson({ sdk_id: 'same-id',
    request_limit: { device_daily_req_limit: 1 } });
  assert.deepEqual({ ...supplier.request_limit }, {
    device_daily_req_limit: 0, device_daily_imp_limit: 0, device_daily_click_limit: 0, device_request_interval: 0
  });
  assert.equal(limitedSupplier.request_limit.device_request_interval, 0);
  const consume = () => manager.consumeRequestQuotaForAdspotId('same-id');
  const [first, second] = await Promise.all([
    Promise.resolve().then(consume),
    Promise.resolve().then(consume)
  ]);
  assert.equal(first, undefined);
  assertLimited(second, 9501);
  assert.equal(manager.consumeRequestQuotaForSupplier(supplier, false), undefined);
  const reloaded = reloadManager();
  assertLimited(reloaded.consumeRequestQuotaForSupplier(limitedSupplier, false), 9505);
  assertLimited(reloaded.consumeRequestQuotaForAdspotId('same-id'), 9501);

  setting.appId = 'other-app';
  setAdspots({ 'same-id': { req_limit: 1 } });
  assert.equal(reloaded.consumeRequestQuotaForAdspotId('same-id'), undefined);
  assert.equal(reloaded.consumeRequestQuotaForSupplier(limitedSupplier, false), undefined);
});
