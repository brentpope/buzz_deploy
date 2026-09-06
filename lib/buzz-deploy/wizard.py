#!/usr/bin/env python3
"""Resumable terminal onboarding for the existing Buzz relay deployment CLI."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

class Back(Exception): pass
class Cancel(Exception): pass

def save(path, data):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError('Setup state must not use symlinks.')
    os.chmod(path.parent, 0o700)
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(data, f, indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)

def load(path):
    if not path.exists(): return {'schema': 1, 'step': 0, 'status': 'needs_setup', 'answers': {}}
    try:
        state = json.loads(path.read_text())
        if state.get('schema') != 1 or not isinstance(state.get('answers'), dict) or not isinstance(state.get('step'), int) or not 0 <= state['step'] <= 3:
            raise ValueError()
        return state
    except (ValueError, TypeError, AttributeError):
        raise ValueError('Setup progress is invalid. Preserve onboarding.json, then move it aside to start again.') from None

def port(value):
    if not value.isdecimal() or not 1 <= int(value) <= 65535: raise ValueError('Enter a port from 1 to 65535.')
    return str(int(value))

def owner(value):
    if not re.fullmatch('[0-9a-fA-F]{64}', value): raise ValueError('Use the 64-character hexadecimal PUBLIC key, never an nsec/private key.')
    return value.lower()

def domain(value):
    labels = value.lower().rstrip('.').split('.')
    if len(value)>253 or len(labels)<2 or not labels[-1].isalpha() or len(labels[-1])<2 or any(not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', x) for x in labels):
        raise ValueError('Enter a DNS name such as buzz.example.com, without a scheme, path, or port.')
    return '.'.join(labels)

def ask(label, default='', validate=lambda v: v):
    while True:
        value = input(f'{label}' + (f' [{default}]' if default else '') + ': ').strip()
        if value.lower() == 'back': raise Back()
        if value.lower() in ('quit', 'q'): raise Cancel()
        value = value or default
        try: return validate(value)
        except ValueError as e: print(e)

def yes(label): return ask(label+' (yes/no)', 'no', lambda x: x.lower() if x.lower() in ('yes','no') else (_ for _ in ()).throw(ValueError('Enter yes or no.'))) == 'yes'

def env_public(path):
    keys={'RELAY_OWNER_PUBKEY':'owner', 'EXPOSURE_MODE':'mode', 'BUZZ_HTTP_PORT':'http_port', 'CADDY_HTTP_PORT':'caddy_http_port', 'CADDY_HTTPS_PORT':'caddy_https_port','BUZZ_DOMAIN':'domain'}
    result={}
    if path.exists():
        for line in path.read_text().splitlines():
            key, sep, value=line.partition('=')
            if sep and key in keys: result[keys[key]]=value.strip().strip('"').strip("'")
    return result

def init_args(a, existing):
    args=['reconfigure' if existing else 'init','--non-interactive','--owner-pubkey',owner(a['owner']),'--mode',a['mode'],'--http-port',port(a['http_port'])]
    if a['mode']=='public-tls':
        hp=port(a['caddy_http_port']); sp=port(a['caddy_https_port'])
        if hp==sp: raise ValueError('HTTP and HTTPS ports must differ.')
        args += ['--domain',domain(a['domain']),'--caddy-http-port',hp,'--caddy-https-port',sp,'--accept-public-exposure']
    elif a['mode']!='local': raise ValueError('Select local or public-tls.')
    return args

def fingerprint(env): return hashlib.sha256(env.read_bytes()).hexdigest() if env.exists() else None

def invoke(root, args):
    # Native operations retain their existing locking, secret and provenance checks.
    result=subprocess.run([str(root/'buzz-deploy'),*args], text=True, capture_output=True)
    if result.returncode:
        print(f"Step failed (exit {result.returncode}). Run ./buzz-deploy {' '.join(args[:1])} with the documented options to diagnose; no ready state was recorded.")
        return False
    # Never echo generated configuration or unknown subprocess output.
    return True

def run(root, status_only=False):
    state_dir=Path(os.environ.get('STATE_DIR',root/'.buzz-deploy'))
    state_path=state_dir/'onboarding.json'; env=root/'deploy/compose/.env'
    state=load(state_path)
    if status_only:
        configured=state.get('status') in ('ready','running') and env.exists() and state.get('config_digest')==fingerprint(env)
        print(json.dumps({'status':state['status'] if configured else 'needs_setup', 'configuration_validated':configured, 'runtime_health':'run ./buzz-deploy status to check live containers'}))
        return 0 if configured else 3
    if not sys.stdin.isatty():
        print('Setup requires an interactive terminal. Use SSH with a TTY, or buzz-deploy init --non-interactive with explicit options.'); return 2
    print('Buzz setup — configuration, validation, then an optional launch.')
    print('This package hosts a Buzz relay with Postgres, Redis and object storage. It does not install coding-agent clients.')
    print('Connect your Buzz client and configure its LLM/provider separately after relay setup. No unused LLM secrets are collected here.')
    print('Enter back to revisit a step or quit to save progress. Ctrl-C also saves progress.')
    if not state['answers']: state['answers']=env_public(env)
    a=state['answers']; state['status']='configuring'; save(state_path,state)
    try:
        while True:
            step=state['step']
            try:
                if step==0:
                    print('\n1/4 — Owner identity. Copy your public identity from your Buzz/Nostr client. Keep the private key in the client.')
                    a['owner']=ask('Owner public key (hex)',a.get('owner',''),owner)
                elif step==1:
                    print('\n2/4 — Access. local uses an SSH tunnel; public-tls exposes the relay and needs DNS pointing to this host.')
                    a['mode']=ask('Access mode: local or public-tls',a.get('mode','local'),lambda x:x if x in ('local','public-tls') else (_ for _ in ()).throw(ValueError('Choose local or public-tls.')))
                    if a['mode']=='local': a.pop('domain',None); a.pop('caddy_http_port',None); a.pop('caddy_https_port',None)
                elif step==2:
                    print('\n3/4 — Network settings. No firewall or DNS changes are made by this wizard.')
                    a['http_port']=ask('Local relay HTTP port',a.get('http_port','3000'),port)
                    if a['mode']=='public-tls':
                        a['domain']=ask('Public domain',a.get('domain',''),domain)
                        a['caddy_http_port']=ask('Caddy HTTP port',a.get('caddy_http_port','80'),port)
                        a['caddy_https_port']=ask('Caddy HTTPS port',a.get('caddy_https_port','443'),port)
                        if a['caddy_http_port']==a['caddy_https_port']: print('HTTP and HTTPS ports must differ.'); continue
                else:
                    print('\n4/4 — Review')
                    print(json.dumps(a,indent=2))
                    print('Authentication and membership are required. Service secrets are generated privately; existing secrets are retained on reconfigure.')
                    print('Hosting resources/fees are managed by your host or SaaS plan. This wizard grants no additional compute or model credit.')
                    if a['mode']=='public-tls' and not yes('Allow public exposure and public TLS certificate requests for this domain?'): raise Cancel()
                    if not yes('Write this configuration and run static validation?'): raise Cancel()
                    args=init_args(a,env.exists())
                    state['status']='validating';save(state_path,state)
                    if not invoke(root,args) or not env.exists() or not invoke(root,['doctor','--static']):
                        state['status']='validation_failed';save(state_path,state);return 1
                    state['status']='ready';state['config_digest']=fingerprint(env);save(state_path,state)
                    print('Configuration validated. Containers have NOT been started.')
                    if yes('Run Docker preflight and start the stack now?'):
                        if not invoke(root,['doctor','--docker']) or not invoke(root,['up']):
                            state['status']='launch_failed';save(state_path,state);return 1
                        state['status']='running';save(state_path,state);print('Native stack health checks passed.')
                    if a['mode']=='local':
                        p=a['http_port'];print(f'From Windows: ssh -L {p}:127.0.0.1:{p} YOUR_USER@YOUR_LINUX_HOST')
                        print(f'Keep SSH connected. Configure your Buzz client relay as ws://127.0.0.1:{p}.')
                    else:
                        suffix='' if a['caddy_https_port']=='443' else ':'+a['caddy_https_port']
                        print(f"Configure your Buzz client relay as wss://{a['domain']}{suffix}.")
                    print('Sign in from the client with the owner identity. Use buzz-deploy members to manage other members.')
                    print('Validate a real owner/client connection before treating the deployment as customer-ready. Re-run setup to adjust configuration.')
                    return 0
                state['step']=min(step+1,3);save(state_path,state)
            except Back:
                state['step']=max(0,step-1);save(state_path,state)
    except (Cancel,KeyboardInterrupt,EOFError):
        # Do not revoke successfully validated configuration merely for declining launch.
        if state['status'] not in ('ready','running'): state['status']='configuring'
        save(state_path,state);print('\nProgress saved. Run ./buzz-deploy setup to resume.');return 0

def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--status',action='store_true');args=parser.parse_args()
    root=Path(os.environ.get('REPO_ROOT',Path(__file__).resolve().parents[2]))
    try: return run(root,args.status)
    except (ValueError,OSError) as e:
        print(f'Setup could not continue: {type(e).__name__}. Check state permissions and configuration; existing files were preserved.',file=sys.stderr);return 2
if __name__=='__main__': sys.exit(main())
