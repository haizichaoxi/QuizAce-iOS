#!/usr/bin/env python3
"""把题库（xlsx 或 QACE1 .dat）转成 iOS/网页版用的 JSON。

JSON 结构：[{"s": 题干, "a": 答案, "o": ["A选项", "B选项", ...]}, ...]

用法：
  python3 bank2json.py 题库.xlsx -o bank.json
  python3 bank2json.py bank_123.dat -o bank.json
"""
import argparse
import json
import re
import sys
import zipfile
import xml.etree.ElementTree as ET

NS = {'m': 'http://schemas.openxmlformats.org/spreadsheetml/2006/main'}
PUNCT = "，。、；：？！“”‘’（）()《》〈〉【】[]{}…—～·,.;:?!'\"`~@#$%^&*+=_|\\/<>-_ \t\r\n"


def full_half(s):
    out = []
    for ch in s:
        code = ord(ch)
        if 65281 <= code <= 65374:
            out.append(chr(code - 65248))
        elif code == 12288:
            out.append(' ')
        else:
            out.append(ch)
    return ''.join(out)


def compact(s):
    s = full_half(s).lower()
    return ''.join(ch for ch in s if ch not in PUNCT and not ch.isspace())


def col_index(ref):
    idx = 0
    for ch in ref:
        if not ch.isalpha():
            break
        idx = idx * 26 + (ord(ch.upper()) - 64)
    return idx - 1


def read_xlsx(path):
    with zipfile.ZipFile(path) as z:
        shared = {}
        if 'xl/sharedStrings.xml' in z.namelist():
            root = ET.fromstring(z.read('xl/sharedStrings.xml'))
            for si in root.findall('m:si', NS):
                parts = []
                for t in si.iter('{%s}t' % NS['m']):
                    parts.append(t.text or '')
                shared[len(shared)] = ''.join(parts)
        sheet = 'xl/worksheets/sheet1.xml'
        if sheet not in z.namelist():
            sheets = sorted(n for n in z.namelist()
                            if n.startswith('xl/worksheets/sheet') and n.endswith('.xml'))
            if not sheets:
                raise ValueError('xlsx 里没有工作表')
            sheet = sheets[0]
        root = ET.fromstring(z.read(sheet))
        rows = []
        for row in root.iter('{%s}row' % NS['m']):
            cells = {}
            for c in row.findall('m:c', NS):
                ref = c.get('r') or ''
                col = col_index(re.sub(r'\d', '', ref))
                t = c.get('t')
                v = c.find('m:v', NS)
                if t == 's' and v is not None:
                    text = shared.get(int((v.text or '0').strip()), '')
                elif v is not None:
                    text = v.text or ''
                else:
                    inline = c.find('m:is/m:t', NS)
                    text = (inline.text or '') if inline is not None else ''
                cells[col] = text.strip()
            if cells:
                width = max(cells) + 1
                rows.append([cells.get(i, '') for i in range(width)])
        return rows


def read_dat(path):
    qs = []
    with open(path, encoding='utf-8') as f:
        for line in f:
            line = line.rstrip('\n')
            if not line or line.startswith('QACE1'):
                continue
            f2 = line.split('\t')
            if len(f2) >= 3 and f2[0] == 'Q':
                unesc = lambda s: (s.replace('\\t', '\t').replace('\\n', '\n')
                                   .replace('\\r', '\r').replace('\\\\', '\\'))
                qs.append({'s': unesc(f2[1]), 'a': unesc(f2[2]),
                           'o': [unesc(x) for x in f2[3:]]})
    return qs


def find_header(rows):
    for i, row in enumerate(rows[:6]):
        hits = sum(1 for c in row if any(k in compact(c) for k in
                   ('题干', '题目', '答案', '选项', '题型')))
        if hits >= 2:
            return i
    return -1


def parse_rows(rows):
    h = find_header(rows)
    if h < 0:
        # 约定：第 1 列题干、第 2 列答案、第 3 列起选项
        stem_col, ans_col, opt_cols, start = 0, 1, [2, 3, 4, 5], 0
    else:
        head = rows[h]
        stem_col = ans_col = -1
        opt_cols = []
        for i, c in enumerate(head):
            cp = compact(c)
            if stem_col < 0 and any(k in cp for k in ('题干', '题目', '问题', '试题', '内容')):
                stem_col = i
            elif ans_col < 0 and any(k in cp for k in ('答案', '正确选项')):
                ans_col = i
            else:
                m = re.fullmatch(r'(?:选项|答案)?([a-f])', cp)
                m2 = re.fullmatch(r'(?:选项|答案)?([1-6])', cp)
                if m:
                    opt_cols.append((i, m.group(1).upper()))
                elif m2:
                    opt_cols.append((i, chr(65 + int(m2.group(1)) - 1)))
        if stem_col < 0:
            stem_col = 0
        if ans_col < 0:
            ans_col = stem_col + 1
        if len(opt_cols) < 2:
            opt_cols = [(i, chr(65 + k)) for k, i in enumerate(range(ans_col + 1, len(head)))]
        start = h + 1

    out = []
    for row in rows[start:]:
        if not row:
            continue
        stem = row[stem_col].strip() if stem_col < len(row) else ''
        ans = row[ans_col].strip() if ans_col < len(row) else ''
        if not stem or not ans or compact(stem) in ('题干', '题目'):
            continue
        opts = []
        for i, _ in opt_cols:
            opts.append(row[i].strip() if i < len(row) else '')
        while opts and not opts[-1]:
            opts.pop()
        out.append({'s': stem[:2000], 'a': ans[:2000], 'o': opts})
        if len(out) >= 20000:
            break
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('input')
    ap.add_argument('-o', '--output', required=True)
    args = ap.parse_args()
    if args.input.lower().endswith('.dat'):
        data = read_dat(args.input)
    elif args.input.lower().endswith('.xlsx'):
        data = parse_rows(read_xlsx(args.input))
    else:
        sys.exit('只支持 .xlsx / .dat')
    with open(args.output, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, separators=(',', ':'))
    print('题目数:', len(data), '->', args.output)


if __name__ == '__main__':
    main()
