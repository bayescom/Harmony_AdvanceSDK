const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const { compileFunction } = require('node:vm');

const ts = require(process.env.ADVANCE_TYPESCRIPT_PATH ||
  '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript');
const bayes = path.resolve(__dirname, '../advancesdk/src/main/ets/bayes');
const component = path.join(bayes, 'advance/utils/MaterialInspection');
const epoch = Date.UTC(2026, 0, 1);
const compiled = new Map();
const white = [255, 255, 255, 255];
const black = [0, 0, 0, 255];
const red = [200, 8, 8, 255];
const green = [8, 200, 8, 255];
const blue = [8, 8, 200, 255];
const settle = () => new Promise(setImmediate);

function fixture() {
  let now = epoch;
  let sequence = 0;
  let timerId = 0;
  const timers = new Map();
  const modules = new Map();
  const windows = new Map();
  const calls = { inspections: [], snapshots: [], componentSnapshots: [], draws: [], packed: [], uploads: [],
    surfaces: [], video: [], closedFiles: [] };
  const settings = {
    config: { enable: 1, exposure_sample_rate: 1, capture_delay_ms: 1000, image_max_size: 500 },
    isAppForeground: true,
    packingSize: () => 8,
    upload: (files) => ({ code: 200, fail_count: 0, urls: files.map((file) => 'https://example.org/' + file.fileName) }),
    surface: () => bitmap(64, 48, red),
    video: () => bitmap(80, 60, green)
  };
  const pixels = [];
  function bitmap(width, height, color) {
    const size = { width, height };
    const pixelMap = {
      size,
      released: 0,
      sample: typeof color === 'function' ? color : () => color,
      async getImageInfo() { return { size }; },
      async readPixels(area) {
        const bytes = new Uint8Array(area.pixels);
        for (let y = 0; y < area.region.size.height; y++) {
          for (let x = 0; x < area.region.size.width; x++) {
            bytes.set(this.sample(x, y), y * area.stride + x * 4);
          }
        }
      },
      async release() { assert.equal(++this.released, 1); }
    };
    pixels.push(pixelMap);
    return pixelMap;
  }
  const contains = (rect, x, y) => x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom;
  class Canvas {
    constructor(pixelMap) { this.pixelMap = pixelMap; }
    drawColor({ red, green, blue, alpha }) {
      this.pixelMap.sample = () => [red, green, blue, alpha];
    }
    clipRect(rect) { this.clip = rect; }
    drawImageRectWithSrc(source, src, dst) {
      const previous = this.pixelMap.sample;
      const clip = this.clip;
      calls.draws.push({ source, src, dst, clip });
      this.pixelMap.sample = (x, y) => {
        if (!contains(dst, x, y) || (clip && !contains(clip, x, y))) return previous(x, y);
        const sx = src.left + (src.right - src.left) * (x - dst.left) / (dst.right - dst.left);
        const sy = src.top + (src.bottom - src.top) * (y - dst.top) / (dst.bottom - dst.top);
        return source.sample(sx, sy);
      };
    }
  }
  const stubs = new Map([
    ['@kit.ArkUI', { window: { findWindow: (name) => windows.get(name) } }],
    ['@kit.ArkTS', { util: { generateRandomUUID: () => 'sample-' + ++sequence } }],
    ['@kit.BasicServicesKit', { systemDateTime: { TimeType: { STARTUP: 0 }, getUptime: () => now - epoch } }],
    ['@kit.ArkGraphics2D', { drawing: { Canvas, SamplingOptions: class {}, FilterMode: { FILTER_MODE_LINEAR: 1 } } }],
    ['@kit.CryptoArchitectureKit', { cryptoFramework: {
      createMd(algorithm) {
        assert.equal(algorithm, 'SHA256');
        const hash = createHash('sha256');
        return { async update({ data }) { hash.update(data); }, async digest() { return { data: hash.digest() }; } };
      }
    } }],
    ['@kit.ImageKit', { image: {
      PixelMapFormat: { RGBA_8888: 3 },
      async createPixelMap(_buffer, { size }) { return bitmap(size.width, size.height, black); },
      async createPixelMapFromSurface(id, region) {
        calls.surfaces.push({ id, region, now });
        return settings.surface();
      },
      createImagePacker() {
        return {
          async packing(pixelMap, { format, quality }) {
            assert.equal(format, 'image/jpeg');
            assert.equal(pixelMap.released, 0);
            const { width, height } = pixelMap.size;
            const color = pixelMap.sample(Math.floor(width / 2), Math.floor(height / 2));
            calls.packed.push({ width, height, quality, color });
            const output = new Uint8Array(settings.packingSize(width, quality));
            output.set(color.slice(0, output.length));
            return output.buffer;
          },
          async release() {}
        };
      }
    } }],
    ['@kit.CoreFileKit', { fileIo: {
      OpenMode: { READ_ONLY: 0 },
      async open(path) { return { fd: 10, path }; },
      async close(file) { calls.closedFiles.push(file); }
    } }],
    ['@kit.MediaKit', { media: {
      AVImageQueryOptions: { AV_IMAGE_QUERY_CLOSEST: 3 },
      async createAVImageGenerator() {
        return {
          async fetchFrameByTime(timeUs, queryMode) {
            calls.video.push({ timeUs, queryMode, fd: this.fdSrc.fd });
            return settings.video();
          },
          async release() {}
        };
      }
    } }],
    [path.join(bayes, 'basic/BYLog.ets'), { BYLog: { printE() {} } }],
    [path.join(bayes, 'basic/BYSetting.ets'), { BYSetting: { get: () => settings } }],
    [path.join(bayes, 'advance/cache/AdvConfigCacheManager.ets'), {
      AdvConfigCacheManager: { materialInspectionConfig: () => settings.config }
    }],
    [path.join(bayes, 'advance/net/AdvanceNetwork.ets'), { default: { shared: () => ({
      async uploadImageFiles(files) {
        calls.uploads.push(files);
        return settings.upload(files);
      }
    }) } }]
  ]);
  function load(file) {
    if (stubs.has(file)) return stubs.get(file);
    if (modules.has(file)) return modules.get(file).exports;
    if (!compiled.has(file)) {
      const result = ts.transpileModule(readFileSync(file, 'utf8'), {
        fileName: file.replace(/\.ets$/, '.ts'),
        compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 },
        reportDiagnostics: true
      });
      assert.deepEqual(result.diagnostics.filter((d) => d.category === ts.DiagnosticCategory.Error), []);
      compiled.set(file, result.outputText);
    }
    const module = { exports: {} };
    modules.set(file, module);
    compileFunction(compiled.get(file), ['require', 'module', 'exports', 'setTimeout', 'clearTimeout', 'Date'],
      { filename: file })(
      (id) => load(id.startsWith('.') ? path.resolve(path.dirname(file), id) + '.ets' : id),
      module, module.exports,
      (callback, delay) => { timers.set(++timerId, { callback, at: now + delay }); return timerId; },
      (id) => timers.delete(id),
      class extends Date { static now() { return now; } });
    return module.exports;
  }
  const { AdvMaterialCaptureManager: Manager, AdvMaterialCaptureStatus: status } =
    load(path.join(component, 'AdvMaterialCaptureManager.ets'));
  function target(capture = () => bitmap(100, 80, white), options = {}) {
    const inspectTree = (componentId) => {
      calls.inspections.push({ at: now - epoch, componentId });
      return JSON.stringify(options.inspectorTree ?? { $type: 'root' });
    };
    return {
      window: {
        isWindowShowing: () => options.showing ?? true,
        getWindowProperties: () => ({
          isPrivacyMode: options.privacy ?? false,
          windowRect: { width: options.width ?? 100, height: options.height ?? 80 }
        }),
        getUIContext: () => ({
          vp2px: (vp) => vp * 2,
          getFrameNodeById: (id) => options.nodes?.[id] ?? null,
          getFrameNodeByUniqueId: (id) => options.nodesById?.[id] ?? null,
          getFilteredInspectorTree: () => inspectTree(),
          getFilteredInspectorTreeById: (id) => inspectTree(id)
        }),
        async snapshot() { calls.snapshots.push(now - epoch); return capture(); }
      },
      componentId: options.componentId,
      getVideoSource: options.getVideoSource
    };
  }
  function componentContext(capture, options) {
    const name = 'component-window';
    windows.set(name, target(() => assert.fail('Expected a component snapshot'), options).window);
    return {
      getWindowName: () => name,
      getComponentSnapshot: () => ({
        async get(id, snapshotOptions) {
          calls.componentSnapshots.push({ at: now - epoch, id, options: snapshotOptions });
          return capture();
        }
      })
    };
  }
  async function advance(ms) {
    const end = now + ms;
    for (;;) {
      const due = [...timers.entries()].sort((a, b) => a[1].at - b[1].at)[0];
      if (!due || due[1].at > end) break;
      const [id, timer] = due;
      timers.delete(id);
      now = timer.at;
      timer.callback();
      await settle();
    }
    now = end;
    await settle();
  }
  return { Manager, status, settings, target, componentContext, bitmap, advance, calls, pixels, timers };
}

