#include "ubox.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include "kernel/calls.h"
#include "kernel/init.h"
#include "kernel/task.h"
#include "fs/path.h"
#include "fs/devices.h"
#include "fs/dev.h"
#include "fs/sock.h"
#include "fs/fake-db.h"
#include "platform/native_fault.h"
#include "asbestos/guest-arm64/jit.h"

static _Atomic(struct tty *) active;
static void (*emit)(const void *,size_t);
static void (*finished)(int);

static int output(struct tty *tty,const void *data,size_t count,bool blocking) {
    emit(data,count);
    return (int)count;
}
static const struct tty_driver_ops ops = {.write=output};
static struct tty_driver driver = {.ops=&ops};
static void halted(int status) {
    atomic_store(&active,NULL);
    finished((status&127) ? 128+(status&127) : status>>8);
}
void ub_flush(void) { if (atomic_load(&active)) fakefs_db_flush_all(); }
void ub_resize(int cols,int rows) {
    struct tty *tty=atomic_load(&active);
    if (!tty || cols<1 || rows<1 || cols>4096 || rows>4096) return;
    lock(&tty->lock);
    tty_set_winsize(tty,(struct winsize_){.col=cols,.row=rows});
    unlock(&tty->lock);
}
int ub_input(const void *data,size_t count) {
    struct tty *tty=atomic_load(&active);
    if (!tty) return _EIO;
    return tty_input(tty,data,count,false);
}
#ifdef __APPLE__
static atomic_bool authorized;
int ub_acquire(bool modern,char *reason,size_t size) {
    if (atomic_load(&authorized)) return 0;
    if (!modern && !ub_permanent() && !ub_debugged()) return -1;
    if (jit_ios_acquire(modern,reason,size)) return -1;
    atomic_store(&authorized,true);
    return 0;
}
#endif

