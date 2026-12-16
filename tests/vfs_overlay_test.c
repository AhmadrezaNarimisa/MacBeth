// Stage 1 of the native mod manager: the Data/ overlay, merged find listings, virtual plugin
// load-order timestamps, write redirection into overwrite/ and Archive Invalidation timestamps.
// Exercised through the real Win32 file shims on a real host filesystem.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "shims.h"

uint8_t *MEM;
_Thread_local uint32_t host_last_error;
extern const ShimTable file_shims;

static void *objects[64];
static int types[64];
uint32_t handle_new(int type, void *object) { for (int i = 1; i < 64; i++) if (!objects[i]) { objects[i] = object; types[i] = type; return (uint32_t)i; } abort(); }
void *handle_get(uint32_t h, int type) { return h < 64 && types[h] == type ? objects[h] : NULL; }
int handle_type(uint32_t h) { return h < 64 ? types[h] : 0; }
void *handle_get_ref(uint32_t h, int type, void (*ref)(void *)) { void *o = handle_get(h, type); if (o) ref(o); return o; }
void handle_close(uint32_t h) { if (h < 64 && objects[h]) { if (types[h] == H_FILE) file_close_obj(objects[h]); objects[h] = NULL; types[h] = 0; } }

static uint32_t call(const char *name, const uint32_t *args, int count) {
    CPU c = {0};
    SETREG(&c, R_ESP, 0x1000);
    P32(0x1000, 0xabc);
    for (int i = 0; i < count; i++) P32(0x1004 + 4 * i, args[i]);
    for (int i = 0; i < file_shims.count; i++)
        if (!strcmp(file_shims.list[i].name, name)) { file_shims.list[i].fn(&c); return REG(&c, R_EAX); }
    abort();
}
static uint32_t str(const char *s) {
    static uint32_t at = 0x10000;
    uint32_t p = at;
    strcpy((char *)MEM + p, s);
    at += (uint32_t)strlen(s) + 1;
    if (at > 0x30000) abort();                 // string arena stays clear of the output areas
    return p;
}
static uint32_t wide(const char *s) {
    static uint32_t at = 0x30000;
    uint32_t p = at;
    do { uint16_t w = (uint8_t)*s; memcpy(MEM + at, &w, 2); at += 2; } while (*s++);
    return p;
}

enum { OUT_FIND = 0x40000, OUT_INFO = 0x60000, OUT_TIME = 0x62000, OUT_TEXT = 0x64000, OUT_COUNT = 0x63000 };

static int failed;
static void check(const char *name, int good) { printf("%s: %s\n", good ? "PASS" : "FAIL", name); failed += !good; }

static const char *root;
static uint64_t ft_of(long long unix_t) { return ((uint64_t)unix_t + 11644473600ull) * 10000000ull; }
#define PLUGIN_EPOCH 1577836800ll
#define LOOSE_EPOCH  1735689600ll

static void mkdir_p(const char *rel) {
    char p[1400];
    snprintf(p, sizeof p, "%s/%s", root, rel);
    for (char *q = p + strlen(root) + 1; *q; q++) if (*q == '/') { *q = 0; mkdir(p, 0755); *q = '/'; }
    mkdir(p, 0755);
}
static void put_file(const char *rel, const char *text, long long mtime) {
    char p[1400];
    snprintf(p, sizeof p, "%s/%s", root, rel);
    const char *slash = strrchr(rel, '/');
    if (slash) { char dir[1400]; size_t n = (size_t)(slash - rel); memcpy(dir, rel, n); dir[n] = 0; mkdir_p(dir); }
    FILE *f = fopen(p, "wb");
    if (!f) { fprintf(stderr, "cannot create %s: %s\n", p, strerror(errno)); exit(2); }
    fputs(text, f);
    fclose(f);
    struct timespec ts[2];
    ts[0].tv_sec = (time_t)mtime; ts[0].tv_nsec = 0;
    ts[1] = ts[0];
    utimensat(AT_FDCWD, p, ts, 0);
}
static int host_exists(const char *rel) {
    char p[1400];
    snprintf(p, sizeof p, "%s/%s", root, rel);
    struct stat st;
    return stat(p, &st) == 0;
}
static int host_text(const char *rel, char *out, size_t n) {
    char p[1400];
    snprintf(p, sizeof p, "%s/%s", root, rel);
    FILE *f = fopen(p, "rb");
    if (!f) return 0;
    size_t got = fread(out, 1, n - 1, f);
    fclose(f);
    out[got] = 0;
    return 1;
}
static int starts_with(const char *s, const char *prefix) { return !strncmp(s, prefix, strlen(prefix)); }
static int ends_with_ci(const char *s, const char *suffix) {
    size_t l = strlen(s), m = strlen(suffix);
    return l >= m && !strcasecmp(s + l - m, suffix);
}
static uint32_t read_count(void) { uint32_t v; memcpy(&v, MEM + OUT_COUNT, 4); return v; }
static uint64_t ft_from(uint32_t base) { uint64_t v; memcpy(&v, MEM + base, 8); return v; }

static uint32_t open_read(const char *win) {
    return call("CreateFileA", (uint32_t[]){str(win), 0x80000000u, 0, 0, 3, 0, 0}, 7);
}
// Read a file through the real CreateFileA/ReadFile shims.
static int read_via_shim(const char *win, char *out, size_t n) {
    uint32_t h = open_read(win);
    if (h == 0xffffffffu) return 0;
    int ok = call("ReadFile", (uint32_t[]){h, OUT_TEXT, (uint32_t)(n - 1), OUT_COUNT, 0}, 5) != 0;
    uint32_t got = ok ? read_count() : 0;
    handle_close(h);
    if (!ok || got >= n) return 0;
    memcpy(out, MEM + OUT_TEXT, got);
    out[got] = 0;
    return 1;
}
static uint64_t handle_filetime(const char *win) {
    uint32_t h = open_read(win);
    uint64_t ft = 0;
    if (h == 0xffffffffu) return 0;
    if (call("GetFileTime", (uint32_t[]){h, 0, 0, OUT_TIME}, 4)) ft = ft_from(OUT_TIME);
    handle_close(h);
    return ft;
}

