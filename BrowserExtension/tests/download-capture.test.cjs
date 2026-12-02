const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('typescript');
const {webcrypto} = require('node:crypto');

const root = path.resolve(__dirname, '..');
function loadSources(overrides = {}) {
    const cache = new Map();
    function load(file) {
        file = path.resolve(file);
        if (cache.has(file)) return cache.get(file).exports;
        const module = {exports: {}};
        cache.set(file, module);
        const output = ts.transpileModule(fs.readFileSync(file, 'utf8'), {
            compilerOptions: {target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, esModuleInterop: true},
        }).outputText;
        const localRequire = id => {
            if (Object.hasOwn(overrides, id)) return overrides[id];
            if (id.startsWith('~/') || id.startsWith('.')) {
                const base = id.startsWith('~/') ? path.join(root, 'src', id.slice(2)) : path.resolve(path.dirname(file), id);
                for (const suffix of ['.ts', '.tsx', '/index.ts']) if (fs.existsSync(base + suffix)) return load(base + suffix);
                throw new Error('Unresolved local module: ' + id);
            }
            return require(id);
        };
        vm.runInNewContext(output, {
            module, exports: module.exports, require: localRequire, console,
            Headers, URL, Date, TextDecoder, TextEncoder, atob, btoa, crypto: webcrypto,
            setTimeout(fn, ms) { const timer = setTimeout(fn, ms); timer.unref(); return timer; }, clearTimeout,
        }, {filename: file});
        return module.exports;
    }
    return relative => load(path.join(root, 'src', relative));
}

function deferred() {
    let resolve, reject;
    const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
    return {promise, resolve, reject};
}
async function until(condition) {
    for (let n = 0; n < 100; n++) {
        if (condition()) return;
        await new Promise(resolve => setImmediate(resolve));
    }
    assert.fail('Expected capture state was not reached');
}

