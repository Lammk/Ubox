#include "ubox.h"
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include <errno.h>

// Only the build-time image is accepted. Guest symlinks are fakefs data files.
int ub_install(const char *archive, const char *dest) {
    int root = open(dest,O_DIRECTORY|O_RDONLY);
    if (root<0) return errno;
    gzFile file = gzopen(archive,"rb");
    if (!file) { close(root); return EIO; }
    char name[1024], buf[65536];
    int result=EINVAL;
    if (gzread(file,buf,5)!=5 || memcmp(buf,"UBOX1",5)) goto end;
    for (;;) {
        uint16_t n;
        uint32_t length;
        if (gzread(file,&n,2)!=2 || gzread(file,&length,4)!=4) break;
        if (n==0) {
            if (length==0 && gzread(file,buf,1)==0 && gzeof(file) &&
                !faccessat(root,"meta.db",F_OK,0) && !faccessat(root,"data/usr/bin/bash",F_OK,0)) result=0;
            break;
        }
        if (n>=sizeof name || gzread(file,name,n)!=n) break;
        name[n]=0;
        if (name[0]=='/' || strlen(name)!=n || !strncmp(name,"..",2) || strstr(name,"/../") ||
            (n>=3 && !strcmp(name+n-3,"/.."))) break;
        if (length==UINT32_MAX) {
            if (mkdirat(root,name,0700)) { result=errno; break; }
            continue;
        }
        int fd=openat(root,name,O_CREAT|O_WRONLY|O_EXCL,0600);
        if (fd<0) { result=errno; break; }
        while (length) {
            int chunk=length>sizeof buf ? sizeof buf : length;
            if (gzread(file,buf,chunk)!=chunk) { close(fd); goto end; }
            for (int pos=0;pos<chunk;) {
                ssize_t written=write(fd,buf+pos,chunk-pos);
                if (written<0 && errno==EINTR) continue;
                if (written<=0) { result=errno ? errno : EIO; close(fd); goto end; }
                pos+=written;
            }
            length-=chunk;
        }
        if (close(fd)) { result=errno; break; }
    }
end:
    if (gzclose(file)!=Z_OK && !result) result=EIO;
    close(root);
    return result;
}
