const assert = require('node:assert/strict');
const { readFileSync, mkdtempSync, rmSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const path = require('node:path');
const { beforeEach, test } = require('node:test');
const { compileFunction } = require('node:vm');

const ts = require(process.env.ADVANCE_TYPESCRIPT_PATH ||
  '/Applications/DevEco-Studio.app/Contents/tools/hvigor/hvigor/node_modules/typescript');
const DatabaseSync = process.getBuiltinModule?.('node:sqlite')?.DatabaseSync;
const bayes = path.resolve(__dirname, '../advancesdk/src/main/ets/bayes');
const component = path.join(bayes, 'advance/utils/TKPersistence');
const epoch = Date.UTC(2026, 0, 1);
const lifetime = 86400000;
const tk = 'https://tracker.example/tk';
const modules = new Map();
const timers = new Map();
const relationalStore = { SecurityLevel: { S1: 1 } };
const http = { RequestMethod: { GET: 'GET' }, HttpDataType: { ARRAY_BUFFER: 2 } };
const connection = { createNetConnection: () => ({ on() {}, register() {} }) };
const commonEventManager = {
  Support: {
    COMMON_EVENT_TIME_CHANGED: 'usual.event.TIME_CHANGED',
    COMMON_EVENT_TIMEZONE_CHANGED: 'usual.event.TIMEZONE_CHANGED',
    COMMON_EVENT_USER_UNLOCKED: 'usual.event.USER_UNLOCKED',
    COMMON_EVENT_SCREEN_UNLOCKED: 'usual.event.SCREEN_UNLOCKED'
  },
  async createSubscriber(info) { return info; },
  subscribe() {}
};
let now;
let sequence;
let timerId;

const stubs = new Map([
  ['@kit.AbilityKit', {
    ApplicationStateChangeCallback: class {},
    appManager: { ProcessState: { STATE_BACKGROUND: 3 } }
  }],
  ['@kit.ArkTS', {
    process: { pid: 1 },
    util: {
      generateRandomUUID: () => `task-${String(++sequence).padStart(3, '0')}`,
      TextEncoder: { create: () => ({ encodeInto: (value) => new TextEncoder().encode(value) }) },
      TextDecoder: { create: (label, options) => {
        const decoder = new TextDecoder(label, options);
        return { decodeToString: (value) => decoder.decode(value) };
      } }
    },
    url: { URL: { parseURL: (value) => new URL(value) } }
  }],
  ['@kit.ArkData', { relationalStore }],
  ['@kit.BasicServicesKit', { commonEventManager }],
  ['@kit.NetworkKit', { http, connection }],
  [path.join(bayes, 'basic/BYApp.ets'), { BYApp: {} }],
  [path.join(bayes, 'basic/BYLog.ets'), { BYLog: { warn() {}, debug() {}, printE() {} } }]
]);

function load(file) {
  if (stubs.has(file)) return stubs.get(file);
  if (modules.has(file)) return modules.get(file);
  const compiled = ts.transpileModule(readFileSync(file, 'utf8'), {
    fileName: file.replace(/\.ets$/, '.ts'),
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 },
    reportDiagnostics: true
  });
  assert.deepEqual(compiled.diagnostics.filter((d) => d.category === ts.DiagnosticCategory.Error), []);
  const module = { exports: {} };
  compileFunction(compiled.outputText, ['require', 'module', 'exports', 'setTimeout', 'clearTimeout', 'Date'],
    { filename: file })(
    (id) => load(id.startsWith('.') ? path.resolve(path.dirname(file), id) + '.ets' : id),
    module, module.exports,
    (callback, delay) => {
      timers.set(++timerId, { callback, at: now + delay });
      return timerId;
    },
    (id) => timers.delete(id),
    class extends Date { static now() { return now; } }
  );
  modules.set(file, module.exports);
  return module.exports;
}

const { AdvanceAdnReportTKEventType: eventType } = load(path.join(bayes, 'advance/define/AdvanceDefine.ets'));
const { AdvTKEvent } = load(path.join(component, 'AdvTKEvent.ets'));
const { AdvTKEventStore } = load(path.join(component, 'AdvTKEventStore.ets'));
const { AdvTKTransport } = load(path.join(component, 'AdvTKTransport.ets'));
const { AdvTKReportManager } = load(path.join(component, 'AdvTKReportManager.ets'));

beforeEach(() => {
  now = epoch;
  sequence = 0;
  timerId = 0;
  timers.clear();
});

const settle = () => new Promise(setImmediate);

async function tick(ms) {
  now += ms;
  for (const [id, timer] of [...timers]) {
    if (timer.at <= now && timers.delete(id)) timer.callback();
  }
  await settle();
}

