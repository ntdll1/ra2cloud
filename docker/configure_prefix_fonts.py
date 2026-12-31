#!/usr/bin/env python3
"""Install CJK font files and substitutions into a Wine prefix.
Must be run while that prefix's wineserver is stopped, because wineserver
rewrites system.reg on exit and would overwrite file edits.
Under LANG=zh_CN.UTF-8, Wine maps MS Shell Dlg to SimSun. Substituting
SimSun, NSimSun, Tahoma, MS Shell Dlg 2 and Microsoft YaHei to Noto Sans CJK SC
keeps both Win32 dialogs and Bold headings readable.
Substituting those names to WenQuanYi Micro Hei / WenQuanYi Zen Hei broke the
12pt/14pt Bold login headings "欢迎回来，指挥官！" and "鸿图对战平台" (because
WenQuanYi lacks a native Bold face), AND under LC_ALL=zh_CN.UTF-8 Wine registers
wqy-zenhei.ttc under its localized Chinese family name "文泉驿正黑" rather than
"WenQuanYi Zen Hei", causing FontSubstitutes->"WenQuanYi Zen Hei" to fail with
FontFamilyNotFound (14) and fall back to Noto Sans CJK SC.
HTEsport.Client.exe (NativeAOT WinForms + AntdUI) requests the Chinese family
name "微软雅黑" at 12pt inside 23px-tall table cells (WindowChangeMap.table1)
with StringFormatFlags.LineLimit; Noto Sans CJK SC's 12pt line height is
23.168px (> 23px, causing Wine gdiplus to clip the entire line to 0 pixels).
Mapping "微软雅黑" specifically to "Noto Serif CJK SC" resolves cleanly in both
LC_ALL=zh_CN.UTF-8 and LC_ALL=C.UTF-8, fits inside 23px cells at 12pt
(16 * 1437 / 1000 = 22.992px <= 23.0px), and provides a native Bold face
(NotoSerifCJK-Bold.ttc) so login headings render without truncation.
"""
import sys
from pathlib import Path

prefix = Path(sys.argv[1])
reg = prefix / 'system.reg'
text = reg.read_text(encoding='utf-8')
font = 'Noto Sans CJK SC'
# Wine Registry Version 2 escapes "微软雅黑" as \x5fae\x8f6f\x96c5\x9ed1.
yahei_cn_escaped = r'\x5fae\x8f6f\x96c5\x9ed1'
wanted = {
    'SimSun': font,
    'NSimSun': font,
    'Tahoma': font,
    'MS Shell Dlg 2': font,
    'Microsoft YaHei': font,
    yahei_cn_escaped: 'Noto Serif CJK SC',
}
key_aliases = {
    '微软雅黑': yahei_cn_escaped,
    yahei_cn_escaped.lower(): yahei_cn_escaped,
    yahei_cn_escaped.upper(): yahei_cn_escaped,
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
        matched_key = None
        for k in wanted:
            if stripped.startswith('"%s"=' % k):
                matched_key = k
                break
        if matched_key is None:
            for alias, canonical in key_aliases.items():
                if stripped.startswith('"%s"=' % alias):
                    matched_key = canonical
                    break
        if matched_key is not None:
            if matched_key not in seen:
                out.append('"%s"="%s"\n' % (matched_key, wanted[matched_key]))
                seen.add(matched_key)
            continue
    out.append(line)
if in_subst:
    flush_missing()
text = ''.join(out)
if not found_section:
    raise SystemExit('FontSubstitutes section not found in %s' % reg)

fonts_header = '[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\Fonts]'
wqy_fonts = [
    ('"WenQuanYi Micro Hei (TrueType)"=',
     '"WenQuanYi Micro Hei (TrueType)"="Z:\\\\usr\\\\share\\\\fonts\\\\truetype\\\\wqy\\\\wqy-microhei.ttc"'),
    ('"WenQuanYi Zen Hei (TrueType)"=',
     '"WenQuanYi Zen Hei (TrueType)"="Z:\\\\usr\\\\share\\\\fonts\\\\truetype\\\\wqy\\\\wqy-zenhei.ttc"'),
]
missing_fonts = [entry for prefix_key, entry in wqy_fonts if prefix_key not in text]
if missing_fonts:
    if fonts_header not in text:
        raise SystemExit('Fonts section not found')
    eol = text.find('\n', text.index(fonts_header))
    if eol == -1:
        text = text + '\n' + '\n'.join(missing_fonts) + '\n'
    else:
        text = text[:eol + 1] + '\n'.join(missing_fonts) + '\n' + text[eol + 1:]
reg.write_text(text, encoding='utf-8')
print('fonts configured', prefix)
