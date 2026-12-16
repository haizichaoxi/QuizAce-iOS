#!/usr/bin/env node
/* 注入脚本自测：不依赖真机/浏览器，用 tools/dom-shim.js 在 Node 里跑 inject.js 的解析、匹配、
 * 自动点选、iframe 中继等核心逻辑。
 *
 *   node tools/selftest.js
 */
'use strict';

const fs = require('fs');
const path = require('path');
const { makeEnvironment } = require('./dom-shim');

const ROOT = path.resolve(__dirname, '..');
const env = makeEnvironment();
global.window = env.window;
global.document = env.document;

const QZA = require(path.join(ROOT, 'QuizAce', 'inject.js'));
const T = QZA.__test;
const doc = env.document;

let passed = 0;
let failed = 0;
const failures = [];

function check(name, cond, detail) {
  if (cond) {
    passed++;
    console.log('  ok   ' + name);
  } else {
    failed++;
    failures.push(name + (detail ? ' :: ' + detail : ''));
    console.log('  FAIL ' + name + (detail ? ' :: ' + detail : ''));
  }
}

function eq(name, actual, expected) {
  check(name, JSON.stringify(actual) === JSON.stringify(expected),
    'actual=' + JSON.stringify(actual) + ' expected=' + JSON.stringify(expected));
}

function h(tag, opts, kids) {
  const el = doc.createElement(tag);
  opts = opts || {};
  if (opts.class) el.className = opts.class;
  if (opts.id) el.id = opts.id;
  if (opts.text != null) el.textContent = opts.text;
  if (opts.attrs) for (const k of Object.keys(opts.attrs)) el.setAttribute(k, opts.attrs[k]);
  for (const c of (kids || [])) el.appendChild(c);
  return el;
}

function describe(p) {
  if (!p) return 'null';
  return 'stem=' + JSON.stringify(p.stem) + ' opts=' + p.options.map((o) => o.label + ':' + o.text).join(' | ');
}

function mount(nodes) {
  doc.body.textContent = '';
  for (const n of nodes) doc.body.appendChild(n);
}

function questionPage(q, opts) {
  opts = opts || {};
  const wrap = h('div', { class: 'wrap' });
  wrap.appendChild(h('div', { class: 'title', text: '第 7 题' }));
  wrap.appendChild(h('div', { class: 'type', text: opts.type || '单选题（2分）' }));
  wrap.appendChild(h('div', { class: 'stem', text: q.s }));
  q.o.forEach((text, i) => {
    const letter = String.fromCharCode(65 + i);
    const label = h('label', { class: 'opt' });
    const input = doc.createElement('input');
    input.type = opts.multi ? 'checkbox' : 'radio';
    input.name = 'q7';
    label.appendChild(input);
    if (opts.splitLabel) {
      label.appendChild(h('div', { class: 'lab', text: letter }));
      label.appendChild(h('div', { class: 'txt', text: text }));
    } else {
      label.appendChild(h('span', { class: 'txt', text: letter + '. ' + text }));
    }
    wrap.appendChild(label);
  });
  const confirm = h('button', { class: 'btn-ok', text: '确定', attrs: { type: 'button' } });
  const next = h('button', { class: 'btn-next', text: '下一题', attrs: { type: 'button' } });
  wrap.appendChild(confirm);
  wrap.appendChild(next);
  mount([wrap]);
  return { wrap, confirm, next };
}

const bank = JSON.parse(fs.readFileSync(path.join(ROOT, 'data', 'sample-bank.json'), 'utf8'));