function fixture({ready = Promise.resolve(), config: changes = {}, background = false} = {}) {
    const event = () => ({listeners: [], addListener(fn) { this.listeners.push(fn); }});
    const storage = {};
    const downloads = new Map();
    const calls = {capture: [], resolve: [], pause: [], cancel: [], resume: [], erase: [], notifications: [], alarms: [], closedTabs: []};
    const config = {autoCaptureLinks: true, sendHeaders: true, registeredFileTypes: ['zip', 'exe', 'dmg'],
        blacklistedUrls: [], captureFileSizeMinimumKb: 0, allowPassDownloadIfAppNotRespond: true,
        closeNewTabIfItWasCaptured: false, silentAddDownload: true, silentStartDownload: true, popupEnabled: false, ...changes};
    const state = {cancelFails: false, pauseCompletes: false, bypass: false, legacyAdds: 0};
    const backend = {
        boot: async () => {},
        async captureDownload(request) {
            calls.capture.push(structuredClone(request));
            const id = Object.values(storage).find(row => row.request?.captureId === request.captureId).downloadId;
            assert.equal(downloads.get(id).paused, true, 'desktop submission must follow browser pause');
            return state.capture ? state.capture(request) : {captureId: request.captureId, state: 'accepted'};
        },
        async resolveCapture(id) {
            calls.resolve.push(id);
            if (state.resolve) return state.resolve(id);
            throw new Error('receipt unavailable');
        },
    };
    const browser = {
        storage: {local: {
            async get(key) { return structuredClone(key === null ? storage : {[key]: storage[key]}); },
            async set(values) {
                if (Object.values(values).some(row => row.phase === state.failStoragePhaseOnce)) {
                    state.failStoragePhaseOnce = null;
                    throw new Error('storage write failed');
                }
                Object.assign(storage, structuredClone(values));
            },
            async remove(key) { delete storage[key]; },
        }},
        tabs: {onCreated: event(), onUpdated: event(), onRemoved: event(), remove: async id => { calls.closedTabs.push(id); }},
        webRequest: {onSendHeaders: event(), onBeforeRedirect: event(), onErrorOccurred: event(), onResponseStarted: event(), onCompleted: event(), onHeadersReceived: event()},
        runtime: {onStartup: event(), getURL: value => 'chrome-extension://fixture/' + value},
        alarms: {onAlarm: event(), async create(name) { calls.alarms.push(name); }},
        notifications: {async create(id, value) { calls.notifications.push(value.message); }},
        downloads: {
            onCreated: event(), onChanged: event(),
            async search({id}) {
                if (state.failSearchAfterPauseOnce && downloads.get(id)?.paused) {
                    state.failSearchAfterPauseOnce = false;
                    throw new Error('download query failed');
                }
                return downloads.has(id) ? [structuredClone(downloads.get(id))] : [];
            },
            async pause(id) {
                calls.pause.push(id);
                assert.ok(storage['cooldm.capture.' + id], 'journal must be durable before pause');
                assert.ok(calls.alarms.length > 0, 'recovery must be armed before pause');
                if (state.pauseCompletes) { downloads.get(id).state = 'complete'; throw new Error('already complete'); }
                downloads.get(id).paused = true;
            },
            async resume(id) {
                calls.resume.push(id);
                if (state.failResumeOnce) { state.failResumeOnce = false; throw new Error('resume failed'); }
                downloads.get(id).paused = false;
            },
            async cancel(id) {
                calls.cancel.push(id);
                if (state.cancelFails) throw new Error('cancel failed');
                downloads.get(id).state = 'interrupted';
            },
            async erase({id}) { calls.erase.push(id); downloads.delete(id); return [id]; },
            async removeFile() { assert.fail('handoff must never delete completed user files'); },
        },
    };
    const overrides = {
        'webextension-polyfill': browser,
        '~/configs/Config': {getLatestConfig: () => config, boot: () => ready},
        '~/backend/Backend': backend,
        '~/background/actions': {
            addDownload: async () => { state.legacyAdds++; return true; },
            getHeadersForUrl: async () => {
                assert.ok([...downloads.values()].some(item => item.paused), 'cookie lookup must follow pause');
                return {'User-Agent': 'fixture'};
            },
        },
        '~/utils/ExtensionInfo': {isChrome: () => true, getExtensionBrowserTarget: () => 'chrome', BrowserTarget: {chrome: 'chrome', firefox: 'firefox'}},
        '~/background/BackgroundSharedState': {isBypassShortcutPressed: () => state.bypass, setHoldingKey() {}},
        '~/utils/platform/InitPlatformFromBackground': {getPlatformInfo: async () => ({os: 'mac'})},
        '~/utils/platform/Platform': {boot: async () => {}},
        '~/contextmenus/ContextMenus': {initializeOptions() {}},
        'webext-bridge/background': {onMessage() {}},
        '~/media/MediaRegistry': {MediaRegistry: class {boot() {}}},
    };
    const load = loadSources(overrides);
    if (background) load('background/background.ts');
    else {
        const {Manifest3DownloadLinkInterceptor} = load('linkgrabber/Manifest3DownloadLinkInterceptor.ts');
        new Manifest3DownloadLinkInterceptor().redirectDownloadsToExtension(ready);
    }
    const emit = (event, details) => Promise.all(event.listeners.map(listener => listener(details)));
    async function request(url = 'https://fixture.invalid/file.zip', {requestId = 'r1', method = 'GET', headers = [], filename = 'file.zip', timeStamp = Date.now(), type = 'main_frame'} = {}) {
        await emit(browser.webRequest.onSendHeaders, {requestId, url, method, type, timeStamp, tabId: 1, requestHeaders: headers});
        await emit(browser.webRequest.onHeadersReceived, {requestId, url, method, type, timeStamp, tabId: 1, statusCode: 200,
            responseHeaders: [{name: 'Content-Type', value: 'application/octet-stream'}, {name: 'Content-Disposition', value: 'attachment; filename="' + filename + '"'}]});
    }
    async function created(id = 1, details = {}) {
        const download = {id, url: 'https://fixture.invalid/file.zip', finalUrl: 'https://fixture.invalid/file.zip',
            filename: '/fixture/file.zip', state: 'in_progress', paused: false,
            fileSize: -1, totalBytes: -1, startTime: new Date().toISOString(), ...details};
        downloads.set(id, download);
        await emit(browser.downloads.onCreated, structuredClone(download));
    }
    const recover = () => emit(browser.alarms.onAlarm, {name: 'cooldm.capture-retry'});
    return {load, browser, backend, state, config, storage, downloads, calls, emit, request, created, recover};
}

test('response and download events submit once, pause before ACK, and never delete user files', async () => {
    const f = fixture({config: {closeNewTabIfItWasCaptured: true}});
    const ack = deferred();
    f.state.capture = () => ack.promise;
    await f.emit(f.browser.tabs.onCreated, {id: 1, url: 'https://fixture.invalid/file.zip'});
    await f.request();
    assert.equal(f.state.legacyAdds, 0);
    assert.equal(f.calls.capture.length, 0);
    const work = f.created();
    await until(() => f.calls.capture.length === 1);
    assert.equal(f.downloads.get(1).paused, true);
    assert.equal(f.calls.cancel.length, 0);
    assert.deepEqual(f.calls.closedTabs, []);
    const duplicate = f.emit(f.browser.downloads.onCreated, f.downloads.get(1));
    ack.resolve({captureId: f.calls.capture[0].captureId, state: 'accepted'});
    await Promise.all([work, duplicate]);
    assert.equal(f.calls.capture.length, 1);
    assert.deepEqual(f.calls.cancel, [1]);
    assert.deepEqual(f.calls.erase, [1]);
    assert.deepEqual(f.calls.closedTabs, [1]);
    assert.deepEqual(Object.keys(f.storage), []);
});

