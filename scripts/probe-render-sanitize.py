#!/usr/bin/env python3
"""The real CLI preview path, including round-two terminal payloads."""
from pathlib import Path
import subprocess
root=Path(__file__).resolve().parents[1]
payloads=[b"\x1b]52;c;ZXZpbA==\x07", "\u202eevil\u202c".encode(), b"\x1b[2J", b"\x00", b"x"*1_048_576, b"@a "*25, b"\xff\xfe"]
for raw in payloads:
    p=subprocess.run([str(root/'bin/colloquy'),'render','--sanitize','--max','80'],input=raw,capture_output=True,timeout=5)
    assert p.returncode==0, p.stderr
    out=p.stdout.decode()
    assert len(out)<=80
    assert not any(ord(c)<32 or 127<=ord(c)<=159 or ord(c) in range(0x202a,0x202f) for c in out)
p=subprocess.run([str(root/'bin/colloquy'),'render','--sanitize','--max','80'],input=b'x'*1_048_577,capture_output=True,timeout=5)
assert p.returncode!=0, 'oversize was silently accepted'
print('render sanitize: PASS (7 hostile payloads; oversize rejection)')