// ---------------------------------------------------------------- 1. 题库匹配
console.log('\n[1] 题库匹配（真实 2623 题）');
{
  T.setBank(bank);
  const q0 = bank[0];
  const opts = q0.o.map((t, i) => String.fromCharCode(65 + i) + '. ' + t);

  let r = T.matchQuestion(q0.s, q0.o);
  check('原始题干命中', r.ok && r.score === 1, JSON.stringify(r.why));
  eq('原始题干答案=D(索引3)', r.picks, [3]);

  r = T.matchQuestion('3、对于列检, 不是车门作业检查项点的是?()', q0.o);
  check('加噪题干命中', r.ok, JSON.stringify(r.why));
  eq('加噪题干答案仍为索引3', r.picks, [3]);

  r = T.matchQuestion(q0.s, opts);
  eq('带 A. 前缀的屏幕选项也能对应', r.picks, [3]);

  const judge = bank.find((q) => q.o.length === 2 && q.o[0] === '是' && /^[AB]$/.test(q.a));
  r = T.matchQuestion(judge.s, judge.o);
  check('判断题（是/否）命中', r.ok, JSON.stringify(r.why));
  eq('判断题答案=0', r.picks, [0]);

  const multi = bank.find((q) => /^[A-F];[A-F]/.test(q.a));
  r = T.matchQuestion(multi.s, multi.o);
  check('多选题（A;B;C）命中', r.ok, JSON.stringify(r.why));
  const want = multi.a.split(';').map((c) => c.charCodeAt(0) - 65);
  eq('多选答案对应索引', r.picks, want);

  r = T.matchQuestion('今天食堂的午饭好吃吗？', ['好吃', '不好吃']);
  check('无关题干不会误答', !r.ok, JSON.stringify(r.why));

  r = T.matchQuestion('', q0.o);
  check('空题干不报错', !r.ok && r.why === '题干为空');

  eq('单字母答案不会被当成判断题', T.truth('A'), null);
}

// ---------------------------------------------------------------- 2. DOM 解析
console.log('\n[2] 页面解析');
{
  const q = bank[0];
  questionPage(q);
  let p = T.parsePage();
  check('经典 A/B/C/D 行可解析', !!p, describe(p));
  eq('解析出 4 个选项', p && p.options.length, 4);
  eq('选项文本正确', p && p.options[0].text, q.o[0]);
  check('题干包含关键字', p && p.stem.indexOf('车门作业检查项点') >= 0, p && p.stem);

  questionPage(q, { splitLabel: true });
  p = T.parsePage();
  check('标签/文本分行也能解析', !!p, describe(p));
  eq('分行时选项数', p && p.options.length, 4);
  eq('分行时选项文本', p && p.options[3].text, q.o[3]);
  check('分行时题干正确', p && p.stem.indexOf('车门作业检查项点') >= 0, p && p.stem);

  mount([h('div', { text: '本页没有任何题目' })]);
  p = T.parsePage();
  check('无题目页面返回 null', p === null, describe(p));
}

// ---------------------------------------------------------------- 3. 面板 + 自动点选
console.log('\n[3] 面板渲染与自动答题');
{
  const clock = { t: 1700000000000 };
  const realNow = Date.now;
  Date.now = () => clock.t;

  const q1 = bank[0];
  const page1 = questionPage(q1);
  let confirmClicks = 0;
  let nextClicks = 0;
  page1.confirm.addEventListener('click', () => { confirmClicks++; });
  page1.next.addEventListener('click', () => { nextClicks++; });

  T.config.gap = 5;
  T.config.scanMs = 0;
  T.setTop(true);
  QZA.setBankText(JSON.stringify(bank));
  QZA.setAuto(false);
  clock.t += 1000;
  QZA.scan();

  let st = QZA.stats();
  check('面板识别命中文库', st.matched, JSON.stringify(st));
  check('命中率 100%', st.score === 100, String(st.score));
  const radios = doc.querySelectorAll('input[type="radio"]');
  eq('页面上有 4 个单选项', radios.length, 4);
  check('未开自动时不会点选', radios.every((r) => !r.checked));

  QZA.setAuto(true);
  clock.t += 10; QZA.scan();       // 建立 key
  clock.t += 10; QZA.scan();       // 点选项
  clock.t += 10; QZA.scan();       // 点确定
  clock.t += 10; QZA.scan();       // 点下一题

  check('自动点选了正确选项 D', radios[3].checked, JSON.stringify(radios.map((r) => r.checked)));
  check('没有误点其它选项', !radios[0].checked && !radios[1].checked && !radios[2].checked);
  check('自动点击了“确定”', confirmClicks >= 1, String(confirmClicks));
  check('自动点击了“下一题”', nextClicks >= 1, String(nextClicks));

  // 换到下一题，自动流程应重新走一遍
  const q2 = bank[1];
  const page2 = questionPage(q2);
  let confirm2 = 0;
  page2.confirm.addEventListener('click', () => { confirm2++; });
  clock.t += 100;
  QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();
  const radios2 = doc.querySelectorAll('input[type="radio"]');
  const want2 = q2.a.charCodeAt(0) - 65;
  check('换题后自动选对', radios2[want2].checked, 'want=' + want2 + ' got=' + JSON.stringify(radios2.map((r) => r.checked)));
  check('换题后点了确定', confirm2 >= 1, String(confirm2));

  // 自动关闭后不再点选
  QZA.setAuto(false);
  const q3 = bank[2];
  questionPage(q3);
  clock.t += 100;
  QZA.scan();
  const radios3 = doc.querySelectorAll('input[type="radio"]');
  check('关闭自动后不点选', radios3.every((r) => !r.checked));

  Date.now = realNow;
}

