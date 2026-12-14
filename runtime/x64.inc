// Exec permissions have already been checked on the guest file.
static int ubox_foreign_exec(struct fd *fd, const char *file, struct exec_args argv,
                             struct exec_args envp, struct exec_ids ids) {
    exec_elf_header hdr;
    if (!fd->ops->pread || fd->ops->pread(fd, &hdr, sizeof(hdr), 0) != sizeof(hdr) ||
        memcmp(&hdr.magic, ELF_MAGIC, sizeof(hdr.magic)) || hdr.bitness != ELF_CLASS ||
        hdr.endian != ELF_LITTLEENDIAN || hdr.elfversion1 != 1 || hdr.machine != 62 ||
        (hdr.type != ELF_EXECUTABLE && hdr.type != ELF_DYNAMIC)) return _ENOEXEC;
    if (ids.secure || ids.euid != current->euid || ids.egid != current->egid) return _EPERM;
    // Keep argv[0] and use paged guest memory.
    static const char prefix[] = "/usr/lib/ubox/blink\0-m\0-0\0--";
    const char *dot = strchr(file, '/') ? "" : "./";
    size_t n = sizeof(prefix) + strlen(dot) + strlen(file) + 1, rest = args_size(argv);
    if (!argv.count || n + rest > ARGV_MAX) return _E2BIG;
    struct fd *engine = generic_open_execat(AT_PWD, prefix, 0);
    if (IS_ERR(engine)) return PTR_ERR(engine);
    struct statbuf st;
    int err = engine->mount->fs->fstat(engine, &st);
    if (!err && (!S_ISREG(st.mode) || !(st.mode & 0111) || engine->mount->flags & MS_NOEXEC_))
        err = _EACCES;
    if (!err) err = access_check(&st, AC_X);
    if (!err) {
        char *buf = malloc(n + rest);
        if (!buf) err = _ENOMEM;
        else {
            memcpy(buf, prefix, sizeof(prefix));
            strcpy(buf + sizeof(prefix), dot);
            strcat(buf + sizeof(prefix), file);
            memcpy(buf + n, argv.args, rest);
            err = elf_exec(engine, prefix, (struct exec_args){argv.count + 5, buf}, envp, ids);
            free(buf);
        }
    }
    fd_close(engine);
    return err;
}
