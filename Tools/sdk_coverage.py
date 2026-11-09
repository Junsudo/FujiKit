#!/usr/bin/env python3
"""Which GFX100RF SDK calls the app uses, which it could, and which the body
refuses (parameter count -1). Run from the repository root."""
import re, glob, subprocess
H = 'Vendor/FujiXSDK/HEADERS/'
opt = ''.join(open(H + f, errors='ignore').read() for f in ['XAPIOpt.H', 'XAPIOpt_MOV.H', 'XAPI.H', 'XAPI_MOV.H'])
codes = {n: int(v, 16) for n, v in re.findall(r'API_CODE_(\w+)\s*=\s*0x([0-9A-Fa-f]+)', opt)}
src = ''.join(open(f, errors='ignore').read() for f in glob.glob('Sources/**/*.swift', recursive=True) + glob.glob('Sources/**/*.c', recursive=True))
used = set(int(x, 16) for x in re.findall(r'0x([0-9A-Fa-f]{4})(?=L?\b)', src))
named = set(re.findall(r'"XSDK_(\w+)"', src))
for model in ['GFX100RF.h', 'GFX100RF_MOV.h']:
    m = open(H + model, errors='ignore').read()
    params = {n: int(v) for n, v in re.findall(r'GFX100RF_API_PARAM_(\w+)\s*=\s*(-?\d+)', m)}
    unsupported = [n for n, p in params.items() if p < 0]
    free = [n for n, p in params.items() if p >= 0 and codes.get(n) not in used and n not in named]
    print(f'{model}: {len(params)} listed, {len(unsupported)} refused by the body, {len(free)} supported but unused')
    print('  unused:', ' '.join(free))
syms = subprocess.run(['nm', '-gU', 'Vendor/FujiXSDK/macOS/XAPI.bundle/Contents/MacOS/XAPI'], capture_output=True, text=True).stdout
exported = sorted(set(re.findall(r'_XSDK_(\w+)$', syms, re.M)))
print('exported functions not called:', ' '.join(f for f in exported if f not in named))
