const assert = require('node:assert/strict');
const { test } = require('node:test');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const { compileFunction } = require('node:vm');
const ts = require(process.env.ADVANCE_TYPESCRIPT_PATH ||
  '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript');
const advance = path.resolve(__dirname, '../advancesdk/src/main/ets/bayes/advance');

function load(name, imports = {}, scheduleTimeout = setTimeout, cancelTimeout = clearTimeout) {
  const file = path.join(advance, name + '.ets');
  const module = { exports: {} };
  const compiled = ts.transpileModule(readFileSync(file, 'utf8'), {
    fileName: file.replace(/\.ets$/, '.ts'),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }
  });
  compileFunction(compiled.outputText, ['require', 'module', 'exports', 'setTimeout', 'clearTimeout'], { filename: file })(
    (id) => { assert.ok(id in imports, 'Unexpected import: ' + id); return imports[id]; },
    module, module.exports, scheduleTimeout, cancelTimeout);
  return module.exports;
}

const errors = load('define/AdvanceError');
const boundary = 'Advance-test-boundary';

function fixture() {
  const requests = [];
  const timeouts = [];
  const http = {
    RequestMethod: { POST: 'POST' },
    HttpDataType: { STRING: 0, OBJECT: 1 },
    createHttp() {
      let request;
      return {
        request(url, options, callback) {
          const record = (complete) => {
            request = { url, options, destroyed: 0, reject: (error) => complete(error),
              respond: (responseCode, result) => complete(undefined, {
                responseCode, result,
                resultType: typeof result === 'string' ? http.HttpDataType.STRING : http.HttpDataType.OBJECT
              }) };
            requests.push(request);
          };
          if (callback) {
            record(callback);
            return;
          }
          return new Promise((resolve, reject) => {
            record((error, response) => error ? reject(error) : resolve(response));
          });
        },
        destroy() { request.destroyed++; }
      };
    }
  };
  const { default: Network } = load('net/AdvanceNetwork', {
    '@ohos.net.http': { default: http },
    '@ohos.bundle.bundleManager': { default: {} },
    '@kit.ArkTS': { util: {
      generateRandomUUID: () => 'test-boundary',
      TextEncoder: { create: () => ({ encodeInto: (value) => new TextEncoder().encode(value) }) }
    } },
    '../../basic/BYLog': { BYLog: { debug() {}, error() {}, warn() {}, printE() {} } },
    '../config/AdvanceSetting': { AdvanceSetting: { get: () => ({ useHttps: true }) } },
    '../define/AdvanceConstant': {},
    '../define/AdvanceError': errors,
    '../model/AdvanceNetModel': {}
  }, (callback, delay) => timeouts.push({ callback, delay }), () => {});
  return { network: Network.shared(), requests, timeouts };
}

test('image upload sends original bytes in repeated images parts and returns partial success', async () => {
  const { network, requests } = fixture();
  const images = [
    { fileName: '素材.PNG', data: Uint8Array.of(0x89, 0x00, 0xff).buffer },
    { fileName: 'photo.jpeg', data: Uint8Array.of(0xff, 0xd8).buffer }
  ];
  const upload = network.uploadImageFiles(images);
  const [request] = requests;
  assert.equal(request.url, 'https://cruiser.bayescom.cn/upload_images');
  assert.equal(request.options.method, 'POST');
  assert.equal(request.options.header['Content-Type'], 'multipart/form-data; boundary=' + boundary);
  assert.equal(request.options.connectTimeout, 15000);
  assert.equal(request.options.readTimeout, 15000);

  const expected = Buffer.concat([
    Buffer.from('--' + boundary + '\r\nContent-Disposition: form-data; name="images"; filename="素材.PNG"\r\n' +
      'Content-Type: image/png\r\n\r\n'),
    Buffer.from(images[0].data),
    Buffer.from('\r\n--' + boundary + '\r\nContent-Disposition: form-data; name="images"; filename="photo.jpeg"\r\n' +
      'Content-Type: image/jpeg\r\n\r\n'),
    Buffer.from(images[1].data),
    Buffer.from('\r\n--' + boundary + '--\r\n')
  ]);
  assert.deepEqual(Buffer.from(request.options.extraData), expected);

  const response = { code: 206, msg: 'PARTIAL_SUCCESS', urls: ['https://example.org/image.png'],
    failed: [{ filename: 'photo.jpeg', reason: 'invalid image' }], success_count: 1, fail_count: 1, total: 2 };
  request.respond(207, JSON.stringify(response));
  assert.deepEqual(await upload, response);
  assert.equal(request.destroyed, 1);
});

