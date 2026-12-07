// Run with: node --test tests/ad-cache.test.cjs
// Executes the production .ets classes; only platform APIs, networking and ADN loading are mocked.
const assert = require('node:assert/strict');
const { beforeEach, test } = require('node:test');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const { compileFunction } = require('node:vm');

const ts = require(process.env.ADVANCE_TYPESCRIPT_PATH ||
  '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript');
const sdk = path.resolve(__dirname, '../advancesdk');
const bayes = path.join(sdk, 'src/main/ets/bayes');
const at = (file) => path.join(bayes, file + '.ets');
const modules = new Map();
const stubs = new Map();
const publicApi = {};
let now = 1000000;
let sequence = 0;
const timers = new Map();
const logger = { debug() {}, error() {}, printE() {} };
const host = { getWindowStage: () => ({}), getUIContext: () => ({}) };
const adn = {};
const placementId = 'aggregation-slot';
const frequencyRecords = new Map();
const strategyRequest = {};
const configCache = {};
const sdkAppId = 'test-sdk-app';
const reportUrls = [];
const reportBatches = [];
const windowApi = {};
const materialCaptures = [];
const materialReports = [];
const flush = () => new Promise(setImmediate);

class FakeMaterialCaptureManager {
  startCaptureIfNeeded(target, sourceId) {
    materialCaptures.push({ manager: this, target, sourceId });
    return new Promise((resolve) => { this.complete = resolve; });
  }
  finishCapture() { this.finished = true; }
}

class FakeNodeController {}

class FakeBuilderNode {
  build(_builder, params) { this.node = params; }
  getFrameNode() { return this.node; }
}

stubs.set(path.join(sdk, 'Index.ets'), publicApi);
stubs.set(at('basic/BYLog'), { BYLog: logger });
stubs.set(at('basic/BYApp'), { BYApp: host });
stubs.set(at('basic/BYConstant'), { BYConstant: { context: {} } });
stubs.set(at('basic/BYUtil'), { BYUtil: { getReqID: () => `req-${++sequence}` } });
stubs.set(at('basic/util/BYStrUtil'), {
  BYStrUtil: { isNotEmpty: (value) => !!value, replaceAll: (s, a, b) => s.split(a).join(b) }
});
stubs.set(at('advance/core/adn/AdvanceADNManager'), { AdvanceADNManager: adn });
stubs.set(at('advance/net/AdvanceNetwork'), { default: { shared: () => ({
  async reportMaterialInspection(parameters) {
    materialReports.push(parameters);
    return { code: 1 };
  }
}) } });
stubs.set(at('advance/utils/TKPersistence/AdvTKReportManager'), { AdvTKReportManager: {
  sharedInstance: () => ({
    async enqueueURLs(urls, appId, eventType) {
      reportBatches.push({ urls, appId, eventType });
      reportUrls.push(...urls);
    }
  })
} });
stubs.set(at('advance/net/AdvanceStrategyRequest'), { AdvanceStrategyRequest: strategyRequest });
stubs.set(at('advance/cache/AdvConfigCacheManager'), { AdvConfigCacheManager: configCache });
stubs.set(at('advance/utils/MaterialInspection/AdvMaterialCaptureManager'), {
  AdvMaterialCaptureManager: FakeMaterialCaptureManager,
  AdvMaterialCaptureStatus: { uploaded: 0 }
});
stubs.set(at('basic/cache/BYPreferencesUtil'), { BYPreferencesUtil: {
  getStringSync: (key, fallback) => frequencyRecords.get(key) ?? fallback,
  putSync: (key, value) => frequencyRecords.set(key, value)
} });
stubs.set('@kit.BasicServicesKit', { systemDateTime: { getTime: () => now } });
stubs.set('@kit.ArkUI', { window: windowApi, NodeController: FakeNodeController, BuilderNode: FakeBuilderNode });

function load(file) {
  if (stubs.has(file)) return stubs.get(file);
  if (modules.has(file)) return modules.get(file).exports;
  const compiled = ts.transpileModule(readFileSync(file, 'utf8'), {
    fileName: file.replace(/\.ets$/, '.ts'),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 },
    reportDiagnostics: true
  });
  assert.deepEqual(compiled.diagnostics.filter((d) => d.category === ts.DiagnosticCategory.Error), []);
  const module = { exports: {} };
  modules.set(file, module);
  const requireEts = (id) => {
    if (stubs.has(id)) return stubs.get(id);
    assert.ok(id.startsWith('.'), `Unexpected platform dependency: ${id}`);
    return load(path.resolve(path.dirname(file), id) + '.ets');
  };
  compileFunction(compiled.outputText, ['require', 'module', 'exports', 'setTimeout', 'clearTimeout', 'wrapBuilder'],
    { filename: file })(requireEts, module, module.exports,
    (callback, delay) => { const id = ++sequence; timers.set(id, { callback, delay }); return id; },
    (id) => timers.delete(id),
    (builder) => builder);
  return module.exports;
}

const errors = load(at('advance/define/AdvanceError'));
const common = load(at('advance/core/adn/AdvanceCommonAdapter'));
Object.assign(publicApi, errors, common, { BYApp: host, BYLog: logger });
const { AdvanceSupplierModel, AdvanceStrategyModel } = load(at('advance/model/AdvanceNetModel'));
const { AdvanceSetting } = load(at('advance/config/AdvanceSetting'));
const { AdvanceAdnLoadAdState, AdvanceAdnReportTKEventType } = load(at('advance/define/AdvanceDefine'));
const { AdvanceAdCacheManager: cache } = load(at('advance/cache/AdvanceAdCacheManager'));
const { AdvFrequencyControlManager: frequency } = load(at('advance/utils/AdvFrequencyControlManager'));
const { registerRenderFeedRootView } = load(at('advance/core/renderFeed/AdvanceRenderFeedAdWrapper'));
stubs.set('advancesdk', { registerRenderFeedRootView });
stubs.set('@gdt/gdt-union-sdk', {});
const formats = [
  ['splash', 'splash/AdvanceSplash', 'AdvanceSplash', false],
  ['interstitial', 'interstitial/AdvanceInterstital', 'AdvanceInterstitial', false],
  ['rewardVideo', 'rewardVideo/AdvanceRewardVideo', 'AdvanceRewardVideo', false],
  ['banner', 'banner/AdvanceBanner', 'AdvanceBanner', true],
  ['nativeExpress', 'nativeExpress/AdvanceNativeExpress', 'AdvanceNativeExpress', true],
  ['renderFeed', 'renderFeed/AdvanceRenderFeed', 'AdvanceRenderFeed', true]
].map(([prefix, file, name, embedded]) => ({
  prefix, Ad: load(at('advance/core/' + file))[name], embedded
}));