function frameNode(x, y, width, height, parent = null, clip = false) {
  return {
    isAttached: () => true, isVisible: () => true, getOpacity: () => 1, isClipToFrame: () => clip,
    getPositionToWindowWithTransform: () => ({ x, y }), getMeasuredSize: () => ({ width, height }),
    getParent: () => parent
  };
}

function videoRenderTree(nodeType = 'Video') {
  return {
    inspectorTree: { $type: 'root', $children: [{ $type: 'Stack', $children: [{ $type: nodeType, $ID: 7 }] }] },
    nodesById: { 7: frameNode(0, 0, 100, 80) }
  };
}

test('disabled capture, invalid image limits and missing targets are rejected before scheduling a frame', async () => {
  const f = fixture();
  const defaults = f.settings.config;
  for (const [config, status] of [
    [undefined, f.status.disabled],
    [{ ...defaults, enable: 0 }, f.status.disabled],
    [{ ...defaults, image_max_size: undefined }, f.status.invalidConfiguration],
    [{ ...defaults, image_max_size: 0 }, f.status.invalidConfiguration]
  ]) {
    f.settings.config = config;
    const result = new f.Manager().startCaptureIfNeeded(f.target(), 'source');
    assert.equal(f.timers.size, 0);
    assert.equal((await result).status, status);
  }

  f.settings.config = defaults;
  const missingTarget = new f.Manager().startCaptureIfNeeded(undefined, 'source');
  assert.equal(f.timers.size, 0);
  assert.equal((await missingTarget).status, f.status.invalidInput);
  assert.equal(f.calls.uploads.length, 0);
});