typedef struct { char name[64]; uint64_t ft; } Ent;
static int list_dir(const char *pattern, Ent *ents, int max) {
    uint32_t h = call("FindFirstFileA", (uint32_t[]){str(pattern), OUT_FIND}, 2);
    int n = 0;
    if (h == 0xffffffffu) return -1;
    for (;;) {
        if (n < max) {
            snprintf(ents[n].name, sizeof ents[n].name, "%s", (char *)MEM + OUT_FIND + 44);
            ents[n].ft = ft_from(OUT_FIND + 4);
            n++;
        }
        if (!call("FindNextFileA", (uint32_t[]){h, OUT_FIND}, 2)) break;
    }
    call("FindClose", (uint32_t[]){h}, 1);
    return n;
}
static int find_ent(const Ent *ents, int n, const char *name) {
    for (int i = 0; i < n; i++) if (!strcasecmp(ents[i].name, name)) return i;
    return -1;
}
static const char *ent_name(const Ent *ents, int n, const char *name) {
    int i = find_ent(ents, n, name);
    return i < 0 ? "" : ents[i].name;
}

// ---- a) layer priority, case-insensitive resolution, base fallback ---------------------------
// The host filesystem may itself be case-insensitive (default APFS), so resolved paths are
// compared case-insensitively; the layer a path came from and the file contents are unambiguous.
static void test_priority(void) {
    char p[1024], text[64];
    char mod1[1024], mod2[1024];
    snprintf(mod1, sizeof mod1, "%s/mods/mod1", root);
    snprintf(mod2, sizeof mod2, "%s/mods/mod2", root);
    char mod1_slash[1100], mod2_slash[1100];
    snprintf(mod1_slash, sizeof mod1_slash, "%s/", mod1);
    snprintf(mod2_slash, sizeof mod2_slash, "%s/", mod2);

    host_vfs_clear();
    host_vfs_add_mod_dir(mod1);
    host_vfs_add_mod_dir(mod2);                        // last added: highest priority
    host_path("Data\\Textures\\skin.dds", p, sizeof p);
    check("mod2/Textures/Skin.dds beats mod1", starts_with(p, mod2_slash));
    check("overlay returns mod2 content", read_via_shim("Data\\Textures\\skin.dds", text, sizeof text) && !strcmp(text, "mod2"));

    host_vfs_clear();
    host_vfs_add_mod_dir(mod2);
    host_vfs_add_mod_dir(mod1);                        // reordering flips the winner
    host_path("DATA/TEXTURES/SKIN.DDS", p, sizeof p);
    check("reordering flips the winner to mod1", starts_with(p, mod1_slash));
    check("reordered overlay returns mod1 content", read_via_shim("DATA/TEXTURES/SKIN.DDS", text, sizeof text) && !strcmp(text, "mod1"));

    host_vfs_clear();
    host_vfs_add_mod_dir(mod1);                        // disabling the other mod keeps resolution working
    host_path("C:\\Games\\FalloutNV\\Data\\Textures\\skin.dds", p, sizeof p);
    check("absolute Windows install path uses the mod", starts_with(p, mod1_slash));
    check("single-mod overlay content", read_via_shim("Data\\Textures\\skin.dds", text, sizeof text) && !strcmp(text, "mod1"));
    host_path("./Data/Textures/skin.dds", p, sizeof p);
    check("relative \"./Data/...\" path uses the overlay", starts_with(p, mod1_slash));

    // b) vanilla fallback for anything no layer provides
    host_vfs_add_mod_dir(mod2);
    host_path("Data\\vanilla.dds", p, sizeof p);
    check("base Data/ fallback for a vanilla-only file", ends_with_ci(p, "Data/vanilla.dds"));
    check("base fallback content", read_via_shim("Data\\vanilla.dds", text, sizeof text) && !strcmp(text, "base vanilla"));

    // Inactive overlay: exactly the pre-overlay resolver.
    host_vfs_clear();
    host_path("Data\\Textures\\skin.dds", p, sizeof p);
    check("inactive overlay resolves vanilla Data/", !strcasecmp(p, "Data/textures/skin.dds"));
    check("inactive overlay reads base content", read_via_shim("Data\\Textures\\skin.dds", text, sizeof text) && !strcmp(text, "base"));
    host_path("Data\\*.esp", p, sizeof p);
    check("wildcard path keeps its literal pattern", !strcasecmp(p, "Data/*.esp"));
    host_path("UserDocuments\\My Games\\FalloutNV\\Fallout.ini", p, sizeof p);
    check("non-Data paths leave the resolver untouched",
          ends_with_ci(p, "UserDocuments/My Games/FalloutNV/Fallout.ini"));

    // A vanilla Data/ write never escapes into a mod directory.
    host_vfs_add_mod_dir(mod1);
    host_vfs_set_overwrite_dir("");
    host_path_for_write("Data\\Config\\new.ini", p, sizeof p);
    check("without an overwrite dir writes stay in Data/", ends_with_ci(p, "Data/Config/new.ini"));
    host_vfs_clear();
}