// ---------------------------------------------------------------- 4. iframe 中继
console.log('\n[4] iframe 中继');
{
  const q = bank[0];
  questionPage(q);
  const parentMessages = [];
  env.window.parent = { postMessage: (m) => parentMessages.push(m) };

  T.setTop(false);
  T.childScan();
  env.window.parent = env.window;

  check('子 frame 上报了解析结果', parentMessages.length >= 1, JSON.stringify(parentMessages));
  const msg = parentMessages[parentMessages.length - 1];
  check('上报消息带协议标记', !!msg && msg.tag === '__quizace_v2__' && msg.kind === 'parsed');
  check('上报含题干与 4 个选项', msg && msg.stem && msg.options.length === 4, JSON.stringify(msg && msg.options));

  // 顶层页面本身没有题目，应使用子 frame 的结果
  mount([h('div', { text: '培训系统外壳页' })]);
  T.setTop(true);
  const childWin = { postMessage: (m) => { childWin.sent.push(m); }, sent: [] };
  T.onMessage({ data: msg, source: childWin });

  const state = T.state();
  check('顶层采用子页面解析', state.lastParsed && state.lastParsed.fromRemote === true);
  check('子页面题目也能匹配', state.lastResult && state.lastResult.ok, JSON.stringify(state.lastResult && state.lastResult.why));
  eq('子页面答案=索引3', state.lastResult.picks, [3]);

  // 自动模式下，点选指令应转发给子 frame
  QZA.setAuto(true);
  const clock2 = { t: 1700000000000 };
  const realNow2 = Date.now;
  Date.now = () => clock2.t;
  T.config.gap = 5;
  clock2.t += 10; T.onMessage({ data: msg, source: childWin });
  clock2.t += 10; T.onMessage({ data: msg, source: childWin });
  Date.now = realNow2;
  const cmds = childWin.sent.filter((m) => m && m.kind === 'cmd');
  check('向子 frame 发送了点选指令', cmds.length >= 1, JSON.stringify(childWin.sent));
  check('指令指向正确选项 D', cmds.length > 0 && cmds[0].options[0].label === 'D', JSON.stringify(cmds[0]));
  QZA.setAuto(false);
}

// ---------------------------------------------------------------- 5. .dat 题库
console.log('\n[5] .dat 题库转换');
{
  const dat = 'QACE1\nQ\t第一题题干\tA\t甲\\n乙\t丙\nQ\t第二题题干\tB\t丁\t戊\t己\n';
  const json = JSON.parse(T.datToJSON(dat));
  eq('.dat 转出 2 题', json.length, 2);
  eq('.dat 题干', json[0].s, '第一题题干');
  eq('.dat 选项反转义', json[0].o[0], '甲\n乙');
  eq('.dat 多选项', json[1].o.length, 3);
}

// ---------------------------------------------------------------- 6. 异常题库
console.log('\n[6] 异常输入');
{
  const ok = QZA.setBankText('{"not":"array"}');
  check('非数组题库被拒绝', ok === false);
  const ok2 = QZA.setBankText('{"broken"');
  check('坏 JSON 被拒绝', ok2 === false);
  QZA.setBankText(JSON.stringify(bank));
  eq('题库恢复', QZA.bankSize(), bank.length);
}

// ---------------------------------------------------------------- 7. 性能
console.log('\n[7] 匹配性能');
{
  const q = bank[Math.floor(bank.length / 2)];
  const start = process.hrtime.bigint();
  let hits = 0;
  for (let i = 0; i < 10; i++) {
    const r = T.matchQuestion(q.s, q.o);
    if (r.ok) hits++;
  }
  const ms = Number(process.hrtime.bigint() - start) / 1e6 / 10;
  check('10 次匹配全部命中', hits === 10, String(hits));
  check('单次匹配耗时 < 50ms（实际 ' + ms.toFixed(2) + 'ms）', ms < 50, ms.toFixed(2));
}


