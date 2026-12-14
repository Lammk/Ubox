import engine, rootfs, shutil, tempfile
from common import *
flags,out,lib=engine.build(False)
for name in ['zconf.h','zlib.h']: shutil.copy(Path('/usr/include')/name,out)
exe=out/'test'
run('clang',*flags,'-fuse-ld=lld',ROOT/'runtime/pty.c',ROOT/'runtime/install.c',ROOT/'tests/smoke.c',lib,'-lz','-lm','-pthread','-ldl','-latomic','-o',exe)
cmd=['qemu-aarch64','-L','/usr/aarch64-linux-gnu',exe]
with tempfile.TemporaryDirectory(dir=out) as tmp:
    run('cc','-I',ROOT/'runtime',ROOT/'runtime/install.c','-x','c','-','-lz','-o',out/'install',input=b'''#include "ubox.h"
int main(int n,char **v){return ub_install(v[1],v[2]);}''')
    run(out/'install',rootfs.build(),tmp)
    script=b'''@resize
stty size
tty
readlink /proc/self/fd/0
echo /dev/pts/*
test -t 0 && echo PTY-OK
. /etc/os-release; echo OS=$VERSION_ID
uname -m
echo abc | tr a-z A-Z
curl --version | head -n 1
test -s /etc/ssl/certs/ca-certificates.crt && test -r /usr/lib/aarch64-linux-gnu/libatomic.so.1 && printf 'Runtime dependencies %s\\n' OK
for tool in git unzip wget xz; do command -v "$tool"; done
/usr/lib/ubox/dash-x86_64 -c 'echo X64=$1; exit 17' hello UBOX
echo RETURN=$?
echo saved > ~/state
exit 0
'''
    for commands, expected in [(script,['32 93','/dev/pts/0','OS=26.04','aarch64','ABC','X64=UBOX','RETURN=17',
            'curl ', 'Runtime dependencies OK', '/usr/bin/git', '/usr/bin/unzip', '/usr/bin/wget', '/usr/bin/xz']),
            (b'cat ~/state\nexit 0\n',['saved'])]:
        try: result=run(*cmd,tmp+'/data',input=commands,stdout=subprocess.PIPE,timeout=240)
        except subprocess.TimeoutExpired as ex:
            print(ex.stdout,flush=True)
            raise
        output=result.stdout.decode(errors='replace')
        print(output,flush=True)
        assert 'not a tty' not in output and 'anon_inode' not in output
        for value in expected: assert value in output,value
