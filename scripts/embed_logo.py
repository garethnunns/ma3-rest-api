"""Writes assets/logo.png into plugin/MA3RestAPI.lua as LOGO_PNG_HEX, between its markers.

    python3 scripts/embed_logo.py
"""
import binascii, re, sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent
hexed = binascii.hexlify((root / 'assets' / 'logo.png').read_bytes()).decode()
lines = ",\n".join("    '%s'" % hexed[i:i + 100] for i in range(0, len(hexed), 100))
block = "-- logo:begin (scripts/embed_logo.py writes this from assets/logo.png)\nlocal LOGO_PNG_HEX = table.concat({\n%s,\n})\n-- logo:end" % lines
lua = root / 'plugin' / 'MA3RestAPI.lua'
text = lua.read_text()
if '-- logo:begin' in text:
    text = re.sub(r'-- logo:begin.*?-- logo:end', lambda _: block, text, flags=re.S)
else:
    text = text.replace("local LOGO_NAME = 'MA3 REST API'", block + "\n\nlocal LOGO_NAME = 'MA3 REST API'")
lua.write_text(text, newline='\n')  # LF, on Windows too
print('logo: %d bytes' % (len(hexed) // 2))