// ---------------------------------------------------------------- 8. 同题干多套选项
console.log('\n[8] 同题干多套选项');
{
  T.setBank(bank);
  const groups = {};
  bank.forEach((q) => { (groups[q.s] = groups[q.s] || []).push(q); });
  const pair = Object.values(groups).find((v) =>
    v.length > 1 && v[0].o.join('|') !== v[1].o.join('|') && v[0].a !== v[1].a);
  check('示例题库里存在同题干不同选项的记录', !!pair);
  if (pair) {
    let r = T.matchQuestion(pair[0].s, pair[1].o);
    check('同名题干按屏幕选项选对版本', r.ok, r.why);
    eq('答案索引与目标版本一致', r.picks, [pair[1].a.charCodeAt(0) - 65]);

    r = T.matchQuestion(pair[0].s, pair[0].o);
    eq('换回另一套选项时答案随之切换', r.picks, [pair[0].a.charCodeAt(0) - 65]);
  }

  const judge = bank.find((q) => q.o.length === 2 && /^(对|是|正确)$/.test(q.o[0]) && /^[AB]$/.test(q.a));
  const r2 = T.matchQuestion(judge.s, ['正确', '错误']);
  check('“正确/错误”选项的判断题可命中', r2.ok, r2.why);
  eq('判断题在正确/错误下答案', r2.picks, [judge.a === 'A' ? 0 : 1]);
}

// ---------------------------------------------------------------- 9. 多选题自动点选
console.log('\n[9] 多选题自动点选');
{
  const clock = { t: 1700000000000 };
  const realNow = Date.now;
  Date.now = () => clock.t;

  const multi = bank.find((q) => /^[A-F];[A-F]/.test(q.a) && q.o.length >= 3);
  const page = questionPage(multi, { multi: true, type: '多选题（2分）' });
  let confirm = 0;
  page.confirm.addEventListener('click', () => { confirm++; });

  T.config.gap = 5;
  T.setTop(true);
  QZA.setBankText(JSON.stringify(bank));
  QZA.setAuto(true);
  clock.t += 100; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();

  const boxes = doc.querySelectorAll('input[type="checkbox"]');
  const want = multi.a.split(';').map((c) => c.charCodeAt(0) - 65);
  eq('多选题勾选数量正确', boxes.filter((b) => b.checked).length, want.length);
  check('多选题勾选的正是答案项', want.every((i) => boxes[i].checked),
    JSON.stringify(boxes.map((b) => b.checked)));
  check('多选题也点了确定', confirm >= 1, String(confirm));
  QZA.setAuto(false);
  Date.now = realNow;
}

// ---------------------------------------------------------------- 10. 模糊匹配性能
console.log('\n[10] 模糊匹配性能');
{
  T.setBank(bank);
  const noisy = '3、对于列检, 不是车门作业检查项点的是?()';
  const start = process.hrtime.bigint();
  let last = null;
  for (let i = 0; i < 20; i++) last = T.matchQuestion(noisy, bank[0].o);
  const ms = Number(process.hrtime.bigint() - start) / 1e6 / 20;
  check('模糊匹配仍命中', last.ok, last.why);
  check('单次模糊匹配 < 60ms（实际 ' + ms.toFixed(2) + 'ms）', ms < 60, ms.toFixed(2));
}


// ---------------------------------------------------------------- 11. 多层 iframe 不会回环转发
console.log('\n[11] 多层 iframe 转发');
{
  const before = T.childWins().length;
  const parentLike = { postMessage: () => {} };
  T.setTop(false);
  T.onMessage({
    data: { tag: '__quizace_v2__', kind: 'cmd', to: 'some-deep-frame', action: 'click', options: [] },
    source: parentLike
  });
  check('cmd 不会把父窗口登记成子窗口', T.childWins().indexOf(parentLike) < 0,
    'childWins=' + T.childWins().length + ' before=' + before);

  const childLike = { postMessage: () => {} };
  const msg = { tag: '__quizace_v2__', kind: 'parsed', from: 'child-x', stem: bank[0].s, options: [{ label: 'A', text: bank[0].o[0] }, { label: 'B', text: bank[0].o[1] }] };
  T.onMessage({ data: msg, source: childLike });
  check('parsed 会登记子窗口用于回发指令', T.childWins().indexOf(childLike) >= 0);
  T.setTop(true);
}


