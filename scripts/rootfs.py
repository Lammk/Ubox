from common import *
import tarfile, stat, sqlite3, gzip, struct, shutil, sys, tempfile

DIGEST = {'arm64':'5a1906794ced63a71a8119c3f211ef5f0bbe0a243001b4bbd41fdf80c5b219fd',
          'amd64':'a496a960472ce474a59590b8987d3a1135d3cbef1991f3b1abe8cacfea8bf85a'}

PACKAGES = {
    'arm64': ('ca-certificates', 'curl', 'git', 'libatomic1', 'unzip', 'wget', 'xz-utils'),
    'amd64': ('libatomic1',),
}

def prepare_base(arch):
    base = download(ROOT/'.cache'/f'ubuntu-{arch}.tar.gz',
        f'https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release/ubuntu-base-26.04.1-base-{arch}.tar.gz',
        DIGEST[arch])
    configuration = '\n'.join((DIGEST[arch], *PACKAGES[arch])).encode()
    key = hashlib.sha256(configuration).hexdigest()[:16]
    output = ROOT/'.cache'/f'ubuntu-{arch}-configured-{key}.tar.gz'
    if output.exists():
        return output
    if os.geteuid():
        run('sudo', sys.executable, Path(__file__).resolve(), '--prepare-base', arch, timeout=1200)
        return output

    # Install packages against the matching base so dpkg state, triggers and
    # generated files such as the CA certificate bundle are all captured.
    # Cross-architecture chroots use the host's qemu-user-binfmt registration.
    with tempfile.TemporaryDirectory() as root, tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as archive:
        temporary = Path(archive.name)
        archive.close()
        try:
            run('tar', '-xpf', base, '--numeric-owner', '-C', root)
            Path(root).chmod(0o755)
            resolver = Path(root)/'etc/resolv.conf'
            resolver.unlink(missing_ok=True)
            shutil.copyfile('/etc/resolv.conf', resolver)
            run('unshare', '--mount', '--propagation', 'private', 'sh', '-ec', '''
                root=$1
                shift
                mount --bind /dev "$root/dev"
                mount -t proc proc "$root/proc"
                chroot "$root" apt-get -o Acquire::Languages=none update
                chroot "$root" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Use-Pty=0 install -y --no-install-recommends "$@"
                chroot "$root" apt-get clean
                rm -rf "$root/var/lib/apt/lists/"*
            ''', 'prepare-ubuntu-base', root, *PACKAGES[arch], timeout=1000)
            run('tar', '-czf', temporary, '--numeric-owner', '-C', root, '.', timeout=180)
            temporary.chmod(0o644)
            temporary.replace(output)
        finally:
            temporary.unlink(missing_ok=True)
    return output

def make_blink():
    checkout(BLINK,'jart/blink','4bc6d8fd88cfe4155c223bb6ae1123b1f7825a77')
    if not (BLINK/'config.mk').exists():
        run('./configure','--static',cwd=BLINK,env=dict(os.environ,CC='aarch64-linux-gnu-gcc',
            AR='aarch64-linux-gnu-ar',CONFIG_RUNNER='qemu-aarch64'))
    run('make','-j3','-o','o//depend','o//blink/blink',cwd=BLINK,timeout=420)
    run('aarch64-linux-gnu-strip','-o',CACHE/'blink-arm64',BLINK/'o/blink/blink')
    return (CACHE/'blink-arm64').read_bytes()