class FakeAdapter extends common.AdvanceCommonAdapter {
  constructor() { super(new common.AdvanceADNUnitData()); this.valid = true; }
  adapter_loadAd() { throw new Error('Cached ads must not load again'); }
  adapter_isAdValid() { return this.valid; }
  adapter_showAd(stage) { this.onShow?.(stage); }
  adapter_render() { this.onRender?.(); }
  adapter_setSplashBridge(bridge) { this.bridge = bridge; }
  adapter_setInterstitialBridge(bridge) { this.bridge = bridge; }
  adapter_setRewardVideoBridge(bridge) { this.bridge = bridge; }
}

function fixture(format) {
  const ad = new format.Ad({ placementId });
  const adapter = new FakeAdapter();
  const supplier = new AdvanceSupplierModel();
  supplier.sdk_id = 'source';
  supplier.id = '3';
  supplier.enable_cache = 1;
  supplier.cache_timeout = 60;
  supplier.priority = 1;
  supplier.sdk_price = 50;
  ad.allSuppliers.push(supplier);
  ad.adapterMap.set(supplier.sdk_id, adapter);
  ad.winAdapter = adapter;
  ad.setAdListener({
    onAdLoaded() {}, onAdShow() {}, onAdShowFailed() {}, onAdClick() {}, onAdClose() {},
    onAdLoadFailed() {}, onRenderSuccess() {}, onRenderFail() {}
  });
  return { ad, adapter, supplier, key: supplier.sdk_id };
}

beforeEach(() => {
  now = 1000000;
  cache.cache.clear();
  timers.clear();
  frequencyRecords.clear();
  AdvanceSetting.get().appId = sdkAppId;
  reportUrls.length = 0;
  reportBatches.length = 0;
  materialCaptures.length = 0;
  materialReports.length = 0;
  windowApi.getLastWindow = async (context) => context.topWindow;
  configCache.sdkConfig = () => undefined;
  configCache.strategyForAdspot = () => undefined;
  configCache.materialInspectionConfig = () => undefined;
  adn.loadADN = async () => undefined;
  adn.generateAdnAdapter = async () => { throw new Error('Expected a cache hit'); };
});

function setAdspotLimits(limits) {
  configCache.sdkConfig = () => ({ adspot_configs: { [placementId]: limits } });
}

function supplierFrequencyRecord(sdkId = 'source') {
  const key = [...frequencyRecords.keys()].find((entry) =>
    entry.startsWith('AdvSupplierFrequencyControlRecordKey:') && entry.endsWith(`:${sdkId}`));
  return key === undefined ? undefined : JSON.parse(frequencyRecords.get(key));
}

test('writing another adapter preserves the first valid entry and its metadata', () => {
  const first = new FakeAdapter();
  cache.cacheAdIfAbsent(first, 50, 60, 'original', 'key');
  now += 10000;
  cache.cacheAdIfAbsent(new FakeAdapter(), 100, 120, 'replacement', 'key');
  const entry = cache.getAdCacheModelFromCachedKey('key');
  assert.equal(entry.adObject, first);
  assert.equal(entry.price, 50);
  assert.equal(entry.sourceReqId, 'original');
  assert.equal(entry.cachedTimestamp, 1000000);
  assert.equal(entry.expireTime, 60);
});

test('expires at the exact TTL boundary and allows a new entry', () => {
  cache.cacheAdIfAbsent(new FakeAdapter(), 50, 60, 'original', 'key');
  now += 59999;
  assert.ok(cache.getAdCacheModelFromCachedKey('key'));
  now += 1;
  assert.equal(cache.getAdCacheModelFromCachedKey('key'), undefined);
  const next = new FakeAdapter();
  cache.cacheAdIfAbsent(next, 70, 60, 'next', 'key');
  assert.equal(cache.getAdCacheModelFromCachedKey('key').adObject, next);
});

test('supplier TTL defaults to 30 minutes and explicit TTL is respected', () => {
  assert.equal(new AdvanceSupplierModel().cache_timeout, 1800);
  for (const duration of [undefined, null, 0]) {
    const supplier = AdvanceSupplierModel.fromJson({ enable_cache: 1, cache_timeout: duration });
    assert.equal(supplier.cache_timeout, 1800);
    const key = String(duration);
    cache.cacheAdIfAbsent(new FakeAdapter(), 50, supplier.cache_timeout, 'req', key);
    assert.equal(cache.getAdCacheModelFromCachedKey(key).expireTime, 1800);
  }
  assert.equal(AdvanceSupplierModel.fromJson({ cache_timeout: 60 }).cache_timeout, 60);
});

test('only the matching adapter can delete an entry', () => {
  const first = new FakeAdapter();
  const next = new FakeAdapter();
  cache.cacheAdIfAbsent(first, 50, 60, 'original', 'key');
  cache.removeAdCacheModelFromCachedKey('key', next);
  assert.equal(cache.getAdCacheModelFromCachedKey('key').adObject, first);
  cache.removeAdCacheModelFromCachedKey('key', first);
  assert.equal(cache.getAdCacheModelFromCachedKey('key'), undefined);
  cache.cacheAdIfAbsent(next, 70, 60, 'next', 'key');
  cache.removeAdCacheModelFromCachedKey('key', first);
  assert.equal(cache.getAdCacheModelFromCachedKey('key').adObject, next);
});

test('writing a new entry replaces an expired entry without a preceding cache read', () => {
  cache.cacheAdIfAbsent(new FakeAdapter(), 50, 60, 'original', 'key');
  now += 60000;
  const next = new FakeAdapter();
  cache.cacheAdIfAbsent(next, 70, 120, 'next', 'key');
  const entry = cache.getAdCacheModelFromCachedKey('key');
  assert.equal(entry.adObject, next);
  assert.equal(entry.price, 70);
  assert.equal(entry.sourceReqId, 'next');
  assert.equal(entry.expireTime, 120);
});

