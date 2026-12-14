#include "ubox.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
extern void jit_counters(uint64_t *,uint64_t *,uint64_t *);
static void done(int code) {
    uint64_t blocks,segments,bytes;
    jit_counters(&blocks,&segments,&bytes);
    fprintf(stderr,"JIT blocks=%lu bytes=%lu status=%d\n",blocks,bytes,code);
    exit(blocks && bytes ? code : 125);
}
static void sink(const void *buf,size_t len) { fwrite(buf,1,len,stdout); fflush(stdout); }
int main(int argc,char **argv) {
    if (argc==3) return ub_install(argv[1],argv[2]);
    int status=ub_start(argv[1],84,28,sink,done);
    if (status<0) { fprintf(stderr,"boot error %d\n",status); return 1; }
    char data[1024];
    while (fgets(data,sizeof data,stdin)) {
        if (!strcmp(data,"@resize\n")) {ub_resize(93,32);continue;}
        if (ub_input(data,strlen(data))<0) return 2;
    }
    for (;;) pause();
}