function event(overrides = {}) {
  return Object.assign(new AdvTKEvent(), {
    taskId: 'stored-task',
    appId: 'sdk-app',
    url: tk,
    eventType: eventType.clicked,
    createdAt: now,
    expiresAt: now + lifetime,
    nextRetryAt: now
  }, overrides);
}

function storeFixture(events = []) {
  const rows = new Map(events.map((task) => [task.taskId, task.copy()]));
  const fixture = {
    rows,
    async loadEvents() {
      fixture.beforeLoad?.();
      return [...rows.values()].map((task) => task.copy());
    },
    async saveEvent(task) {
      fixture.beforeSave?.(task);
      rows.set(task.taskId, task.copy());
    },
    async removeEvent(task) {
      fixture.beforeRemove?.(task);
      rows.delete(task.taskId);
    }
  };
  return fixture;
}

function managerFixture(store = storeFixture(), context) {
  const requests = [];
  const manager = new AdvTKReportManager(store, {
    sendURL(url, timeout, complete) {
      const request = { url, timeout, complete, canceled: false, persisted: [...store.rows.values()] };
      requests.push(request);
      return () => { request.canceled = true; };
    }
  }, () => now, context);
  return { manager, store, requests, enqueue: (urls) => manager.enqueueURLs(urls, 'sdk-app', eventType.clicked) };
}

test('persists each final URL and its attempt before GET, with only three requests in flight', async () => {
  const { enqueue, store, requests, manager } = managerFixture();
  const finalURL = tk + '?price=18&reqid=%2B';
  const urls = [finalURL, finalURL, tk + '/3', tk + '/4',
    'file:///invalid', 'https://', 'https:///invalid.example', tk + '测'.repeat(6000)];
  const submitted = enqueue(urls);
  urls[0] = tk + '/mutated';
  await submitted;

  assert.deepEqual(requests.map(({ url }) => url), [finalURL, finalURL, tk + '/3']);
  assert.equal(store.rows.size, 4);
  assert.equal(requests[0].persisted.length, 4);
  for (const [index, request] of requests.entries()) {
    const task = request.persisted[index];
    assert.equal(task.attemptCount, 1);
    assert.equal(task.nextRetryAt, epoch + 10000);
    assert.equal(task.expiresAt, epoch + lifetime);
    assert.equal(task.eventType, eventType.clicked);
    assert.equal(task.appId, 'sdk-app');
    assert.equal(task.url, request.url);
    assert.equal(request.timeout, 5000);
  }
  await manager.flush();
  assert.equal(requests.length, 3);
  requests[0].complete({ statusCode: 204 });
  await settle();
  assert.equal(requests[3].url, tk + '/4');
  assert.equal(store.rows.has('task-001'), false);
  requests[1].complete({ statusCode: 404 });
  requests[2].complete({ invalidURL: true });
  requests[3].complete({ statusCode: 200 });
  await settle();
  assert.equal(store.rows.size, 0);
  assert.equal(timers.size, 0);
});

test('honors Retry-After seconds and HTTP-date for retryable responses', async () => {
  const { enqueue, requests, store, manager } = managerFixture();
  await enqueue([tk + '/seconds', tk + '/date', tk + '/408']);
  requests[0].complete({ statusCode: 429, headers: { 'rEtRy-AfTeR': '13' } });
  requests[1].complete({ statusCode: 503, headers: { 'Retry-After': new Date(epoch + 26000).toUTCString() } });
  requests[2].complete({ statusCode: 408, headers: { 'Retry-After': '0x20' } });
  await settle();
  assert.deepEqual([...store.rows.values()].map((task) => task.nextRetryAt),
    [epoch + 13000, epoch + 26000, epoch + 5000]);
  await manager.flush();
  await tick(4999);
  assert.equal(requests.length, 3);
  await tick(1);
  await tick(8000);
  await tick(13000);
  assert.deepEqual(requests.slice(3).map(({ url }) => url), [tk + '/408', tk + '/seconds', tk + '/date']);
});