test('TK enqueues all resolved URLs with event metadata once per supplier instance', () => {
  const format = formats[0];
  const { ad, adapter, supplier } = fixture(format);
  const exposureUrls = ['https://tracker.example/exposed/1?time=__TIME__',
    'https://tracker.example/exposed/2?time=__TIME__'];
  const clickUrl = 'https://tracker.example/clicked?time=__TIME__';
  const resolved = (url) => url.replace('__TIME__', String(now));
  supplier.imptk = [null, ...exposureUrls, ''];
  supplier.clicktk = [clickUrl];
  const callbacks = [];
  ad.mListener.onAdShow = () => callbacks.push('exposed');
  ad.mListener.onAdClick = () => callbacks.push('clicked');

  ad.bridge.splash_didAdShow(adapter);
  ad.bridge.splash_didAdShow(adapter);
  ad.bridge.splash_didAdClick(adapter);
  ad.bridge.splash_didAdClick(adapter);

  assert.deepEqual(reportUrls.map((url) => url.split('&')[0]), [...exposureUrls, clickUrl].map(resolved));
  assert.deepEqual(reportBatches.map(({ urls, appId, eventType }) => [urls.length, appId, eventType]), [
    [2, sdkAppId, AdvanceAdnReportTKEventType.exposed],
    [1, sdkAppId, AdvanceAdnReportTKEventType.clicked]
  ]);
  assert.deepEqual(callbacks, ['exposed', 'exposed', 'clicked', 'clicked']);

  const next = fixture(format);
  assert.equal(next.supplier.sdk_id, supplier.sdk_id);
  next.supplier.imptk = exposureUrls;
  next.ad.bridge.splash_didAdShow(next.adapter);
  assert.deepEqual(reportUrls.slice(3).map((url) => url.split('&')[0]), exposureUrls.map(resolved));
});

for (const format of formats) {
  test(`${format.prefix}: adspot and supplier each count exposure and click once per ad object`, () => {
    const { ad, adapter } = fixture(format);
    const { exposed, clicked } = AdvanceAdnReportTKEventType;
    const reported = [];
    const delivered = [];
    ad.reportAdnTask = (event) => reported.push(event);
    ad.mListener.onAdShow = () => delivered.push(exposed);
    ad.mListener.onAdClick = () => delivered.push(clicked);
    const show = `${format.prefix}_didAdShow`;
    const click = `${format.prefix}_didAdClick`;
    ad.bridge[show](adapter);
    ad.bridge[show](adapter);
    ad.bridge[click](adapter);
    ad.bridge[click](adapter);

    assert.deepEqual(reported, [exposed, exposed, clicked, clicked]);
    assert.deepEqual(delivered, reported);
    assert.equal(frequencyRecords.size, 2);
    const key = [...frequencyRecords.keys()].find((entry) => entry.startsWith('AdvFrequencyControlRecordKey:'));
    assert.equal(JSON.parse(frequencyRecords.get(key)).impressionCount, 1);
    assert.equal(JSON.parse(frequencyRecords.get(key)).clickCount, 1);
    assert.equal(supplierFrequencyRecord().impressionCount, 1);
    assert.equal(supplierFrequencyRecord().clickCount, 1);

    const next = fixture(format);
    next.ad.bridge[show](next.adapter);
    next.ad.bridge[click](next.adapter);
    assert.equal(JSON.parse(frequencyRecords.get(key)).impressionCount, 2);
    assert.equal(JSON.parse(frequencyRecords.get(key)).clickCount, 2);
    assert.equal(supplierFrequencyRecord().impressionCount, 2);
    assert.equal(supplierFrequencyRecord().clickCount, 2);
  });

  test(`${format.prefix}: successful non-winning ads remain cached`, () => {
    const { ad, adapter, supplier, key } = fixture(format);
    const higher = new AdvanceSupplierModel();
    higher.sdk_price = 100;
    ad.parallelSuppliers = [higher, supplier];
    ad.bridge[`${format.prefix}_didAdLoaded`](adapter, 50);
    assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, adapter);
  });

  test(`${format.prefix}: supplier exposure becoming limited during loading excludes the ad from bidding`, () => {
    const { ad, adapter, supplier, key } = fixture(format);
    const other = new AdvanceSupplierModel();
    ad.parallelSuppliers = [supplier, other];
    supplier.request_limit.device_daily_imp_limit = 1;
    supplier.failedtk = ['failed?time=__TIME__'];
    frequency.recordValidImpressionForSupplier(supplier);

    ad.bridge[`${format.prefix}_didAdLoaded`](adapter, 50);
    ad.bridge[`${format.prefix}_didAdLoaded`](adapter, 50);

    assert.equal(supplier.loadAdState, AdvanceAdnLoadAdState.failed);
    assert.deepEqual(ad.parallelSuppliers, [other]);
    assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, adapter);
    assert.deepEqual(reportUrls, ['failed?time=1000000&t_msg=err_9507']);
  });

  test(`${format.prefix}: cache deletion precedes channel and media callbacks; later callbacks preserve new cache`, () => {
    const { ad, adapter, key } = fixture(format);
    const next = new FakeAdapter();
    cache.cacheAdIfAbsent(adapter, 50, 60, 'original', key);
    const refill = () => {
      assert.equal(cache.getAdCacheModelFromCachedKey(key), undefined);
      cache.cacheAdIfAbsent(next, 70, 60, 'next', key);
    };
    if (format.embedded) {
      ad.mListener.onAdLoaded = refill;
      adapter.onRender = () => assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, next);
      ad.adnBidWin({});
    } else {
      adapter.onShow = refill;
      ad.showAd({});
    }
    const fail = format.embedded && format.prefix !== 'banner' ? 'didAdRenderFail' : 'didAdShowFailed';
    ad.bridge[`${format.prefix}_${fail}`](adapter, new errors.AdvanceError(1, 'show failed'));
    if (!format.embedded || format.prefix === 'banner') ad.bridge[`${format.prefix}_didAdShow`](adapter);
    if (format.embedded && format.prefix !== 'banner') {
      ad.bridge[`${format.prefix}_didAdRenderSuccess`](adapter, {});
    }
    assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, next);
  });

  test(`${format.prefix}: replaying a cache hit preserves metadata and cannot refresh an expired entry`, () => {
    const { ad, adapter, supplier, key } = fixture(format);
    const higher = new AdvanceSupplierModel();
    higher.sdk_price = 100;
    ad.parallelSuppliers = [higher, supplier];
    cache.cacheAdIfAbsent(adapter, 50, 60, 'original', key);
    now += 10000;
    adapter.isFromCache = true;
    ad.bridge[`${format.prefix}_didAdLoaded`](adapter, 100);
    assert.equal(cache.getAdCacheModelFromCachedKey(key).cachedTimestamp, 1000000);
    assert.equal(cache.getAdCacheModelFromCachedKey(key).price, 50);
    assert.equal(cache.getAdCacheModelFromCachedKey(key).sourceReqId, 'original');
    now += 50000;
    assert.equal(cache.getAdCacheModelFromCachedKey(key), undefined);
    ad.bridge[`${format.prefix}_didAdLoaded`](adapter, 100);
    assert.equal(cache.getAdCacheModelFromCachedKey(key), undefined);
  });
}

