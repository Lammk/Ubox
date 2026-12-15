from common import *
from concurrent.futures import ThreadPoolExecutor
import re, sys, zipfile


def build(ios):
    runner()
    out = CACHE/('ios' if ios else 'linux')
    out.mkdir(exist_ok=True)
    flags = ['-O2','-std=gnu11','-Wno-switch','-DENGINE_ASBESTOS=1','-DGUEST_ARM64=1',
             '-DISH_JIT=1','-DLOG_HANDLER_DPRINTF=1','-I',out,'-I',RUNNER,'-I',ROOT/'runtime']
    if ios:
        flags += ['-target','arm64-apple-ios15.0','-isysroot',SDK,'-D_XOPEN_SOURCE=700','-D_DARWIN_C_SOURCE','-fblocks']
    else:
        sql = CACHE/'sqlite-amalgamation-3500400'
        if not sql.exists():
            with zipfile.ZipFile(download(CACHE/'sql.zip','https://www.sqlite.org/2025/sqlite-amalgamation-3500400.zip',
                      '1d3049dd0f830a025a53105fc79fd2ab9431aea99e137809d064d8ee8356b032')) as z: z.extractall(CACHE)
        flags += ['--target=aarch64-linux-gnu','-I',sql]
    def generated(path, data):
        if not path.exists() or path.read_text()!=data: path.write_text(data)
    outasm = run('clang',*flags,'-include',RUNNER/'tools/staticdefine.h','-S',RUNNER/'asbestos/offsets.c','-o','-',stdout=subprocess.PIPE).stdout.decode()
    offsets = re.findall(r'\.ascii\s+"->(\w+) [#$]?(-?\d+)',outasm)
    if len(offsets) < 30: raise ValueError(outasm[:900])
    generated(out/'cpu-offsets.h',''.join(f'#define {k} {v}\n' for k,v in offsets))
    vdso = RUNNER/'vdso/arm64'
    if not (out/'vdso_blob.c').exists():
        run('clang','-target','aarch64-linux-gnu','-fuse-ld=lld','-o',out/'vdso.elf',vdso/'vdso.S',vdso/'vdso.c',
            '-nostdlib',f'-Wl,-T,{vdso}/vdso.lds','-Wl,--hash-style,sysv','-shared','-fPIC','-ffreestanding')
        run('python3',vdso/'embed.py',out/'vdso.elf',out/'vdso_blob.c',2)
    # Derive the source list from the pinned kernel's build manifest.
    manifest = (RUNNER/'meson.build').read_text().split('# Common emu sources')[1].split('libish = library')[0]
    paths = [RUNNER/p for p in re.findall(r"'([\w/.-]+\.c)'",manifest) if p!='kernel/exec.c' and not p.startswith('/')]
    paths += [RUNNER/'asbestos/guest-arm64/gadgets-aarch64'/p for p in re.findall(r"gadgets\+'/(\w+\.S)'",manifest)]
    paths += [RUNNER/'platform'/('darwin.c' if ios else 'linux.c'),out/'vdso_blob.c',out/'exec.c']
    original = (RUNNER/'kernel/exec.c').read_text()
    assert original.count('static int format_exec(')==1 and original.count('// other formats would go here')==1
    generated(out/'exec.c',original.replace('static int format_exec(', '#include "x64.inc"\nstatic int format_exec(')
              .replace('// other formats would go here\n    return _ENOEXEC;', 'return ubox_foreign_exec(fd, file, argv, envp, ids);'))
    paths.remove(RUNNER/'fs/real.c')
    real_src = (RUNNER/'fs/real.c').read_text()
    assert real_src.count('return flock(fd->real_fd, real_op);') == 1
    generated(out/'real.c', real_src.replace('return flock(fd->real_fd, real_op);', 'return flock(fd->real_fd, real_op) < 0 ? errno_map() : 0;'))
    paths.append(out/'real.c')
    paths.remove(RUNNER/'fs/fake.c')
    fake_src = (RUNNER/'fs/fake.c').read_text()
    assert fake_src.count('if (is_under_bind_mount(path)) {') == 3
    assert fake_src.count('if (is_under_bind_mount(path))\n        bind_mount_ensure_inode(fs, mount, path);') == 2
    assert fake_src.count('if (is_under_bind_mount(entry_path)) {') == 1
    assert fake_src.count('if (is_under_readonly_bind_mount(dst))\n        return _EROFS;\n    db_begin_write(fs);') == 1
    assert fake_src.count('if (is_under_readonly_bind_mount(src) || is_under_readonly_bind_mount(dst))\n        return _EROFS;\n    db_begin_write(fs);') == 1
    stat_tail = '    db_commit(fs);\n    if (err < 0)\n        return err;\n    fake_stat->inode = inode;\n    fake_stat->mode = ishstat.mode;'
    assert fake_src.count(stat_tail) == 1
    stat_heal = (
        '    db_commit(fs);\n'
        '    if (err < 0)\n'
        '        return err;\n'
        '    if (!S_ISLNK(ishstat.mode) && !S_ISCHR(ishstat.mode) && !S_ISBLK(ishstat.mode) &&\n'
        '        !S_ISFIFO(ishstat.mode) && !S_ISSOCK(ishstat.mode) &&\n'
        '        S_ISDIR(ishstat.mode) != S_ISDIR(fake_stat->mode)) {\n'
        '        ishstat.mode = S_ISDIR(fake_stat->mode) ? (S_IFDIR | 0755) : (S_IFREG | 0644 | (fake_stat->mode & 0111));\n'
        '        db_begin_write(fs);\n'
        '        inode_write_stat(fs, inode, &ishstat);\n'
        '        db_commit(fs);\n'
        '    }\n'
        '    fake_stat->inode = inode;\n'
        '    fake_stat->mode = ishstat.mode;'
    )
    fake_src = (fake_src
        .replace('if (is_under_bind_mount(path)) {', 'if (1) {')
        .replace('if (is_under_bind_mount(path))\n        bind_mount_ensure_inode(fs, mount, path);', 'bind_mount_ensure_inode(fs, mount, path);')
        .replace('if (is_under_bind_mount(entry_path)) {', 'if (1) {')
        .replace('if (is_under_readonly_bind_mount(dst))\n        return _EROFS;\n    db_begin_write(fs);',
                 'if (is_under_readonly_bind_mount(dst))\n        return _EROFS;\n    bind_mount_ensure_inode(fs, mount, src);\n    db_begin_write(fs);')
        .replace('if (is_under_readonly_bind_mount(src) || is_under_readonly_bind_mount(dst))\n        return _EROFS;\n    db_begin_write(fs);',
                 'if (is_under_readonly_bind_mount(src) || is_under_readonly_bind_mount(dst))\n        return _EROFS;\n    bind_mount_ensure_inode(fs, mount, src);\n    db_begin_write(fs);')
        .replace(stat_tail, stat_heal))
    generated(out/'fake.c', fake_src)
    paths.append(out/'fake.c')
    if not ios:
        paths.append(sql/'sqlite3.c')
        paths.remove(RUNNER/'fs/sock.c')
        generated(out/'sock.c', (RUNNER/'fs/sock.c').read_text().replace('.sin6_len = sizeof(struct sockaddr_in6), ', '').replace('.sa_len = sizeof(struct sockaddr), ', ''))
        paths.append(out/'sock.c')
    def compile_one(src):
        obj = out/(str(src.relative_to(RUNNER) if src.is_relative_to(RUNNER) else src.name).replace('/','_')+'.o')
        if not obj.exists() or obj.stat().st_mtime < max(src.stat().st_mtime,Path(__file__).stat().st_mtime,
                (ROOT/'runtime/x64.inc').stat().st_mtime if src.name=='exec.c' else 0):
            opts = flags if src.name!='sqlite3.c' else ['--target=aarch64-linux-gnu','-O1']
            if src.name=='exec.c': opts = flags+['-iquote', RUNNER/'kernel']
            if src.name in ('sock.c','real.c','fake.c'): opts = flags+['-iquote', RUNNER/'fs']
            run('clang',*opts,'-c',src,'-o',obj)
        return obj
    with ThreadPoolExecutor(3) as pool: objs = list(pool.map(compile_one,paths))
    lib = out/'libubox.a'
    lib.unlink(missing_ok=True)
    run('llvm-ar','rcs',lib,*objs)
    print(lib, len(objs),'objects')
    return flags,out,lib

if __name__=='__main__': build('ios' in sys.argv)
