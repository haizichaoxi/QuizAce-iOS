#!/usr/bin/env python3
"""把 QuizAce/inject.js 生成成 QuizAce/InjectJS.swift（改脚本后需重新运行本脚本）。

生成的 Swift 里用原始字符串（#"..."#）承载 JS，脚本会自动选择足够多的 # 分隔符，
并在写完后反向解析校验，确保 Swift 文件里的 JS 与源文件逐字符一致。
"""
import hashlib
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parent.parent
JS_PATH = ROOT / 'QuizAce' / 'inject.js'
OUT_PATH = ROOT / 'QuizAce' / 'InjectJS.swift'


def pick_hash_count(js: str) -> int:
    for count in range(1, 8):
        if ('"""' + '#' * count) not in js:
            return count
    raise SystemExit('inject.js 里出现了太多 """###，无法用 Swift 原始字符串包装')


def main() -> None:
    js = JS_PATH.read_text(encoding='utf-8')
    if js.endswith('\n'):
        js = js[:-1]
    hashes = '#' * pick_hash_count(js)

    swift = (
        'import Foundation\n'
        '\n'
        '/// 由 tools/embed_js.py 从 inject.js 生成，请勿手改。\n'
        '/// 修改 QuizAce/inject.js 后重新运行：python3 tools/embed_js.py\n'
        'enum InjectJS {\n'
        '    static let source: String = ' + hashes + '"""\n'
        + js +
        '\n"""' + hashes + '\n'
        '}\n'
    )
    OUT_PATH.write_text(swift, encoding='utf-8')

    pattern = re.compile(re.escape(hashes + '"""\n') + '(.*)\n"""' + re.escape(hashes), re.S)
    match = pattern.search(OUT_PATH.read_text(encoding='utf-8'))
    if not match or match.group(1) != js:
        raise SystemExit('生成校验失败：InjectJS.swift 与 inject.js 不一致')

    digest = hashlib.sha256(js.encode('utf-8')).hexdigest()[:16]
    print('InjectJS.swift ok: js=%d chars sha256=%s' % (len(js), digest))


if __name__ == '__main__':
    main()
