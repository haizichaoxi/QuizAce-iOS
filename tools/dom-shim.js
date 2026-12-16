/* 极简 DOM 仿真，只实现 inject.js 用到的 API，供 tools/selftest.js 在 Node 里跑注入脚本。
 * 不是通用 DOM 实现，不要用于其它用途。
 */
'use strict';

const BLOCK = new Set([
  'DIV', 'P', 'LI', 'UL', 'OL', 'TR', 'TABLE', 'TBODY', 'THEAD', 'SECTION',
  'ARTICLE', 'HEADER', 'FOOTER', 'MAIN', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6',
  'FORM', 'LABEL', 'BUTTON', 'BODY', 'HTML', 'BLOCKQUOTE', 'PRE', 'DD', 'DT'
]);

function parseSelector(part) {
  part = String(part).trim();
  if (!part) return null;
  if (part === 'body *') return { all: true };
  const m = /^([a-zA-Z*]+)?((?:[#.][\w-]+|\[[^\]]+\])*)$/.exec(part);
  if (!m) return null;
  const tokens = [];
  const re = /([#.][\w-]+|\[[^\]]+\])/g;
  let t;
  while ((t = re.exec(m[2] || '')) !== null) tokens.push(t[1]);
  return { tag: m[1] || null, tokens };
}

function matchToken(el, token) {
  if (token[0] === '#') return el.getAttribute('id') === token.slice(1);
  if (token[0] === '.') {
    const cls = String(el.className || '').split(/\s+/);
    return cls.indexOf(token.slice(1)) >= 0;
  }
  const inner = token.slice(1, -1);
  const eq = inner.indexOf('=');
  if (eq < 0) return el.hasAttribute(inner);
  const rawKey = inner.slice(0, eq);
  const opMatch = /[~*^$|]$/.exec(rawKey);
  const op = opMatch ? opMatch[0] : '';
  const key = op ? rawKey.slice(0, -1) : rawKey;
  const val = inner.slice(eq + 1).replace(/^["']|["']$/g, '');
  const actual = el.getAttribute(key);
  if (actual == null) return false;
  if (op === '*') return actual.indexOf(val) >= 0;
  if (op === '^') return actual.indexOf(val) === 0;
  if (op === '$') return actual.endsWith(val);
  if (op === '~') return actual.split(/\s+/).indexOf(val) >= 0;
  return actual === val;
}

class FakeElement {
  constructor(doc, tag) {
    this.ownerDocument = doc;
    this.tagName = String(tag || '').toUpperCase();
    this.nodeType = 1;
    this.children = [];
    this.parentNode = null;
    this._attrs = Object.create(null);
    this._text = '';
    this._listeners = Object.create(null);
    this.style = {};

    this.checked = false;
    this.value = '';
    this.files = null;
    this.name = '';
  }

  get childNodes() { return this.children; }
  get firstChild() { return this.children[0] || null; }
  get lastChild() { return this.children[this.children.length - 1] || null; }

  get type() { return this.getAttribute('type') || ''; }
  set type(v) { this.setAttribute('type', v); }

  get id() { return this.getAttribute('id') || ''; }
  set id(v) { this.setAttribute('id', v); }

  get textContent() {
    if (this.children.length) return this.children.map((c) => c.textContent).join('');
    return this._text;
  }
  set textContent(v) {
    this.children = [];
    this._text = (v == null) ? '' : String(v);
  }

  get innerText() {
    if (!this.children.length) return this._text;
    let out = '';
    for (const c of this.children) {
      const t = c.innerText;
      if (!t) continue;
      if (out) out += BLOCK.has(c.tagName) ? '\n' : ' ';
      out += t;
    }
    return out;
  }

  setAttribute(k, v) { this._attrs[String(k)] = String(v); }
  getAttribute(k) {
    if (k === 'class') return this.className || null;
    return (k in this._attrs) ? this._attrs[k] : null;
  }
  hasAttribute(k) { return k in this._attrs; }
  removeAttribute(k) { delete this._attrs[k]; }

  appendChild(child) {
    if (child.parentNode) child.parentNode.removeChild(child);
    child.parentNode = this;
    this.children.push(child);
    return child;
  }

  removeChild(child) {
    const i = this.children.indexOf(child);
    if (i >= 0) this.children.splice(i, 1);
    child.parentNode = null;
    return child;
  }

  remove() { if (this.parentNode) this.parentNode.removeChild(this); }

  contains(node) {
    if (!node) return false;
    if (node === this) return true;
    for (const c of this.children) if (c.contains(node)) return true;
    return false;
  }

  matches(sel) {
    const p = parseSelector(sel);
    if (!p) return false;
    if (p.all) return true;
    if (p.tag && p.tag !== '*' && this.tagName !== p.tag.toUpperCase()) return false;
    return p.tokens.every((t) => matchToken(this, t));
  }

  closest(sel) {
    let n = this;
    while (n && n.nodeType === 1) {
      if (n.matches(sel)) return n;
      n = n.parentNode;
    }
    return null;
  }

  _descendants(out) {
    for (const c of this.children) {
      if (c.nodeType === 1) {
        out.push(c);
        c._descendants(out);
      }
    }
    return out;
  }

  querySelectorAll(sel) {
    const parts = String(sel).split(',').map((s) => s.trim()).filter(Boolean);
    const out = [];
    for (const el of this._descendants([])) {
      for (const p of parts) {
        if (p === 'body *') break;
        if (el.matches(p)) { out.push(el); break; }
      }
    }
    return out;
  }

  querySelector(sel) {
    return this.querySelectorAll(sel)[0] || null;
  }

  addEventListener(type, fn) {
    (this._listeners[type] = this._listeners[type] || []).push(fn);
  }

  removeEventListener(type, fn) {
    const list = this._listeners[type] || [];
    const i = list.indexOf(fn);
    if (i >= 0) list.splice(i, 1);
  }

  dispatchEvent(ev) {
    if (!ev.target) ev.target = this;
    let node = this;
    while (node) {
      ev.currentTarget = node;
      for (const fn of (node._listeners[ev.type] || []).slice()) {
        try { fn.call(node, ev); } catch (e) { throw e; }
      }
      if (!ev.bubbles) break;
      node = node.parentNode;
      if (node && node.nodeType === 9) break;
    }
    return true;
  }

  click() {
    const doc = this.ownerDocument;
    if (this.tagName === 'INPUT' && this.type === 'radio') {
      if (this.name) {
        for (const el of doc.querySelectorAll('input[type="radio"]')) {
          if (el !== this && el.name === this.name) el.checked = false;
        }
      }
      this.checked = true;
    } else if (this.tagName === 'INPUT' && this.type === 'checkbox') {
      this.checked = !this.checked;
    }
    this.dispatchEvent({ type: 'click', bubbles: true, cancelable: true });
    this.dispatchEvent({ type: 'change', bubbles: true });
  }

  scrollIntoView() {}
  focus() {}
  blur() {}
}

class FakeDocument {
  constructor() {
    this.nodeType = 9;
    this.readyState = 'complete';
    this.documentElement = new FakeElement(this, 'html');
    this.head = new FakeElement(this, 'head');
    this.body = new FakeElement(this, 'body');
    this.documentElement.appendChild(this.head);
    this.documentElement.appendChild(this.body);
    this._listeners = Object.create(null);
  }

  createElement(tag) { return new FakeElement(this, tag); }

  createEvent(kind) {
    return { type: '', bubbles: false, cancelable: false, initEvent(type, bubbles, cancelable) { this.type = type; this.bubbles = !!bubbles; this.cancelable = !!cancelable; } };
  }

  querySelectorAll(sel) {
    const parts = String(sel).split(',').map((s) => s.trim()).filter(Boolean);
    const out = [];
    for (const el of this.body._descendants([])) {
      for (const p of parts) {
        if (p === 'body *') { out.push(el); break; }
        if (el.matches(p)) { out.push(el); break; }
      }
    }
    return out;
  }

  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }

  addEventListener(type, fn) { this._listeners[type] = (this._listeners[type] || []).concat(fn); }
  removeEventListener(type, fn) {
    this._listeners[type] = (this._listeners[type] || []).filter((f) => f !== fn);
  }
  dispatchEvent(ev) {
    for (const fn of (this._listeners[ev.type] || []).slice()) fn.call(this, ev);
    return true;
  }
}

class FakeEvent {
  constructor(type, opts) {
    this.type = type;
    this.bubbles = !!(opts && opts.bubbles);
    this.cancelable = !!(opts && opts.cancelable);
    this.target = null;
    if (opts) for (const k of Object.keys(opts)) if (!(k in this)) this[k] = opts[k];
  }
}

class FakeFileReader {
  readAsText(file) {
    this.result = String(file && file.content != null ? file.content : '');
    setTimeout(() => { if (this.onload) this.onload({ target: this }); }, 0);
  }
}

function makeEnvironment() {
  const document = new FakeDocument();
  const posted = [];
  const win = {
    document,
    parent: null,
    top: null,
    self: null,
    name: '',
    localStorage: {
      _data: Object.create(null),
      getItem(k) { return (k in this._data) ? this._data[k] : null; },
      setItem(k, v) { this._data[k] = String(v); },
      removeItem(k) { delete this._data[k]; }
    },
    addEventListener(type, fn) {
      win._listeners[type] = (win._listeners[type] || []).concat(fn);
    },
    removeEventListener() {},
    _listeners: Object.create(null),
    dispatchMessage(ev) {
      for (const fn of (win._listeners.message || []).slice()) fn(ev);
    },
    postMessage(msg) { posted.push(msg); },
    PointerEvent: FakeEvent,
    MouseEvent: FakeEvent,
    FileReader: FakeFileReader,
    _posted: posted
  };
  win.top = win;
  win.self = win;
  win.parent = win;
  return { document, window: win };
}

module.exports = { makeEnvironment, FakeElement, FakeDocument, FakeEvent, FakeFileReader };