// ---------------------------------------------------------------- 12. 面板按钮 & boot
console.log('\n[12] 面板按钮与启动路径');
{
  questionPage(bank[0]);
  T.setTop(true);
  QZA.setAuto(false);
  QZA.scan();

  const autoBtn = doc.documentElement.querySelector('[data-a="auto"]');
  const hideBtn = doc.documentElement.querySelector('[data-a="hide"]');
  const panel = doc.documentElement.querySelector('#qza-panel');
  const ball = doc.documentElement.querySelector('#qza-ball');
  check('面板渲染出来了', !!autoBtn && !!panel, String(!!panel));

  autoBtn.dispatchEvent({ type: 'click', bubbles: true });
  check('面板“自动”按钮能切换状态', QZA.stats().auto === true);
  autoBtn.dispatchEvent({ type: 'click', bubbles: true });
  check('再点一次关闭自动', QZA.stats().auto === false);

  hideBtn.dispatchEvent({ type: 'click', bubbles: true });
  check('“收起”隐藏面板并显示小球', panel.style.display === 'none' && ball.style.display === 'block');
  ball.dispatchEvent({ type: 'click', bubbles: true });
  check('点小球恢复面板', panel.style.display === 'block' && ball.style.display === 'none');

  // boot 启动路径（定时器用桩替身，避免进程挂住）
  const realSetInterval = global.setInterval;
  const realSetTimeout = global.setTimeout;
  const timers = [];
  global.setInterval = (fn) => { timers.push(fn); return timers.length; };
  global.setTimeout = (fn) => { timers.push(fn); return timers.length; };
  try {
    T.config.scanMs = 5;
    questionPage(bank[0]);
    T.boot();
    check('boot 注册了扫描定时器', timers.length >= 2, String(timers.length));
    timers.forEach((fn) => fn());
    check('boot 后正常识别', QZA.stats().matched === true, JSON.stringify(QZA.stats()));
  } finally {
    global.setInterval = realSetInterval;
    global.setTimeout = realSetTimeout;
  }
}

// ---------------------------------------------------------------- 13. 子 frame 执行点选指令
console.log('\n[13] 子 frame 执行点选指令');
{
  questionPage(bank[0]);
  const myId = T.frameId();
  T.setTop(false);
  T.onMessage({
    data: {
      tag: '__quizace_v2__',
      kind: 'cmd',
      to: myId,
      action: 'click',
      options: [{ label: 'D', text: bank[0].o[3] }]
    },
    source: { postMessage: () => {} }
  });
  const radios = doc.querySelectorAll('input[type="radio"]');
  check('子 frame 按指令点了 D', radios[3].checked, JSON.stringify(radios.map((r) => r.checked)));
  T.setTop(true);
}


// ---------------------------------------------------------------- 14. 页头/导航干扰
console.log('\n[14] 页头导航干扰');
{
  const q = bank[0];
  const wrap = h('div', { class: 'wrap' });
  wrap.appendChild(h('div', { class: 'header', text: 'XX地铁 培训考试系统 首页 我的课程 消息中心 退出' }));
  wrap.appendChild(h('div', { class: 'nav', text: '模拟考试 共 10 题 剩余 25 分钟' }));
  const block = h('div', { class: 'question' });
  wrap.appendChild(block);
  block.appendChild(h('div', { class: 'stem', text: q.s }));
  q.o.forEach((text, i) => {
    const label = h('label', { class: 'opt' });
    const input = doc.createElement('input');
    input.type = 'radio';
    input.name = 'qz';
    label.appendChild(input);
    label.appendChild(h('span', { class: 'txt', text: String.fromCharCode(65 + i) + '. ' + text }));
    block.appendChild(label);
  });
  mount([wrap]);

  const parsed = T.parsePage();
  check('有页头时仍能解析', !!parsed, describe(parsed));
  check('题干不含页头文字', parsed && parsed.stem.indexOf('退出') < 0, parsed && parsed.stem);
  QZA.setAuto(false);
  QZA.scan();
  check('有页头时仍能命中文库', QZA.stats().matched === true, JSON.stringify(QZA.stats()));
}


