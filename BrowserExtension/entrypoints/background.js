export default defineBackground(() => {
  // Send message keys to the popup so an open notice can change language.
  const pages = new Map();
  let port, pendingReply = false, lastReply = 0, lastSent = 0, heartbeat, nativeError = '', gain;
  let connection = 'idle', idleTimer;
  let pending = Promise.resolve();
  function disconnectNative() {
    const current = port;
    port = undefined; pendingReply = false; lastReply = 0; gain = undefined; connection = 'idle';
    current?.disconnect();
  }
  async function audio(message) {
    const contexts = await chrome.runtime.getContexts({contextTypes: ['OFFSCREEN_DOCUMENT']});
    if (!contexts.length) {
      if (message.command !== 'capture') return {active: false};
      await chrome.offscreen.createDocument({url: 'offscreen.html', reasons: ['USER_MEDIA'],
        justification: chrome.i18n.getMessage('justification')});
    }
    const result = await chrome.runtime.sendMessage({...message, target: 'audio'});
    if (result?.errorKey) throw Error(result.errorKey);
    return result;
  }
  function connect() {
    if (port) return;
    const current = chrome.runtime.connectNative('local.shenglin.browser');
    port = current; connection = 'connecting'; nativeError = '';
    current.onMessage.addListener(message => {
      if (port !== current) return;
      pendingReply = false;
      if (!message.ok || !message.browser || message.browser.leaseSeconds !== 5 ||
          !Number.isFinite(message.browser.gain) || message.browser.gain < 0 || message.browser.gain > 1) {
        nativeError = message.message || 'unavailable';
        connection = 'unavailable'; gain = undefined;
        audio({command: 'release-all'}).catch(() => {}); return;
      }
      lastReply = Date.now(); nativeError = ''; connection = 'connected'; gain = message.browser.gain;
      audio({command: 'targets', gain: message.browser.gain}).catch(e => { nativeError = e.message; connection = 'unavailable'; gain = undefined; });
    });
    current.onDisconnect.addListener(() => {
      if (port !== current) return;
      nativeError = chrome.runtime.lastError?.message || 'disconnected';
      connection = 'unavailable'; gain = undefined;
      port = undefined; pendingReply = false;
      audio({command: 'release-all'}).catch(() => {});
    });
  }
  async function update() {
    if (!pages.size) {
      if (port && !pendingReply) port.postMessage({connection: '', pages: []});
      disconnectNative(); clearInterval(heartbeat); heartbeat = undefined; return;
    }
    const snapshot = [];
    for (const [tabId, page] of pages) {
      try {
        const result = await chrome.scripting.executeScript({target: {tabId}, world: 'ISOLATED',
          func: () => ({input: window.__shenglinInputState?.input || 'unknown',
            updated: window.__shenglinInputState?.updated || 0})});
        const current = result[0];
        if (!current || current.documentId !== page.documentId) { await remove(tabId); continue; }
        if (!page.loading) page.navigationExpected = false;
        let controllable = false;
        if (page.role === 'background') controllable = !!(await audio({command: 'status', tabId})).active;
        const input = page.role === 'background' ? 'idle' :
          (Date.now() - current.result.updated <= 1500 ? current.result.input : 'unknown');
        page.input = input; page.controllable = controllable;
        snapshot.push({id: page.documentId, role: page.role, input, controllable});
      } catch (_) {
        // activeTab may hide the new URL after cross-site navigation. A loading event plus lost
        // document access ends the old instance; observation failure without navigation stays unknown.
        if (page.navigationExpected) { await remove(tabId); continue; }
        // Losing activeTab access doesn't mean input ended; retain protection until document replacement.
        page.input = 'unknown';
        snapshot.push({id: page.documentId, role: page.role, input: page.role === 'background' ? 'idle' : 'unknown', controllable: false});
        await audio({command: 'release', tabId});
      }
    }
    connect();
    if (pendingReply && Date.now() - lastSent > 5000) {
      disconnectNative(); nativeError = 'timeout';
      connection = 'unavailable'; await audio({command: 'release-all'}); return;
    }
    if (!pendingReply && port) {
      pendingReply = true; lastSent = Date.now();
      port.postMessage({connection: '', pages: snapshot});
    }
  }
  async function remove(tabId) {
    pages.delete(tabId);
    await audio({command: 'release', tabId});
  }
  async function execute(message) {
    if (!Number.isInteger(message.tabId)) throw Error('invalidTab');
    const tabId = message.tabId;
    if (['status', 'retry'].includes(message.command)) {
      if (message.command === 'retry') disconnectNative();
      if (!port) {
        connect();
        if (!pages.size) {
          pendingReply = true; lastSent = Date.now();
          port.postMessage({connection: '', pages: []});
        } else await update();
      } else if (!pages.size && (!pendingReply || Date.now() - lastSent > 5000)) {
        pendingReply = true; lastSent = Date.now();
        port.postMessage({connection: '', pages: []});
      }
      const page = pages.get(tabId);
      if (page?.role === 'background') page.controllable = !!(await audio({command: 'status', tabId})).active;
      clearTimeout(idleTimer);
      if (!pages.size) idleTimer = setTimeout(() => { if (!pages.size) disconnectNative(); }, 5000);
      return status(tabId);
    }
    if (message.command === 'release') {
      await remove(tabId);
      try {
        await chrome.scripting.executeScript({target: {tabId}, world: 'MAIN',
          func: () => window.postMessage({type: 'shenglin-input-stop'}, location.origin)});
      } catch (_) {}
      await update(); return {...status(tabId), messageKey: 'removed'};
    }
    if (!['conversation', 'background'].includes(message.command)) throw Error('invalidAction');
    if (!pages.has(tabId) && pages.size >= 64) throw Error('limit');
    const tab = await chrome.tabs.get(tabId), url = new URL(tab.url);
    if (!['https:', 'http:'].includes(url.protocol)) throw Error('httpOnly');
    if (message.command === 'conversation' && !(url.protocol === 'https:' && url.hostname === 'chatgpt.com') &&
        !(url.protocol === 'http:' && ['localhost', '127.0.0.1'].includes(url.hostname)))
      throw Error('voiceOnly');
    const result = await chrome.scripting.executeScript({target: {tabId}, world: 'ISOLATED', func: () => true});
    const documentId = result[0].documentId;
    await remove(tabId);
    if (message.command === 'conversation') {
      await chrome.scripting.executeScript({target: {tabId}, world: 'ISOLATED', files: ['input-bridge.js']});
      await chrome.scripting.executeScript({target: {tabId}, world: 'MAIN', files: ['input-main.js']});
    } else {
      await chrome.scripting.executeScript({target: {tabId}, world: 'MAIN',
        func: () => window.postMessage({type: 'shenglin-input-stop'}, location.origin)});
      const streamId = await chrome.tabCapture.getMediaStreamId({targetTabId: tabId});
      const capture = await audio({command: 'capture', tabId, streamId});
      if (!capture.active) throw Error(capture.error || 'captureFailed');
    }
    clearTimeout(idleTimer);
    pages.set(tabId, {documentId, origin: url.origin, role: message.command, input: message.command === 'conversation' ? 'unknown' : 'idle'});
    if (!heartbeat) heartbeat = setInterval(() => { pending = pending.then(update).catch(e => { nativeError = e.message; connection = 'unavailable'; gain = undefined; }); }, 1000);
    await update();
    return {...status(tabId), messageKey: message.command === 'conversation' ?
      'callReady' : 'backgroundReady'};
  }
  function status(tabId) {
    const fresh = lastReply && Date.now() - lastReply < 5000;
    return {page: pages.get(tabId), connection: connection === 'connected' && !fresh ? 'connecting' : connection,
      nativeError, gain: connection === 'connected' && fresh ? gain : undefined};
  }
  chrome.runtime.onMessage.addListener((message, sender, reply) => {
    if (message.target !== 'worker' || sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL('popup.html')) return;
    pending = pending.then(() => execute(message)).then(reply, e => reply({...status(message.tabId), error: e.message}));
    return true;
  });
  chrome.tabs.onRemoved.addListener(tabId => {
    pending = pending.then(async () => {
      if (pages.has(tabId)) { await remove(tabId); await update(); }
    }).catch(e => { nativeError = e.message; connection = 'unavailable'; gain = undefined; });
  });
  chrome.tabs.onUpdated.addListener((tabId, change) => {
    if (!change.url && !change.status) return;
    pending = pending.then(async () => {
      const page = pages.get(tabId);
      if (!page) return;
      if (change.url && new URL(change.url).origin !== page.origin) {
        await remove(tabId);
      } else if (change.status === 'loading') {
        // A same-document transition may keep the conversation, but always releases capture.
        page.loading = true; page.navigationExpected = true;
        await audio({command: 'release', tabId});
      } else if (change.status === 'complete') {
        page.loading = false;
      } else return;
      await update();
    }).catch(e => { nativeError = e.message; connection = 'unavailable'; gain = undefined; });
  });
});