#define CHECK(expr) do { int status=(expr); if (status<0) return status; } while(0)
int ub_start(const char *root,int cols,int rows,void (*sink)(const void *,size_t),void (*done)(int)) {
#ifdef __APPLE__
    if (!atomic_load(&authorized)) return _EPERM;
#endif
    if (!jit_units_begin()) return _EPERM;
    if (ish_app_native_fault_install()) return _EIO;
    emit=sink; finished=done; halt_hook=halted;
#ifdef __APPLE__
    const char *tmp = getenv("TMPDIR");
    if (tmp && *tmp) {
        if (strncmp(tmp, "/private/var/", 13) == 0) tmp += 8;
        static char sock_buf[128];
        snprintf(sock_buf, sizeof sock_buf, "%s%ss", tmp, tmp[strlen(tmp) - 1] == '/' ? "" : "/");
        sock_tmp_prefix = sock_buf;
    }
#endif
    CHECK(mount_root(&fakefs,root));
    CHECK(become_first_process());
    current->thread=pthread_self();
    struct {const char *file; int major,minor;} devices[]={
        {"/dev/null",MEM_MAJOR,DEV_NULL_MINOR},{"/dev/zero",MEM_MAJOR,DEV_ZERO_MINOR},
        {"/dev/full",MEM_MAJOR,DEV_FULL_MINOR},{"/dev/random",MEM_MAJOR,DEV_RANDOM_MINOR},
        {"/dev/urandom",MEM_MAJOR,DEV_URANDOM_MINOR},{"/dev/tty",TTY_ALTERNATE_MAJOR,DEV_TTY_MINOR},
        {"/dev/console",TTY_ALTERNATE_MAJOR,DEV_CONSOLE_MINOR},{"/dev/ptmx",TTY_ALTERNATE_MAJOR,DEV_PTMX_MINOR}};
    for (size_t i=0;i<sizeof devices/sizeof *devices;i++) {
        int err=generic_mknodat(AT_PWD,devices[i].file,S_IFCHR|0666,dev_make(devices[i].major,devices[i].minor));
        if (err && err!=_EEXIST) return err;
    }
    CHECK(do_mount(&procfs,"proc","/proc","",0));
    CHECK(do_mount(&devptsfs,"devpts","/dev/pts","",0));
    CHECK(prepare_guest_runtime_dirs());
    generic_setattrat(AT_PWD,"/",make_attr(mode,0755),false);
    static const struct {const char *path; mode_t_ mode;} dirs[]={
        {"/tmp",01777},{"/var",0755},{"/var/tmp",01777},{"/var/mail",01777},
        {"/run",0755},{"/run/lock",01777},{"/home",0755},{"/mnt",0755}};
    for (size_t i=0;i<sizeof dirs/sizeof *dirs;i++) {
        generic_mkdirat(AT_PWD,dirs[i].path,dirs[i].mode);
        generic_setattrat(AT_PWD,dirs[i].path,make_attr(mode,dirs[i].mode),false);
    }
    struct statbuf mtab_st;
    if (generic_statat(AT_PWD,"/etc/mtab",&mtab_st,false)==_ENOENT)
        generic_symlinkat("/proc/mounts",AT_PWD,"/etc/mtab");
    struct fd *home=generic_open("/root",O_RDONLY_|O_DIRECTORY_,0);
    if (IS_ERR(home)) return PTR_ERR(home);
    fs_chdir(current->fs,home);
    struct tty *tty=pty_open_fake(&driver);
    if (IS_ERR(tty)) return PTR_ERR(tty);
    char slave[48];
    snprintf(slave,sizeof slave,"/dev/pts/%d",tty->num);
    struct fd *io=generic_open(slave,O_RDWR_,0);
    if (IS_ERR(io)) return PTR_ERR(io);
    if (!S_ISCHR(io->type) || io->tty != tty) { fd_close(io); return _ENOTTY; }
    current->files->files[0]=io;
    current->files->files[1]=fd_retain(io);
    current->files->files[2]=fd_retain(io);
    const char *base_env="HOME=/root\0USER=root\0LOGNAME=root\0SHELL=/bin/bash\0LANG=C.UTF-8\0"
        "TMPDIR=/tmp\0PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\0TERM=xterm-256color\0"
        "COLORTERM=truecolor\0PS1=\\[\\e[38;5;78m\\]ubox\\[\\e[0m\\] \\w # \0";
#ifdef __APPLE__
    char env[512];
    size_t base_len = sizeof("HOME=/root\0USER=root\0LOGNAME=root\0SHELL=/bin/bash\0LANG=C.UTF-8\0"
        "TMPDIR=/tmp\0PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\0TERM=xterm-256color\0"
        "COLORTERM=truecolor\0PS1=\\[\\e[38;5;78m\\]ubox\\[\\e[0m\\] \\w # \0") - 1;
    memcpy(env, base_env, base_len);
    const char *u = getenv("UBOX_USER");
    char clean_user[33] = "root";
    if (u && *u) {
        size_t j = 0;
        for (size_t i = 0; u[i] && j < 32; i++) {
            unsigned char c = (unsigned char)u[i];
            if ((c>='a'&&c<='z')||(c>='A'&&c<='Z')||(c>='0'&&c<='9')||c=='_'||c=='-') clean_user[j++]=(char)c;
        }
        if (j > 0) clean_user[j] = '\0';
    }
    int added = snprintf(env + base_len, sizeof(env) - base_len - 1, "UBOX_USER=%s", clean_user);
    env[base_len + (added > 0 ? (size_t)added + 1 : 0)] = '\0';
    const char loop_args[] =
        "sh\0-c\0"
        "while true; do "
        "u=\"${UBOX_USER:-root}\"; "
        "if [ \"$u\" != \"root\" ] && grep -q \"^${u}:\" /etc/passwd 2>/dev/null; then su - \"$u\"; "
        "else /bin/bash -l -i; fi; "
        "code=$?; "
        "printf '\\r\\n[Ubox] Shell exited (%d). Press Enter to start a new session...\\r\\n' \"$code\"; "
        "read -r _; "
        "done\0";
    CHECK(do_execve("/bin/sh", 3, loop_args, env));
#else
    CHECK(do_execve("/bin/bash",3,"bash\0-l\0-i\0",base_env));
#endif
    // Retain the initial reference for the lifetime of this single-session host.
    atomic_store(&active,tty);
    ub_resize(cols,rows);
    int result=task_start(current);
    if (result<0) atomic_store(&active,NULL);
    return result;
}