test('cancel failure preserves paused state and recovery does not resubmit', async () => {
    const f = fixture();
    f.state.cancelFails = true;
    await f.request();
    await f.created();
    assert.equal(f.downloads.get(1).paused, true);
    assert.equal(f.storage['cooldm.capture.1'].phase, 'accepted');
    assert.equal(f.calls.capture.length, 1);
    f.state.cancelFails = false;
    await f.recover();
    assert.equal(f.calls.capture.length, 1);
    assert.deepEqual(f.calls.erase, [1]);
});

test('lost ACK queries the same operation; accepted operation cancels browser download', async () => {
    const f = fixture();
    f.state.capture = () => { throw new Error('response lost'); };
    f.state.resolve = id => ({captureId: id, state: 'accepted'});
    await f.request();
    await f.created();
    assert.deepEqual(f.calls.resolve, [f.calls.capture[0].captureId]);
    assert.deepEqual(f.calls.cancel, [1]);
    assert.deepEqual(f.calls.resume, []);
});

test('unavailable receipt keeps download paused; subsequent recovery uses persisted capture ID', async () => {
    const f = fixture();
    f.state.capture = () => { throw new Error('response lost'); };
    await f.request();
    await f.created();
    const id = f.calls.capture[0].captureId;
    assert.equal(f.storage['cooldm.capture.1'].phase, 'unknown');
    assert.equal(f.downloads.get(1).paused, true);
    f.state.resolve = captureId => ({captureId, state: 'processed'});
    const {DownloadCaptureCoordinator} = f.load('linkgrabber/DownloadCaptureCoordinator.ts');
    await new DownloadCaptureCoordinator(Promise.resolve(), () => null).recover();
    assert.equal(f.calls.capture.length, 1);
    assert.equal(f.calls.resolve.at(-1), id);
    assert.deepEqual(f.calls.cancel, [1]);
});

for (const allowBrowserFallback of [false, true]) test('definitive release honors browser fallback setting: ' + allowBrowserFallback, async () => {
    const f = fixture({config: {allowPassDownloadIfAppNotRespond: allowBrowserFallback}});
    f.state.capture = () => { throw new Error('not received'); };
    f.state.resolve = captureId => ({captureId, state: 'released'});
    await f.request();
    await f.created();
    assert.deepEqual(f.calls.resume, allowBrowserFallback ? [1] : []);
    assert.equal(f.downloads.get(1).paused, !allowBrowserFallback);
    assert.deepEqual(f.calls.cancel, []);
    assert.deepEqual(Object.keys(f.storage), []);
});

test('completion before pause leaves browser file intact and never submits to desktop', async () => {
    const f = fixture();
    f.state.pauseCompletes = true;
    await f.request();
    await f.created();
    assert.equal(f.downloads.get(1).state, 'complete');
    assert.equal(f.calls.capture.length, 0);
    assert.deepEqual(f.calls.erase, []);
});

test('unsupported desktop fails before submission and resumes the original browser item', async () => {
    const f = fixture();
    const {CaptureUnsupportedError} = f.load('backend/BrowserCapture.ts');
    f.state.capture = () => { throw new CaptureUnsupportedError('update required'); };
    await f.request();
    await f.created();
    assert.deepEqual(f.calls.resolve, []);
    assert.deepEqual(f.calls.resume, [1]);
    assert.deepEqual(f.calls.cancel, []);
});

test('journal persistence failure leaves the browser running and never submits', async () => {
    const f = fixture();
    f.state.failStoragePhaseOnce = 'preparing';
    await f.request();
    await f.created();
    assert.equal(f.downloads.get(1).paused, false);
    assert.deepEqual(f.calls.pause, []);
    assert.deepEqual(f.calls.capture, []);
});

test('query failure after pause returns browser ownership without orphaning the item', async () => {
    const f = fixture();
    f.state.failSearchAfterPauseOnce = true;
    await f.request();
    await f.created();
    assert.deepEqual(f.calls.capture, []);
    assert.deepEqual(f.calls.resume, [1]);
    assert.equal(f.downloads.get(1).paused, false);
    assert.deepEqual(Object.keys(f.storage), []);
});