def build():
    image = CACHE/'ubuntu.ubz'
    if image.exists() and image.stat().st_mtime > Path(__file__).stat().st_mtime: return image
    blink = make_blink()
    meta = CACHE/'seed.db'
    meta.unlink(missing_ok=True)
    db = sqlite3.connect(meta)
    db.executescript('''create table meta(id integer unique default 0, db_inode integer);
        insert into meta(db_inode) values (0);
        create table stats(inode integer primary key, stat blob);
        create table paths(path blob primary key, inode integer references stats(inode));
        create index inode_to_path on paths(inode,path);
        pragma user_version=3;''')
    seen = set()
    with gzip.open(CACHE/'root.tmp','wb',compresslevel=4) as f:
        f.write(b'UBOX1')
        def pack(path,data):
            raw = path.encode()
            f.write(struct.pack('<HI',len(raw),len(data) if data is not None else 0xffffffff)+raw)
            if data: f.write(data)
        def add(path, data=None, mode=0o755, uid=0, gid=0, link=False, hard=None):
            path = path.rstrip('/')
            if path in seen: return
            if path.startswith('/') or '..' in path.split('/'): raise ValueError(path)
            if '/' in path: add(path.rsplit('/',1)[0])
            seen.add(path)
            kind = stat.S_IFDIR if data is None else stat.S_IFLNK if link else stat.S_IFREG
            if hard:
                inode = db.execute('select inode from paths where path=?',(('/'+hard).encode(),)).fetchone()[0]
            else:
                inode = db.execute('insert into stats(stat) values (?)',(struct.pack('<IIII',kind|mode,uid,gid,0),)).lastrowid
            db.execute('insert into paths values (?,?)', (('/'+path if path else '').encode(),inode))
            pack('data'+('/'+path if path else ''),data)
        add('')
        for arch in PACKAGES:
            tgz = prepare_base(arch)
            with tarfile.open(tgz) as tar:
                packed = {}
                for m in tar:
                    original = m.name.removeprefix('./')
                    name = original
                    if arch=='amd64':
                        if name=='usr/bin/dash': name='usr/lib/ubox/dash-x86_64'
                        elif not name.startswith(('usr/lib/x86_64-linux-gnu/','usr/lib64/')) and name!='lib64': continue
                    if name in ('', '.', 'etc/resolv.conf','etc/hostname','etc/hosts','etc/ld.so.cache'): continue
                    hard = packed.get(m.linkname.removeprefix('./')) if m.islnk() else None
                    if m.isdir(): data=None
                    elif m.issym(): data=m.linkname.encode()
                    elif hard: data=b''
                    elif m.isfile() or m.islnk():
                        data=tar.extractfile(m).read()
                        if name=='etc/login.defs' and b'CREATE_HOME' not in data:
                            data += b'\nCREATE_HOME\tyes\n'
                        elif name=='etc/default/useradd':
                            data = data.replace(b'SHELL=/bin/sh',b'SHELL=/bin/bash')
                    else: continue
                    add(name,data,m.mode,m.uid,m.gid,m.issym(),hard)
                    packed[original] = name
        add('usr/lib/ubox/blink',blink)
        add('usr/local/bin/ubox-info',b'''#!/bin/sh
. /etc/os-release 2>/dev/null || true
printf 'Ubox Environment\\n'
printf '  OS      : %s\\n' "${PRETTY_NAME:-Ubuntu}"
printf '  Kernel  : %s (%s)\\n' "$(uname -sr)" "$(uname -m)"
printf '  User    : %s (uid=%s, shell=%s)\\n' "$(id -un)" "$(id -u)" "${SHELL:-unknown}"
printf '  CPU     : %s cores\\n' "$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo)"
awk '/^MemTotal:/{t=$2}/^MemFree:/{f=$2}END{if(t)printf "  Memory  : %.0f MB total (%.0f MB free)\\n",t/1024,f/1024}' /proc/meminfo 2>/dev/null
printf '  x86_64  : %s\\n' "$([ -x /usr/lib/ubox/blink ] && echo 'enabled (blink)' || echo 'disabled')"
''',0o755)
        add('etc/hostname',b'ubox\n',0o644)
        add('etc/hosts',b'127.0.0.1 localhost ubox\n::1 localhost\n',0o644)
        add('etc/resolv.conf',b'nameserver 1.1.1.1\nnameserver 9.9.9.9\n',0o644)
        add('dev/pts'); add('proc'); add('home',mode=0o755); add('var/mail',mode=0o1777); add('root',mode=0o700)
        db.commit(); db.close()
        pack('meta.db',meta.read_bytes())
        f.write(bytes(6))
    (CACHE/'root.tmp').replace(image)
    print(len(seen),'guest paths',image.stat().st_size,'compressed bytes')
    return image

if __name__=='__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '--prepare-base':
        for arch in sys.argv[2:]:
            prepare_base(arch)
    else:
        build()
