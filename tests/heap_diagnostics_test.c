#include "FNVGuestMemory.h"
#include "../upstream/recomp/host/gheap.c"
#include <assert.h>
#include "no_core.h"
uint8_t *MEM;
int main(int argc,char **argv){
    fnv_test_disable_core_dumps();
    assert(argc==2);MEM=fnv_reserve_guest();assert(MEM!=MAP_FAILED);
    uint32_t q=gmalloc(40);
    if(!strcmp(argv[1],"tail")){MEM[q+40]=0;gfree(q);}
    else if(!strcmp(argv[1],"header")){P32(q-HDR,99);gsize(q);}
    else if(!strcmp(argv[1],"class")){P32(q-HDR+4,99);gfree(q);}
    else if(!strcmp(argv[1],"double-free")){gfree(q);gfree(q);}
    else if(!strcmp(argv[1],"unowned")){gfree(0xfffffff0);}
    else if(!strcmp(argv[1],"bad-free-list")){gfree(q);freelist[cls(40+HDR)]=0xffffff00;gmalloc(40);}
    else if(!strcmp(argv[1],"live-free-list")){freelist[cls(40+HDR)]=q-HDR;gmalloc(40);}
    else if(!strcmp(argv[1],"valid")){
        uint32_t original=q;memset(MEM+q,0x5a,40);assert(gsize(q)==40);
        q=grealloc(q,44);assert(q==original&&gsize(q)==44);
        for(unsigned i=0;i<40;i++)assert(MEM[q+i]==0x5a);
        q=grealloc(q,12);assert(q==original&&gsize(q)==12);gfree(q);
        for(unsigned i=0;i<10000;i++){q=gmalloc(40);memset(MEM+q,0x5a,40);gfree(q);}
        q=gmalloc(9<<20);memset(MEM+q,0x5a,9<<20);gfree(q);q=gmalloc(9<<20);gfree(q);
        void *r1=gheap_reserve_host_aligned(16u<<20,16u<<20);
        assert(r1 && (((uintptr_t)r1 & ((16u<<20)-1))==0));
        uintptr_t off1=(uintptr_t)r1-(uintptr_t)MEM;
        assert(off1>=HEAP_LO && off1+(16u<<20)<=HEAP_HI);
        memset(r1,0x3c,4096);
        void *r2=gheap_reserve_host_aligned(32u<<20,32u<<20);
        assert(r2 && (((uintptr_t)r2 & ((32u<<20)-1))==0));
        uintptr_t off2=(uintptr_t)r2-(uintptr_t)MEM;
        assert(off2>=HEAP_LO && off2+(32u<<20)<=off1);
        assert(!gheap_reserve_fixed((uint32_t)off2,(uint32_t)(off2+0x10000)));
        puts("PASS: checked allocation/reallocation/reuse, unchanged addresses and capacities");return 0;
    }else if(!strcmp(argv[1],"uninit")){
        // gmalloc_uninit(): same blocks, same sizes, but the caller must not rely on zeroed bytes
        // for recycled blocks. Freshly bumped blocks still come from zero-filled anonymous pages.
        uint32_t fresh=gmalloc_uninit(64);assert(fresh);
        for(unsigned i=0;i<64;i++)assert(MEM[fresh+i]==0);
        memset(MEM+fresh,0x5a,64);gfree(fresh);
        uint32_t again=gmalloc_uninit(64);assert(again==fresh);
        for(unsigned i=0;i<64;i++)assert(MEM[again+i]==0x5a);   // recycled, deliberately not cleared
        assert(gsize(again)==64);
        gfree(again);
        uint32_t z=gmalloc(64);assert(z==again);
        for(unsigned i=0;i<64;i++)assert(MEM[z+i]==0);          // gmalloc() still zeroes recycled blocks
        memset(MEM+z,0x5a,64);assert(gsize(z)==64);
        uint32_t grown=grealloc(z,128);assert(grown);assert(gsize(grown)==128);
        for(unsigned i=0;i<64;i++)assert(MEM[grown+i]==0x5a);
        gfree(grown);
        uint32_t huge=gmalloc_uninit(9<<20);assert(huge);memset(MEM+huge,0x5a,9<<20);gfree(huge);
        uint32_t huge2=gmalloc_uninit(9<<20);assert(huge2==huge);assert(MEM[huge2]=='Z');gfree(huge2);
        puts("PASS: gmalloc_uninit leaves recycled bytes alone, gmalloc still zeroes");return 0;
    }else return 2;
    fputs("Expected heap corruption was not stopped\n",stderr);return 1;
}