test('stopping before the first frame cancels the timer and prevents reuse', async () => {
  const f = fixture();
  const manager = new f.Manager();
  const result = manager.startCaptureIfNeeded(f.target(), 'source');
  assert.equal(f.timers.size, 1);
  manager.finishCapture();
  assert.equal(f.timers.size, 0);
  assert.equal((await result).status, f.status.captureStopped);
  assert.equal((await manager.startCaptureIfNeeded(f.target(), 'source')).status, f.status.alreadyStarted);
  assert.equal(f.calls.inspections.length, 0);
  assert.equal(f.calls.snapshots.length, 0);
});

test('an image is sampled once after the configured delay and cropped to its visible component area', async () => {
  const f = fixture();
  f.settings.config.capture_delay_ms = 750;
  const parent = frameNode(5, 0, 50, 100, null, true);
  const node = frameNode(15, 10, 60, 60, parent);
  const target = f.target(() => f.bitmap(200, 160, white), {
    componentId: 'material', nodes: { material: node },
    getVideoSource: () => { throw new Error('playback bounds unavailable'); }
  });
  const result = new f.Manager().startCaptureIfNeeded(target, 'source');
  await f.advance(749);
  assert.equal(f.calls.snapshots.length, 0);
  await f.advance(1);
  const capture = await result;
  assert.equal(capture.status, f.status.uploaded);
  assert.deepEqual(capture.urls, ['https://example.org/sample-1_0.jpg']);
  assert.deepEqual(f.calls.inspections, [{ at: 750, componentId: 'material' }]);
  assert.deepEqual(f.calls.snapshots, [750]);
  assert.deepEqual(f.calls.draws[0].src, { left: 60, top: 40, right: 120, bottom: 160 });
  assert.ok(f.pixels.every((pixelMap) => pixelMap.released === 1));
});

test('a mounted Banner uses a component snapshot and retains only the visible part of its container', async () => {
  const f = fixture();
  const parent = frameNode(5, 0, 50, 100, null, true);
  const node = frameNode(15, 10, 60, 60, parent);
  const uiContext = f.componentContext(() => f.bitmap(60, 60, red), {
    nodes: { banner: node }
  });
  let component;
  const pending = new f.Manager().startCaptureIfNeeded({ getComponent: () => component }, 'banner-source');
  await f.advance(999);
  component = { uiContext, componentId: 'banner' };
  await f.advance(1);
  assert.equal((await pending).status, f.status.uploaded);
  assert.deepEqual(f.calls.componentSnapshots,
    [{ at: 1000, id: 'banner', options: { waitUntilRenderFinished: true } }]);
  assert.deepEqual(f.calls.inspections, [{ at: 1000, componentId: 'banner' }]);
  assert.deepEqual(f.calls.snapshots, []);
  assert.deepEqual(f.calls.draws[0].src, { left: 0, top: 0, right: 30, bottom: 60 });
  assert.ok(f.pixels.every((pixelMap) => pixelMap.released === 1));
});

