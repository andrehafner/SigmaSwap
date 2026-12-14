// SigmaContribute browser page. Posts are written and signed inside the Ergo wallet
// (Mosaik). This page exists for the one thing a wallet form does badly: a long text
// with paragraphs. The wallet's "Open the editor" button opens it with a session id
// (?s=...); the text saved here is attached to that session, and the wallet carries
// on from there. Nothing is published from this page.

let config = { editor: 0, max_chars: 100000 };
const session = new URLSearchParams(window.location.search).get('s') || '';

async function apiCall(action, params = {}) {
    const formData = new FormData();
    formData.append('action', action);
    Object.entries(params).forEach(([k, v]) => {
        if (v !== undefined && v !== null) formData.append(k, v);
    });
    const response = await fetch('api.pl?action=' + encodeURIComponent(action), { method: 'POST', body: formData });
    const data = await response.json();
    if (!data.success) throw new Error(data.error || 'Unknown error');
    return data;
}

const el = id => document.getElementById(id);
let savedText = '';

function showCount() {
    const n = Array.from(el('text').value).length;          // characters, not UTF-16 units
    el('count').textContent = `${n.toLocaleString()} / ${config.max_chars.toLocaleString()} characters`;
    el('count').classList.toggle('over', n > config.max_chars);
    if (el('text').value !== savedText) el('doneMsg').hidden = true;
}

async function save() {
    const msg = el('saveMsg');
    const text = el('text').value;
    if (!text.trim()) { msg.textContent = 'Write something first.'; return; }
    msg.textContent = 'Saving…';
    el('save').disabled = true;
    try {
        await apiCall('save', { s: session, text });
        savedText = text;
        msg.textContent = '';
        el('doneMsg').hidden = false;
    } catch (e) {
        msg.textContent = e.message;
    } finally {
        el('save').disabled = false;
    }
}

async function copyFrom(inputId, button) {
    const input = el(inputId);
    try {
        await navigator.clipboard.writeText(input.value);
        const old = button.textContent;
        button.textContent = 'Copied';
        setTimeout(() => { button.textContent = old; }, 1500);
    } catch (e) {
        input.select();
    }
}

async function init() {
    // host-agnostic: the dApp address is wherever this page is served from
    el('appUrl').value = new URL('api.pl', window.location.href.split('?')[0]).href;
    el('copyApp').addEventListener('click', ev => copyFrom('appUrl', ev.target));
    el('save').addEventListener('click', save);
    el('text').addEventListener('input', showCount);
    // leaving with unsaved text asks first
    window.addEventListener('beforeunload', ev => { if (el('text').value !== savedText) { ev.preventDefault(); ev.returnValue = ''; } });
    if (!session) return;                 // plain visit: just the "open it in your wallet" info
    try {
        config = await apiCall('config', { s: session });
    } catch (e) { /* treated as expired */ }
    el('editorCard').hidden = !config.editor;
    el('expiredCard').hidden = !!config.editor;
    if (config.editor) {
        savedText = config.text || '';
        el('text').value = savedText;      // the post being edited, or what was saved earlier in this session
        showCount();
    }
}

document.addEventListener('DOMContentLoaded', init);