// ---- c) merged, case-insensitively deduplicated directory listings ---------------------------
static void test_find_merge(void) {
    char mod1[1024], mod2[1024], overwrite[1024];
    snprintf(mod1, sizeof mod1, "%s/mods/mod1", root);
    snprintf(mod2, sizeof mod2, "%s/mods/mod2", root);
    snprintf(overwrite, sizeof overwrite, "%s/overwrite", root);
    host_vfs_clear();
    host_vfs_add_mod_dir(mod1);
    host_vfs_add_mod_dir(mod2);
    host_vfs_set_overwrite_dir(overwrite);

    Ent ents[64];
    int n = list_dir("Data\\*.esp", ents, 64);
    check("FindFirstFileA merges Data\\*.esp", n == 7);
    check("all seven unique plugins listed",
          n == 7 && find_ent(ents, n, "Vanilla.esp") >= 0 && find_ent(ents, n, "ModA.esp") >= 0 &&
          find_ent(ents, n, "ModB.esp") >= 0 && find_ent(ents, n, "Mod1Only.esp") >= 0 &&
          find_ent(ents, n, "Mod2Only.esp") >= 0 && find_ent(ents, n, "OverOnly.esp") >= 0 &&
          find_ent(ents, n, "Shared.esp") >= 0);
    check("case-insensitive dedup keeps the highest-priority spelling", !strcasecmp(ent_name(ents, n, "Shared.esp"), "SHARED.esp"));

    n = list_dir("Data\\textures\\*.dds", ents, 64);
    check("FindFirstFileA merges Data\\textures\\*.dds", n == 4);
    check("skin.dds deduplicated across three layers", n == 4 && find_ent(ents, n, "skin.dds") >= 0);
    check("dedup winner is mod2's spelling", !strcasecmp(ent_name(ents, n, "skin.dds"), "Skin.dds"));
    check("mod2-only, mod1-only and vanilla textures all listed",
          n == 4 && find_ent(ents, n, "mod2_only.dds") >= 0 && find_ent(ents, n, "mod1_only.dds") >= 0 &&
          find_ent(ents, n, "base_only.dds") >= 0);

    // FindFirstFileExW / FindNextFileW must merge identically and return UTF-16 names.
    uint32_t h = call("FindFirstFileExW", (uint32_t[]){wide("Data\\Textures\\*.dds"), 0, OUT_FIND, 0, 0, 0}, 6);
    check("FindFirstFileExW merges too", h != 0xffffffffu);
    if (h != 0xffffffffu) {
        int wide_ok = 1, count = 0;
        for (;;) {
            uint16_t ch;
            memcpy(&ch, MEM + OUT_FIND + 44, 2);
            if (!ch) wide_ok = 0;
            count++;
            if (!call("FindNextFileW", (uint32_t[]){h, OUT_FIND}, 2)) break;
        }
        check("FindNextFileW walks the merged snapshot with wide names", wide_ok && count == 4);
        call("FindClose", (uint32_t[]){h}, 1);
    }

    n = list_dir("Data\\Config\\*.ini", ents, 64);
    check("subdirectory with no mod files falls back to vanilla", n == 2);
    n = list_dir("UserDocuments\\My Games\\FalloutNV\\*.ini", ents, 64);
    check("non-Data listings never merge the overlay", n == 1 && !strcasecmp(ent_name(ents, n, "Fallout.ini"), "Fallout.ini"));
}

// ---- d) virtual plugin timestamps follow the load order --------------------------------------
static void test_plugin_times(void) {
    static const char *order[] = { "Base.esm", "ModB.esp", "ModA.esp" };
    static const char *names[] = { "Base.esm", "ModB.esp", "ModA.esp" };
    char mod1[1024], mod2[1024];
    snprintf(mod1, sizeof mod1, "%s/mods/mod1", root);
    snprintf(mod2, sizeof mod2, "%s/mods/mod2", root);
    host_vfs_clear();
    host_vfs_add_mod_dir(mod1);
    host_vfs_add_mod_dir(mod2);
    host_vfs_set_plugin_order(order, 3);

    Ent ents[64];
    int n = list_dir("dAtA\\*.eS*", ents, 64);
    int base = n > 0 ? find_ent(ents, n, "Base.esm") : -1;
    int b = n > 0 ? find_ent(ents, n, "ModB.esp") : -1;
    int a = n > 0 ? find_ent(ents, n, "ModA.esp") : -1;
    check("merged listing includes all three plugins", base >= 0 && b >= 0 && a >= 0);
    check("FindFirstFileA: Base.esm < ModB.esp", base >= 0 && b >= 0 && ents[base].ft < ents[b].ft);
    check("FindFirstFileA: ModB.esp < ModA.esp despite ModA's newer real mtime",
          b >= 0 && a >= 0 && ents[b].ft < ents[a].ft);
    check("FindFirstFileA: exact one-minute load-order slots",
          base >= 0 && b >= 0 && a >= 0 && ents[base].ft == ft_of(PLUGIN_EPOCH) &&
          ents[b].ft == ft_of(PLUGIN_EPOCH + 60) && ents[a].ft == ft_of(PLUGIN_EPOCH + 120));

    uint64_t attr_ft[3] = {0, 0, 0};
    for (int i = 0; i < 3; i++) {
        char win[256];
        snprintf(win, sizeof win, "Data\\%s", names[i]);
        if (call("GetFileAttributesExA", (uint32_t[]){str(win), 0, OUT_INFO}, 3)) attr_ft[i] = ft_from(OUT_INFO + 4);
    }
    check("GetFileAttributesExA honours the load order", attr_ft[0] && attr_ft[0] < attr_ft[1] && attr_ft[1] < attr_ft[2]);

    uint64_t hft[3] = {0, 0, 0};
    for (int i = 0; i < 3; i++) {
        char win[256];
        snprintf(win, sizeof win, "Data\\%s", names[i]);
        hft[i] = handle_filetime(win);
    }
    check("GetFileTime honours the load order", hft[0] && hft[0] < hft[1] && hft[1] < hft[2]);
    check("GetFileTime, GetFileAttributesExA and FindFirstFileA agree",
          hft[0] == attr_ft[0] && hft[1] == attr_ft[1] && hft[2] == attr_ft[2] &&
          base >= 0 && hft[0] == ents[base].ft);

    // Streaming (no mod layers) listings must virtualise exactly the same way.
    host_vfs_clear();
    host_vfs_set_plugin_order(order, 3);
    n = list_dir("Data\\*.esm", ents, 64);
    check("single-directory listing virtualises plugins too",
          n == 1 && ents[0].ft == ft_of(PLUGIN_EPOCH));
    n = list_dir("Data\\*.esp", ents, 64);
    int v = n > 0 ? find_ent(ents, n, "Vanilla.esp") : -1;
    check("a plugin outside the load order keeps its real mtime", v >= 0 && ents[v].ft == ft_of(2010));
    host_vfs_clear();
}

