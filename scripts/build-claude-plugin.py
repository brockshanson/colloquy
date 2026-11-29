#!/usr/bin/env python3
"""Build the offline marketplace. Source hooks are copied, never forked."""
import argparse
import json
from pathlib import Path
import shutil

p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--root',default=str(Path(__file__).resolve().parents[1]))
p.add_argument('--out',default=None)
a=p.parse_args()
root=Path(a.root).resolve()
out=Path(a.out).resolve() if a.out else root/'dist/claude-plugin'
if out.exists(): shutil.rmtree(out)
plugin=out/'colloquy'
shutil.copytree(root/'claude-plugin',plugin,ignore=shutil.ignore_patterns('__pycache__','*.pyc','types','tsconfig.json'))
manifest=plugin/'.claude-plugin/plugin.json'
d=json.loads(manifest.read_text());d['version']=(root/'VERSION').read_text().strip()
manifest.write_text(json.dumps(d,indent=2)+'\n')
runtime=plugin/'runtime/hooks'
(runtime/'claude').mkdir(parents=True)
for src,dst in [('hooks/colloquy-python','colloquy-python'),('hooks/colloquy-hook-render','colloquy-hook-render'),('hooks/colloquy-hook-adapter','colloquy-hook-adapter'),('hooks/claude/colloquy-claude-hook','claude/colloquy-claude-hook')]:
    shutil.copy2(root/src,runtime/dst)
(out/'.claude-plugin').mkdir()
(out/'.claude-plugin/marketplace.json').write_text(json.dumps({
    'name':'colloquy-local','description':'Offline Colloquy Claude Code surface','owner':{'name':'Brock Hanson'},
    'plugins':[{'name':'colloquy','source':'./colloquy','description':d['description'],'version':d['version']}]
},indent=2)+'\n')
print('claude-plugin: built '+str(out))