test('background, private, hidden or unmounted capture targets do not request a snapshot', async () => {
  const f = fixture();
  f.settings.isAppForeground = false;
  let result = new f.Manager().startCaptureIfNeeded(f.target(), 'source');
  await f.advance(1000);
  assert.equal((await result).status, f.status.applicationInactive);

  f.settings.isAppForeground = true;
  const node = frameNode(10, 10, 40, 20);
  node.isVisible = () => false;
  for (const target of [f.target(undefined, { privacy: true }),
    f.target(undefined, { componentId: 'material', nodes: { material: node } }),
    { ...f.target(), getComponent: () => undefined }]) {
    result = new f.Manager().startCaptureIfNeeded(target, 'source');
    await f.advance(1000);
    assert.equal((await result).status, f.status.viewUnavailable);
  }
  assert.equal(f.calls.snapshots.length, 0);
});

test('a video in a feed container uploads the first frame when the container scrolls offscreen', async () => {
  const f = fixture();
  const componentId = 'feed-card';
  const node = frameNode(0, 0, 80, 60);
  const uiContext = f.componentContext(() => f.bitmap(80, 60, red), {
    ...videoRenderTree('XComponent'),
    nodes: { [componentId]: node }
  });
  const target = { getComponent: () => ({ uiContext, componentId }) };
  const result = new f.Manager().startCaptureIfNeeded(target, 'feed-source');
  await f.advance(1000);
  assert.equal(f.calls.componentSnapshots.length, 1);
  assert.equal(f.calls.uploads.length, 0);

  node.getPositionToWindowWithTransform = () => ({ x: 0, y: 200 });
  await f.advance(2000);
  assert.equal(f.timers.size, 0);
  const capture = await result;
  assert.equal(capture.status, f.status.uploaded);
  assert.deepEqual(capture.urls, ['https://example.org/sample-1_0.jpg']);
  assert.deepEqual(f.calls.inspections, [{ at: 1000, componentId }]);
  assert.deepEqual(f.calls.componentSnapshots.map(({ at }) => at), [1000]);
  assert.deepEqual(f.calls.snapshots, []);
  assert.ok(f.pixels.every((pixelMap) => pixelMap.released === 1));
});

test('hidden Video and fully clipped XComponent nodes keep the sample at one frame', async () => {
  const f = fixture();
  const hiddenParent = frameNode(0, 0, 100, 80);
  hiddenParent.isVisible = () => false;
  const clippingParent = frameNode(0, 0, 20, 20, null, true);
  const target = f.target(undefined, {
    inspectorTree: { $type: 'root', $children: [
      { $type: 'Image', $ID: 5 },
      { $type: 'Video', $ID: 7 },
      { $type: 'XComponent', $ID: 8 }
    ] },
    nodesById: {
      7: frameNode(0, 0, 100, 80, hiddenParent),
      8: frameNode(20, 0, 40, 40, clippingParent)
    },
    getVideoSource: () => ({})
  });
  const waiting = new f.Manager().startCaptureIfNeeded(target, 'source');
  await f.advance(5000);
  assert.equal((await waiting).status, f.status.uploaded);
  assert.deepEqual(f.calls.snapshots, [1000]);
  assert.equal(f.calls.uploads[0].length, 1);
});

test('a visible XComponent node triggers three frames', async () => {
  const f = fixture();
  delete f.settings.config.capture_delay_ms;
  const target = f.target(undefined, videoRenderTree('XComponent'));
  const waiting = new f.Manager().startCaptureIfNeeded(target, 'source');
  await f.advance(5000);
  assert.equal((await waiting).status, f.status.uploaded);
  assert.deepEqual(f.calls.snapshots, [1000, 3000, 5000]);
  assert.equal(f.calls.uploads[0].length, 3);
});

test('a visible Video node triggers three frames and black regions can use the Surface', async () => {
  const f = fixture();
  const colors = [red, green, blue];
  f.settings.surface = () => f.bitmap(64, 48, colors[f.calls.surfaces.length - 1]);
  const target = f.target(() => f.bitmap(100, 80, black), {
    ...videoRenderTree(),
    getVideoSource: () => ({ surfaceId: 'playback-surface', surfaceSize: { width: 64, height: 48 } })
  });
  const waiting = new f.Manager().startCaptureIfNeeded(target, 'video-source');
  await f.advance(4999);
  assert.deepEqual(f.calls.snapshots, [1000, 3000]);
  assert.equal(f.calls.uploads.length, 0);
  await f.advance(1);
  const result = await waiting;
  assert.equal(result.status, f.status.uploaded);
  assert.deepEqual(f.calls.snapshots, [1000, 3000, 5000]);
  assert.deepEqual(f.calls.inspections, [{ at: 1000, componentId: undefined }]);
  assert.deepEqual(f.calls.surfaces.map(({ id }) => id), Array(3).fill('playback-surface'));
  assert.deepEqual(f.calls.packed.map(({ color }) => color), colors);
  assert.equal(f.calls.uploads[0].length, 3);
  assert.ok(f.pixels.every((pixelMap) => pixelMap.released === 1));
});