// ---- e) write redirection into overwrite/ ---------------------------------------------------
static void test_write_redirect(void) {
    char overwrite[1024], text[256];
    snprintf(overwrite, sizeof overwrite, "%s/overwrite", root);
    host_vfs_clear();
    host_vfs_set_overwrite_dir(overwrite);

    uint32_t h = call("CreateFileA", (uint32_t[]){str("Data\\Config\\test.ini"), 0x40000000u, 0, 0, 4, 0, 0}, 7);
    check("CreateFileA(GENERIC_WRITE) on Data/ succeeds", h != 0xffffffffu);
    if (h != 0xffffffffu) {
        const char *payload = "hello overlay";
        call("WriteFile", (uint32_t[]){h, str(payload), (uint32_t)strlen(payload), OUT_COUNT, 0}, 5);
        check("WriteFile wrote the payload", read_count() == strlen(payload));
        handle_close(h);
    }
    check("write landed in overwrite/Config/test.ini",
          host_text("overwrite/Config/test.ini", text, sizeof text) && !strcmp(text, "hello overlay"));
    check("vanilla Data/Config/test.ini untouched", !host_exists("Data/Config/test.ini"));
    check("host_path() reads the overwrite copy",
          read_via_shim("Data\\Config\\test.ini", text, sizeof text) && !strcmp(text, "hello overlay"));

    // Copy-on-write: an O_RDWR / OPEN_EXISTING edit of a vanilla file keeps the original bytes.
    h = call("CreateFileA", (uint32_t[]){str("Data\\Config\\base.ini"), 0xc0000000u, 0, 0, 3, 0, 0}, 7);
    check("CreateFileA(GENERIC_READ|WRITE) on an existing vanilla file succeeds", h != 0xffffffffu);
    if (h != 0xffffffffu) {
        int ok = call("ReadFile", (uint32_t[]){h, OUT_TEXT, 128, OUT_COUNT, 0}, 5) != 0;
        uint32_t got = ok ? read_count() : 0;
        char seen[129];
        if (got >= sizeof seen) got = 0;
        memcpy(seen, MEM + OUT_TEXT, got);
        seen[got] = 0;
        check("copy-on-write preserved the original contents", ok && strstr(seen, "Keep=1"));
        call("SetFilePointer", (uint32_t[]){h, 0, 0, 2 /*FILE_END*/}, 4);
        call("WriteFile", (uint32_t[]){h, str("Added=2\n"), 8, OUT_COUNT, 0}, 5);
        handle_close(h);
    }
    check("edit materialised in overwrite/Config/base.ini",
          host_text("overwrite/Config/base.ini", text, sizeof text) && strstr(text, "Added=2") && strstr(text, "Keep=1"));
    check("vanilla base.ini unchanged", host_text("Data/Config/base.ini", text, sizeof text) && !strstr(text, "Added=2"));

    // WritePrivateProfileStringA reads through the overlay and writes into overwrite/.
    uint32_t r = call("WritePrivateProfileStringA",
                      (uint32_t[]){str("General"), str("Fresh"), str("42"), str("Data\\Config\\prof.ini")}, 4);
    check("WritePrivateProfileStringA redirected into overwrite/", r == 1 && host_exists("overwrite/Config/prof.ini"));
    check("vanilla prof.ini untouched", host_text("Data/Config/prof.ini", text, sizeof text) && !strstr(text, "Fresh"));
    call("GetPrivateProfileStringA",
         (uint32_t[]){str("General"), str("Fresh"), str("none"), OUT_TEXT, 128, str("Data\\Config\\prof.ini")}, 6);
    check("GetPrivateProfileStringA sees the new overwrite value", !strcmp((char *)MEM + OUT_TEXT, "42"));
    call("GetPrivateProfileStringA",
         (uint32_t[]){str("General"), str("Old"), str("none"), OUT_TEXT, 128, str("Data\\Config\\prof.ini")}, 6);
    check("the overwrite copy inherited the vanilla keys", !strcmp((char *)MEM + OUT_TEXT, "1"));
    check("both keys present in overwrite/Config/prof.ini",
          host_text("overwrite/Config/prof.ini", text, sizeof text) && strstr(text, "Old=1") && strstr(text, "Fresh=42"));

    // Nothing outside Data/ is ever redirected.
    h = call("CreateFileA", (uint32_t[]){str("UserDocuments\\My Games\\FalloutNV\\notes.txt"), 0x40000000u, 0, 0, 4, 0, 0}, 7);
    check("writes outside Data/ keep the normal resolver",
          h != 0xffffffffu && host_exists("UserDocuments/My Games/FalloutNV/notes.txt"));
    if (h != 0xffffffffu) handle_close(h);
    check("nothing mirrored under overwrite/UserDocuments", !host_exists("overwrite/UserDocuments"));
    host_vfs_clear();
}

// ---- f) loose files outrank vanilla BSAs (Archive Invalidation) ------------------------------
static void test_loose_newer(void) {
    char mod1[1024], mod2[1024];
    snprintf(mod1, sizeof mod1, "%s/mods/mod1", root);
    snprintf(mod2, sizeof mod2, "%s/mods/mod2", root);
    host_vfs_clear();
    host_vfs_add_mod_dir(mod1);
    host_vfs_add_mod_dir(mod2);

    static const char *skin = "Data\\Textures\\skin.dds";
    uint64_t plain = handle_filetime(skin);
    check("without the flag a loose mod file keeps its real mtime", plain == ft_of(2010));

    host_vfs_set_loose_newer(1);
    uint64_t boosted = handle_filetime(skin);
    check("loose mod texture reports >= 2025-01-01", boosted >= ft_of(LOOSE_EPOCH));
    check("loose mod texture outranks every vanilla BSA", boosted > ft_of(2020));

    Ent ents[64];
    int n = list_dir("Data\\textures\\*.dds", ents, 64);
    int s = n > 0 ? find_ent(ents, n, "Skin.dds") : -1;
    check("FindFirstFileA applies the same boost", s >= 0 && ents[s].ft >= ft_of(LOOSE_EPOCH));
    int vanilla_only = n > 0 ? find_ent(ents, n, "base_only.dds") : -1;
    check("vanilla files are not boosted", vanilla_only >= 0 && ents[vanilla_only].ft == ft_of(2010));
    check("GetFileAttributesExA applies the same boost",
          call("GetFileAttributesExA", (uint32_t[]){str("Data\\Textures\\SKIN.DDS"), 0, OUT_INFO}, 3) &&
          ft_from(OUT_INFO + 4) >= ft_of(LOOSE_EPOCH));

    uint64_t bsa = 0;
    if (call("GetFileAttributesExA", (uint32_t[]){str("Data\\Fallout - Meshes.bsa"), 0, OUT_INFO}, 3)) bsa = ft_from(OUT_INFO + 4);
    check("archives themselves stay untouched", bsa == ft_of(2010));

    host_vfs_set_loose_newer(0);
    check("clearing the flag restores the real mtime", handle_filetime(skin) == ft_of(2010));
    host_vfs_clear();
}