test('restart retains the pending attempt, exponential backoff and final retry limit', async () => {
  const initial = managerFixture();
  await initial.enqueue([tk]);
  timers.clear();
  const { manager, store, requests } = managerFixture(initial.store);
  await manager.start();
  await tick(9999);
  assert.equal(requests.length, 0);
  await tick(1);
  assert.equal(requests.length, 1);
  for (let attempt = 2; attempt <= 10; attempt++) {
    const request = requests.at(-1);
    assert.equal(request.persisted[0].attemptCount, attempt);
    request.complete({});
    await settle();
    const expected = Math.min(120000, 5000 * 2 ** (attempt - 1));
    assert.equal([...store.rows.values()][0].nextRetryAt, now + expected);
    await tick(expected - 1);
    assert.equal(requests.at(-1), request);
    await tick(1);
  }
  assert.equal(requests.length, 10);
  assert.equal(requests.at(-1).persisted[0].attemptCount, 11);
  timers.clear();
  const afterFinalAttempt = managerFixture(store);
  await afterFinalAttempt.manager.start();
  assert.equal(afterFinalAttempt.requests.length, 0);
  assert.equal(store.rows.size, 0);
});

test('restored tasks can send before a new batch encounters a storage error', async () => {
  const { enqueue, store, requests } = managerFixture(storeFixture([event({ url: tk + '/restored' })]));
  store.beforeSave = (task) => { if (task.url === tk) throw new Error('disk full'); };
  await enqueue([tk]);
  assert.deepEqual(requests.map(({ url }) => url), [tk + '/restored']);
  assert.equal(store.rows.size, 1);
  store.beforeSave = undefined;
  await tick(5000);
  assert.deepEqual(requests.map(({ url }) => url), [tk + '/restored', tk]);
});

test('retries storage failures before sending and retries only deletion after acknowledgement', async () => {
  const { enqueue, manager, store, requests } = managerFixture();
  store.beforeLoad = () => { throw new Error('busy'); };
  await enqueue([tk]);
  assert.equal(store.rows.size, 0);
  assert.equal(requests.length, 0);
  store.beforeLoad = undefined;
  store.beforeSave = () => { throw new Error('queue save failed'); };
  await tick(5000);
  assert.equal(store.rows.size, 0);
  assert.equal(requests.length, 0);
  store.beforeSave = (task) => { if (task.attemptCount) throw new Error('attempt save failed'); };
  await tick(5000);
  assert.equal([...store.rows.values()][0].attemptCount, 0);
  assert.equal(requests.length, 0);
  store.beforeSave = undefined;
  await manager.flush();
  assert.equal(requests.length, 0);
  await tick(5000);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].persisted[0].attemptCount, 1);
  store.beforeRemove = () => { throw new Error('delete failed'); };
  requests[0].complete({ statusCode: 204 });
  await settle();
  await tick(15000);
  assert.equal(store.rows.size, 1);
  assert.equal(requests.length, 1);
  store.beforeRemove = undefined;
  await tick(5000);
  assert.equal(store.rows.size, 0);
  assert.equal(requests.length, 1);
});

test('expiry bounds Retry-After, cancels in-flight requests and prevents GET after a slow save', async () => {
  const { manager, store, requests } = managerFixture(storeFixture([
    event({ taskId: 'one', url: tk + '/one', expiresAt: now + 6000 }),
    event({ taskId: 'two', url: tk + '/two', expiresAt: now + 6000 }),
    event({ taskId: 'three', url: tk + '/three', expiresAt: now + 100, nextRetryAt: now + 50 })
  ]));
  store.beforeSave = (task) => { if (task.taskId === 'three') now += 50; };
  await manager.start();
  requests[0].complete({ statusCode: 429, headers: { 'Retry-After': '3600' } });
  await settle();
  assert.equal(store.rows.get('one').nextRetryAt, epoch + 6000);
  await tick(50);
  assert.equal(requests.length, 2);
  await tick(5900);
  assert.equal(requests.length, 2);
  assert.equal(requests[1].canceled, true);
  requests[1].complete({ statusCode: 503 });
  await settle();
  assert.equal(store.rows.size, 0);
});

test('persists in background, stops a pending send on backgrounding and wakes on network recovery', async (t) => {
  let state;
  let networkAvailable;
  let receiveInitialState;
  const initialState = new Promise((resolve) => { receiveInitialState = resolve; });
  t.mock.method(connection, 'createNetConnection', () => ({
    on(type, callback) { assert.equal(type, 'netAvailable'); networkAvailable = callback; },
    register(callback) { callback(); }
  }));
  const context = {
    on(type, callback) { assert.equal(type, 'applicationStateChange'); state = callback; },
    getRunningProcessInformation() { return initialState; }
  };
  const { enqueue, store, requests } = managerFixture(storeFixture(), context);
  await enqueue([tk]);
  assert.equal(store.rows.size, 1);
  assert.equal(requests.length, 0);
  receiveInitialState([{ pid: 1, state: 3 }]);
  networkAvailable();
  await settle();
  assert.equal(requests.length, 0);
  store.beforeSave = (task) => {
    if (task.attemptCount === 1) state.onApplicationBackground();
  };
  state.onApplicationForeground();
  await settle();
  assert.equal(requests.length, 0);
  assert.equal([...store.rows.values()][0].attemptCount, 0);
  store.beforeSave = undefined;
  state.onApplicationForeground();
  await settle();
  assert.equal(requests.length, 1);
  requests[0].complete({});
  await settle();
  now += 5000;
  networkAvailable();
  await settle();
  assert.equal(requests.length, 2);
});

