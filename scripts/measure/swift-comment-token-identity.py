#!/usr/bin/env python3
# measure: proves a comment-only Swift change leaves code identical. Strips comments and whitespace from each
# Swift file changed since BASE_REF (base vs worktree) and compares. Run: python3 -I scripts/measure/swift-comment-token-identity.py . origin/feat-cmux-next
"""Assert each changed Swift file's code is unchanged: strip comments (//, ///, /* */ outside strings) and all whitespace, compare base vs worktree.
usage: token_identity.py REPO BASE_REF"""
import sys,subprocess
def strip(src):
    o=[];i=0;n=len(src)
    while i<n:
        c=src[i]
        if src.startswith('//',i):
            j=src.find('\n',i); i=n if j<0 else j; continue
        if src.startswith('/*',i):
            d=1;i+=2
            while i<n and d:
                if src.startswith('/*',i): d+=1;i+=2
                elif src.startswith('*/',i): d-=1;i+=2
                else: i+=1
            continue
        if src.startswith('"""',i):
            j=src.find('"""',i+3); j=n if j<0 else j+3; o.append(src[i:j]); i=j; continue
        if c=='"':
            j=i+1
            while j<n and src[j]!='"' and src[j]!='\n':
                j+= 2 if src[j]=='\\' else 1
            o.append(src[i:j+1]); i=j+1; continue
        if not c.isspace(): o.append(c)
        i+=1
    return ''.join(o)
repo,base=sys.argv[1],sys.argv[2]
files=[f for f in subprocess.check_output(['git','-C',repo,'diff','--name-only',base,'--','*.swift']).decode().split() if f]
bad=0
for f in files:
    a=subprocess.check_output(['git','-C',repo,'show',f'{base}:{f}']).decode()
    b=open(f'{repo}/{f}',encoding='utf-8').read()
    if strip(a)!=strip(b): print('CODE CHANGED',f); bad+=1
print(f'token-identity: {len(files)-bad}/{len(files)} files code-identical')
sys.exit(1 if bad else 0)
