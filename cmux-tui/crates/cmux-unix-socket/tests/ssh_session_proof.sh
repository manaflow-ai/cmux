#!/bin/bash
# Scratch proof, never merged: two home folders on one Mac stand for the serving Mac (h5) and the viewing Mac (h2).
OUT="$1"; mkdir -p "$(dirname "$OUT")"; exec >"$OUT" 2>&1
W=$(mktemp -d /tmp/sp.XXXX); U=$(id -u); mkdir -p $W/h5/.local/bin $W/h2 $W/t5 $W/t2 $W/tx $W/b; chmod 700 $W/*
APP=bf598e23c04601e55d59ecbbf8050d9b7a96a11b; SSHBIN=b67b4b3eb83171c9ad64483b37235ae20c1790c0
CLI=2f5ea8272bafd2c8ea24f75171c0fea0ce23a211; NEW=795409402cee60c50bda673fd517f523d0637f4f
A=cmux-tui-aarch64-apple-darwin
for c in $APP $SSHBIN $CLI $NEW; do curl -fsSL -m 300 -o $W/b/$c https://files.cmux.com/cmux-tui/$c/$A || echo "FETCH FAILED $c"; chmod 755 $W/b/$c
 want=$(curl -fsSL -m 30 https://files.cmux.com/cmux-tui/$c/manifest.json | /usr/bin/python3 -c "import json,sys;d=json.load(sys.stdin);print(d['binaries']['$A'] if isinstance(d['binaries']['$A'],str) else d['binaries']['$A'].get('sha256'))"); got=$(shasum -a 256 $W/b/$c|cut -d' ' -f1); [ "$want" = "$got" ] && echo "binary ${c:0:9} verified" || echo "binary ${c:0:9} MISMATCH $want $got"; done
cp $W/b/$SSHBIN $W/h5/.local/bin/cmux-tui
echo $W/t5 > $W/sshtmp
P=/usr/bin:/bin:/usr/sbin:/sbin
e5(){ env -i HOME=$W/h5 TMPDIR=$W/t5 PATH=$P USER=$USER LOGNAME=$USER SHELL=/bin/zsh LANG=en_US.UTF-8 "$@" </dev/null; }
e2(){ env -i HOME=$W/h2 TMPDIR=$W/t2 PATH=$P USER=$USER LOGNAME=$USER SHELL=/bin/zsh LANG=en_US.UTF-8 TERM=xterm-256color "$@"; }
cat > $W/ssh <<S
#!/bin/bash
echo "ssh \$*" >> $W/ssh.log
for a in "\$@"; do case "\$a" in -N) echo cmux-ssh-master-ready; exec -a cmux-proof-master sleep 600;; -O|-G|-M) exit 255;; esac; done
while [ \$# -gt 0 ]; do a="\$1"; shift; case "\$a" in serving-mac|*@serving-mac) break;; esac; done
T=\$(cat $W/sshtmp); set -- "\$*"
if [ "\$T" = unset ]; then exec env -i HOME=$W/h5 PATH=$P USER=$USER SHELL=/bin/zsh /bin/zsh -c "\$1"; fi
exec env -i HOME=$W/h5 TMPDIR=\$T PATH=$P USER=$USER SHELL=/bin/zsh /bin/zsh -c "\$1"
S
chmod 755 $W/ssh
S5=$W/t5/cmux-tui-$U/cmux-app.sock
O="$W/b/$APP --session cmux-app"
procs(){ ps -axww -o pid=,ppid=,args= | grep -F "$W" | grep -v grep | sed "s#$W#W#g" | cut -c1-230; }
owner(){ ps -axww -o pid=,args= | grep -F "$W/b/$APP" | grep -- --headless | grep -v grep | awk '{print $1}' | head -1; }
state(){ echo "-- $1: owner=$(owner) shell=$(cat $W/shellpid 2>/dev/null) shell_alive=$(kill -0 $(cat $W/shellpid) 2>/dev/null && echo yes || echo no) ticks=$(wc -l < $W/ticks | tr -d ' ')"; }
wss(){ e5 $O workspace list 2>&1 | cut -c1-400 | head -12; }
finish(){ echo "== cleanup"; pkill -f "$W/" ; sleep 1; pkill -9 -f "$W/"; pkill -f "^cmux-proof-master 600"; rm -rf $W; echo done; }
trap finish EXIT
echo "== 0 app daemon"; sw_vers -productVersion
e5 $W/b/$APP --session cmux-app --json server ensure --terminal-reap-grace-seconds 30 | cut -c1-400
e5 $O workspace create --name alpha | cut -c1-300
e5 $O workspace create --name beta | cut -c1-300
wss
WS=$(e5 $O --json workspace list | /usr/bin/python3 -c "
import json,sys
t=sys.stdin.read()
d=json.loads(t)
def f(x):
  if isinstance(x,dict):
    if x.get('name')=='alpha' or x.get('title')=='alpha': print(x.get('id') or x.get('workspace_id') or x.get('workspace')); return True
    return any(f(v) for v in x.values())
  if isinstance(x,list): return any(f(v) for v in x)
f(d)"); echo "alpha id=$WS"
e5 $O workspace "$WS" run --name marker shell "echo \$\$ > $W/shellpid; echo MARKER-ALPHA; while :; do date >> $W/ticks; sleep 1; done" | cut -c1-300
sleep 4; state start; e5 $O terminal list | cut -c1-500
SIZE(){ e5 $O --json terminal list | grep -oE '"(cols|rows|columns)": *[0-9]+' | tr '\n' ' '; echo; }
SIZE
procs
echo "== 1 terminal fallback with the explicit socket (headless form)"
L=$W/t2/l.sock
link(){ e2 $W/b/$1 remote connect ssh://serving-mac --session cmux-app --headless --json --no-install --ssh-binary $W/ssh --local-socket $L --connect-timeout-seconds 30 "${@:2}" </dev/null >$W/link.out 2>$W/link.err & LP=$!; for i in $(seq 60); do grep -qE "connected|ready" $W/link.out && break; kill -0 $LP 2>/dev/null || break; sleep 0.25; done; sleep 1; echo "link out: $(head -c 400 $W/link.out)"; echo "link err: $(head -c 600 $W/link.err)"; }
link $CLI --remote-mux-socket $S5
echo "viewer sees:"; e2 $W/b/$CLI --socket $L workspace list </dev/null 2>&1 | cut -c1-400 | head -12
state "while linked"; procs
kill -TERM $LP; sleep 2; state "after a clean stop"
link $CLI --remote-mux-socket $S5; kill -9 $LP; pkill -9 -f "remote-link --stdio"; sleep 2; state "after kill -9 of the viewer and the ssh side"
echo "== 1b the terminal interface itself"
SIZE
/usr/bin/python3 - $W $CLI $S5 <<'PY'
import os,pty,sys,time,select,struct,fcntl,termios,re,signal
W,c,s=sys.argv[1:]
pid,fd=pty.fork()
if pid==0:
    env=dict(HOME=W+'/h2',TMPDIR=W+'/t2',PATH='/usr/bin:/bin:/usr/sbin:/sbin',SHELL='/bin/zsh',TERM='xterm-256color',LANG='en_US.UTF-8',USER=os.environ.get('USER','x'))
    b=W+'/b/'+c
    os.execve(b,[b,'remote','connect','ssh://serving-mac','--session','cmux-app','--no-install','--ssh-binary',W+'/ssh','--remote-mux-socket',s],env)
fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack('HHHH',33,101,0,0))
buf=b'';end=time.time()+10
while time.time()<end:
    r,_,_=select.select([fd],[],[],0.5)
    if r:
        try: d=os.read(fd,65536)
        except OSError: break
        buf+=d
t=re.sub(rb'\x1b\[[0-9;?>=]*[A-Za-z]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b[()][A-Z0-9]|\x1b[=>]',b' ',buf).decode('utf8','replace')
print('tui bytes',len(buf),'alpha' in t,'beta' in t,'MARKER-ALPHA' in t)
print('tui text:',re.sub(r'\s+',' ',t)[:900])
open(W+'/tui.pid','w').write(str(pid))
os.system("true")
sys.stdout.flush()
os.system("ps -o pid=,stat=,args= -p %d | cut -c1-160"%pid)
time.sleep(1)
os.kill(pid,signal.SIGHUP); os.close(fd)
PY
SIZE
state "after the terminal interface closed"; wss
echo "== 2a would the new build update the ssh binary?"
e5 $W/h5/.local/bin/cmux-tui remote-probe --json --build-facts > $W/probe.json
e2 $W/b/$NEW remote-update-need --probe-json $W/probe.json </dev/null; e2 $W/b/$CLI remote-update-need --probe-json $W/probe.json </dev/null
echo "agent daemon status in a clean home:"; find $W/h5 | sort > $W/f1; procs | sort > $W/p1
e5 $W/h5/.local/bin/cmux-tui acp --json daemon status | cut -c1-500; echo "exit $?"; find $W/h5 | sort > $W/f2; procs | sort > $W/p2; echo "files changed:"; diff $W/f1 $W/f2 | sed "s#$W#W#" ; echo "processes changed:"; diff $W/p1 $W/p2
echo "== 2b the app's install, then its restart script (word for word)"
link $NEW; kill -TERM $LP; sleep 1; state "after a plain link that found the session"
cp $W/b/$NEW $W/h5/.local/bin/new; mv -f $W/h5/.local/bin/new $W/h5/.local/bin/cmux-tui
OP=$(owner); cat > $W/restart.sh <<R
B="\$HOME"/'.local/bin/cmux-tui'
"\$B" remote stop --session 'cmux-app' >/dev/null 2>&1 || true
args=\$(ps -o args= -p $OP 2>/dev/null || true)
exe=\$(readlink /proc/$OP/exe 2>/dev/null || lsof -a -p $OP -d txt -Fn 2>/dev/null | sed -n 's/^n//p' || true)
case "\$args" in
  *"--session cmux-app"|*"--session cmux-app "*) case "\$exe \$args" in *cmux-tui*) kill -TERM $OP 2>/dev/null || true; echo MATCHED ;; esac ;;
esac
echo cmux-restart-ok
R
ps -o args= -p $OP | sed "s#$W#W#g"; e5 /bin/sh $W/restart.sh; for i in $(seq 20); do kill -0 $OP 2>/dev/null || break; sleep 1; done
kill -0 $OP 2>/dev/null && echo "owner $OP STILL RUNS after ${i}s" || echo "owner $OP ENDED after ${i}s"; state "after the restart script"; procs
echo "-- the viewer links again"; link $NEW; procs; echo "viewer sees:"; e2 $W/b/$NEW --socket $L workspace list </dev/null 2>&1 | cut -c1-400 | head; state "after the relink"
echo "-- the app's own next ensure"; e5 $W/b/$APP --session cmux-app --json server ensure --terminal-reap-grace-seconds 30 | cut -c1-500; wss; SIZE
kill -TERM $LP
echo "== 3 ssh with another TMPDIR"
e5 $W/b/$APP --session cmux-app --json server status | cut -c1-300
cp $W/b/$SSHBIN $W/h5/.local/bin/old; mv -f $W/h5/.local/bin/old $W/h5/.local/bin/cmux-tui
e5 $W/h5/.local/bin/cmux-tui remote stop --session cmux-app; echo $W/tx > $W/sshtmp
link $CLI; echo "viewer sees:"; e2 $W/b/$CLI --socket $L workspace list </dev/null 2>&1 | cut -c1-400 | head; procs; kill -TERM $LP; sleep 1
echo "-- the right TMPDIR again, plain link"; echo $W/t5 > $W/sshtmp; link $CLI; echo "viewer sees:"; e2 $W/b/$CLI --socket $L workspace list </dev/null 2>&1 | cut -c1-400 | head; kill -TERM $LP; sleep 1
echo "-- the right TMPDIR, explicit socket"; link $CLI --remote-mux-socket $S5; echo "viewer sees:"; e2 $W/b/$CLI --socket $L workspace list </dev/null 2>&1 | cut -c1-400 | head; kill -TERM $LP
state end; wss
echo "== ssh log"; sort $W/ssh.log | uniq -c | sort -rn | cut -c1-330 | sed "s#$W#W#g" | head -20
