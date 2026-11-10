#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
typedef long (*f_info)(long, char *, long *, char *);
int main(int argc, char **argv) {
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    f_info f = (f_info)dlsym(lib, "XSDK_APICode2APIInfo");
    if (!f) { fprintf(stderr, "no symbol\n"); return 1; }
    int n = 0;
    for (long code = 0; code <= 0xFFFF; code++) {
        char name[256] = {0}, sig[256] = {0}; long params = -9;
        if (f(code, name, &params, sig) == 0) { printf("0x%04lX\t%s\t%ld\t%s\n", code, name, params, sig); n++; }
    }
    fprintf(stderr, "%d codes\n", n);
    return 0;
}