for (const format of formats.filter((f) => !f.embedded)) {
  test(`${format.prefix}: showAd skips presentation when there is no winning adapter`, () => {
    const { ad, adapter } = fixture(format);
    const stage = {};
    let presentations = 0;
    adapter.onShow = (passedStage) => {
      assert.equal(passedStage, stage);
      presentations++;
    };
    ad.mListener.onAdShowFailed = (error) => assert.fail(error);

    ad.winAdapter = undefined;
    assert.doesNotThrow(() => ad.showAd(stage));
    assert.equal(presentations, 0);

    ad.winAdapter = adapter;
    ad.showAd(stage);
    assert.equal(presentations, 1);
  });

  test(`${format.prefix}: first exposure samples the presentation window and reports after image upload`, async () => {
    const { ad, adapter, supplier } = fixture(format);
    const name = format.prefix;
    const exposureTime = now;
    const topWindow = {};
    const mainWindow = { getUIContext: () => ({ getHostContext: () => ({ topWindow }) }) };
    const stage = { getMainWindowSync: () => mainWindow };
    configCache.materialInspectionConfig = () => ({ enable: 1 });
    ad.currentRequestId = 'exposure-request';
    supplier.cachedReqId = 'cached-request';
    adapter.onShow = (passedStage) => {
      assert.equal(passedStage, stage);
      ad.bridge[`${name}_didAdShow`](adapter);
      ad.bridge[`${name}_didAdShow`](adapter);
    };
    ad.showAd(stage);
    await flush();

    assert.equal(materialCaptures.length, 1);
    assert.equal(materialReports.length, 0);
    const { manager, target, sourceId } = materialCaptures[0];
    assert.equal(target.window, topWindow);
    assert.equal(sourceId, supplier.sdk_id);
    assert.equal(target.getVideoSource, undefined);

    ad.mListener.onAdClose = () => assert.equal(manager.finished, true);
    ad.bridge[`${name}_didAdClose`](adapter);
    ad.currentRequestId = 'later-request';
    now += 2000;
    manager.complete({ status: 0, sampleId: 'material-sample', urls: ['https://example.com/frame.jpg'] });
    await flush();

    assert.equal(materialReports.length, 1);
    const report = materialReports[0];
    assert.equal(report.adn_source_id, supplier.sdk_id);
    assert.equal(report.request_id, 'exposure-request');
    assert.equal(report.cached_reqid, 'cached-request');
    assert.equal(report.exposure_timestamp, exposureTime);
    assert.equal(report.sample_id, 'material-sample');
    assert.deepEqual(report.image_urls, ['https://example.com/frame.jpg']);
  });

  test(`${format.prefix}: display limit is checked before cache removal and validity`, () => {
    const { ad, adapter, supplier, key } = fixture(format);
    setAdspotLimits({ imp_limit: 1 });
    frequency.recordValidImpressionForAdspotId(placementId);
    supplier.request_limit.device_daily_click_limit = 1;
    frequency.recordClickForSupplier(supplier);
    cache.cacheAdIfAbsent(adapter, 50, 60, 'original', key);
    adapter.adapter_isAdValid = () => assert.fail('Frequency rejection must precede validity');
    adapter.onShow = () => assert.fail('Frequency-limited ad must not be presented');

    let failure;
    ad.mListener.onAdShowFailed = (error) => { failure = error; };
    ad.showAd({});

    assert.equal(failure?.code, String(errors.ADV_ERR_IMPRESSION_DAILY_LIMIT));
    setAdspotLimits({});
    ad.showAd({});
    assert.equal(failure?.code, String(errors.ADV_ERR_SUPPLIER_CLICK_DAILY_LIMIT));
    assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, adapter);
    assert.equal(timers.size, 0);
  });

  test(`${format.prefix}: invalid ads are removed before reporting presentation failure`, () => {
    const { ad, adapter, key } = fixture(format);
    cache.cacheAdIfAbsent(adapter, 50, 60, 'original', key);
    adapter.valid = false;
    let failed = false;
    ad.mListener.onAdShowFailed = () => {
      failed = true;
      assert.equal(cache.cache.has(key), false);
      assert.equal(cache.getAdCacheModelFromCachedKey(key), undefined);
    };
    adapter.onShow = () => assert.fail('Invalid ad must not be presented');
    ad.showAd({});
    assert.equal(failed, true);
  });
}

test('material inspection cannot start after the ad closes during window lookup', async () => {
  const { ad, adapter } = fixture(formats.find((format) => format.prefix === 'splash'));
  const stage = { getMainWindowSync: () => ({ getUIContext: () => ({ getHostContext: () => ({}) }) }) };
  let resolveWindow;
  windowApi.getLastWindow = () => new Promise((resolve) => { resolveWindow = resolve; });
  configCache.materialInspectionConfig = () => ({ enable: 1 });
  adapter.onShow = () => ad.bridge.splash_didAdShow(adapter);
  ad.showAd(stage);
  ad.bridge.splash_didAdClose(adapter);
  resolveWindow({});
  await flush();
  assert.equal(materialCaptures.length, 0);
  assert.equal(materialReports.length, 0);
});

test('Banner delivers the component when ready and within display frequency limits', () => {
  const format = formats.find((item) => item.prefix === 'banner');
  assert.equal(new format.Ad({ placementId }).getAdComponent(), undefined);
  const { ad, adapter, supplier } = fixture(format);
  const component = {};
  adapter.adapter_getAdComponent = () => component;
  assert.equal(ad.getAdComponent().makeNode({}).controller, component);

  setAdspotLimits({ click_limit: 1 });
  frequency.recordClickForAdspotId(placementId);
  supplier.request_limit.device_daily_click_limit = 1;
  frequency.recordClickForSupplier(supplier);
  adapter.adapter_getAdComponent = () => assert.fail('Limited Banner must withhold the component');
  let failure;
  ad.mListener.onAdShowFailed = (error) => { failure = error; };
  assert.equal(ad.getAdComponent(), undefined);
  assert.equal(failure?.code, String(errors.ADV_ERR_CLICK_DAILY_LIMIT));
  setAdspotLimits({});
  assert.equal(ad.getAdComponent(), undefined);
  assert.equal(failure?.code, String(errors.ADV_ERR_SUPPLIER_CLICK_DAILY_LIMIT));
});

