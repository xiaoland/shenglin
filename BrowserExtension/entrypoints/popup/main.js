import { createApp } from 'vue';
import App from './App.vue';
import './style.css';

document.documentElement.lang = chrome.i18n.getUILanguage();
document.title = chrome.i18n.getMessage('extensionName');
createApp(App).mount('#app');
