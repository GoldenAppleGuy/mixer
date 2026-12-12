// Checks MXFind.h on the Mac against MediaExperience binaries extracted from iOS shared caches
// (ipsw dyld extract <cache> MediaExperience). Each binary is laid out in memory the way dyld maps it, then
// searched exactly as the audio parts search it on the phone. Prints each function's address in the binary.
//
//   clang -I.. tools/mxfind-test.c -o mxfind-test && ./mxfind-test <MediaExperience> [cache dylibOffset]
#include <stdio.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <mach-o/nlist.h>
#include "../MXFind.h"

static uint64_t symAddr(const uint8_t *file, const char *name) { // exported data symbols, from the symbol table
    const struct mach_header_64 *mh = (const struct mach_header_64 *)file;
    const uint8_t *lc = file + sizeof *mh;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *c = (const struct load_command *)lc;
        if (c->cmd == LC_SYMTAB) {
            const struct symtab_command *st = (const struct symtab_command *)c;
            const struct nlist_64 *nl = (const struct nlist_64 *)(file + st->symoff);
            for (uint32_t k = 0; k < st->nsyms; k++)
                if (!strcmp((const char *)file + st->stroff + nl[k].n_un.n_strx, name)) return nl[k].n_value;
        }
        lc += c->cmdsize;
    }
    return 0;
}

int main(int argc, char **argv) {
    int fd = open(argv[1], O_RDONLY); struct stat sb; fstat(fd, &sb);
    const uint8_t *file = mmap(NULL, sb.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    const struct mach_header_64 *mh = (const struct mach_header_64 *)file;
    uint64_t lo = UINT64_MAX, hi = 0;
    const uint8_t *lc = file + sizeof *mh;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
        if (sg->cmd == LC_SEGMENT_64 && strncmp(sg->segname, "__PAGEZERO", 16)) {
            if (sg->vmaddr < lo) lo = sg->vmaddr;
            if (sg->vmaddr + sg->vmsize > hi) hi = sg->vmaddr + sg->vmsize;
        }
        lc += sg->cmdsize;
    }
    uint8_t *mem = mmap(NULL, hi - lo, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    lc = file + sizeof *mh;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
        if (sg->cmd == LC_SEGMENT_64 && strncmp(sg->segname, "__PAGEZERO", 16) && sg->filesize)
            memcpy(mem + (sg->vmaddr - lo), file + sg->fileoff, sg->filesize);
        lc += sg->cmdsize;
    }
    intptr_t slide = (intptr_t)mem - (intptr_t)lo;
    MXImage im;
    if (!mxImageInit(&im, mem, slide)) { puts("image: no function starts"); return 1; }
    printf("function starts: %u\n", im.nstarts);
    if (argc > 3 && !strcmp(argv[2], "--name")) { // any other binary (AudioToolbox...): look up the given strings
        for (int i = 3; i < argc; i++) {
            void *p = mxFindByName(&im, argv[i]);
            printf("%-60.60s 0x%llx\n", argv[i], p ? (unsigned long long)((uintptr_t)p - slide) : 0ULL);
        }
        return 0;
    }
    const char *byName[] = {"CMSUtility_ShouldInterrupt", "cmsSetIsPlaying", "cmsUpdateAudioBehavior"};
    for (int i = 0; i < 3; i++) {
        void *p = mxFindByName(&im, byName[i]);
        printf("%-48s 0x%llx\n", byName[i], p ? (unsigned long long)((uintptr_t)p - slide) : 0ULL);
    }
    const char *keys[] = {"QuietVolume", "VolumeChangeDuration", "InterruptedDueToAppSuspension", "AirPlayVideoWillBeInterrupted"};
    uintptr_t addrs[4];
    for (int i = 0; i < 4; i++) {
        char a[128], b[128];
        snprintf(a, sizeof a, "_k%sSession%s%s", "CM", i == 3 ? "Notification_" : "InterruptionInfoKey_", keys[i]);
        snprintf(b, sizeof b, "_k%sSession%s%s", "MX", i == 3 ? "Notification_" : "InterruptionInfoKey_", keys[i]);
        uint64_t v = symAddr(file, a); if (!v) v = symAddr(file, b);
        addrs[i] = v ? (uintptr_t)(v + slide) : 0;
    }
    void *post = mxFindByRefs(&im, addrs, 4);
    printf("%-48s 0x%llx\n", "CMSUtility_PostInterruptionCommandNotification", post ? (unsigned long long)((uintptr_t)post - slide) : 0ULL);
    if (argc > 3) {
        const char *getters[] = {"CMSUtility_GetDisplayID", "CMSUtility_GetClientPID", "CMSUtility_GetAudioCategory",
                                 "CMSUtility_GetClientName", "CMSUtility_GetIsPlaying", "CMSUtility_SessionMixesWithOthers"};
        uint64_t out[6];
        bool ok = mxLocalSymbols(argv[2], strtoull(argv[3], NULL, 0), getters, 6, out);
        printf("local symbols %s\n", ok ? "read" : "FAILED");
        for (int i = 0; i < 6; i++) printf("%-48s 0x%llx\n", getters[i], (unsigned long long)out[i]);
    }
    return 0;
}