test('clock change and unlock wake due work without bypassing retry deadlines', async (t) => {
  const { Support } = commonEventManager;
  let emit;
  t.mock.method(commonEventManager, 'subscribe', (subscriber, callback) => {
    assert.ok(subscriber.events.includes(Support.COMMON_EVENT_TIME_CHANGED));
    assert.ok(subscriber.events.includes(Support.COMMON_EVENT_USER_UNLOCKED));
    emit = (event) => {
      if (subscriber.events.includes(event)) callback(null, { event });
    };
  });
  const context = {
    on() {},
    async getRunningProcessInformation() { return [{ pid: 1, state: 1 }]; }
  };
  const store = storeFixture([event({ nextRetryAt: now + 8000 })]);
  let restores = 0;
  store.beforeLoad = () => {
    restores++;
    if (restores === 1) throw new Error('storage locked');
  };
  const { manager, requests } = managerFixture(store, context);
  await manager.start();
  await settle();
  emit(Support.COMMON_EVENT_TIME_CHANGED);
  await settle();
  assert.equal(restores, 1);
  now += 5000;
  emit(Support.COMMON_EVENT_USER_UNLOCKED);
  await settle();
  assert.equal(restores, 2);
  assert.equal(requests.length, 0);
  now += 3000;
  emit(Support.COMMON_EVENT_TIME_CHANGED);
  await settle();
  assert.equal(requests.length, 1);
});

test('HTTP transport preserves the URL, forwards response headers and completes or cancels once', async () => {
  const results = [];
  const requests = [];
  http.createHttp = () => {
    const request = {
      destroyed: 0,
      request(url, options, complete) {
        Object.assign(this, { url, options, complete });
      },
      destroy() { this.destroyed++; }
    };
    requests.push(request);
    return request;
  };
  const transport = new AdvTKTransport();
  const send = (url = tk) => transport.sendURL(url, 5000, (result) => results.push(result));
  send(tk + '?raw=%2B');
  const [first] = requests;
  assert.equal(first.url, tk + '?raw=%2B');
  assert.equal(first.options.method, 'GET');
  assert.equal(first.options.usingCache, false);
  assert.equal(first.options.connectTimeout, 5000);
  assert.equal(first.options.readTimeout, 5000);
  const headers = { 'rEtRy-AfTeR': '60', 'Content-Type': 'image/gif' };
  first.complete(null, { responseCode: 503, header: headers });
  first.complete(null, { responseCode: 200 });
  assert.equal(first.destroyed, 1);
  assert.deepEqual(results[0], { statusCode: 503, headers });
  const cancel = send();
  cancel();
  requests[1].complete(null, { responseCode: 200 });
  assert.equal(requests[1].destroyed, 1);
  assert.equal(results.length, 1);
  send();
  await tick(15000);
  assert.deepEqual(results[1], {});
  assert.equal(requests[2].destroyed, 1);
  send();
  requests[3].complete({ code: 2300003 });
  assert.equal(results[2].invalidURL, true);
  send();
  const errorHeaders = { 'Retry-After': '30' };
  requests[4].complete({ code: 2300028 }, { responseCode: 429, header: errorHeaders });
  assert.equal(results[3].statusCode, undefined);
  assert.equal(results[3].headers, errorHeaders);
});