// ---- g) MO2-style file hiding ("<name>.mohidden") -------------------------------------------
static void test_mohidden(void) {
    char mod1[1024], mod2[1024];
    snprintf(mod1, sizeof mod1, "%s/mods/mod1", root);
    snprintf(mod2, sizeof mod2, "%s/mods/mod2", root);
    // mod2 ships the highest-priority copy of Textures/Skin.dds; hide it by renaming on disk.
    char live[1400], hidden[1400];
    snprintf(live, sizeof live, "%s/Textures/Skin.dds", mod2);
    snprintf(hidden, sizeof hidden, "%s/Textures/Skin.dds.mohidden", mod2);
    int renamed = rename(live, hidden) == 0;
    check("fixture: mod2 texture renamed to .mohidden", renamed);

    host_vfs_clear();
    host_vfs_add_mod_dir(mod1);
    host_vfs_add_mod_dir(mod2);   // highest priority, but its copy is hidden

    char p[1024], text[64];
    char mod1_slash[1100];
    snprintf(mod1_slash, sizeof mod1_slash, "%s/", mod1);
    host_path("Data\\Textures\\Skin.dds", p, sizeof p);
    check(".mohidden file falls through to the next layer", starts_with(p, mod1_slash));
    check(".mohidden fallthrough reads mod1 content",
          read_via_shim("Data\\Textures\\Skin.dds", text, sizeof text) && !strcmp(text, "mod1"));

    Ent ents[64];
    int n = list_dir("Data\\Textures\\*", ents, 64);
    check("FindFirstFileA omits .mohidden entries", n >= 0 && find_ent(ents, n, "Skin.dds.mohidden") < 0);
    check("FindFirstFileA still lists the lower layer's Skin.dds",
          n > 0 && find_ent(ents, n, "Skin.dds") >= 0);

    // An explicit pattern for the hidden suffix keeps them reachable for tooling.
    n = list_dir("Data\\Textures\\*.mohidden", ents, 64);
    check("an explicit *.mohidden pattern lists hidden entries",
          n == 1 && !strcasecmp(ents[0].name, "Skin.dds.mohidden"));

    // Single-directory (no overlay) listings hide them too.
    host_vfs_clear();
    char stray[1400], stray_hidden[1400];
    snprintf(stray, sizeof stray, "%s/UserDocuments/My Games/FalloutNV/Saves/old.fos", root);
    snprintf(stray_hidden, sizeof stray_hidden,
             "%s/UserDocuments/My Games/FalloutNV/Saves/old.fos.mohidden", root);
    put_file("UserDocuments/My Games/FalloutNV/Saves/old.fos", "save", 2010);
    check("fixture: save renamed to .mohidden", rename(stray, stray_hidden) == 0);
    n = list_dir("UserDocuments\\My Games\\FalloutNV\\Saves\\*", ents, 64);
    // The streamed listing keeps the historical "." / ".." entries; the hidden file must be gone.
    check("single-directory listings omit .mohidden entries",
          n >= 1 && find_ent(ents, n, "old.fos.mohidden") < 0 && find_ent(ents, n, "save1.fos") >= 0);
    unlink(stray_hidden);

    rename(hidden, live);   // restore the fixture for the following tests
    host_vfs_clear();
}

