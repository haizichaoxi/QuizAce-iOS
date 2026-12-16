import Foundation

/// 由 tools/embed_js.py 从 inject.js 生成，请勿手改。
/// 修改 QuizAce/inject.js 后重新运行：python3 tools/embed_js.py
enum InjectJS {
    static let source: String = #"""
/* QuizAce inject.js
 * 注入到培训系统网页：解析题干/选项 -> 匹配本地题库 -> 面板显示答案 -> 可选自动点选。
 * 兼容主页面 + iframe（脚本注入所有 frame，子 frame 通过 postMessage 把解析结果交给顶层）。
 * 该文件由 App 端 WKUserScript 直接执行；本地调试可用 node 跑 tools/selftest.js。
 */
(function () {
  'use strict';

  var IS_TEST = (typeof module !== 'undefined' && module.exports);
  var WIN = (typeof window !== 'undefined') ? window : {};
  var DOC = (typeof document !== 'undefined') ? document : null;

  var IS_TOP = true;
  try { IS_TOP = !WIN.parent || WIN.parent === WIN.self; } catch (e) { IS_TOP = false; }

  if (!IS_TEST && WIN.__QZA_V2__) return;
  if (!IS_TEST) WIN.__QZA_V2__ = true;

  var VERSION = '2.0.0';
  var CONFIG = {
    threshold: 0.72,   // 题干相似度阈值
    optionScore: 0.62, // 答案文本 -> 屏幕选项 的匹配阈值
    auto: false,
    gap: 300,          // 自动答题每一步之间的间隔(ms)，可设 100–1000
    gapMin: 100,
    gapMax: 1000,
    scanMs: 600,       // 轮询间隔(ms)
    remoteTtl: 4000,   // 子 frame 解析结果有效期(ms)
    maxOptions: 8,
    rounds: 0,         // 计划做几套；0 = 不限
    done: 0,           // 已完成套数
    display: 'all'     // all=题干+选项+答案 / answer=只显示答案 / none=都不显示
  };

  var bank = [];
  var normCache = [];
  var exactIndex = Object.create(null);
  var stemBuckets = Object.create(null);
  var paused = false;
  var lastScanAt = 0;
  var lastParsed = null;
  var lastResult = null;
  var pageSig = '';
  var autoState = { key: '', step: 0, at: 0, tries: 0 };
  var remote = { from: '', at: 0, data: null };
  var childWins = [];
  var panel, statusEl, stemEl, optionsEl, answerEl, autoBtn, pauseBtn, ball;
  var frameId = 'qza' + Math.random().toString(36).slice(2, 8) + Math.floor(Math.random() * 1e6).toString(36);
  var MSG = '__quizace_v2__';

  // ---------------------------------------------------------------- 文本工具

  function fullHalf(s) {
    if (!s) return '';
    var out = '';
    for (var i = 0; i < s.length; i++) {
      var c = s.charCodeAt(i);
      if (c >= 65281 && c <= 65374) out += String.fromCharCode(c - 65248);
      else if (c === 12288) out += ' ';
      else out += s.charAt(i);
    }
    return out;
  }

  function stripNumbering(s) {
    return s.replace(/^\s*(?:第?\s*[0-9一二三四五六七八九十]{1,3}\s*[题.、)）:：]\s*|[（(]\s*[0-9一二三四五六七八九十]{1,3}\s*[)）]\s*)/, '');
  }

  function norm(s) {
    if (!s) return '';
    var t = stripNumbering(fullHalf(String(s)).toLowerCase());
    return t.replace(/[，。、；：？！“”‘’（）()《》〈〉【】\[\]{}…—～·,.．;:?!"'`~@#$%^&*+=_|\\/<>\s\t\r\n-]/g, '');
  }

  function truth(s) {
    var n = norm(s);
    if (!n) return null;
    // 注意：不要放 a/b（题库答案大量使用 A/B/C/D 表示选项），否则单选题会被误判成判断题
    var T = ['对', '是', '正确', '√', 'true', 'yes', '对的', '正确的', '✔', 't', 'v', 'y'];
    var F = ['错', '否', '错误', '×', 'false', 'no', '错的', '错误的', '✘', 'f', 'x', 'n'];
    if (T.indexOf(n) >= 0) return 'T';
    if (F.indexOf(n) >= 0) return 'F';
    return null;
  }

  function canon(s) {
    var t = truth(s);
    return t ? '#' + t : norm(s);
  }

  function dice(a, b) {
    a = (a == null) ? '' : String(a);
    b = (b == null) ? '' : String(b);
    if (a === b) return 1;
    if (!a.length || !b.length) return 0;
    if (a.length < 2 || b.length < 2) return a.charAt(0) === b.charAt(0) ? 0.5 : 0;
    var map = Object.create(null);
    var i, hit = 0;
    for (i = 0; i + 1 < a.length; i++) {
      var g = a.substr(i, 2);
      map[g] = (map[g] || 0) + 1;
    }
    for (i = 0; i + 1 < b.length; i++) {
      var g2 = b.substr(i, 2);
      if (map[g2] > 0) { hit++; map[g2]--; }
    }
    return (2 * hit) / (a.length - 1 + b.length - 1);
  }

  function stripLabel(s) {
    if (!s) return '';
    var t = String(s).trim();
    t = t.replace(/^[（(]\s*[A-Za-z0-9一二三四五六七八九十]{1,3}\s*[)）]\s*/, '');
    t = t.replace(/^[A-Fa-f]\s*[.、．)）:：]\s*/, '');
    t = t.replace(/^[①②③④⑤⑥⑦⑧⑨]\s*/, '');
    t = t.replace(/^[1-9]\s*[.、．)）]\s*/, '');
    return t.trim();
  }

  function optCanon(s) { return canon(stripLabel(s)); }

  function collapse(s) { return (s == null ? '' : String(s)).replace(/\s+/g, ' ').trim(); }

  // ---------------------------------------------------------------- 题库

  function rebuildIndex() {
    normCache = [];
    exactIndex = Object.create(null);
    stemBuckets = Object.create(null);
    for (var i = 0; i < bank.length; i++) {
      var n = norm(bank[i].s);
      normCache[i] = n;
      if (!n) continue;
      if (!(n in exactIndex)) exactIndex[n] = i;
      if (!(n in stemBuckets)) stemBuckets[n] = [i];
      else if (stemBuckets[n].length < 12) stemBuckets[n].push(i);
    }
  }

  // 同一题干可能对应多套选项（题库里 40+ 组），用屏幕选项集挑最吻合的一条。
  function optionSetScore(entry, optionTexts) {
    var opts = entry.o || [];
    if (!opts.length || !optionTexts || !optionTexts.length) return 0;
    var used = [];
    var hit = 0;
    for (var i = 0; i < optionTexts.length; i++) {
      var oc = optCanon(optionTexts[i]);
      if (!oc) continue;
      var bestSc = 0, bestIdx = -1;
      for (var j = 0; j < opts.length; j++) {
        if (used.indexOf(j) >= 0) continue;
        var ec = optCanon(opts[j]);
        if (!ec) continue;
        var sc = ec === oc ? 1 : dice(ec, oc);
        if (sc > bestSc) { bestSc = sc; bestIdx = j; }
      }
      if (bestIdx >= 0 && bestSc >= 0.6) { used.push(bestIdx); hit += bestSc; }
    }
    return hit / Math.max(optionTexts.length, opts.length);
  }

  function extractLetters(answer) {
    var n = norm(answer).toUpperCase();
    if (!/^(答案|正确答案|选|选项)?[A-F]{1,6}$/.test(n)) return '';
    var out = '';
    for (var i = 0; i < n.length; i++) {
      var c = n.charAt(i);
      if (c >= 'A' && c <= 'F' && out.indexOf(c) < 0) out += c;
    }
    return out;
  }

  function pickIndices(entry, optionTexts) {
    var picks = [];
    if (!optionTexts || !optionTexts.length) return picks;
    var answer = collapse(entry.a || '');
    var t = truth(answer);
    var targets = [];
    var i, j;

    if (t) {
      targets.push('#' + t);
    } else {
      var letters = extractLetters(answer);
      for (i = 0; i < letters.length; i++) {
        var idx = letters.charCodeAt(i) - 65;
        if (entry.o && idx >= 0 && idx < entry.o.length) targets.push(optCanon(entry.o[idx] || ''));
      }
    }
    if (!targets.length) {
      var c = canon(answer);
      if (c) {
        for (j = 0; j < (entry.o || []).length; j++) {
          if (optCanon(entry.o[j]) === c) { targets.push(c); break; }
        }
      }
    }

    for (var k = 0; k < targets.length; k++) {
      var best = -1, bestScore = 0;
      for (var m = 0; m < optionTexts.length; m++) {
        var oc = optCanon(optionTexts[m]);
        if (!oc) continue;
        var sc = oc === targets[k] ? 1 : dice(oc, targets[k]);
        if (sc > bestScore) { bestScore = sc; best = m; }
      }
      if (best >= 0 && bestScore >= CONFIG.optionScore && picks.indexOf(best) < 0) picks.push(best);
    }

    if (!picks.length) {
      var letters2 = extractLetters(answer);
      for (var n = 0; n < letters2.length; n++) {
        var ix = letters2.charCodeAt(n) - 65;
        if (ix >= 0 && ix < optionTexts.length) picks.push(ix);
      }
    }
    picks.sort(function (a, b) { return a - b; });
    return picks;
  }

  function matchQuestion(stem, optionTexts) {
    var res = { ok: false, score: 0, why: '', entry: null, picks: [] };
    var n = norm(stem);
    if (!n) { res.why = '题干为空'; return res; }
    if (n.length < 5) { res.why = '题干太短，已跳过'; return res; }

    var best = -1, bestScore = 0;
    if (n in exactIndex) {
      best = exactIndex[n];
      res.entry = bank[best];
      res.score = 1;
    } else {
      for (var i = 0; i < bank.length; i++) {
        var ns = normCache[i];
        if (!ns) continue;
        var sc = dice(n, ns);
        if (ns.length >= 8 && n.length >= 8 && (ns.indexOf(n) === 0 || n.indexOf(ns) === 0)) {
          sc = Math.max(sc, 0.96);
        }
        if (sc > bestScore) { bestScore = sc; best = i; }
      }
      if (best >= 0) { res.entry = bank[best]; res.score = bestScore; }
    }

    // 同题干多条记录：按屏幕选项挑最贴合的一套
    var bucket = stemBuckets[n];
    if (bucket && bucket.length > 1 && optionTexts && optionTexts.length) {
      var chosen = bucket[0], chosenScore = -1;
      for (var c = 0; c < bucket.length; c++) {
        var sscore = optionSetScore(bank[bucket[c]], optionTexts);
        if (sscore > chosenScore) { chosenScore = sscore; chosen = bucket[c]; }
      }
      best = chosen;
      res.entry = bank[chosen];
    }

    if (!res.entry || res.score < 0.32) { res.why = '题库里找不到相近题目'; return res; }
    if (res.score < CONFIG.threshold) {
      res.why = '相似度不足(' + res.score.toFixed(2) + ')';
      return res;
    }
    res.picks = pickIndices(res.entry, optionTexts);
    if (!res.picks.length) { res.why = '答案无法对应到屏幕选项'; return res; }
    res.ok = true;
    res.why = 'OK';
    return res;
  }

  // ---------------------------------------------------------------- 页面文本

  var TYPE_RE = /^(?:单选题|多选题|判断题|填空题|简答题|不定项选择题|不定项|单选|多选|判断)\s*(?:[（(]\s*\d+\s*分\s*[)）])?/;
  var NUMBER_RE = /^(?:第?\s*\d{1,3}\s*[题.、)）:：]|[（(]\s*\d{1,3}\s*[)）]|\d{1,3}\s*[.、])/;