test('Banner samples the mounted container when getting the controller triggers exposure synchronously', async () => {
  const { ad, adapter, supplier } = fixture(formats.find((format) => format.prefix === 'banner'));
  const channelController = new FakeNodeController();
  configCache.materialInspectionConfig = () => ({ enable: 1 });
  adapter.adapter_getAdComponent = () => {
    ad.bridge.banner_didAdShow(adapter);
    return channelController;
  };
  const controller = ad.getAdComponent();
  assert.equal(ad.getAdComponent(), controller);
  assert.equal(materialCaptures.length, 1);
  const { manager, target, sourceId } = materialCaptures[0];
  assert.equal(sourceId, supplier.sdk_id);
  assert.equal(target.window, undefined);
  assert.equal(target.getComponent(), undefined);

  const uiContext = {};
  const node = controller.makeNode(uiContext);
  assert.equal(node.controller, channelController);
  assert.deepEqual(target.getComponent(), { uiContext, componentId: node.componentId });

  assert.equal(materialReports.length, 0);
  ad.mListener.onAdClose = () => assert.equal(manager.finished, true);
  ad.bridge.banner_didAdClose();
  assert.equal(target.getComponent(), undefined);
  manager.complete({ status: 0, sampleId: 'banner-sample', urls: ['https://example.com/banner.jpg'] });
  await flush();
  assert.equal(materialReports.length, 1);
  assert.equal(materialReports[0].sample_id, 'banner-sample');
  assert.deepEqual(materialReports[0].image_urls, ['https://example.com/banner.jpg']);
});

test('template feed samples the mounted container for the current channel controller', async () => {
  const format = formats.find((item) => item.prefix === 'nativeExpress');
  assert.equal(new format.Ad({ placementId }).getAdComponent(), undefined);
  const { ad, adapter, supplier } = fixture(format);
  let channelController = new FakeNodeController();
  configCache.materialInspectionConfig = () => ({ enable: 1 });
  adapter.adapter_getAdComponent = () => {
    ad.bridge.nativeExpress_didAdShow(adapter);
    return channelController;
  };

  const firstController = ad.getAdComponent();
  assert.equal(ad.getAdComponent(), firstController);
  channelController = new FakeNodeController();
  const controller = ad.getAdComponent();
  assert.notEqual(controller, firstController);
  assert.equal(materialCaptures.length, 1);
  const { manager, target, sourceId } = materialCaptures[0];
  assert.equal(sourceId, supplier.sdk_id);
  assert.equal(target.window, undefined);
  assert.equal(target.getComponent(), undefined);

  const uiContext = {};
  const node = controller.makeNode(uiContext);
  assert.equal(node.controller, channelController);
  assert.deepEqual(target.getComponent(), { uiContext, componentId: node.componentId });

  ad.mListener.onAdClose = () => assert.equal(manager.finished, true);
  ad.bridge.nativeExpress_didAdClose(adapter);
  assert.equal(target.getComponent(), undefined);
  manager.complete({ status: 0, sampleId: 'feed-sample', urls: ['https://example.com/feed.jpg'] });
  await flush();
  assert.equal(materialReports.length, 1);
  assert.equal(materialReports[0].sample_id, 'feed-sample');
  assert.deepEqual(materialReports[0].image_urls, ['https://example.com/feed.jpg']);
});

test('template feed routes a frequency rejection through the render failure callback', () => {
  const { ad, adapter, supplier } = fixture(formats.find((format) => format.prefix === 'nativeExpress'));
  setAdspotLimits({ imp_limit: 1 });
  frequency.recordValidImpressionForAdspotId(placementId);
  ad.mListener.onRenderSuccess = () => assert.fail('Limited template feed must not report render success');
  let failure;
  ad.mListener.onRenderFail = (error) => { failure = error; };
  ad.bridge.nativeExpress_didAdRenderSuccess(adapter);
  assert.equal(failure?.code, String(errors.ADV_ERR_IMPRESSION_DAILY_LIMIT));
  setAdspotLimits({});
  supplier.request_limit.device_daily_imp_limit = 1;
  frequency.recordValidImpressionForSupplier(supplier);
  ad.bridge.nativeExpress_didAdRenderSuccess(adapter);
  assert.equal(failure?.code, String(errors.ADV_ERR_SUPPLIER_IMPRESSION_DAILY_LIMIT));
});

test('self-rendered feed samples its registered root even if channel registration reports exposure synchronously', async () => {
  const { ad, adapter, supplier } = fixture(formats.find((format) => format.prefix === 'renderFeed'));
  const { AdvGDTRenderFeedAdWrapper } = load(path.resolve(__dirname, '../gdt_adapter/src/main/ets/gdtadapter',
    'AdvGDTRenderFeedAdapter/AdvGDTRenderFeedAdWrapper.ets'));
  const uiContext = {};
  const rootViewId = 'render-feed-root';
  const clickableIds = ['render-feed-button'];
  const captureComponent = { uiContext, componentId: rootViewId };
  const wrapper = new AdvGDTRenderFeedAdWrapper({
    getAdData: () => ({}),
    registerViewForInteraction(context, viewId, ids) {
      assert.deepEqual([context, viewId, ids], [uiContext, rootViewId, clickableIds]);
      ad.bridge.renderFeed_didAdShow(adapter);
      assert.deepEqual(materialCaptures[0].target.getComponent(), captureComponent);
    }
  });
  configCache.materialInspectionConfig = () => ({ enable: 1 });
  ad.mListener.onRenderSuccess = (delivered) => {
    assert.equal(delivered, wrapper);
    delivered.registerViewForInteraction(uiContext, rootViewId, clickableIds);
  };

  ad.bridge.renderFeed_didAdRenderSuccess(adapter, wrapper);
  ad.bridge.renderFeed_didAdShow(adapter);
  assert.equal(materialCaptures.length, 1);
  const { manager, target, sourceId } = materialCaptures[0];
  assert.equal(sourceId, supplier.sdk_id);
  assert.equal(target.window, undefined);
  manager.complete({ status: 0, sampleId: 'render-feed-sample', urls: ['https://example.com/render-feed.jpg'] });
  await flush();
  assert.equal(materialReports.length, 1);
  assert.equal(materialReports[0].sample_id, 'render-feed-sample');
});