// ---- h) optional per-profile saves & INI isolation --------------------------------------------
static void test_profile_isolation(void) {
    char p[1024], text[256];
    char savesRoot[1024], iniRoot[1024];
    snprintf(savesRoot, sizeof savesRoot, "%s/profile-saves", root);
    snprintf(iniRoot, sizeof iniRoot, "%s/profile-ini", root);

    // The manager always points FNV_USER_DIR at the game's user tree; pin it to the fixture here so
    // the redirect logic (which keys off paths below My Games/) is what is under test.
    char userDir[1200];
    snprintf(userDir, sizeof userDir, "%s/UserDocuments", root);
    setenv("FNV_USER_DIR", userDir, 1);
    host_vfs_clear();
    unsetenv("FNV_SAVES_DIR");
    unsetenv("FNV_PROFILE_INI_DIR");
    host_path("UserDocuments\\My Games\\Fallout3\\Saves\\Quick.fos", p, sizeof p);
    check("without FNV_SAVES_DIR saves stay in UserDocuments",
          ends_with_ci(p, "UserDocuments/My Games/Fallout3/Saves/Quick.fos"));

    setenv("FNV_SAVES_DIR", savesRoot, 1);
    host_path("UserDocuments\\My Games\\Fallout3\\Saves\\Quick.fos", p, sizeof p);
    char want[1400];
    snprintf(want, sizeof want, "%s/Quick.fos", savesRoot);
    check("FNV_SAVES_DIR redirects a save file", !strcmp(p, want));
    host_path("UserDocuments\\My Games\\Fallout3\\Saves", p, sizeof p);
    check("FNV_SAVES_DIR redirects the Saves directory itself", !strcmp(p, savesRoot));
    host_path("userdocuments/my games/fallout3/saves/sub/Deep.fos", p, sizeof p);
    snprintf(want, sizeof want, "%s/sub/Deep.fos", savesRoot);
    check("FNV_SAVES_DIR keeps the relative tail (case-insensitive match)", !strcmp(p, want));

    // Writes land inside the profile's Saves directory, leaving the shared user dir untouched.
    mkdir_p("profile-saves");
    uint32_t h = call("CreateFileA", (uint32_t[]){str("UserDocuments\\My Games\\Fallout3\\Saves\\New.fos"),
                                                  0x40000000u, 0, 0, 2, 0, 0}, 7);
    check("CreateFileA writes through FNV_SAVES_DIR", h != 0xffffffffu);
    if (h != 0xffffffffu) {
        const char *payload = "profile save";
        call("WriteFile", (uint32_t[]){h, str(payload), (uint32_t)strlen(payload), OUT_COUNT, 0}, 5);
        handle_close(h);
    }
    check("the save landed in FNV_SAVES_DIR",
          host_text("profile-saves/New.fos", text, sizeof text) && !strcmp(text, "profile save"));
    check("the shared UserDocuments tree stays untouched",
          !host_exists("UserDocuments/My Games/Fallout3/Saves/New.fos"));
    check("reads see the profile save",
          read_via_shim("UserDocuments\\My Games\\Fallout3\\Saves\\New.fos", text, sizeof text) &&
          !strcmp(text, "profile save"));
    check("GetFileAttributesA honours FNV_SAVES_DIR",
          call("GetFileAttributesA", (uint32_t[]){str("UserDocuments\\My Games\\Fallout3\\Saves\\New.fos")},
               1) != 0xffffffffu);
    Ent ents[32];
    int n = list_dir("UserDocuments\\My Games\\Fallout3\\Saves\\*", ents, 32);
    check("FindFirstFileA lists the profile's saves", n >= 1 && find_ent(ents, n, "New.fos") >= 0);

    unsetenv("FNV_SAVES_DIR");
    host_path("UserDocuments\\My Games\\Fallout3\\Saves\\Quick.fos", p, sizeof p);
    check("unsetting FNV_SAVES_DIR restores the normal path",
          ends_with_ci(p, "UserDocuments/My Games/Fallout3/Saves/Quick.fos"));

    // INI isolation is independent of the saves redirect.
    setenv("FNV_PROFILE_INI_DIR", iniRoot, 1);
    host_path("UserDocuments\\My Games\\Fallout3\\Fallout.ini", p, sizeof p);
    snprintf(want, sizeof want, "%s/Fallout.ini", iniRoot);
    check("FNV_PROFILE_INI_DIR redirects the main INI", !strcmp(p, want));
    host_path("UserDocuments\\My Games\\Fallout3\\FALLOUT.INI", p, sizeof p);
    snprintf(want, sizeof want, "%s/FALLOUT.INI", iniRoot);
    check("the INI redirect keeps the original spelling", !strcmp(p, want));
    host_path("UserDocuments\\My Games\\Fallout3\\notes.txt", p, sizeof p);
    check("non-INI files under My Games keep the normal path",
          ends_with_ci(p, "UserDocuments/My Games/Fallout3/notes.txt"));
    host_path("UserDocuments\\My Games\\Fallout3\\Saves\\Quick.fos", p, sizeof p);
    check("the INI redirect never touches saves",
          ends_with_ci(p, "UserDocuments/My Games/Fallout3/Saves/Quick.fos"));

    mkdir_p("profile-ini");
    uint32_t r = call("WritePrivateProfileStringA",
                      (uint32_t[]){str("General"), str("SStartingCell"), str("Goodsprings"),
                                   str("UserDocuments\\My Games\\Fallout3\\Fallout.ini")}, 4);
    check("WritePrivateProfileStringA writes into FNV_PROFILE_INI_DIR",
          r == 1 && host_exists("profile-ini/Fallout.ini"));
    check("the shared INI stays untouched",
          host_text("UserDocuments/My Games/FalloutNV/Fallout.ini", text, sizeof text) &&
          !strstr(text, "Goodsprings"));
    call("GetPrivateProfileStringA",
         (uint32_t[]){str("General"), str("SStartingCell"), str("none"), OUT_TEXT, 128,
                      str("UserDocuments\\My Games\\Fallout3\\Fallout.ini")}, 6);
    check("GetPrivateProfileStringA reads from FNV_PROFILE_INI_DIR",
          !strcmp((char *)MEM + OUT_TEXT, "Goodsprings"));

    unsetenv("FNV_PROFILE_INI_DIR");
    host_path("UserDocuments\\My Games\\Fallout3\\Fallout.ini", p, sizeof p);
    check("unsetting FNV_PROFILE_INI_DIR restores the normal path",
          ends_with_ci(p, "UserDocuments/My Games/Fallout3/Fallout.ini"));
    unsetenv("FNV_USER_DIR");
    host_vfs_clear();
}