function databaseFixture(t) {
  const directory = mkdtempSync(path.join(tmpdir(), 'advance-tk-'));
  const filename = path.join(directory, 'tk.db');
  const fixture = { filename, rebuilds: 0 };
  relationalStore.getRdbStore = async (_context, config) => {
    assert.equal(config.allowRebuild, false);
    if (fixture.openError) throw fixture.openError;
    const db = new DatabaseSync(filename);
    fixture.db = db;
    const execute = (sql, args = []) => {
      if (fixture.writeError && sql.startsWith('INSERT OR REPLACE')) throw fixture.writeError;
      try { db.prepare(sql).run(...args); }
      catch (error) {
        if (error.errcode === 26) error.code = 14800011;
        throw error;
      }
    };
    return {
      async executeSql(sql, args) { execute(sql, args); },
      executeSync: execute,
      beginTransaction() { db.exec('BEGIN'); },
      commit() { db.exec('COMMIT'); },
      rollBack() { db.exec('ROLLBACK'); },
      async querySql(sql) {
        if (fixture.cursorError) {
          return {
            rowCount: fixture.cursorRowCount ?? -1,
            goToNextRow: () => false,
            isColumnNull() { throw fixture.cursorError; },
            close() {}
          };
        }
        const rows = db.prepare(sql).all().map((row) => Object.values(row));
        let index = -1;
        const get = (column) => rows[index][column];
        return {
          rowCount: rows.length,
          goToNextRow: () => ++index < rows.length,
          getLong: get, getString: get, getBlob: get, close() {}
        };
      },
      async close() { fixture.close(); }
    };
  };
  relationalStore.deleteRdbStore = async (_context, config) => {
    assert.equal(config.name, 'tk.db');
    fixture.rebuilds++;
    fixture.cursorError = undefined;
    rmSync(filename);
  };
  fixture.close = () => {
    fixture.db?.close();
    fixture.db = undefined;
  };
  t.after(() => {
    fixture.close();
    rmSync(directory, { recursive: true, force: true });
  });
  return fixture;
}

test('SQLite store restores valid tasks and quarantines raw bad rows atomically', { skip: !DatabaseSync }, async (t) => {
  const db = databaseFixture(t);
  const task = event();
  const first = new AdvTKEventStore({});
  await assert.rejects(first.saveEvent(task));
  assert.deepEqual(await first.loadEvents(), []);
  await first.saveEvent(task);
  const invalidPayload = Uint8Array.of(0xff, 0x80);
  db.db.prepare('INSERT INTO tk_events (task_id, payload) VALUES (?, ?)').run('bad-row', invalidPayload);
  db.db.exec(`CREATE TRIGGER prevent_delete BEFORE DELETE ON tk_events WHEN old.task_id = 'bad-row'
    BEGIN SELECT RAISE(ABORT, 'delete failed'); END`);
  db.close();

  const restored = new AdvTKEventStore({});
  await assert.rejects(restored.loadEvents(), /delete failed/);
  assert.equal(db.db.prepare('SELECT count(*) AS n FROM tk_events').get().n, 2);
  assert.equal(db.db.prepare('SELECT count(*) AS n FROM tk_quarantine').get().n, 0);
  db.db.exec('DROP TRIGGER prevent_delete');
  assert.deepEqual(await restored.loadEvents(), [task]);
  const quarantined = db.db.prepare('SELECT task_id, payload FROM tk_quarantine').get();
  assert.equal(quarantined.task_id, 'bad-row');
  assert.deepEqual(quarantined.payload, invalidPayload);
  await restored.removeEvent(task);
  assert.deepEqual(await restored.loadEvents(), []);
  assert.equal(db.rebuilds, 0);
});

test('rebuilds only confirmed corruption at restore and retains the database on write failures',
  { skip: !DatabaseSync }, async (t) => {
    const db = databaseFixture(t);
    const store = new AdvTKEventStore({});
    db.openError = Object.assign(new Error('busy'), { code: 14800024 });
    await assert.rejects(store.loadEvents(), /busy/);
    assert.equal(db.rebuilds, 0);

    db.openError = undefined;
    writeFileSync(db.filename, 'invalid SQLite file'.repeat(512));
    assert.deepEqual(await store.loadEvents(), []);
    assert.equal(db.rebuilds, 1);
    await store.saveEvent(event());
    db.writeError = Object.assign(new Error('corrupted'), { code: 14800011 });
    await assert.rejects(store.saveEvent(event({ taskId: 'other-task' })), /corrupted/);
    assert.equal(db.rebuilds, 1);
    assert.equal(db.db.prepare('SELECT count(*) AS n FROM tk_events').get().n, 1);
  });

test('recovers the original RDB error for cursor failures during restore', { skip: !DatabaseSync }, async (t) => {
  const db = databaseFixture(t);
  const store = new AdvTKEventStore({});
  await store.loadEvents();
  await store.saveEvent(event());
  db.cursorError = Object.assign(new Error('locked'), { code: 14800024 });
  await assert.rejects(store.loadEvents(), /locked/);
  assert.equal(db.rebuilds, 0);
  assert.equal(db.db.prepare('SELECT count(*) AS n FROM tk_events').get().n, 1);
  db.cursorRowCount = 1;
  db.cursorError = Object.assign(new Error('corrupted cursor'), { code: 14800011 });
  assert.deepEqual(await store.loadEvents(), []);
  assert.equal(db.rebuilds, 1);
});