test('self-rendered feed keeps root registration scoped to each wrapper', () => {
  const { ad, adapter } = fixture(formats.find((format) => format.prefix === 'renderFeed'));
  const wrapper = {
    registerViewForInteraction(context, viewId) { registerRenderFeedRootView(this, context, viewId); }
  };
  const otherWrapper = {};
  const uiContext = {};
  const rootViewId = 'render-feed-root';
  configCache.materialInspectionConfig = () => ({ enable: 1 });
  ad.bridge.renderFeed_didAdRenderSuccess(adapter, wrapper);
  wrapper.registerViewForInteraction(uiContext, rootViewId, []);
  registerRenderFeedRootView(otherWrapper, {}, 'other-feed-root');
  ad.bridge.renderFeed_didAdShow(adapter);
  assert.equal(materialCaptures.length, 1);
  assert.deepEqual(materialCaptures[0].target.getComponent(), { uiContext, componentId: rootViewId });
  wrapper.registerViewForInteraction(uiContext, '', []);
  assert.equal(materialCaptures[0].target.getComponent(), undefined);
  materialCaptures[0].manager.complete({ status: 1 });
});

test('self-rendered feed checks display frequency before delivering its wrapper', () => {
  const { ad, adapter, supplier } = fixture(formats.find((format) => format.prefix === 'renderFeed'));
  const delivered = [];
  const failures = [];
  ad.mListener.onRenderSuccess = (wrapper) => delivered.push(wrapper);
  ad.mListener.onRenderFail = (error) => failures.push(error);

  const wrapper = {};
  ad.bridge.renderFeed_didAdRenderSuccess(adapter, wrapper);
  assert.equal(delivered.length, 1);
  assert.equal(delivered[0], wrapper);
  assert.deepEqual(failures, []);

  setAdspotLimits({ click_limit: 1 });
  frequency.recordClickForAdspotId(placementId);
  ad.bridge.renderFeed_didAdRenderSuccess(adapter, {});
  assert.equal(delivered.length, 1);
  assert.equal(failures.length, 1);
  assert.equal(failures[0].code, String(errors.ADV_ERR_CLICK_DAILY_LIMIT));
  setAdspotLimits({});
  supplier.request_limit.device_daily_click_limit = 1;
  frequency.recordClickForSupplier(supplier);
  ad.bridge.renderFeed_didAdRenderSuccess(adapter, {});
  assert.equal(delivered.length, 1);
  assert.equal(failures.length, 2);
  assert.equal(failures[1].code, String(errors.ADV_ERR_SUPPLIER_CLICK_DAILY_LIMIT));
});

test('one adspot request covers cached strategy and refresh, and exhaustion blocks both paths', () => {
  setAdspotLimits({ req_limit: 2 });
  const original = new AdvanceStrategyModel();
  const refreshed = new AdvanceStrategyModel();
  refreshed.setting.enable_strategy_cache = 1;
  const cacheReads = [];
  const writes = [];
  const requests = [];
  let cached = original;
  configCache.strategyForAdspot = (id) => { cacheReads.push(id); return cached; };
  configCache.cacheStrategy = (id, strategy) => writes.push({ id, strategy });
  strategyRequest.requestAdStrategy = (config, callback) => requests.push({ config, callback });

  const first = fixture(formats[0]).ad;
  const executions = [];
  first.loadSuppliersConcurrently = () => executions.push(first.strategyModel);
  first.loadAd();
  assert.deepEqual(executions, [original]);
  assert.equal(requests.length, 1);
  requests[0].callback(undefined, refreshed);
  assert.deepEqual(writes, [{ id: placementId, strategy: refreshed }]);
  assert.deepEqual(executions, [original]);

  const second = fixture(formats[1]).ad;
  const failed = new errors.AdvanceError(errors.ADV_ERR_NET_EXCEPTION, 'request failed');
  let failure;
  second.mListener.onAdLoadFailed = (error) => { failure = error; };
  cached = undefined;
  second.loadAd();
  assert.equal(requests.length, 2);
  requests[1].callback(failed, undefined);
  assert.equal(failure, failed);

  const limited = fixture(formats[2]).ad;
  limited.mListener.onAdLoadFailed = (error) => { failure = error; };
  cached = refreshed;
  limited.loadSuppliersConcurrently = () => assert.fail('Limited load must not execute cached strategy');
  limited.loadAd();
  assert.equal(failure?.code, String(errors.ADV_ERR_REQUEST_DAILY_LIMIT));
  assert.deepEqual(cacheReads, [placementId, placementId]);
  assert.equal(requests.length, 2);
});

function prepareCacheHit() {
  const format = formats[0];
  const { ad, adapter, supplier, key } = fixture(format);
  ad.allSuppliers = [];
  ad.adapterMap.clear();
  ad.winAdapter = undefined;
  const strategy = new AdvanceStrategyModel();
  strategy.suppliers = [supplier];
  strategy.setting.parallel_group = [[supplier.priority]];
  ad.strategyModel = strategy;
  cache.cacheAdIfAbsent(adapter, 50, 60, 'original', key);
  return { ad, adapter, supplier, key };
}

test('cache-hit loading preserves the original request, price and expiry without another ADN request', async () => {
  const { ad, adapter, supplier, key } = prepareCacheHit();
  supplier.request_limit.device_daily_req_limit = 1;
  supplier.request_limit.device_request_interval = 60000;
  const firstRequestTime = now;
  assert.equal(frequency.consumeRequestQuotaForSupplier(supplier, false), undefined);
  now += 10000;
  ad.loadSuppliersConcurrently();
  await Promise.resolve();
  assert.equal(ad.winAdapter, adapter);
  assert.equal(adapter.isFromCache, true);
  assert.equal(adapter.price, 50);
  assert.equal(supplier.cachedReqId, 'original');
  assert.equal(cache.getAdCacheModelFromCachedKey(key).cachedTimestamp, 1000000);
  assert.equal(supplierFrequencyRecord().requestCount, 1);
  assert.equal(supplierFrequencyRecord().lastRequestTimestamp, firstRequestTime);
  assert.equal(timers.size, 0);
});

test('a supplier exposure limit rejects a cache hit before rebinding its adapter', async () => {
  const { ad, adapter, supplier, key } = prepareCacheHit();
  supplier.request_limit.device_daily_imp_limit = 1;
  supplier.failedtk = ['failed?time=__TIME__'];
  frequency.recordValidImpressionForSupplier(supplier);
  ad.loadSuppliersConcurrently();
  await flush();

  assert.equal(ad.winAdapter, undefined);
  assert.equal(adapter.bridge, undefined);
  assert.equal(adapter.isFromCache, false);
  assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, adapter);
  assert.equal(supplierFrequencyRecord().requestCount, 0);
  assert.match(reportUrls.at(-1), /t_msg=err_9507$/);
});