// ---- i) many mod layers: the in-memory index ------------------------------------------------
typedef struct { int count; int dirs; } VfsListCount;
static void count_entry(const char *name, int is_dir, void *ctx) {
    (void)name;
    VfsListCount *c = ctx;
    c->count++;
    c->dirs += is_dir ? 1 : 0;
}
// 64 layers exercise the open-addressed index: priority overrides across layers, case-insensitive
// hits, directory merging across layers, cheap negative misses, and rebuild after invalidation.
static void test_many_layers(void) {
    enum { LAYERS = 64 };
    char p[1024], text[64];
    char dirs[LAYERS][1024], win[1400];

    // Each layer `i` ships Textures/Layer%02d.dds and LayerOver.dds (the shared override name);
    // layers 0..3 also ship Textures/Deep/Nested.dds so the merge spans several directories.
    for (int i = 0; i < LAYERS; i++) {
        char rel[256];
        snprintf(dirs[i], sizeof dirs[i], "%s/mods/layer%02d", root, i);
        snprintf(rel, sizeof rel, "mods/layer%02d/Textures/Layer%02d.dds", i, i);
        snprintf(win, sizeof win, "layer%02d", i);
        put_file(rel, win, 2010);
        snprintf(rel, sizeof rel, "mods/layer%02d/Textures/LayerOver.dds", i);
        snprintf(win, sizeof win, "over%02d", i);
        put_file(rel, win, 2010);
        if (i < 4) {
            snprintf(rel, sizeof rel, "mods/layer%02d/Textures/Deep/Nested.dds", i);
            snprintf(win, sizeof win, "nested%02d", i);
            put_file(rel, win, 2010);
        }
    }

    host_vfs_clear();
    for (int i = 0; i < LAYERS; i++) host_vfs_add_mod_dir(dirs[i]);   // layer63 = highest priority

    // Priority: the last added layer wins the shared name, resolved case-insensitively and
    // with any spelling of the separators/leading components.
    host_path("Data\\Textures\\LayerOver.dds", p, sizeof p);
    char want[1400];
    snprintf(want, sizeof want, "%s/Textures/", dirs[LAYERS - 1]);
    check("many layers: highest priority wins the shared name", starts_with(p, want));
    check("many layers: shared name reads the top layer",
          read_via_shim("Data\\Textures\\LayerOver.dds", text, sizeof text) &&
          !strcmp(text, "over63"));
    host_path("DATA/textures/LAYEROVER.DDS", p, sizeof p);
    check("many layers: case-insensitive hit on the indexed path", starts_with(p, want));
    host_path("./Data//Textures//layerover.dds", p, sizeof p);
    check("many layers: \"./\" and doubled separators normalise", starts_with(p, want));

    // Every layer's own file is reachable (no truncation at depth or table growth).
    int found = 1;
    for (int i = 0; i < LAYERS; i++) {
        char w[256], t[64];
        snprintf(w, sizeof w, "Data\\Textures\\Layer%02d.dds", i);
        snprintf(t, sizeof t, "layer%02d", i);
        if (!read_via_shim(w, text, sizeof text) || strcmp(text, t)) { found = 0; break; }
    }
    check("many layers: every layer's own file resolves", found);

    // Negative misses fall straight through to vanilla Data/ (and to nothing when vanilla lacks it).
    host_path("Data\\Textures\\NotInAnyLayer.dds", p, sizeof p);
    check("many layers: a miss falls through to vanilla Data/", ends_with_ci(p, "Data/Textures/NotInAnyLayer.dds"));
    host_path("Data\\Textures\\Textures\\skin.dds", p, sizeof p);
    check("many layers: a deep miss keeps the constructed path",
          ends_with_ci(p, "Data/Textures/Textures/skin.dds"));

    // Directory merge across all 64 layers, twice deduplicated (LayerOver.dds) and with vanilla.
    Ent ents[256];
    int n = list_dir("Data\\Textures\\*.dds", ents, 256);
    check("many layers: FindFirstFileA merges every layer", n == LAYERS + 3);
    check("many layers: merged listing keeps the top layer's shared spelling",
          n > 0 && find_ent(ents, n, "LayerOver.dds") >= 0);
    check("many layers: merged listing includes the first and last layer",
          n > 0 && find_ent(ents, n, "Layer00.dds") >= 0 && find_ent(ents, n, "Layer63.dds") >= 0);

    VfsListCount list = {0};
    host_vfs_list_dir("Textures", count_entry, &list);
    check("many layers: host_vfs_list_dir sees the same entries", list.count == LAYERS + 4);   // + the Deep/ directory

    // Priority override on a deep path: layer 3 owns Nested.dds while layers 0..2 also ship it.
    host_path("Data\\Textures\\Deep\\Nested.dds", p, sizeof p);
    snprintf(want, sizeof want, "%s/Textures/Deep/", dirs[3]);
    check("many layers: deep override goes to the highest layer", starts_with(p, want));
    check("many layers: deep override reads the top layer",
          read_via_shim("Data\\Textures\\Deep\\Nested.dds", text, sizeof text) && !strcmp(text, "nested03"));
    n = list_dir("Data\\Textures\\Deep\\*.dds", ents, 64);
    check("many layers: deep listing dedups across layers", n == 1 && !strcasecmp(ent_name(ents, n, "Nested.dds"), "Nested.dds"));

    // Invalidation: host_vfs_add_mod_dir() must rebuild the index so a new layer takes over.
    char extra[1024];
    snprintf(extra, sizeof extra, "%s/mods/last", root);
    put_file("mods/last/Textures/LayerOver.dds", "last", 2010);
    host_vfs_add_mod_dir(extra);
    host_path("Data\\Textures\\LayerOver.dds", p, sizeof p);
    snprintf(want, sizeof want, "%s/Textures/", extra);
    check("many layers: adding a layer invalidates the index", starts_with(p, want));
    check("many layers: the new layer's content wins",
          read_via_shim("Data\\Textures\\LayerOver.dds", text, sizeof text) && !strcmp(text, "last"));
    n = list_dir("Data\\Textures\\*.dds", ents, 256);
    check("many layers: the new layer joins the merge", n == LAYERS + 3);

    // Invalidation: host_vfs_clear() must drop the index (fall back to the vanilla-only path).
    host_vfs_clear();
    host_path("Data\\Textures\\LayerOver.dds", p, sizeof p);
    check("many layers: host_vfs_clear drops the index", ends_with_ci(p, "Data/Textures/LayerOver.dds"));

    // Far fewer layers again, then a lot of misses: no stale keys survive the rebuild.
    host_vfs_clear();
    host_vfs_add_mod_dir(dirs[0]);
    host_path("Data\\Textures\\Layer63.dds", p, sizeof p);
    check("many layers: keys from a disabled layer are gone", ends_with_ci(p, "Data/Textures/Layer63.dds"));
    host_path("Data\\Textures\\Layer00.dds", p, sizeof p);
    snprintf(want, sizeof want, "%s/Textures/", dirs[0]);
    check("many layers: the remaining layer still resolves", starts_with(p, want));

    // .mohidden still bypasses the index (it hides names, so a direct scan is required).
    char live[1400], hidden[1400];
    snprintf(live, sizeof live, "%s/Textures/Layer00.dds", dirs[0]);
    snprintf(hidden, sizeof hidden, "%s/Textures/Layer00.dds.mohidden", dirs[0]);
    check("many layers: fixture renames to .mohidden", rename(live, hidden) == 0);
    host_vfs_add_mod_dir(dirs[1]);
    host_path("Data\\Textures\\Layer00.dds", p, sizeof p);
    check("many layers: a hidden file is not indexed", ends_with_ci(p, "Data/Textures/Layer00.dds"));
    rename(hidden, live);

    host_vfs_clear();
}