test('failed browser resume remains recoverable without another desktop submission', async () => {
    const f = fixture();
    const {CaptureUnsupportedError} = f.load('backend/BrowserCapture.ts');
    f.state.capture = () => { throw new CaptureUnsupportedError('update required'); };
    f.state.failResumeOnce = true;
    await f.request();
    await f.created();
    assert.equal(f.storage['cooldm.capture.1'].phase, 'released');
    assert.equal(f.downloads.get(1).paused, true);
    await f.recover();
    assert.equal(f.calls.capture.length, 1);
    assert.deepEqual(f.calls.resume, [1, 1]);
    assert.equal(f.downloads.get(1).paused, false);
    assert.deepEqual(Object.keys(f.storage), []);
});

test('multi-hop Claude-style redirect uses final URL and final-host headers', async () => {
    const f = fixture();
    const entry = 'https://claude.fixture.invalid/api/desktop/dmg/latest/redirect';
    const middle = 'https://downloads.fixture.invalid/latest';
    const final = 'https://cdn.fixture.invalid/releases/Claude.dmg?version=1';
    const requestId = 'claude';
    const timestamp = Date.now();
    await f.request(entry, {requestId, filename: 'Claude.dmg', timeStamp: timestamp});
    await f.emit(f.browser.webRequest.onBeforeRedirect, {requestId, url: entry, redirectUrl: middle});
    await f.request(middle, {requestId, filename: 'Claude.dmg', timeStamp: timestamp + 1});
    await f.emit(f.browser.webRequest.onBeforeRedirect, {requestId, url: middle, redirectUrl: final});
    await f.request(final, {requestId, filename: 'Claude.dmg', timeStamp: timestamp + 2, headers: [{name: 'Cookie', value: 'cdn=fixture'}]});
    await f.created(1, {url: middle, finalUrl: final, filename: '/fixture/Claude.dmg'});
    assert.equal(f.calls.capture.length, 1);
    assert.equal(f.calls.capture[0].items[0].link, final);
    assert.equal(f.calls.capture[0].items[0].headers.Cookie, 'cdn=fixture');
    assert.equal(f.calls.capture[0].items[0].suggestedName, 'Claude.dmg');
});

test('two intentional clicks on the same URL have different operation IDs', async () => {
    const f = fixture();
    await f.request();
    await Promise.all([f.created(1), f.created(2)]);
    assert.equal(f.calls.capture.length, 2);
    assert.notEqual(f.calls.capture[0].captureId, f.calls.capture[1].captureId);
});

test('unknown size is not mistaken for a small file', async () => {
    const f = fixture({config: {captureFileSizeMinimumKb: 1024}});
    await f.request();
    await f.created();
    assert.equal(f.calls.capture.length, 1);
});

test('POST, extension-owned, bypassed, and blacklisted downloads stay in browser', async () => {
    for (const variant of ['post', 'extension', 'bypass', 'blacklist']) {
        const f = fixture();
        if (variant === 'bypass') f.state.bypass = true;
        if (variant === 'blacklist') f.config.blacklistedUrls = ['https://fixture.invalid/*'];
        await f.request(undefined, {method: variant === 'post' ? 'POST' : 'GET'});
        await f.created(1, variant === 'extension' ? {byExtensionId: 'another-extension'} : {});
        assert.equal(f.calls.capture.length, 0, variant);
        assert.equal(f.calls.pause.length, 0, variant);
    }
});

test('background listeners register before async configuration and native startup finish', async () => {
    const ready = deferred();
    const f = fixture({ready: ready.promise, background: true});
    assert.equal(f.browser.downloads.onCreated.listeners.length, 1);
    assert.equal(f.browser.webRequest.onSendHeaders.listeners.length, 1);
    await f.request();
    const work = f.created();
    assert.equal(f.calls.capture.length, 0);
    ready.resolve();
    await work;
    assert.equal(f.calls.capture.length, 1);
});

test('transport fallback preserves capture ID and malformed receipts are rejected', async () => {
    const load = loadSources();
    const {CompositeAppApi} = load('backend/CompositeAppApi.ts');
    const {parseCaptureReceipt} = load('backend/BrowserCapture.ts');
    const sent = [];
    const request = {captureId: webcrypto.randomUUID(), items: [], options: {silentAdd: true, silentStart: false}};
    const api = new CompositeAppApi([
        {capture: async value => { sent.push(value.captureId); throw new Error('lost HTTP reply'); }},
        {capture: async value => { sent.push(value.captureId); return {captureId: value.captureId, state: 'accepted'}; }},
    ], {});
    assert.equal((await api.capture(request)).state, 'accepted');
    assert.deepEqual(sent, [request.captureId, request.captureId]);
    assert.throws(() => parseCaptureReceipt({captureId: 'wrong', state: 'accepted'}, request.captureId));
    assert.throws(() => parseCaptureReceipt({captureId: request.captureId, state: 'unknown'}, request.captureId));
});
