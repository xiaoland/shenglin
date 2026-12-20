<script setup>
import { computed, onMounted, onUnmounted, ref, watchEffect } from 'vue';

import en from '../../public/_locales/en/messages.json';
import zhHans from '../../public/_locales/zh_CN/messages.json';
import zhHant from '../../public/_locales/zh_TW/messages.json';

const catalogs = { en, 'zh-Hans': zhHans, 'zh-Hant': zhHant };
const saved = localStorage.getItem('interfaceLanguage');
const language = ref(Object.hasOwn(catalogs, saved) ? saved : 'system');
const t = key => language.value === 'system'
  ? chrome.i18n.getMessage(key) : catalogs[language.value][key].message;
watchEffect(() => {
  document.documentElement.lang = language.value === 'system' ? chrome.i18n.getUILanguage() : language.value;
  document.title = t('extensionName');
});
function chooseLanguage(event) {
  language.value = event.target.value;
  localStorage.setItem('interfaceLanguage', language.value);
}

const choices = computed(() => [
  { command: 'release', label: t('release'), title: t('releaseTitle') },
  { command: 'conversation', label: t('call'), title: t('callTitle') },
  { command: 'background', label: t('background'), title: t('backgroundTitle') },
]);
const tab = ref();
const status = ref({});
const busy = ref(false);
const actionError = ref('');
const requestError = ref('');
let polling = false, timer, disposed = false;

const page = computed(() => status.value.page);
const connected = computed(() => status.value.connection === 'connected');
const unavailable = computed(() => status.value.connection === 'unavailable');
const connectionLabel = computed(() => connected.value ? t('connected') : unavailable.value ? t('retry') : t('connecting'));
const connectionTone = computed(() => connected.value ? 'good' : unavailable.value ? 'warning' : 'pending');
const url = computed(() => {
  try { return new URL(tab.value?.url); } catch { return undefined; }
});
const supported = computed(() => ['http:', 'https:'].includes(url.value?.protocol));
const voice = computed(() => supported.value && (
  url.value.protocol === 'https:' && url.value.hostname === 'chatgpt.com' ||
  url.value.protocol === 'http:' && ['localhost', '127.0.0.1'].includes(url.value.hostname)
));
const role = computed(() => page.value?.role === 'background' && !page.value.controllable ? 'release' : page.value?.role || 'release');
const nativeError = computed(() => unavailable.value ? status.value.nativeError || t('openMac') : '');
const hint = computed(() => !tab.value ? '' : !supported.value ? t('unsupported')
  : connected.value && page.value?.role === 'background' && !page.value.controllable ? t('released')
  : page.value?.role === 'conversation' && page.value.input === 'unknown' ? t('voice') : '');
const error = computed(() => actionError.value || requestError.value || status.value.error || nativeError.value);
const notice = computed(() => readableError(error.value || hint.value));

function readableError(message = '') {
  if (Object.hasOwn(en, message)) return t(message);
  if (message === 'appUnavailable' || message.startsWith('无法连接声邻 App')) return t('openMac');
  if (/native host has exited/i.test(message)) return t('restart');
  if (/specified native messaging host not found/i.test(message)) return t('install');
  if (/access to the specified native messaging host is forbidden/i.test(message)) return t('forbidden');
  return message;
}

function disabled(command) {
  return !tab.value?.id || busy.value || (command === 'release' ? !page.value
    : !connected.value || !supported.value || command === 'conversation' && !voice.value || role.value === command);
}

async function send(command, quiet = false) {
  if (!tab.value?.id) return;
  if (!quiet) { busy.value = true; actionError.value = ''; }
  try {
    const result = await chrome.runtime.sendMessage({ target: 'worker', command, tabId: tab.value.id });
    if (!result) throw Error('reload');
    if (disposed) return;
    requestError.value = '';
    if (!quiet) actionError.value = result.error || '';
    if (result.connection) status.value = result;
  } catch (error) {
    if (!disposed) {
      requestError.value = error.message;
      if (!quiet) actionError.value = error.message;
    }
  } finally {
    if (!quiet) busy.value = false;
  }
}

onMounted(async () => {
  try {
    const [activeTab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (disposed) return;
    if (!activeTab?.id) throw Error('noTab');
    tab.value = activeTab;
    await send('status', true);
    if (disposed) return;
    timer = setInterval(async () => {
      if (busy.value || polling) return;
      polling = true;
      try { await send('status', true); } finally { polling = false; }
    }, 1000);
  } catch (error) {
    if (!disposed) requestError.value = error.message;
  }
});

onUnmounted(() => {
  disposed = true;
  clearInterval(timer);
});
</script>

<template>
  <header>
    <img src="/icons/icon128.png" width="28" height="28" alt="">
    <h1>{{ t('appName') }}</h1>
    <button id="retry" class="connection" type="button" :data-tone="connectionTone"
      :aria-label="connectionLabel" :title="connectionLabel" :disabled="busy || !unavailable" @click="send('retry')">
      <span aria-hidden="true"></span>
    </button>
  </header>
  <main>
    <div class="roles" role="group" :aria-label="t('roleGroup')">
      <button v-for="choice in choices" :key="choice.command" :data-command="choice.command" type="button"
        :aria-pressed="role === choice.command" :title="choice.title" :disabled="disabled(choice.command)" @click="send(choice.command)">{{ choice.label }}</button>
    </div>
    <p v-if="notice" id="notice" role="status" aria-live="polite" :data-tone="error ? 'warning' : 'hint'">{{ notice }}</p>
    <label class="language">
      {{ t('language') }}
      <select :value="language" @change="chooseLanguage">
        <option value="system">{{ t('followBrowser') }}</option>
        <option value="en" lang="en">English</option>
        <option value="zh-Hans" lang="zh-Hans">简体中文</option>
        <option value="zh-Hant" lang="zh-Hant">繁體中文</option>
      </select>
    </label>
  </main>
</template>