static void test_fallout_custom_ini(void) {
    char udir[1400], pdir[1400];
    snprintf(udir, sizeof udir, "%s/UserDocuments", root);
    snprintf(pdir, sizeof pdir, "%s/profile_custom_ini", root);
    put_file("profile_custom_ini/FALLOUT.INI",
             "[General]\nSCharGenQuest=00102037\nSBaseOnly=from_fallout_ini\n"
             "[BackgroundLoad]\nbBackgroundLoadLipFiles=0\n",
             2010);
    put_file("profile_custom_ini/FalloutPrefs.ini",
             "[Display]\niSize W=1280\niSize H=720\n",
             2010);
    put_file("profile_custom_ini/FalloutCustom.ini",
             "[General]\nSCharGenQuest=001FFFF8\n"
             "[BackgroundLoad]\nbBackgroundLoadLipFiles=1\n"
             "[Display]\niSize W=1920\n",
             2010);
    setenv("FNV_USER_DIR", udir, 1);
    setenv("FNV_PROFILE_INI_DIR", pdir, 1);

    const char *ini_win = "UserDocuments\\My Games\\FalloutNV\\FALLOUT.INI";
    const char *prefs_win = "UserDocuments\\My Games\\FalloutNV\\FalloutPrefs.ini";

    // Overridden string in FALLOUT.INI comes from FalloutCustom.ini
    uint32_t a1[6] = {str("General"), str("SCharGenQuest"), str("def"), OUT_TEXT, 256, str(ini_win)};
    call("GetPrivateProfileStringA", a1, 6);
    check("FalloutCustom.ini overrides FALLOUT.INI string", !strcmp((char *)MEM + OUT_TEXT, "001FFFF8"));

    // Overridden int in FALLOUT.INI comes from FalloutCustom.ini
    uint32_t a2[4] = {str("BackgroundLoad"), str("bBackgroundLoadLipFiles"), 0, str(ini_win)};
    check("FalloutCustom.ini overrides FALLOUT.INI int", call("GetPrivateProfileIntA", a2, 4) == 1);

    // Key absent from FalloutCustom.ini falls back to FALLOUT.INI
    uint32_t a3[6] = {str("General"), str("SBaseOnly"), str("def"), OUT_TEXT, 256, str(ini_win)};
    call("GetPrivateProfileStringA", a3, 6);
    check("FALLOUT.INI fallback when absent from FalloutCustom.ini",
          !strcmp((char *)MEM + OUT_TEXT, "from_fallout_ini"));

    // Overridden key in FalloutPrefs.ini comes from FalloutCustom.ini; absent key falls back
    uint32_t a4[4] = {str("Display"), str("iSize W"), 0, str(prefs_win)};
    check("FalloutCustom.ini overrides FalloutPrefs.ini int", call("GetPrivateProfileIntA", a4, 4) == 1920);
    uint32_t a5[4] = {str("Display"), str("iSize H"), 0, str(prefs_win)};
    check("FalloutPrefs.ini fallback when absent from FalloutCustom.ini",
          call("GetPrivateProfileIntA", a5, 4) == 720);

    // WritePrivateProfileStringA writes to FALLOUT.INI without clobbering FalloutCustom.ini
    uint32_t w1[4] = {str("General"), str("SBaseOnly"), str("updated_base"), str(ini_win)};
    check("WritePrivateProfileStringA succeeds on FALLOUT.INI", call("WritePrivateProfileStringA", w1, 4) != 0);
    uint32_t a6[6] = {str("General"), str("SBaseOnly"), str("def"), OUT_TEXT, 256, str(ini_win)};
    call("GetPrivateProfileStringA", a6, 6);
    check("WritePrivateProfileStringA updated FALLOUT.INI", !strcmp((char *)MEM + OUT_TEXT, "updated_base"));
    uint32_t a7[6] = {str("General"), str("SCharGenQuest"), str("def"), OUT_TEXT, 256, str(ini_win)};
    call("GetPrivateProfileStringA", a7, 6);
    check("FalloutCustom.ini still intact after FALLOUT.INI write", !strcmp((char *)MEM + OUT_TEXT, "001FFFF8"));

    unsetenv("FNV_PROFILE_INI_DIR");
    unsetenv("FNV_USER_DIR");
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    root = argv[1];
    if (chdir(root)) return 2;
    setenv("FNV_ROOT", root, 1);
    unsetenv("FNV_USER_DIR");
    unsetenv("SKYRIM_ROOT");
    unsetenv("SKYRIM_USER_DIR");
    unsetenv("FNV_SAVES_DIR");
    unsetenv("FNV_PROFILE_INI_DIR");
    MEM = calloc(1, 1 << 21);
    if (!MEM) return 2;

    static const struct { const char *rel; const char *text; long long mtime; } files[] = {
        {"Data/textures/skin.dds", "base", 2010},
        {"Data/textures/base_only.dds", "base", 2010},
        {"Data/vanilla.dds", "base vanilla", 2010},
        {"Data/Vanilla.esp", "vanilla", 2010},
        {"Data/Shared.esp", "base shared", 2010},
        {"Data/Base.esm", "base master", 2010},
        {"Data/ModA.esp", "mod a", 1420070400},              // newest on disk, but last in the load order
        {"Data/ModB.esp", "mod b", 1293840000},
        {"Data/Fallout - Meshes.bsa", "archive", 2010},
        {"Data/Config/base.ini", "[General]\nKeep=1\n", 2010},
        {"Data/Config/prof.ini", "[General]\nOld=1\n", 2010},
        {"mods/mod1/textures/skin.dds", "mod1", 2010},
        {"mods/mod1/textures/mod1_only.dds", "mod1", 2010},
        {"mods/mod1/Mod1Only.esp", "mod1", 2010},
        {"mods/mod1/Shared.esp", "mod1 shared", 2010},
        {"mods/mod2/Textures/Skin.dds", "mod2", 2010},
        {"mods/mod2/Textures/mod2_only.dds", "mod2", 2010},
        {"mods/mod2/Mod2Only.esp", "mod2", 2010},
        {"mods/mod2/shared.esp", "mod2 shared", 2010},
        {"overwrite/OverOnly.esp", "overwrite", 2010},
        {"overwrite/SHARED.esp", "overwrite shared", 2010},
        {"UserDocuments/My Games/FalloutNV/Saves/save1.fos", "save", 2010},
        {"UserDocuments/My Games/FalloutNV/Fallout.ini", "[General]\nSStartingCell=\n", 2010},
    };
    for (size_t i = 0; i < sizeof files / sizeof *files; i++) put_file(files[i].rel, files[i].text, files[i].mtime);

    test_priority();
    test_find_merge();
    test_plugin_times();
    test_write_redirect();
    test_loose_newer();
    test_mohidden();
    test_profile_isolation();
    test_many_layers();
    test_fallout_custom_ini();

    host_vfs_clear();
    free(MEM);
    return failed ? 1 : 0;
}
