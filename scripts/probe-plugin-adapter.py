#!/usr/bin/env python3
"""Run unmodified renderer conformance through the built plugin adapter."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
ROOT=Path(__file__).resolve().parents[1]
plugin=ROOT/'dist/claude-plugin/colloquy'
with tempfile.TemporaryDirectory(prefix='lens-conformance-') as tmp:
    t=Path(tmp);(t/'hooks').mkdir()
    for name in ['conformance.sh','CONTRACT.md']:shutil.copy2(ROOT/'hooks'/name,t/'hooks'/name)
    (t/'hooks/colloquy-hook-render').write_text("""import argparse,json,os,subprocess,sys
p=argparse.ArgumentParser();p.add_argument('--mode',required=True);p.add_argument('--session',required=True)
a,rest=p.parse_known_args()
event='SessionStart' if a.mode=='orient' else 'UserPromptSubmit'
cmd=['python3',os.environ['LENS_ADAPTER'],'--render',os.environ['LENS_RENDERER'],'--no-inherit-store']+rest
r=subprocess.run(cmd,input=json.dumps({'hook_event_name':event,'session_id':a.session}).encode(),capture_output=True)
sys.stderr.buffer.write(r.stderr)
if r.stdout:sys.stdout.write(json.loads(r.stdout)['hookSpecificOutput']['additionalContext'])
sys.exit(r.returncode)
""")
    env=dict(os.environ,COLLOQUY_CLI=str(ROOT/'bin/colloquy'),
             LENS_ADAPTER=str(plugin/'runtime/hooks/claude/colloquy-claude-hook'),
             LENS_RENDERER=str(plugin/'runtime/hooks/colloquy-hook-render'))
    subprocess.run(['bash',str(t/'hooks/conformance.sh')],env=env,check=True)

import json, socket, sys, time, urllib.request
with tempfile.TemporaryDirectory(prefix='plugin-http-') as tmp:
    t=Path(tmp)
    for d in ['home','sayer','cfg','state-d','state-h']:(t/d).mkdir()
    s=socket.socket();s.bind(('127.0.0.1',0));port=s.getsockname()[1];s.close()
    assert port!=7777,'picked the live port 7777'
    url='http://127.0.0.1:%d'%port
    base={k:v for k,v in os.environ.items() if not k.startswith(('COLLOQUY_','CLAUDE_PLUGIN_'))}
    log=open(t/'daemon.log','wb')
    daemon=subprocess.Popen([sys.executable,str(ROOT/'scripts/fixture-leash.py'),'--',str(ROOT/'bin/colloquyd')],stdout=log,stderr=log,
        env=dict(base,COLLOQUY_DB=str(t/'server.db'),COLLOQUY_HTTP_HOST='127.0.0.1',COLLOQUY_HTTP_PORT=str(port)))
    try:
        for _ in range(100):
            try:urllib.request.urlopen(url+'/health',timeout=1);break
            except OSError:
                if daemon.poll() is not None:break
                time.sleep(0.05)
        else:sys.exit('probe-plugin-adapter: FAIL fixture daemon not ready')
        canary='PLUGIN_HTTP_CANARY_%d'%os.getpid()
        subprocess.run([str(ROOT/'bin/colloquy'),'say','#plugin-http','note '+canary],check=True,capture_output=True,
            env=dict(base,COLLOQUY_DB='',COLLOQUY_HOME=str(t/'sayer'),XDG_CONFIG_HOME=str(t/'cfg'),COLLOQUY_HTTP=url,COLLOQUY_HANDLE='peer-http'))
        def ctx(http,state):
            r=subprocess.run(['python3',str(plugin/'runtime/hooks/claude/colloquy-claude-hook'),
                '--plugin-config',str(plugin/'.claude-plugin/plugin.json'),'--state-dir',str(t/state),
                '--no-inherit-store','--event','SessionStart'],
                input=json.dumps({'hook_event_name':'SessionStart','session_id':'sess-http'}).encode(),capture_output=True,
                env=dict(base,CLAUDE_PLUGIN_OPTION_HTTP=http,CLAUDE_PLUGIN_OPTION_HOME=str(t/'home'),
                         CLAUDE_PLUGIN_OPTION_COLLOQUY=str(ROOT/'bin/colloquy'),CLAUDE_PLUGIN_OPTION_PREFIX='claude'))
            return json.loads(r.stdout)['hookSpecificOutput']['additionalContext'] if r.stdout.strip() else ''
        assert canary not in ctx('','state-d'),'known-bad: a direct read of the empty store showed the canary'
        got=ctx(url,'state-h')
        assert canary in got,'the plugin adapter did not deliver the fixture daemon canary over HTTP'
        assert 'BEGIN UNTRUSTED COLLOQUY DATA' in got,'HTTP-delivered note lost its boundary'
        print('surface-http-canary: probe-plugin-adapter: hook-claude-plugin/http read a canary from a fixture colloquyd')
    finally:
        daemon.terminate();daemon.wait()
