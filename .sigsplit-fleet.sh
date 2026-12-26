for f in $(cat .sigsplit-tests.txt); do r=$(timeout 300 python3 "$f" 2>&1 | tail -3 | tr "\n" " "); echo "$f :: $r"; done
