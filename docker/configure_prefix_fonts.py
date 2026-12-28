#!/usr/bin/env python3
"""Install CJK font files and substitutions into a Wine prefix.
Must be run while that prefix's wineserver is stopped, because wineserver
rewrites system.reg on exit and would overwrite file edits.
Under LANG=zh_CN.UTF-8, Wine maps MS Shell Dlg to SimSun. Substituting
SimSun, NSimSun, Tahoma, MS Shell Dlg 2 and Microsoft YaHei to Noto Sans CJK SC
keeps both Win32 dialogs and the WPF login heading readable.
Substituting those names to WenQuanYi Micro Hei made Win32 dialogs readable,
but broke the login heading "欢迎回来，指挥官！" and the logo text "鸿图对战平台".
"""
import sys
from pathlib import Path

prefix = Path(sys.argv[1])
reg = prefix / 'system.reg'
text = reg.read_text(encoding='utf-8')
font = 'Noto Sans CJK SC'
wanted = {
    'SimSun': font,
    'NSimSun': font,
    'Tahoma': font,
    'MS Shell Dlg 2': font,
    'Microsoft YaHei': font,
}
header = '[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontSubstitutes]'
lines = text.splitlines(keepends=True)
out = []
in_subst = False
seen = set()
found_section = False

def flush_missing():
    for k, v in wanted.items():
        if k not in seen:
            out.append('"%s"="%s"\n' % (k, v))

for line in lines:
    if line.startswith(header):
        in_subst = True
        found_section = True
        seen = set()
        out.append(line)
        continue
    if in_subst and line.startswith('['):
        flush_missing()
        in_subst = False
    if in_subst:
        stripped = line.strip()
        hit = False
        for k, v in wanted.items():
            if stripped.startswith('"%s"=' % k):
                if k not in seen:
                    out.append('"%s"="%s"\n' % (k, v))
                    seen.add(k)
                hit = True
                break
        if hit:
            continue
    out.append(line)
if in_subst:
    flush_missing()
text = ''.join(out)
if not found_section:
    raise SystemExit('FontSubstitutes section not found in %s' % reg)

fonts_header = '[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\Fonts]'
if '"WenQuanYi Micro Hei (TrueType)"=' not in text:
    insert = (
        fonts_header + '\n'
        + '"WenQuanYi Micro Hei (TrueType)"="Z:\\\\usr\\\\share\\\\fonts\\\\truetype\\\\wqy\\\\wqy-microhei.ttc"\n'
        + '"WenQuanYi Zen Hei (TrueType)"="Z:\\\\usr\\\\share\\\\fonts\\\\truetype\\\\wqy\\\\wqy-zenhei.ttc"'
    )
    if fonts_header not in text:
        raise SystemExit('Fonts section not found')
    text = text.replace(fonts_header, insert, 1)
reg.write_text(text, encoding='utf-8')
print('fonts configured', prefix)