  function isNoiseLine(l) {
    if (!l) return true;
    if (/^\d{1,3}\s*\/\s*\d{1,3}$/.test(l)) return true;
    if (/^\d{1,2}:\d{2}(?::\d{2})?$/.test(l)) return true;
    if (/^\d{1,3}\s*分$/.test(l)) return true;
    if (/^(?:剩余时间|剩余|已用时|用时|得分|分数|正确率)[\s:：]?[\d:：./%]*$/.test(l)) return true;
    if (/^(?:上一题|下一题|返回|交卷|提交|收藏|标记|纠错|查看解析|答题卡|我的答案|正确答案|答案解析)$/.test(l)) return true;
    return false;
  }

  function innerTextOf(node) {
    if (!node) return '';
    if (typeof node.innerText === 'string' && node.innerText) return node.innerText;
    if (node === DOC || node.nodeType === 9) {
      return DOC.body ? (DOC.body.innerText || DOC.body.textContent || '') : '';
    }
    return node.textContent || '';
  }

  function textLines(root) {
    var raw = innerTextOf(root);
    var arr = String(raw).split(/\n+/);
    var out = [];
    for (var i = 0; i < arr.length; i++) {
      var s = fullHalf(arr[i]).replace(/\s+/g, ' ').trim();
      if (s) out.push(s);
    }
    return out;
  }