test('a black region falls back to the local video position and a late frame is released after closing', async () => {
  const f = fixture();
  f.settings.surface = () => { throw new Error('no surface buffer'); };
  let releaseSnapshot;
  const deferred = new Promise((resolve) => { releaseSnapshot = resolve; });
  const target = f.target(() => f.calls.snapshots.length === 1 ? f.bitmap(100, 80, black) : deferred, {
    ...videoRenderTree(),
    getVideoSource: () => ({ surfaceId: 'video', surfaceSize: { width: 64, height: 48 },
      filePath: '/local/cached.mp4', positionMs: 1250 })
  });
  const manager = new f.Manager();
  const result = manager.startCaptureIfNeeded(target, 'video-source');
  await f.advance(3000);
  assert.deepEqual(f.calls.video, [{ timeUs: 1250000, queryMode: 3, fd: 10 }]);
  assert.deepEqual(f.calls.closedFiles, [{ fd: 10, path: '/local/cached.mp4' }]);
  manager.finishCapture();
  assert.equal((await result).status, f.status.uploaded);
  assert.equal(f.calls.uploads[0].length, 1);
  const late = f.bitmap(100, 80, black);
  releaseSnapshot(late);
  await settle();
  assert.equal(late.released, 1);
  assert.ok(f.pixels.every((pixelMap) => pixelMap.released === 1));
  assert.equal(f.timers.size, 0);
});

test('JPEG compression reduces quality and dimensions to meet the configured byte limit', async () => {
  const f = fixture();
  f.settings.config.image_max_size = 1;
  f.settings.packingSize = (width, quality) => width > 960 || quality > 78 ? 2048 : 512;
  const target = f.target(() => f.bitmap(1600, 800, white), { width: 1600, height: 800 });
  const waiting = new f.Manager().startCaptureIfNeeded(target, 'source');
  await f.advance(1000);
  assert.equal((await waiting).status, f.status.uploaded);
  assert.deepEqual(f.calls.packed.map(({ width, quality }) => [width, quality]),
    [[1280, 88], [1280, 78], [1280, 68], [960, 88], [960, 78]]);
  assert.equal(f.calls.uploads[0][0].data.byteLength, 512);
  assert.ok(f.pixels.every((pixelMap) => pixelMap.released === 1));
});

test('upload failure releases the fingerprint and similar pictures deduplicate by source for 24 hours', async () => {
  const f = fixture();
  const sample = async (source, color) => {
    const waiting = new f.Manager().startCaptureIfNeeded(f.target(() => f.bitmap(100, 80, color)), source);
    await f.advance(1000);
    return (await waiting).status;
  };
  const upload = f.settings.upload;
  f.settings.upload = () => ({ code: 206, fail_count: 1, urls: [] });
  assert.equal(await sample('source', red), f.status.uploadFailed);
  f.settings.upload = upload;
  assert.equal(await sample('source', red), f.status.uploaded);
  assert.equal(await sample('source', [198, 11, 8, 255]), f.status.duplicate);
  assert.equal(await sample('other-source', red), f.status.uploaded);
  await f.advance(24 * 60 * 60 * 1000);
  assert.equal(await sample('source', red), f.status.uploaded);
  assert.equal(f.calls.uploads.length, 4);
});

test('distinct video material needs two matching frames to be treated as a duplicate', async () => {
  const f = fixture();
  const sample = async (colors) => {
    let index = 0;
    const target = f.target(() => f.bitmap(100, 80, colors[index++]), videoRenderTree());
    const waiting = new f.Manager().startCaptureIfNeeded(target, 'video-source');
    await f.advance(5000);
    return (await waiting).status;
  };
  assert.equal(await sample([red, green, blue]), f.status.uploaded);
  assert.equal(await sample([red, white, [220, 220, 10, 255]]), f.status.uploaded);
  assert.equal(await sample([red, green, white]), f.status.duplicate);
  assert.equal(f.calls.surfaces.length, 0);
});