test('initialization finishing after timeout cannot rebind a cached adapter', async () => {
  const { ad, adapter, key } = prepareCacheHit();
  let finishInit;
  adn.loadADN = () => new Promise((resolve) => { finishInit = resolve; });
  ad.loadSuppliersConcurrently();
  ad.observeLoadAdTimeout();
  finishInit();
  await Promise.resolve();
  assert.equal(adapter.isFromCache, false);
  assert.equal(adapter.bridge, undefined);
  assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, adapter);
  assert.equal(ad.allSuppliers[0].loadAdState, AdvanceAdnLoadAdState.timeout);
  assert.equal(supplierFrequencyRecord(), undefined);
});

function runTimers(delay) {
  for (const [id, timer] of [...timers]) {
    if (timer.delay === delay && timers.delete(id)) timer.callback();
  }
}

function preloadPolicy(overrides = {}) {
  return AdvanceStrategyModel.fromJson({
    code: 200,
    suppliers: [
      { sdk_id: 'other-source', priority: 1, enable_cache: 1 },
      { id: '3', sdk_id: 'source', adspotid: 'channel-slot', priority: 2, enable_cache: 1, cache_timeout: 75,
        is_head_bidding: 1, timeout: 600, custom_params: '{"channelFlag":2}',
        loadedtk: ['loaded?time=__TIME__'], loadendtk: ['loadend?time=__TIME__'],
        succeedtk: ['succeed?time=__TIME__'], failedtk: ['failed?time=__TIME__'],
        imptk: ['exposed?time=__TIME__'], ...overrides }
    ],
    setting: { parallel_timeout: 250, head_bidding_group: [2] },
    server_reward: { name: 'credits', count: 3 }
  });
}

function mockPreload(format) {
  const requests = [];
  const created = [];
  const initialized = [];
  const writes = [];
  strategyRequest.requestAdStrategy = (config, callback) => requests.push({ config, callback });
  configCache.cacheStrategy = (id, strategy) => writes.push({ id, strategy });
  adn.loadADN = async (supplier) => { initialized.push(supplier); };
  const CommonAdapter = common[format.Ad.name.replace('Advance', 'AdvanceCommon') + 'Adapter'];
  adn.generateAdnAdapter = async (unitData) => {
    const adapter = new class extends CommonAdapter {
      loads = 0;
      renders = 0;
      shows = 0;
      adapter_loadAd() { this.loads++; }
      adapter_render() { this.renders++; }
      adapter_showAd() { this.shows++; }
      adapter_getAdComponent() { return this; }
    }(unitData);
    created.push(adapter);
    return adapter;
  };
  return { requests, created, initialized, writes };
}

test('a supplier request-limit failure falls through to the next waterfall group', async () => {
  const format = formats[0];
  const { requests, created, initialized } = mockPreload(format);
  const strategy = preloadPolicy({ is_head_bidding: 0, request_limit: { device_daily_req_limit: 1 } });
  strategy.setting.head_bidding_group = [];
  strategy.setting.parallel_group = [[2], [1]];
  const [fallback, limited] = strategy.suppliers;
  fallback.adspotid = 'fallback-channel-slot';
  assert.equal(frequency.consumeRequestQuotaForSupplier(limited, false), undefined);

  const ad = new format.Ad({ placementId });
  ad.loadAd();
  requests[0].callback(undefined, strategy);
  await flush();

  assert.deepEqual(initialized, [limited, fallback]);
  assert.equal(limited.loadAdState, AdvanceAdnLoadAdState.failed);
  assert.ok(reportUrls.some((url) => url.endsWith('t_msg=err_9505')));
  assert.equal(created.length, 1);
  assert.equal(created[0].unitData.placementId, fallback.adspotid);
  assert.equal(created[0].loads, 1);
  assert.equal(supplierFrequencyRecord(limited.sdk_id).requestCount, 1);
  assert.equal(supplierFrequencyRecord(fallback.sdk_id).requestCount, 1);
  created[0].bridge.splash_didAdLoaded(created[0], 50);
  assert.equal(ad.winAdapter, created[0]);
});

for (const format of formats) {
  test(`${format.prefix}: consuming an ad preloads the same source for the next request`, async () => {
    const { requests, created, initialized } = mockPreload(format);
    const config = { placementId, adWidth: 320, adHeight: 180, rewardVideoModel: { userId: 'user' } };
    const ad = new format.Ad(config);
    const loaded = [];
    ad.setAdListener({ onAdLoaded: (info) => loaded.push(info) });
    ad.loadAd();
    requests[0].callback(undefined, preloadPolicy());
    await flush();
    const first = created[0];
    first.bridge[`${format.prefix}_didAdLoaded`](first, 50);
    assert.equal(loaded.length, 1);

    if (!format.embedded) {
      runTimers(0);
      assert.equal(requests.length, 1, 'the display entry point has not been called');
      ad.showAd({});
      ad.showAd({});
    }
    assert.equal(cache.getAdCacheModelFromCachedKey('source'), undefined);
    assert.equal(requests.length, 1, 'preload starts after foreground callbacks');
    assert.equal(timers.size, 1, 'each ad object schedules only one preload');
    runTimers(0);
    assert.equal(requests.length, 2);
    const preloadRequest = requests[1];
    assert.equal(preloadRequest.config.placementId, placementId);
    assert.notEqual(preloadRequest.config.reqId, config.reqId);

    const strategy = preloadPolicy({ adspotid: 'updated-channel-slot' });
    strategy.setting.head_bidding_group = [1];
    preloadRequest.callback(undefined, strategy);
    await flush();
    assert.equal(initialized.length, 2);
    assert.equal(initialized[1], strategy.suppliers[1]);
    const next = created[1];
    assert.equal(next.unitData.placementId, 'updated-channel-slot');
    assert.equal(next.unitData.vpWidth, 320);
    assert.equal(next.unitData.vpHeight, 180);
    assert.deepEqual(next.unitData.custom_adn_extra, { channelFlag: 2 });
    assert.equal(next.unitData.timeout, 600);
    assert.equal(next.unitData.rewardVideoModel, config.rewardVideoModel);
    assert.equal(next.unitData.serverRewardName, 'credits');
    assert.equal(next.unitData.serverRewardCount, 3);
    assert.equal(next.loads, 1);
    const trackedEvents = reportUrls.length;
    next.bridge[`${format.prefix}_didAdShow`](next);
    assert.equal(reportUrls.length, trackedEvents);
    next.bridge[`${format.prefix}_didAdLoaded`](next, 73);

    const entry = cache.getAdCacheModelFromCachedKey('source');
    assert.equal(entry.adObject, next);
    assert.equal(entry.sourceReqId, preloadRequest.config.reqId);
    assert.equal(entry.price, 73);
    assert.equal(entry.expireTime, 75);
    assert.equal(next.renders, 0);
    assert.equal(next.shows, 0);
    assert.equal(next.bridge, undefined);
    assert.equal(loaded.length, 1);
    assert.match(reportUrls.at(-1), /^succeed\?.*&bidResult=73$/);
    assert.equal(timers.size, 0);

    const consumer = new format.Ad({ placementId });
    consumer.setAdListener({ onAdLoaded: (info) => loaded.push(info) });
    consumer.loadAd();
    requests[2].callback(undefined, preloadPolicy());
    await flush();
    assert.equal(consumer.winAdapter, next);
    assert.equal(consumer.allSuppliers[0].cachedReqId, entry.sourceReqId);
    assert.equal(loaded[1].fromCache, true);
    assert.equal(next.loads, 1);
    assert.equal(created.length, 2);
    const cacheHitTK = new URLSearchParams(reportUrls.at(-1).split('?')[1]);
    assert.equal(cacheHitTK.get('is_cached'), '1');
    assert.equal(cacheHitTK.get('cached_reqid'), entry.sourceReqId);
  });
}

