#import "bridge.h"
#import <unistd.h>
extern int csops(pid_t,unsigned,void *,size_t) __attribute__((weak_import));
extern CFTypeRef SecTaskCreateFromSelf(CFAllocatorRef) __attribute__((weak_import));
extern CFTypeRef SecTaskCopyValueForEntitlement(CFTypeRef,CFStringRef,CFErrorRef *) __attribute__((weak_import));
bool ub_debugged(void) {
    uint32_t flags=0;
    return csops && csops(getpid(),0,&flags,sizeof(flags))==0 && (flags&0x10000000u)!=0;
}
bool ub_permanent(void) {
    if (!SecTaskCreateFromSelf || !SecTaskCopyValueForEntitlement) return false;
    CFTypeRef task=SecTaskCreateFromSelf(NULL);
    if (!task) return false;
    CFTypeRef entitlement=SecTaskCopyValueForEntitlement(task, CFSTR("dynamic-codesigning"),NULL);
    CFRelease(task);
    bool ok=entitlement && CFEqual(entitlement,kCFBooleanTrue);
    if (entitlement) CFRelease(entitlement);
    return ok;
}