  function parseOptionText(t) {
    if (!t) return null;
    var s = fullHalf(String(t)).replace(/\s+/g, ' ').trim();
    if (s.length < 2 || s.length > 180) return null;
    var m = /^([A-F])\s*[.、．)）:：]\s*(.+)$/.exec(s);
    if (m) return { label: m[1], text: m[2].trim() };
    m = /^[（(]\s*([A-F])\s*[)）]\s*(.+)$/.exec(s);
    if (m) return { label: m[1], text: m[2].trim() };
    m = /^([A-F])\s+(.+)$/.exec(s);
    if (m && /[0-9一-龥A-Za-z]/.test(m[2])) return { label: m[1], text: m[2].trim() };
    return null;
  }

  function cleanOptionText(t) {
    if (!t) return '';
    var s = String(t).trim();
    // 选项末尾可能粘着页面按钮文字（如 "4错题集确定"），去掉后仍有内容才采用
    var stripped = s.replace(/\s*(?:错题集|错题本|收藏|纠错|查看解析|答题卡|交卷|上一题|下一题|确定|提交)\s*$/, '').trim();
    return stripped || s;
  }

  function mergeLabelLines(lines) {
    var out = [];
    var loneRe = /^(?:[A-F]|[（(]\s*[A-F]\s*[)）])\s*[.、．)）:：]?$/;
    for (var i = 0; i < lines.length; i++) {
      var l = lines[i];
      // 单独一行的选项标记（"A" / "A." / "A、" / "（A）"）与下一行文本合并
      var nextIsOption = false;
      if (i + 1 < lines.length) {
        nextIsOption = loneRe.test(lines[i + 1]) || !!parseOptionText(lines[i + 1]);
      }
      if (loneRe.test(l) && i + 1 < lines.length && !nextIsOption &&
          lines[i + 1].length <= 120 && !isNoiseLine(lines[i + 1])) {
        var letter = (/[A-F]/.exec(l))[0];
        out.push(letter + '. ' + lines[i + 1]);
        i++;
      } else {
        out.push(l);
      }
    }
    return out;
  }

  // 从选项之前的若干行里取题干：优先从题型/题号标记之后开始。
  function stemFromLines(lines, optIndex) {
    if (optIndex <= 0) return '';
    var start = 0;
    var floor = Math.max(0, optIndex - 30);
    for (var b = optIndex - 1; b >= floor; b--) {
      if (TYPE_RE.test(lines[b]) || NUMBER_RE.test(lines[b])) { start = b + 1; break; }
    }
    var seg = [];
    for (var i = start; i < optIndex; i++) {
      if (!isNoiseLine(lines[i])) seg.push(lines[i]);
    }
    if (seg.length > 8) seg = seg.slice(-8);
    var stem = seg.join(' ');
    stem = stem.replace(/^\s*(?:第?\s*\d{1,3}\s*[题.、)）:：]|[（(]\s*\d{1,3}\s*[)）]|\d{1,3}\s*[.、])\s*/, '');
    return stem.trim().slice(0, 320);
  }

  function analyzeLines(lines) {
    var start = -1;
    var i;
    for (i = 0; i < lines.length; i++) {
      var o = parseOptionText(lines[i]);
      if (!o) continue;
      var follow = 0;
      for (var j = i + 1; j < lines.length && j <= i + 4; j++) {
        var o2 = parseOptionText(lines[j]);
        if (o2 && o2.label !== o.label) follow++;
      }
      if (o.label === 'A' || follow >= 2) { start = i; break; }
    }
    if (start < 0) return null;

    var options = [];
    for (var k = start; k < lines.length && k < start + 80; k++) {
      var opt = parseOptionText(lines[k]);
      if (!opt) continue;
      var last = options[options.length - 1];
      if (last && opt.label === last.label) continue;
      if (options.length && opt.label === 'A') break;
      options.push({ label: opt.label, text: cleanOptionText(opt.text) });
      if (options.length >= CONFIG.maxOptions) break;
    }
    if (options.length < 2) return null;

    var cut = 0;
    while (cut < options.length && options[cut].label !== 'A') cut++;
    if (cut > 0) options = options.slice(cut);
    if (options.length < 2) return null;

    for (var x = 1; x < options.length; x++) {
      if (options[x].label.charCodeAt(0) <= options[x - 1].label.charCodeAt(0)) {
        options.length = x;
        break;
      }
    }
    if (options.length < 2) return null;

    return { stem: stemFromLines(lines, start), options: options, start: start };
  }

  // ---------------------------------------------------------------- DOM 选项

  function textOf(el) {
    if (!el) return '';
    return collapse(el.innerText || el.textContent || '');
  }

  function isQza(el) {
    var n = el;
    for (var d = 0; d < 14 && n && n.getAttribute; d++) {
      var id = n.getAttribute('id');
      if (id && id.indexOf('qza-') === 0) return true;
      if (n.getAttribute('data-qza') === '1') return true;
      n = n.parentNode;
    }
    return false;
  }

  function collectOptionCands() {
    var out = [];
    if (!DOC || !DOC.body || !DOC.querySelectorAll) return out;
    var nodes = DOC.querySelectorAll('body *');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      if (isQza(el)) continue;
      if (el.children && el.children.length > 8) continue;
      var t = textOf(el);
      if (!t || t.length > 170) continue;
      var o = parseOptionText(t);
      if (!o) continue;
      out.push({ el: el, label: o.label, text: o.text });
    }
    var kept = [];
    for (var k = 0; k < out.length; k++) {
      var ancestor = false;
      for (var m = 0; m < out.length; m++) {
        if (m === k) continue;
        if (out[m].el !== out[k].el && out[m].el.contains && out[m].el.contains(out[k].el)) {
          ancestor = true;
          break;
        }
      }
      if (!ancestor) kept.push(out[k]);
    }
    return kept;
  }

  function commonAncestor(a, b) {
    var x = a;
    while (x) {
      if (x.contains && x.contains(b)) return x;
      if (x === DOC) break;
      x = x.parentNode;
    }
    return DOC && DOC.body ? DOC.body : null;
  }

  function analyzeCands(cands) {
    if (!cands || cands.length < 2) return null;
    var runs = [];
    var cur = [];
    for (var i = 0; i < cands.length; i++) {
      var c = cands[i];
      if (!cur.length) { cur = [c]; continue; }
      var prev = cur[cur.length - 1];
      if (c.label === prev.label) continue;
      if (c.label.charCodeAt(0) === prev.label.charCodeAt(0) + 1) {
        cur.push(c);
      } else {
        if (cur.length >= 2) runs.push(cur);
        cur = [c];
      }
    }
    if (cur.length >= 2) runs.push(cur);
    if (!runs.length) return null;

    var best = null;
    for (var r = 0; r < runs.length; r++) {
      if (runs[r][0].label !== 'A') continue;
      if (!best || runs[r].length > best.length) best = runs[r];
    }
    if (!best) {
      for (var q = 0; q < runs.length; q++) if (!best || runs[q].length > best.length) best = runs[q];
    }
    if (!best || best.length < 2) return null;

    var options = [];
    for (var s = 0; s < best.length; s++) {
      options.push({ label: best[s].label, text: best[s].text, el: best[s].el });
    }

    var scope = commonAncestor(best[0].el, best[best.length - 1].el);
    var lines = textLines(scope);
    var cut = 0;
    var key = norm(best[0].text).slice(0, 12);
    for (var t = 0; t < lines.length; t++) {
      var p = parseOptionText(lines[t]);
      if (p && p.label === best[0].label) {
        if (!key || norm(p.text).indexOf(key) === 0) { cut = t; break; }
      }
    }
    if (!cut) {
      for (var u = 0; u < lines.length; u++) {
        var p2 = parseOptionText(lines[u]);
        if (p2 && p2.label === 'A') { cut = u; break; }
      }
    }
    return { stem: stemFromLines(lines, cut), options: options, start: cut };
  }

  function attachEls(options, cands) {
    if (!cands || !cands.length) return;
    for (var i = 0; i < options.length; i++) {
      var o = options[i];
      if (o.el) continue;
      var best = null, bestScore = 0;
      var a = norm(o.text);
      if (!a) continue;
      for (var j = 0; j < cands.length; j++) {
        var c = cands[j];
        if (c.label !== o.label) continue;
        var b = norm(c.text);
        if (!b) continue;
        var sc = a === b ? 1 : dice(a, b);
        if (a.indexOf(b) === 0 || b.indexOf(a) === 0) sc = Math.max(sc, 0.9);
        if (sc > bestScore) { bestScore = sc; best = c.el; }
      }
      if (best && bestScore >= 0.72) o.el = best;
    }
  }

  // ---------- 按 DOM 结构取选项（支持"字母 / 文本"分成两个元素的布局）----------

  function classHas(el, sub) {
    var cls = (el && el.className) ? String(el.className).toLowerCase() : '';
    return cls.indexOf(sub) >= 0;
  }

  function findDescendantByClass(root, sub) {
    if (!root || !root.children) return null;
    for (var i = 0; i < root.children.length; i++) {
      var child = root.children[i];
      if (classHas(child, sub)) return child;
      var deep = findDescendantByClass(child, sub);
      if (deep) return deep;
    }
    return null;
  }

  function rowParts(row) {
    var orderEl = findDescendantByClass(row, 'order') || findDescendantByClass(row, 'order-num') ||
      findDescendantByClass(row, 'index') || findDescendantByClass(row, 'num');
    var textEl = findDescendantByClass(row, 'options-text') || findDescendantByClass(row, 'option-text') ||
      findDescendantByClass(row, 'optioncontent') || findDescendantByClass(row, 'text');
    var full = collapse(row.innerText || row.textContent || '');
    var letter = '';
    if (orderEl) {
      var m = /([A-F])/.exec(collapse(orderEl.innerText || orderEl.textContent || ''));
      if (m) letter = m[1];
    }
    if (!letter) {
      // 没有单独的字母元素时，从行首文本里认 "A." / "（A）"
      var m2 = /^(?:[（(]\s*([A-F])\s*[)）]|([A-F])\s*[.、．)）:：]|([A-F])\s+)/.exec(full);
      if (m2) letter = m2[1] || m2[2] || m2[3];
    }
    var text = '';
    if (textEl) text = collapse(textEl.innerText || textEl.textContent || '');
    if (!text) {
      text = full;
      if (letter) {
        text = text.replace(new RegExp('^\\s*[（(]\\s*' + letter + '\\s*[)）]\\s*'), '');
        text = text.replace(new RegExp('^\\s*' + letter + '\\s*[.、．)）:：]?\\s*'), '');
      }
    }
    return { label: letter, text: cleanOptionText(text) };
  }

  function inputLabelRow(input) {
    var id = (input.getAttribute) ? input.getAttribute('id') : '';
    if (id) {
      var byFor = null;
      try { byFor = DOC.querySelector('label[for="' + id + '"]'); } catch (e) { byFor = null; }
      if (byFor) return byFor;
    }
    var node = input.parentNode;
    for (var d = 0; d < 4 && node; d++, node = node.parentNode) {
      if (node.tagName === 'LABEL') return node;
    }
    return null;
  }

  function findStemFromDom() {
    var selectors = ['[class*="tcontent"]', '.stem', '[class*="stem"]', '[class*="question-title"]', '.subject'];
    for (var s = 0; s < selectors.length; s++) {
      var list = [];
      try { list = DOC.querySelectorAll(selectors[s]); } catch (e) { list = []; }
      for (var i = 0; i < list.length; i++) {
        if (isQza(list[i])) continue;
        var t = collapse(list[i].innerText || list[i].textContent || '');
        if (t.length >= 4 && t.length <= 320) return cleanStem(t);
      }
    }
    return '';
  }

  function cleanStem(t) {
    var s = collapse(t);
    s = s.replace(/^(?:单选题|多选题|判断题|填空题|简答题|不定项选择题|不定项|单选|多选|判断)\s*[（(]?\s*\d*\s*分?\s*[)）]?\s*/, '');
    return s.slice(0, 320);
  }

  function analyzeDomRows() {
    if (!DOC || !DOC.querySelectorAll) return null;
    var inputs = [];
    try { inputs = DOC.querySelectorAll('input[type="radio"], input[type="checkbox"]'); } catch (e) { return null; }
    var seen = [];
    var picked = [];
    for (var i = 0; i < inputs.length; i++) {
      var input = inputs[i];
      if (isQza(input)) continue;
      var row = inputLabelRow(input);
      if (!row || seen.indexOf(row) >= 0) continue;
      seen.push(row);
      var parts = rowParts(row);
      if (!parts.text) continue;
      picked.push({ label: parts.label, text: parts.text, el: row });
    }
    if (picked.length < 2) return null;

    var hasLetters = true;
    for (var k = 0; k < picked.length; k++) {
      if (!/^[A-F]$/.test(picked[k].label)) { hasLetters = false; break; }
    }
    if (!hasLetters) {
      for (var n = 0; n < picked.length; n++) picked[n].label = String.fromCharCode(65 + n);
    }

    var start = 0;
    while (start < picked.length && picked[start].label !== 'A') start++;
    var options = picked.slice(start);
    for (var x = 1; x < options.length; x++) {
      if (options[x].label.charCodeAt(0) <= options[x - 1].label.charCodeAt(0)) {
        options.length = x;
        break;
      }
    }
    if (options.length < 2) return null;

    var stem = findStemFromDom();
    if (!stem) {
      var scope = commonAncestor(options[0].el, options[options.length - 1].el);
      var lines = textLines(scope || DOC.body);
      var cut = 0;
      for (var j = 0; j < lines.length; j++) {
        if (/^(?:[A-F]|[（(]\s*[A-F]\s*[)）])\s*[.、．)）:：]?$/.test(lines[j])) { cut = j; break; }
      }
      stem = stemFromLines(lines, cut);
    }
    return { stem: stem, options: options, start: 0, fromDom: true };
  }

  function parsePage() {
    if (!DOC || !DOC.body) return null;
    var lines = mergeLabelLines(textLines(DOC.body));
    var textParsed = analyzeLines(lines);
    var domParsed = null;
    try { domParsed = analyzeDomRows(); } catch (e) { domParsed = null; }
    var parsed = null;
    if (domParsed && (!textParsed || domParsed.options.length >= textParsed.options.length)) parsed = domParsed;
    else parsed = textParsed;
    var cands = null;
    try { cands = collectOptionCands(); } catch (e) { cands = null; }
    if (!parsed) {
      var alt = analyzeCands(cands);
      if (!alt) return null;
      parsed = alt;
    } else {
      attachEls(parsed.options, cands);
      // 整页 innerText 可能混进页头/导航；题目块内有 DOM 结构时，用范围更小的题干覆盖明显偏长的结果
      // （DOM 结构里已经精确取到题干的就不覆盖）
      if (!parsed.fromDom && cands && cands.length >= 2) {
        var scoped = analyzeCands(cands);
        if (scoped && scoped.stem) {
          var textStem = parsed.stem || '';
          if (textStem.length > 40 && scoped.stem.length < textStem.length * 0.75) {
            parsed.stem = scoped.stem;
          }
          for (var oi = 0; oi < parsed.options.length; oi++) {
            var so = scoped.options[oi];
            if (!parsed.options[oi].el && so && so.el && so.label === parsed.options[oi].label) {
              parsed.options[oi].el = so.el;
            }
          }
        }
      }
    }
    if (!parsed.stem) {
      var alt2 = analyzeCands(cands);
      if (alt2 && alt2.stem) parsed.stem = alt2.stem;
    }
    if (!parsed.stem) parsed.stem = findStemFromDom();
    if (!parsed.stem || parsed.options.length < 2) return null;
    return parsed;
  }

  // ---------------------------------------------------------------- 点击

  function fireClick(el) {
    if (!el) return;
    if (window.__QZA_DEBUG__) console.log('[qza] fireClick', el.tagName, textOf(el));
    try { if (el.scrollIntoView) el.scrollIntoView({ block: 'center', inline: 'nearest' }); } catch (e) {}
    try {
      var opts = { bubbles: true, cancelable: true, view: WIN, button: 0 };
      var types = ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'];
      for (var i = 0; i < types.length; i++) {
        var type = types[i];
        var ev;
        try {
          ev = (type.indexOf('pointer') === 0 && typeof WIN.PointerEvent === 'function')
            ? new WIN.PointerEvent(type, opts)
            : new WIN.MouseEvent(type, opts);
        } catch (e2) {
          ev = DOC.createEvent('MouseEvents');
          ev.initEvent(type, true, true);
        }
        el.dispatchEvent(ev);
      }
    } catch (e3) {
      try { el.click(); } catch (e4) {}
    }
  }

  function inputOf(el) {
    if (!el) return null;
    if (el.tagName === 'INPUT') return el;
    var input = null;
    var forId = (el.getAttribute) ? el.getAttribute('for') : '';
    if (forId) {
      try { input = DOC.querySelector('input[id="' + forId + '"]'); } catch (e) { input = null; }
      if (input) return input;
    }
    try { input = el.querySelector ? el.querySelector('input[type="radio"],input[type="checkbox"]') : null; } catch (e) {}
    if (!input && el.parentNode && el.parentNode.querySelectorAll) {
      var siblings = [];
      try { siblings = el.parentNode.querySelectorAll('input[type="radio"],input[type="checkbox"]'); } catch (e) { siblings = []; }
      // 同容器有多个选项时不能瞎猜点哪个
      if (siblings.length === 1) input = siblings[0];
    }
    return input || null;
  }

  function clickOptionElement(el) {
    if (!el) return false;
    var input = inputOf(el);
    if (input) {
      if (input.checked) return true;
      try { if (input.click) input.click(); } catch (e) {}
      if (!input.checked) fireClick(input);
      if (!input.checked) fireClick(el);
      return !!input.checked || true;
    }
    fireClick(el);
    return true;
  }

  function clickOption(parsed, idx) {
    var opt = parsed && parsed.options ? parsed.options[idx] : null;
    if (!opt) return false;
    var el = opt.el || findOptionElement(opt.label, opt.text);
    if (!el) return false;
    return clickOptionElement(el);
  }

  function findOptionElement(label, text) {
    var wanted = norm(text);
    if (!wanted) return null;
    var cands = collectOptionCands();
    var best = null, bestScore = 0;
    for (var i = 0; i < cands.length; i++) {
      if (cands[i].label !== label) continue;
      var b = norm(cands[i].text);
      if (!b) continue;
      var sc = b === wanted ? 1 : dice(b, wanted);
      if (sc > bestScore) { bestScore = sc; best = cands[i].el; }
    }
    return bestScore >= 0.6 ? best : null;
  }

  function isButtonNoise(el) {
    if (!el) return true;
    if (isQza(el)) return true;
    var dis = el.getAttribute ? (el.getAttribute('disabled') || el.getAttribute('aria-disabled')) : null;
    if (dis === 'true' || dis === 'disabled') return true;
    var cls = el.className ? String(el.className) : '';
    if (/\b(disabled|is-disabled)\b/i.test(cls)) return true;
    return false;
  }

  function findButton(words) {
    if (!DOC || !DOC.querySelectorAll) return null;
    var nodes = DOC.querySelectorAll('button, a, [role="button"], input[type="button"], input[type="submit"], .btn, .button, div, span');
    var best = null, bestRank = 1e9;
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      if (isButtonNoise(el)) continue;
      var t = collapse(el.innerText || el.textContent || el.value || '');
      if (!t || t.length > 12) continue;
      var cls = el.className ? String(el.className) : '';
      var isControl = el.tagName === 'BUTTON' || el.tagName === 'A' || el.tagName === 'INPUT' ||
        (el.getAttribute && el.getAttribute('role') === 'button') || /(?:^|\s)(?:btn|button)(?:\s|$)/i.test(cls);
      for (var j = 0; j < words.length; j++) {
        var hit = t === words[j] || (isControl && t.indexOf(words[j]) === 0);
        if (hit) {
          var rank = t.length * 10 + j;
          if (rank < bestRank) { best = el; bestRank = rank; }
        }
      }
    }
    return best;
  }

  var CONFIRM_WORDS = ['确定', '确认', '提交本题', '提交答案', '提交', '确认答案', '确定答案', '保存'];
  var NEXT_WORDS = ['下一题', '下一道', '下一步', '继续答题', '继续', '下一个', '下一节'];
  var SUBMIT_WORDS = ['交卷', '提交试卷', '提交答案', '完成答题'];
  var RESTART_WORDS = ['再做一套', '再来一套', '再考一次', '再来一次', '重新开始', '重新练习', '下一套'];
  var restartAt = 0;

  // ---------------------------------------------------------------- 面板

  function el(tag, cls, text) {
    var node = DOC.createElement(tag);
    if (cls) node.className = cls;
    if (text != null) node.textContent = text;
    node.setAttribute('data-qza', '1');
    return node;
  }

  function buildPanel() {
    if (!IS_TOP || !DOC || !DOC.documentElement) return;
    if (panel) return;

    var style = DOC.createElement('style');
    style.setAttribute('data-qza', '1');
    style.textContent =
      '#qza-panel{position:fixed;top:76px;right:10px;width:298px;max-width:86vw;z-index:2147483647;' +
      'background:rgba(26,31,38,.95);color:#e8eaed;border-radius:14px;box-shadow:0 8px 26px rgba(0,0,0,.38);' +
      'font:13px/1.45 -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;padding:10px 12px;' +
      '-webkit-user-select:none;user-select:none}' +
      '#qza-panel .qza-status{color:#9aa0a6;font-size:11px;margin-bottom:6px;display:flex;justify-content:space-between;gap:8px}' +
      '#qza-panel .qza-stem{font-weight:600;font-size:13px;max-height:46px;overflow:hidden;margin-bottom:6px}' +
      '#qza-panel .qza-opts{font-size:12px;color:#c8ccd2;max-height:104px;overflow:auto;margin-bottom:6px}' +
      '#qza-panel .qza-item{padding:2px 6px;border-radius:6px;margin-bottom:2px;white-space:pre-wrap}' +
      '#qza-panel .qza-item.hit{background:rgba(70,200,120,.18);color:#7ee0a1;font-weight:600}' +
      '#qza-panel .qza-ans{display:inline-block;background:rgba(70,200,120,.18);color:#5fd68a;font-weight:700;' +
      'padding:3px 10px;border-radius:8px;font-size:12px}' +
      '#qza-panel .qza-ans.bad{background:rgba(255,170,60,.16);color:#f0b866}' +
      '#qza-panel .qza-bar{margin-top:8px;display:flex;gap:6px;flex-wrap:wrap}' +
      '#qza-panel button{background:rgba(255,255,255,.1);color:#e8eaed;border:1px solid rgba(255,255,255,.16);' +
      'border-radius:8px;font-size:12px;padding:4px 10px;font-family:inherit}' +
      '#qza-ball{position:fixed;right:14px;top:120px;width:40px;height:40px;border-radius:20px;' +
      'background:#2a3038;border:2px solid #4b8bd8;z-index:2147483647;display:none;' +
      'color:#cfe3ff;font:11px/36px -apple-system,sans-serif;text-align:center}';
    DOC.documentElement.appendChild(style);

    panel = el('div');
    panel.id = 'qza-panel';

    statusEl = el('div', 'qza-status');
    var verEl = el('span', null, 'v' + VERSION);
    statusEl.appendChild(el('span', null, '题库助手 · 等待题目'));
    statusEl.appendChild(verEl);
    panel.appendChild(statusEl);

    stemEl = el('div', 'qza-stem');
    panel.appendChild(stemEl);

    optionsEl = el('div', 'qza-opts');
    panel.appendChild(optionsEl);

    answerEl = el('div', 'qza-ans');
    answerEl.style.display = 'none';
    panel.appendChild(answerEl);

    var bar = el('div', 'qza-bar');
    autoBtn = el('button', null, '自动:关');
    autoBtn.setAttribute('data-a', 'auto');
    pauseBtn = el('button', null, '暂停');
    pauseBtn.setAttribute('data-a', 'pause');
    var scanBtn = el('button', null, '识别');
    scanBtn.setAttribute('data-a', 'scan');
    var hideBtn = el('button', null, '收起');
    hideBtn.setAttribute('data-a', 'hide');
    bar.appendChild(autoBtn);
    bar.appendChild(pauseBtn);
    bar.appendChild(scanBtn);
    bar.appendChild(hideBtn);
    panel.appendChild(bar);
    DOC.documentElement.appendChild(panel);

    ball = el('div');
    ball.id = 'qza-ball';
    ball.textContent = '答';
    DOC.documentElement.appendChild(ball);


    panel.addEventListener('click', onPanelClick, false);
    ball.addEventListener('click', function () {
      ball.style.display = 'none';
      panel.style.display = 'block';
    }, false);
  }

  function onPanelClick(e) {
    var node = e.target;
    var btn = null;
    while (node && node !== panel) {
      if (node.tagName === 'BUTTON') { btn = node; break; }
      node = node.parentNode;
    }
    if (!btn) return;
    var action = btn.getAttribute('data-a');
    if (action === 'auto') {
      setAuto(!CONFIG.auto);
    } else if (action === 'pause') {
      paused = !paused;
      pauseBtn.textContent = paused ? '继续' : '暂停';
      setStatus(paused ? '已暂停' : '已恢复');
      if (!paused) { autoState = { key: '', step: 0, at: 0, tries: 0 }; scanOnce(true); }
    } else if (action === 'scan') {
      scanOnce(true);
    } else if (action === 'hide') {
      panel.style.display = 'none';
      ball.style.display = 'block';
    }
  }

  function datToJSON(text) {
    var list = [];
    var lines = String(text).split('\n');
    for (var i = 0; i < lines.length; i++) {
      var f = lines[i].replace(/\r$/, '').split('\t');
      if (f.length >= 3 && f[0] === 'Q') {
        var opts = [];
        for (var j = 3; j < f.length; j++) opts.push(unescapeField(f[j]));
        list.push({ s: unescapeField(f[1]), a: unescapeField(f[2]), o: opts });
      }
    }
    return JSON.stringify(list);
  }

  function unescapeField(s) {
    return String(s).replace(/\\t/g, '\t').replace(/\\n/g, '\n').replace(/\\r/g, '\r').replace(/\\\\/g, '\\');
  }

  function setStatus(t) {
    if (!statusEl) return;
    var span = statusEl.firstChild;
    if (span && span !== statusEl) span.textContent = t;
  }

  function render(parsed, result, fromRemote) {
    if (!IS_TOP || !panel) return;
    if (!parsed) {
      setStatus('未识别到题目' + (CONFIG.auto ? ' · 自动' : ''));
      stemEl.textContent = '';
      optionsEl.textContent = '';
      answerEl.style.display = 'none';
      notifyStats();
      return;
    }

    var status = '题库助手 · ' + roundLabel() + (CONFIG.auto ? ' · 自动 ' + CONFIG.gap + 'ms' : ' · 仅显示');
    if (fromRemote) status += ' · 子页面';
    if (result && result.ok) status += ' · 命中 ' + Math.round(result.score * 100) + '%';
    else if (result && result.why) status += ' · ' + result.why;
    setStatus(status);

    var mode = CONFIG.display || 'all';
    if (mode === 'none') {
      stemEl.textContent = '';
      optionsEl.textContent = '';
      answerEl.style.display = 'none';
      notifyStats();
      return;
    }
    if (mode === 'answer') {
      stemEl.textContent = '';
      optionsEl.textContent = '';
      answerEl.style.display = 'inline-block';
      if (result && result.ok) {
        answerEl.className = 'qza-ans';
        answerEl.textContent = '答案：' + picksToLetters(result, parsed) + ' ' + picksToText(result, parsed);
      } else {
        answerEl.className = 'qza-ans bad';
        answerEl.textContent = '答案：' + ((result && result.why) || '未识别');
      }
      notifyStats();
      return;
    }

    stemEl.textContent = parsed.stem;

    optionsEl.textContent = '';
    var picks = (result && result.ok) ? result.picks : [];
    for (var i = 0; i < parsed.options.length; i++) {
      var o = parsed.options[i];
      var row = el('div', 'qza-item' + (picks.indexOf(i) >= 0 ? ' hit' : ''));
      row.textContent = o.label + '. ' + o.text;
      optionsEl.appendChild(row);
    }

    answerEl.style.display = 'inline-block';
    if (result && result.ok) {
      answerEl.className = 'qza-ans';
      answerEl.textContent = '答案：' + picksToLetters(result, parsed) + ' ' + picksToText(result, parsed);
    } else {
      answerEl.className = 'qza-ans bad';
      answerEl.textContent = '答案：' + ((result && result.why) || '未识别');
    }
    notifyStats();
  }

  function picksToLetters(result, parsed) {
    var out = [];
    for (var i = 0; i < result.picks.length; i++) {
      var p = result.picks[i];
      var o = parsed && parsed.options[p];
      out.push(o ? o.label : String.fromCharCode(65 + p));
    }
    return out.join('');
  }

  function picksToText(result, parsed) {
    var out = [];
    for (var i = 0; i < result.picks.length; i++) {
      var o = parsed && parsed.options[result.picks[i]];
      if (o) out.push(o.text);
    }
    return out.length ? '（' + out.join(' / ').slice(0, 60) + '）' : '';
  }

  var lastStats = '';
  function notifyStats() {
    try {
      var h = WIN.webkit && WIN.webkit.messageHandlers && WIN.webkit.messageHandlers.qza;
      if (!h) return;
      var payload = {
        kind: 'stats',
        bank: bank.length,
        matched: !!(lastResult && lastResult.ok),
        score: lastResult ? Math.round((lastResult.score || 0) * 100) : 0,
        auto: CONFIG.auto,
        paused: paused,
        rounds: CONFIG.rounds,
        done: CONFIG.done,
        display: CONFIG.display
      };
      var sig = JSON.stringify(payload);
      if (sig === lastStats) return;
      lastStats = sig;
      h.postMessage(payload);
    } catch (e) {}
  }

  // ---------------------------------------------------------------- 自动答题

  function setAuto(v) {
    CONFIG.auto = !!v;
    if (autoBtn) autoBtn.textContent = '自动:' + (CONFIG.auto ? '开' : '关');
    autoState = { key: '', step: 0, at: 0, tries: 0 };
    notifyStats();
  }

  function selectionOk(parsed, picks) {
    var inputs = 0, checked = 0;
    var hinted = false;
    for (var i = 0; i < picks.length; i++) {
      var o = parsed.options[picks[i]];
      if (!o) continue;
      var input = inputOf(o.el);
      if (input) {
        inputs++;
        if (input.checked) checked++;
        continue;
      }
      var n = o.el;
      for (var d = 0; d < 3 && n; d++, n = n.parentNode) {
        if (!n.getAttribute) break;
        var aria = n.getAttribute('aria-checked') || n.getAttribute('aria-selected');
        if (aria === 'true') { hinted = true; break; }
        var cls = n.className ? String(n.className) : '';
        if (/(?:^|[\s_-])(?:active|checked|selected|current|on|correct)(?:$|[\s_-])/i.test(cls)) { hinted = true; break; }
      }
    }
    if (inputs) return checked === inputs;
    return hinted;
  }

  function applyClick(parsed, picks) {
    var clicked = false;
    for (var i = 0; i < picks.length; i++) {
      if (clickOption(parsed, picks[i])) clicked = true;
    }
    return clicked;
  }

  function doClick(parsed, result, fromRemote) {
    if (fromRemote) {
      sendCmd({
        action: 'click',
        options: result.picks.map(function (p) {
          var o = parsed.options[p];
          return { label: o ? o.label : '', text: o ? o.text : '' };
        })
      });
      return;
    }
    applyClick(parsed, result.picks);
  }

  function doButton(words, fromRemote) {
    var local = findButton(words);
    if (local) { fireClick(local); return true; }
    if (fromRemote) { sendCmd({ action: 'button', words: words }); return true; }
    return false;
  }

  function runAuto(parsed, result, fromRemote) {
    if (!CONFIG.auto || paused || !result || !result.ok) return;
    var key = norm(parsed.stem) + '|' + parsed.options.map(function (o) { return o.label; }).join('');
    var now = Date.now();
    if (autoState.key !== key) autoState = { key: key, step: 0, at: now, tries: 0 };
    if (now - autoState.at < CONFIG.gap) return;

    if (autoState.step === 0) {
      doClick(parsed, result, fromRemote);
      autoState.step = 1;
      autoState.at = now;
      return;
    }
    if (autoState.step === 1) {
      if (!fromRemote && !selectionOk(parsed, result.picks) && autoState.tries < 2) {
        autoState.tries++;
        applyClick(parsed, result.picks);
        autoState.at = now;
        return;
      }
      doButton(CONFIRM_WORDS, fromRemote);
      autoState.step = 2;
      autoState.at = now;
      return;
    }
    if (autoState.step === 2) {
      if (doButton(NEXT_WORDS, fromRemote)) {
        autoState.step = 3;
      } else if (doButton(SUBMIT_WORDS, fromRemote)) {
        // 最后一题没有「下一题」，直接交卷
        autoState.step = 3;
      } else {
        autoState.step = 4;
      }
      autoState.at = now;
      return;
    }
    if (autoState.step === 3) {
      // 交卷确认框 / 结果页的「确定」
      doButton(CONFIRM_WORDS, fromRemote);
      autoState.step = 4;
      autoState.at = now;
    }
  }

  // 答题报告页：自动再开一套
  function maybeRestart() {
    var now = Date.now();
    if (now - restartAt < 5000) return;
    var btn = findButton(RESTART_WORDS);
    if (!btn) return;
    restartAt = now;
    CONFIG.done++;
    if (CONFIG.rounds > 0 && CONFIG.done >= CONFIG.rounds) {
      setAuto(false);
      setStatus('已完成 ' + CONFIG.done + ' 套，自动已停止');
      notifyStats();
      return;
    }
    fireClick(btn);
    setStatus('已完成 ' + CONFIG.done + ' 套' +
      (CONFIG.rounds ? ' / ' + CONFIG.rounds : '') + '，开始下一套');
    lastScanAt = 0;
  }

  function roundLabel() {
    if (!CONFIG.rounds) return '不限套数';
    return '第 ' + Math.min(CONFIG.done + 1, CONFIG.rounds) + '/' + CONFIG.rounds + ' 套';
  }

  // ---------------------------------------------------------------- 扫描

  function scanOnce(force) {
    if (!IS_TOP) { childScan(); return; }
    var now = Date.now();
    if (!force && now - lastScanAt < 150) return;
    lastScanAt = now;
    buildPanel();
    if (paused) { setStatus('已暂停'); return; }

    var parsed = parsePage();
    var fromRemote = false;
    if (!parsed && remote.data && now - remote.at < CONFIG.remoteTtl) {
      parsed = remote.data;
      fromRemote = true;
    }
    var result = null;
    if (parsed) {
      restartAt = 0;
      result = matchQuestion(parsed.stem, parsed.options.map(function (o) { return o.text; }));
      parsed.fromRemote = fromRemote;
    } else if (CONFIG.auto && !paused) {
      maybeRestart();
    }
    lastParsed = parsed;
    lastResult = result;
    render(parsed, result, fromRemote);
    runAuto(parsed, result, fromRemote);
  }

  function childScan() {
    var parsed = parsePage();
    if (!parsed || !parsed.stem) return;
    postToParent({
      kind: 'parsed',
      from: frameId,
      stem: parsed.stem,
      options: parsed.options.map(function (o) { return { label: o.label, text: o.text }; }),
      at: Date.now()
    });
  }

  // ---------------------------------------------------------------- frame 通信

  function postToParent(msg) {
    if (IS_TOP || !WIN.parent || WIN.parent === WIN.self) return;
    msg.tag = MSG;
    try { WIN.parent.postMessage(msg, '*'); } catch (e) {}
  }

  function sendCmd(msg) {
    msg.tag = MSG;
    msg.kind = 'cmd';
    msg.to = remote.from;
    var targets = childWins.slice();
    if (remote.win && targets.indexOf(remote.win) < 0) targets.push(remote.win);
    for (var i = 0; i < targets.length; i++) {
      try { targets[i].postMessage(msg, '*'); } catch (e) {}
    }
  }

  function onMessage(e) {
    var d = e && e.data;
    if (!d || typeof d !== 'object' || d.tag !== MSG) return;

    if (d.kind === 'parsed') {
      if (IS_TOP) {
        remote.from = d.from;
        remote.at = Date.now();
        remote.data = {
          stem: d.stem,
          options: (d.options || []).map(function (o) { return { label: o.label, text: o.text }; })
        };
        remote.win = e.source || null;
        if (e.source && childWins.indexOf(e.source) < 0) childWins.push(e.source);
        scanOnce(true);
      } else {
        // 中间层：向上转发
        if (e.source && childWins.indexOf(e.source) < 0) childWins.push(e.source);
        postToParent(d);
      }
      return;
    }

    if (d.kind === 'cmd') {
      if (d.to && d.to !== frameId) {
        // 不是给我的，继续向子 frame 转发
        for (var i = 0; i < childWins.length; i++) {
          try { childWins[i].postMessage(d, '*'); } catch (e2) {}
        }
        return;
      }
      handleCmd(d);
    }
  }

  function handleCmd(cmd) {
    if (cmd.action === 'click') {
      var descs = cmd.options || [];
      var local = parsePage();
      if (!local) return;
      for (var i = 0; i < descs.length; i++) {
        for (var j = 0; j < local.options.length; j++) {
          if (local.options[j].label === descs[i].label) {
            clickOption(local, j);
            break;
          }
        }
      }
    } else if (cmd.action === 'button') {
      var btn = findButton(cmd.words || []);
      if (btn) fireClick(btn);
    }
  }

  // ---------------------------------------------------------------- 对外接口

  function setBankText(text) {
    try {
      var data = JSON.parse(String(text));
      if (!Array.isArray(data)) throw new Error('题库格式不正确（需要 JSON 数组）');
      var list = [];
      for (var i = 0; i < data.length; i++) {
        var q = data[i];
        if (!q || typeof q.s !== 'string' || !q.s) continue;
        var opts = [];
        if (Array.isArray(q.o)) {
          for (var j = 0; j < q.o.length; j++) opts.push(String(q.o[j] == null ? '' : q.o[j]));
        }
        list.push({ s: q.s, a: q.a == null ? '' : String(q.a), o: opts });
      }
      bank = list;
      rebuildIndex();
      setStatus('题库已加载 ' + bank.length + ' 题');
      lastScanAt = 0;
      scanOnce(true);
      return true;
    } catch (e) {
      setStatus('题库解析失败: ' + e.message);
      return false;
    }
  }

  function boot() {
    if (IS_TOP) {
      buildPanel();
      try {
        var cached = WIN.localStorage && WIN.localStorage.getItem('qza_bank_v1');
        if (cached) setBankText(cached);
      } catch (e) {}
      // 页面变化即时扫描（题目切换不用等轮询）
      try {
        if (WIN.MutationObserver && DOC.body) {
          var pending = false;
          var observer = new WIN.MutationObserver(function () {
            if (pending) return;
            pending = true;
            setTimeout(function () { pending = false; scanOnce(false); }, 120);
          });
          observer.observe(DOC.body, { childList: true, subtree: true, characterData: true });
        }
      } catch (e) {}
      setInterval(function () { scanOnce(false); }, CONFIG.scanMs);
      // 自动答题的快速推进（点击间隔由 CONFIG.gap 控制）
      setInterval(function () {
        if (!CONFIG.auto || paused) return;
        if (lastParsed && lastResult) runAuto(lastParsed, lastResult, !!lastParsed.fromRemote);
      }, 50);
      setTimeout(function () { scanOnce(true); }, 250);
    } else {
      setInterval(childScan, CONFIG.scanMs);
      setTimeout(childScan, 250);
    }
    if (WIN.addEventListener) WIN.addEventListener('message', onMessage, false);
  }

  WIN.QZA = {
    version: VERSION,
    setBankText: setBankText,
    setAuto: setAuto,
    setRounds: function (n) {
      var v = parseInt(n, 10) || 0;
      if (v < 0) v = 0;
      if (v > 100) v = 100;
      CONFIG.rounds = v;
      CONFIG.done = 0;
      scanOnce(true);
      notifyStats();
      return CONFIG.rounds;
    },
    setDisplay: function (m) {
      CONFIG.display = (m === 'answer' || m === 'none') ? m : 'all';
      scanOnce(true);
      notifyStats();
      return CONFIG.display;
    },
    settings: function () {
      return { rounds: CONFIG.rounds, done: CONFIG.done, display: CONFIG.display, auto: CONFIG.auto, gap: CONFIG.gap };
    },
    setThreshold: function (v) { CONFIG.threshold = Number(v) || CONFIG.threshold; },
    setGap: function (v) {
      var n = parseInt(v, 10) || CONFIG.gap;
      CONFIG.gap = Math.min(CONFIG.gapMax, Math.max(CONFIG.gapMin, n));
      return CONFIG.gap;
    },
    scan: function () { scanOnce(true); },
    bankSize: function () { return bank.length; },
    stats: function () {
      return {
        version: VERSION,
        bank: bank.length,
        matched: !!(lastResult && lastResult.ok),
        score: lastResult ? Math.round((lastResult.score || 0) * 100) : 0,
        auto: CONFIG.auto,
        paused: paused,
        rounds: CONFIG.rounds,
        done: CONFIG.done,
        display: CONFIG.display
      };
    },
    _debug: {
      parsePage: parsePage,
      matchQuestion: matchQuestion,
      pickIndices: pickIndices,
      norm: norm,
      dice: dice,
      canon: canon,
      truth: truth,
      datToJSON: datToJSON,
      boot: boot,
      onMessage: onMessage,
      childScan: childScan,
      findButton: findButton,
      maybeRestart: maybeRestart,
      scanOnce: scanOnce,
      setTop: function (v) { IS_TOP = !!v; },
      childWins: function () { return childWins.slice(); },
      frameId: function () { return frameId; },
      setBank: function (list) { bank = list; rebuildIndex(); },
      config: CONFIG,
      state: function () {
        return { lastParsed: lastParsed, lastResult: lastResult, autoState: autoState, remote: remote, paused: paused };
      }
    }
  };

  if (IS_TEST) {
    module.exports = WIN.QZA;
    module.exports.__test = WIN.QZA._debug;
    return;
  }

  if (DOC.readyState === 'loading') {
    DOC.addEventListener('DOMContentLoaded', boot, false);
  } else {
    boot();
  }
})();
"""#
}