// ---------------------------------------------------------------- 15. 真实平台结构（成都轨道 cmts）
console.log('\n[15] 真实平台结构（cmts 培训系统）');
{
  const wrap = h('div', { class: 'question' });
  const title = h('div', { class: 'title' });
  title.appendChild(h('div', { class: 'type', text: '单选' }));
  title.appendChild(h('div', { class: 'tcontent rich-text-style', text: '一节车辆一般停放制动压力开关有（）个。' }));
  wrap.appendChild(title);

  ['1', '2', '3', '4'].forEach((text, i) => {
    const letter = String.fromCharCode(65 + i);
    const id = 'opt-' + i;
    const label = h('label', { class: 'opt', attrs: { for: id } });
    const box = h('div', { class: 'rich box' });
    box.appendChild(h('div', { class: 'order', text: letter + '.' }));
    box.appendChild(h('div', { class: 'rich-text-style options-text', text: text }));
    label.appendChild(box);
    wrap.appendChild(label);
    const input = doc.createElement('input');
    input.type = 'radio';
    input.name = 'q15';
    input.id = id;
    input.value = String(i);
    wrap.appendChild(input);
  });
  wrap.appendChild(h('div', { class: 'actions', text: '错题集' }));
  wrap.appendChild(h('button', { text: '确定' }));
  mount([wrap]);

  const p = T.parsePage();
  check('字母/文本分行的结构可解析', !!p, describe(p));
  eq('选项文本 1-4', p ? p.options.map((o) => o.text) : null, ['1', '2', '3', '4']);
  eq('选项字母 A-D', p ? p.options.map((o) => o.label) : null, ['A', 'B', 'C', 'D']);
  check('题干不含"单选"', p && p.stem === '一节车辆一般停放制动压力开关有（）个。', p && p.stem);

  T.setBank(bank);
  QZA.setAuto(false);
  QZA.scan();
  check('命中真实题库', QZA.stats().matched === true, JSON.stringify(QZA.stats()));
  eq('答案 A → 索引 0', T.state().lastResult && T.state().lastResult.picks, [0]);

  const clock = { t: 1700000000000 };
  const realNow = Date.now;
  Date.now = () => clock.t;
  T.config.gap = 5;
  QZA.setAuto(true);
  clock.t += 100; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();
  const radios = doc.querySelectorAll('input[type="radio"]');
  check('label[for] 能正确定位并只勾选答案', radios[0].checked && !radios[1].checked && !radios[2].checked && !radios[3].checked,
    JSON.stringify(radios.map((r) => r.checked)));
  QZA.setAuto(false);
  Date.now = realNow;
}


// ---------------------------------------------------------------- 16. 自动交卷 / 再开一套
console.log('\n[16] 自动交卷与再开一套');
{
  const clock = { t: 2000000000000 };  // 远大于之前的 remote 时间，避免落到 iframe 中继缓存
  const realNow = Date.now;
  Date.now = () => clock.t;

  const q = bank[0];
  const wrap = h('div', { class: 'wrap' });
  const title = h('div', { class: 'title' });
  title.appendChild(h('div', { class: 'type', text: '单选' }));
  title.appendChild(h('div', { class: 'tcontent rich-text-style', text: q.s }));
  wrap.appendChild(title);
  q.o.forEach((text, i) => {
    const id = 'lq-' + i;
    const label = h('label', { class: 'opt', attrs: { for: id } });
    const box = h('div', { class: 'rich box' });
    box.appendChild(h('div', { class: 'order', text: String.fromCharCode(65 + i) + '.' }));
    box.appendChild(h('div', { class: 'rich-text-style options-text', text: text }));
    label.appendChild(box);
    wrap.appendChild(label);
    const input = doc.createElement('input');
    input.type = 'radio';
    input.name = 'lq';
    input.id = id;
    wrap.appendChild(input);
  });
  const confirmBtn = h('div', { class: 'btn', text: '确定', attrs: { role: 'button' } });
  const submitBtn = h('div', { class: 'btn', text: '交卷', attrs: { role: 'button' } });
  wrap.appendChild(confirmBtn);
  wrap.appendChild(submitBtn);
  mount([wrap]);

  let confirmClicks = 0, submitClicks = 0;
  confirmBtn.addEventListener('click', () => { confirmClicks++; });
  submitBtn.addEventListener('click', () => { submitClicks++; });

  T.config.gap = 5;
  T.config.scanMs = 0;
  QZA.setBankText(JSON.stringify(bank));
  QZA.setAuto(true);
  clock.t += 100; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();
  clock.t += 10; QZA.scan();

  const radios = doc.querySelectorAll('input[type="radio"]');
  check('最后一题自动选中答案', radios.some((r) => r.checked), JSON.stringify(radios.map((r) => r.checked)));
  check('点了「确定」', confirmClicks >= 1, String(confirmClicks));
  check('没有下一题时会点「交卷」', submitClicks >= 1, String(submitClicks));

  const report = h('div', { class: 'report', text: '答题报告 5/5 正确率 100%' });
  const againBtn = h('div', { class: 'btn', text: '再做一套', attrs: { role: 'button' } });
  let againClicks = 0;
  againBtn.addEventListener('click', () => { againClicks++; });
  report.appendChild(againBtn);
  mount([report]);
  clock.t += 100;
  QZA.scan();
  check('报告页自动点「再做一套」', againClicks >= 1, String(againClicks));

  QZA.setAuto(false);
  Date.now = realNow;
}


