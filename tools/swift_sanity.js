#!/usr/bin/env node
/* Swift 源码结构自检：跳过注释/字符串后检查 () [] {} 是否配对。
 * 不是编译器，只用来在没有 Xcode 的环境里兜住低级语法错误。
 *
 *   node tools/swift_sanity.js
 */
'use strict';

const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..');
const FILES = [
  'QuizAce/AppDelegate.swift',
  'QuizAce/WebViewController.swift',
  'QuizAce/InjectJS.swift'
];

function check(file) {
  const source = fs.readFileSync(path.join(ROOT, file), 'utf8');
  const stack = [];
  const errors = [];
  const pairs = { ')': '(', ']': '[', '}': '{' };
  let line = 1;
  let column = 0;
  let i = 0;

  const advance = (ch) => {
    if (ch === '\n') { line++; column = 0; } else column++;
  };
  const skip = (count) => {
    for (let k = 0; k < count; k++) advance(source[i + k]);
    i += count;
  };

  while (i < source.length) {
    const c = source[i];

    if (c === '/' && source[i + 1] === '/') {
      while (i < source.length && source[i] !== '\n') skip(1);
      continue;
    }

    if (c === '/' && source[i + 1] === '*') {
      let depth = 0;
      while (i < source.length) {
        if (source[i] === '/' && source[i + 1] === '*') { depth++; skip(2); continue; }
        if (source[i] === '*' && source[i + 1] === '/') { depth--; skip(2); if (depth === 0) break; continue; }
        skip(1);
      }
      continue;
    }

    if (c === '#') {
      let hashes = 0;
      while (source[i + hashes] === '#') hashes++;
      let j = i + hashes;
      if (source[j] === '"') {
        const multi = source.slice(j, j + 3) === '"""';
        const open = multi ? 3 : 1;
        const close = (multi ? '"""' : '"') + '#'.repeat(hashes);
        const end = source.indexOf(close, j + open);
        if (end < 0) { errors.push('未闭合原始字符串 @' + line); break; }
        skip(end + close.length - i);
        continue;
      }
    }

    if (source.slice(i, i + 3) === '"""') {
      const end = source.indexOf('"""', i + 3);
      if (end < 0) { errors.push('未闭合多行字符串 @' + line); break; }
      skip(end + 3 - i);
      continue;
    }

    if (c === '"') {
      skip(1);
      let closed = false;
      while (i < source.length) {
        if (source[i] === '\\') { skip(2); continue; }
        if (source[i] === '\n') { errors.push('字符串跨行 @' + line); break; }
        const ch = source[i];
        skip(1);
        if (ch === '"') { closed = true; break; }
      }
      if (!closed) errors.push('未闭合字符串 @' + line);
      continue;
    }

    if (c === '(' || c === '[' || c === '{') {
      stack.push({ c, line, column });
      skip(1);
      continue;
    }

    if (c === ')' || c === ']' || c === '}') {
      const top = stack.pop();
      if (!top || top.c !== pairs[c]) {
        errors.push('括号不匹配 ' + c + ' @' + line + ':' + column + '，栈顶=' + (top ? top.c + '@' + top.line : '空'));
      }
      skip(1);
      continue;
    }

    skip(1);
  }

  if (stack.length) {
    errors.push('未闭合：' + stack.map((x) => x.c + '@' + x.line).join(', '));
  }

  if (errors.length) {
    console.log('  FAIL ' + file);
    for (const err of errors) console.log('       ' + err);
    return false;
  }
  console.log('  ok   ' + file);
  return true;
}

let ok = true;
for (const file of FILES) ok = check(file) && ok;
process.exit(ok ? 0 : 1);