test('image upload validates count, format, file size and the complete multipart size', async () => {
  const { network, requests } = fixture();
  const image = { fileName: 'material.png', data: new ArrayBuffer(1) };
  const maxImageBytes = 5 * 1024 * 1024;
  const fullImage = { ...image, data: new ArrayBuffer(maxImageBytes) };
  const cases = [
    [[], /1～9/],
    [Array(10).fill(image), /1～9/],
    [[{ ...image, fileName: '../material.png' }], /文件名无效/],
    [[{ ...image, fileName: 'material.tif' }], /图片文件格式/],
    [[{ ...image, data: new ArrayBuffer(0) }], /图片数据/],
    [[{ ...image, data: new ArrayBuffer(maxImageBytes + 1) }], /单张图片/],
    [Array(4).fill(fullImage), /完整上传请求/]
  ];
  for (const [files, message] of cases) {
    await assert.rejects(network.uploadImageFiles(files), (error) => message.test(error.msg));
  }
  assert.equal(requests.length, 0);
});

test('image upload preserves batch results and returns upload-specific errors', async () => {
  const { network, requests } = fixture();
  const file = { fileName: 'material.webp', data: new ArrayBuffer(1) };
  const allFailed = { code: 500, msg: 'ALL_FAILED', success_count: 0, fail_count: 1, total: 1 };
  let upload = network.uploadImageFiles([file]);
  requests[0].respond(200, JSON.stringify(allFailed));
  assert.deepEqual(await upload, allFailed);
  upload = network.uploadImageFiles([file]);
  requests[1].respond(200, '<html>invalid</html>');
  await assert.rejects(upload, (error) =>
    error.code === String(errors.ADV_ERR_NET_UNSUPPORT_TYPE) && error.msg === '上传响应格式错误');
  upload = network.uploadImageFiles([file]);
  requests[2].respond(503, '');
  await assert.rejects(upload, (error) => error.code === '503' && error.msg === '上传请求失败');
  assert.ok(requests.every((request) => request.destroyed === 1));
});

test('material audit posts JSON and returns the response object for caller-side business checks', async () => {
  const { network, requests, timeouts } = fixture();
  const parameters = { request_id: 'current-request', exposure_timestamp: 1700000000000,
    image_urls: ['https://example.org/material.png'] };
  let report = network.reportMaterialInspection(parameters);
  const [request] = requests;
  assert.equal(request.url, 'https://cruiser.bayescom.cn/sdk_audit');
  assert.equal(request.options.method, 'POST');
  assert.equal(request.options.connectTimeout, 10000);
  assert.equal(request.options.readTimeout, 10000);
  assert.equal(request.options.expectDataType, 1);
  assert.deepEqual(request.options.extraData, parameters);
  const success = { code: 1 };
  request.respond(200, success);
  assert.equal(await report, success);

  report = network.reportMaterialInspection(parameters);
  const failure = { code: 3, msg: 'request invalid' };
  requests[1].respond(200, failure);
  assert.equal(await report, failure);
  report = network.reportMaterialInspection(parameters);
  requests[2].respond(503, success);
  await assert.rejects(report, (error) => error.code === '503' && error.msg.includes('503'));
  report = network.reportMaterialInspection(parameters);
  requests[3].reject({ code: 2300028, message: 'timed out' });
  await assert.rejects(report, (error) => error.code === '2300028' && error.msg.endsWith('timed out'));
  report = network.reportMaterialInspection(parameters);
  requests[4].respond(200, '<html>invalid</html>');
  await assert.rejects(report, (error) => error.code === String(errors.ADV_ERR_NET_UNSUPPORT_TYPE));
  report = network.reportMaterialInspection(parameters);
  requests[5].respond(200, {});
  await assert.rejects(report, (error) => error.code === String(errors.ADV_ERR_NET_UNSUPPORT_TYPE));
  report = network.reportMaterialInspection(parameters);
  const timeout = timeouts.at(-1);
  assert.equal(timeout.delay, 5000);
  timeout.callback();
  await assert.rejects(report, (error) => error.code === String(errors.ADV_ERR_NET_TIME_OUT) && error.msg.length > 0);
  assert.ok(requests.every((item) => item.destroyed === 1));
});