test('preload skips a filled cache and respects the adspot daily request limit', () => {
  const format = formats[0];
  const { requests } = mockPreload(format);
  setAdspotLimits({ req_limit: 1 });
  const uncached = fixture(format);
  uncached.supplier.enable_cache = 0;
  uncached.ad.showAd({});
  assert.equal(timers.size, 0);

  const { ad, adapter, key } = fixture(format);
  ad.showAd({});
  cache.cacheAdIfAbsent(adapter, 50, 60, 'foreground', key);
  runTimers(0);
  assert.equal(requests.length, 0);
  assert.equal(JSON.parse([...frequencyRecords.values()][0]).requestCount, 0);

  cache.removeAdCacheModelFromCachedKey(key, adapter);
  assert.equal(frequency.consumeRequestQuotaForAdspotId(placementId), undefined);
  fixture(format).ad.showAd({});
  runTimers(0);
  assert.equal(requests.length, 0);
});

test('preload uses the supplier daily request quota and preserves the last regular request time', async () => {
  const format = formats[0];
  const { requests, created } = mockPreload(format);
  const limits = {
    device_daily_req_limit: 2, device_daily_imp_limit: 1, device_daily_click_limit: 1,
    device_request_interval: 1000
  };
  const strategy = preloadPolicy({ request_limit: limits });
  const supplier = strategy.suppliers[1];
  const firstRequestTime = now;
  assert.equal(frequency.consumeRequestQuotaForSupplier(supplier, false), undefined);
  frequency.recordValidImpressionForSupplier(supplier);
  frequency.recordClickForSupplier(supplier);
  now += 100;

  fixture(format).ad.showAd({});
  runTimers(0);
  requests[0].callback(undefined, strategy);
  await flush();
  assert.equal(created.length, 1);
  assert.equal(created[0].loads, 1);
  assert.equal(supplierFrequencyRecord().requestCount, 2);
  assert.equal(supplierFrequencyRecord().lastRequestTimestamp, firstRequestTime);
  created[0].bridge.splash_didAdLoadFailed(created[0], new errors.AdvanceError(1, 'load failed'));

  fixture(format).ad.showAd({});
  runTimers(0);
  requests[1].callback(undefined, preloadPolicy({ request_limit: limits }));
  await flush();
  assert.equal(created.length, 1);
  assert.equal(supplierFrequencyRecord().requestCount, 2);
  assert.match(reportUrls.at(-1), /t_msg=err_9505$/);
  assert.equal(timers.size, 0);
});

test('preload skips supplier quota when a regular request fills the cache during strategy loading', async () => {
  const format = formats[0];
  const { requests, created } = mockPreload(format);
  const { ad, key } = fixture(format);
  ad.showAd({});
  runTimers(0);
  const cachedAd = new FakeAdapter();
  cache.cacheAdIfAbsent(cachedAd, 50, 60, 'foreground', key);
  requests[0].callback(undefined, preloadPolicy());
  await flush();

  assert.equal(created.length, 0);
  assert.equal(cache.getAdCacheModelFromCachedKey(key).adObject, cachedAd);
  assert.equal(supplierFrequencyRecord().requestCount, 0);
  assert.equal(timers.size, 0);
});

test('one active preload per slot and source, with retry on the next ad after strategy failure', () => {
  const format = formats[0];
  const { requests } = mockPreload(format);
  fixture(format).ad.showAd({});
  fixture(format).ad.showAd({});
  runTimers(0);
  assert.equal(requests.length, 1);
  assert.equal(JSON.parse([...frequencyRecords.values()][0]).requestCount, 1);
  requests[0].callback(new errors.AdvanceError(errors.ADV_ERR_NET_FAILED, 'strategy failed'));

  fixture(format).ad.showAd({});
  runTimers(0);
  assert.equal(requests.length, 2);
  requests[1].callback(new errors.AdvanceError(errors.ADV_ERR_NET_FAILED, 'strategy failed'));
});

for (const enableCache of [1, 0]) {
  test(`cached policy decides preload eligibility (enable_cache=${enableCache}); refresh only updates policy cache`,
    async () => {
      const format = formats[0];
      const { requests, created, writes } = mockPreload(format);
      configCache.strategyForAdspot = () => preloadPolicy({ enable_cache: enableCache });
      fixture(format).ad.showAd({});
      runTimers(0);
      await flush();
      assert.equal(created.length, enableCache);
      assert.equal(requests.length, 1);
      const refreshed = preloadPolicy();
      refreshed.setting.enable_strategy_cache = 1;
      requests[0].callback(undefined, refreshed);
      await flush();
      assert.deepEqual(writes, [{ id: placementId, strategy: refreshed }]);
      assert.equal(created.length, enableCache);
      if (enableCache) created[0].bridge.splash_didAdLoaded(created[0], 50);
    });
}

test('a timed-out preload releases its bridge and later callbacks cannot fill the cache', async () => {
  const format = formats[0];
  const { requests, created } = mockPreload(format);
  fixture(format).ad.showAd({});
  runTimers(0);
  requests[0].callback(undefined, preloadPolicy());
  await flush();
  const adapter = created[0];
  const bridge = adapter.bridge;
  runTimers(250);
  assert.equal(adapter.bridge, undefined);
  bridge.splash_didAdLoaded(adapter, 50);
  assert.equal(cache.getAdCacheModelFromCachedKey('source'), undefined);
  assert.match(reportUrls.at(-1), /t_msg=err_9903$/);
  fixture(format).ad.showAd({});
  runTimers(0);
  assert.equal(requests.length, 2);
  requests[1].callback(new errors.AdvanceError(errors.ADV_ERR_NET_FAILED, 'strategy failed'));
});