// ---------------------------------------------------------------- 17. 套数控制与显示模式
console.log('\n[17] 套数控制与显示模式');
{
  const clock = { t: 2100000000000 };
  const realNow = Date.now;
  Date.now = () => clock.t;
  T.config.gap = 5;
  T.config.scanMs = 0;
  T.setTop(true);
  QZA.setBankText(JSON.stringify(bank));

  questionPage(bank[0]);
  QZA.setAuto(false);
  const panel = doc.documentElement.querySelector('#qza-panel');
  const stemEl = panel.querySelector('.qza-stem');
  const optsEl = panel.querySelector('.qza-opts');
  const ansEl = panel.querySelector('.qza-ans');

  QZA.setDisplay('answer');
  QZA.scan();
  check('只显示答案：题干隐藏', stemEl.textContent === '', JSON.stringify(stemEl.textContent).slice(0, 40));
  check('只显示答案：选项隐藏', optsEl.textContent === '', JSON.stringify(optsEl.textContent).slice(0, 40));
  check('只显示答案：答案可见', ansEl.style.display === 'inline-block' && /答案：/.test(ansEl.textContent), ansEl.textContent);

  QZA.setDisplay('none');
  QZA.scan();
  check('隐藏模式：答案也隐藏', ansEl.style.display === 'none');

  QZA.setDisplay('all');
  QZA.scan();
  check('全部显示：题干恢复', stemEl.textContent.length > 0);

  // 套数：做 2 套后停止
  QZA.setRounds(2);
  QZA.setAuto(true);
  let restarts = 0;
  const report = h('div', { class: 'report', text: '答题报告 5/5 正确率 100%' });
  const again = h('div', { class: 'btn', text: '再做一套', attrs: { role: 'button' } });
  again.addEventListener('click', () => { restarts++; });
  report.appendChild(again);

  mount([report]);
  clock.t += 100;
  QZA.scan();
  check('第 1 套完成后自动再开一套', restarts === 1, String(restarts));
  eq('完成套数=1', QZA.stats().done, 1);

  mount([report]);
  clock.t += 6000;
  QZA.scan();
  check('达到设定套数后自动停止', QZA.stats().auto === false, JSON.stringify(QZA.stats()));
  check('达到套数后不再点再做一套', restarts === 1, String(restarts));
  eq('完成套数=2', QZA.stats().done, 2);

  QZA.setAuto(false);
  QZA.setRounds(0);
  QZA.setDisplay('all');
  Date.now = realNow;
}


// ---------------------------------------------------------------- 18. 点击间隔设置
console.log('\n[18] 点击间隔设置');
{
  eq('间隔下限 100ms', QZA.setGap(50), 100);
  eq('间隔上限 1000ms', QZA.setGap(5000), 1000);
  eq('可设置 100ms', QZA.setGap(100), 100);
  eq('可设置 600ms', QZA.setGap(600), 600);
  eq('settings 返回 gap', QZA.settings().gap, 600);
  QZA.setGap(300);
}

// ---------------------------------------------------------------- 汇总
console.log('\n========================================');
console.log('通过 ' + passed + ' 项，失败 ' + failed + ' 项');
if (failed) {
  console.log('失败项：');
  for (const f of failures) console.log(' - ' + f);
  process.exit(1);
}
console.log('全部通过');
