// Files, directories, find-first/next, attributes and INI profile functions.
// Windows paths map onto the host: '\' -> '/', a drive letter or the game's install path maps to
// FNV_ROOT / SKYRIM_ROOT (default: the current directory, which holds Data/ and the INIs).
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>
#include "shims.h"

__attribute__((weak)) const char *host_game_dir(void) { return "FalloutNV"; }
static const char *game_dir_name(void) { return host_game_dir(); }
void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) __attribute__((weak));
void host_queue_io_apc(uint32_t fn, uint32_t err, uint32_t nbytes, uint32_t ov) { (void)fn; (void)err; (void)nbytes; (void)ov; }

static void a2w_write(uint32_t dst, const char *s, size_t max_chars) {
    size_t i = 0;
    for (; i + 1 < max_chars && s[i]; i++) {
        uint16_t ch = (uint8_t)s[i];
        memcpy(MEM + dst + 2 * i, &ch, 2);
    }
    if (max_chars) { uint16_t z = 0; memcpy(MEM + dst + 2 * i, &z, 2); }
}

static void existing_path_case(const char *path,char *out,size_t n) {
    // lstat(): a symlink inside a mod directory resolves to whatever it points at, while the path
    // itself still counts as present for the case-correction walk.
    if (!n) return;
    struct stat st;
    if (!lstat(path,&st)) { snprintf(out,n,"%s",path); return; }
    char result[1024]="",part[1024],candidate[1024];
    const char *p=path;
    if (*p=='/') { strcpy(result,"/"); p++; }
    while (*p) {
        while (*p=='/') p++;
        if (!*p) break;
        const char *end=strchr(p,'/');size_t length=end?(size_t)(end-p):strlen(p);
        if (length>=sizeof part) break;
        memcpy(part,p,length);part[length]=0;
        size_t used=strlen(result);const char *slash=used&&result[used-1]!='/'?"/":"";
        snprintf(candidate,sizeof candidate,"%s%s%s",result,slash,part);
        if (lstat(candidate,&st)) {
            DIR *directory=opendir(result[0]?result:".");
            if (!directory) {
                // The parent directory does not exist, so nothing below it can exist either:
                // append the remaining components verbatim instead of probing every prefix.
                char tail[1024]; int ok=1; size_t k=0;
                const char *r=p;
                while (*r) {
                    while (*r=='/') r++;
                    if (!*r) break;
                    const char *e=strchr(r,'/');size_t len=e?(size_t)(e-r):strlen(r);
                    if (len>=sizeof part) { ok=0; break; }
                    if (k && k+1<sizeof tail) tail[k++]='/'; else if (k) { ok=0; break; }
                    if (k+len>=sizeof tail) { ok=0; break; }
                    memcpy(tail+k,r,len); k+=len;
                    r=e?e+1:r+len;
                }
                if (ok) {
                    tail[k]=0;
                    snprintf(out,n,"%s%s%s",result,slash,tail);
                    return;
                }
            } else {
                struct dirent *entry;
                while ((entry=readdir(directory))) if (!strcasecmp(entry->d_name,part)) {
                    snprintf(part,sizeof part,"%s",entry->d_name);break;
                }
                closedir(directory);
            }
        }
        snprintf(candidate,sizeof candidate,"%s%s%s",result,slash,part);
        snprintf(result,sizeof result,"%s",candidate);
        p=end?end+1:p+length;
    }
    snprintf(out,n,"%s",result);
}

// ---- native mod manager, stage 1: a VFS overlay over Data/ --------------------------------------
// Loose files in the mod directories and in the manager's overwrite directory shadow vanilla Data/,
// directory listings merge the layers by priority, writes under Data/ are redirected into overwrite/
// (so the vanilla install stays untouched), and plugin timestamps follow the load order so Archive
// Invalidation sees the ordering it expects. Everything here is published before the game starts;
// the lock only ever serialises that setup, it never guards the game's own steady-state I/O.
enum { VFS_MAX_MODS = 512, VFS_MAX_PLUGINS = 512, VFS_PATH_MAX = 1024, VFS_NAME_MAX = 260 };
#define VFS_PLUGIN_EPOCH 1577836800ll    // 2020-01-01T00:00:00Z; one load-order slot = one minute
#define VFS_LOOSE_EPOCH  1735689600ll    // 2025-01-01T00:00:00Z; loose mod files outrank vanilla BSAs

static pthread_rwlock_t g_vfs_lock = PTHREAD_RWLOCK_INITIALIZER;
static char g_vfs_mods[VFS_MAX_MODS][VFS_PATH_MAX];        // ascending priority: the last wins
static int g_vfs_mod_count;
static char g_vfs_overwrite[VFS_PATH_MAX];                 // write target, highest-priority layer
static char g_vfs_plugins[VFS_MAX_PLUGINS][VFS_NAME_MAX];  // ordered plugin basenames
static int g_vfs_plugin_count;
static int g_vfs_loose_newer;

static uint64_t unix_to_ft(time_t t) { return ((uint64_t)t + 11644473600ull) * 10000000ull; }
static int vfs_active(void) { return g_vfs_mod_count > 0 || g_vfs_overwrite[0] != 0; }
static void vfs_store_dir(char *dst, size_t n, const char *src) {
    snprintf(dst, n, "%s", src ? src : "");
    for (size_t l = strlen(dst); l > 1 && (dst[l - 1] == '/' || dst[l - 1] == '\\'); l--) dst[l - 1] = 0;
}
static int ends_with_ci(const char *s, const char *suffix) {
    size_t l = strlen(s), m = strlen(suffix);
    return l >= m && !strcasecmp(s + l - m, suffix);
}
// MO2-style file hiding: a file renamed to "<name>.mohidden" is invisible to the game. Directory
// enumerations skip those names (unless the search pattern asks for them explicitly), and a lookup
// for "<name>" naturally misses the renamed file and falls through to the next layer.
static int is_mohidden_name(const char *name) {
    if (!name) return 0;
    size_t l = strlen(name);
    return l >= 9 && !strcasecmp(name + l - 9, ".mohidden");
}
// ---- in-memory mod-layer index -----------------------------------------------------------------
// Every Data/-relative path the read-only mod layers provide is folded into two open-addressed tables
// once, on the first lookup after a change: a file table keyed by the ASCII-lowercased relative path and
// a directory table keyed by the lowercased parent path, holding the merged unique children. A lookup
// then costs zero syscalls on a hit and zero syscalls on a miss, instead of one lstat/opendir walk per
// layer per path component. Only the mods are indexed; overwrite/ stays a live directory because the
// game writes into it.
typedef struct { char *key; char *host_path; uint64_t hash; uint8_t is_dir; } VfsIdxFile;
typedef struct { char *name; char *host_path; uint8_t is_dir; } VfsIdxChild;
typedef struct { char *key; VfsIdxChild *children; int count, cap; } VfsIdxDir;

static VfsIdxFile *g_vfs_idx_files;
static size_t g_vfs_idx_file_count, g_vfs_idx_file_cap;
static VfsIdxDir *g_vfs_idx_dirs;
static size_t g_vfs_idx_dir_count, g_vfs_idx_dir_cap;
static int g_vfs_idx_ready;      // __atomic: 1 once the tables mirror g_vfs_mods[0..g_vfs_mod_count-1]

static uint64_t vfs_idx_hash(const char *s) {
    uint64_t h = 1469598103934665603ull;               // FNV-1a; keys are already folded to lowercase
    for (; *s; s++) { h ^= (uint8_t)*s; h *= 1099511628211ull; }
    return h;
}
static size_t vfs_idx_probe(uint64_t hash, size_t mask) { return (size_t)(hash ^ (hash >> 29)) & mask; }

// Normalise a Data/-relative path in place: no leading './' or '/', no trailing '/', '/' separators and
// ASCII-lowercase. Returns dst (always NUL-terminated).
static char *vfs_fold_rel(char *dst, size_t n, const char *src) {
    const char *r = src ? src : "";
    while (r[0] == '.' && r[1] == '/') r += 2;
    while (*r == '/' || *r == '\\') r++;
    size_t k = 0;
    for (; *r && k + 1 < n; r++) {
        char ch = *r == '\\' ? '/' : *r;
        if (ch == '/' && (k == 0 || dst[k - 1] == '/')) continue;   // collapse '//'
        dst[k++] = (char)tolower((unsigned char)ch);
    }
    while (k && dst[k - 1] == '/') k--;
    dst[k] = 0;
    return dst;
}

static void vfs_idx_free(void) {
    for (size_t i = 0; i < g_vfs_idx_file_cap; i++) { free(g_vfs_idx_files[i].key); free(g_vfs_idx_files[i].host_path); }
    free(g_vfs_idx_files); g_vfs_idx_files = NULL;
    g_vfs_idx_file_count = g_vfs_idx_file_cap = 0;
    for (size_t i = 0; i < g_vfs_idx_dir_cap; i++) {
        free(g_vfs_idx_dirs[i].key);
        for (int c = 0; c < g_vfs_idx_dirs[i].count; c++) {
            free(g_vfs_idx_dirs[i].children[c].name);
            free(g_vfs_idx_dirs[i].children[c].host_path);
        }
        free(g_vfs_idx_dirs[i].children);
    }
    free(g_vfs_idx_dirs); g_vfs_idx_dirs = NULL;
    g_vfs_idx_dir_count = g_vfs_idx_dir_cap = 0;
    __atomic_store_n(&g_vfs_idx_ready, 0, __ATOMIC_RELEASE);
}

// Grow + insert into the file table. Returns 1 when the key was new (so the caller also links it into
// its parent's child list), 0 when a higher-priority layer already provided it.
static int vfs_idx_file_insert(char *key, char *host_path, uint64_t hash, int is_dir) {
    if ((g_vfs_idx_file_count + 1) * 2 > g_vfs_idx_file_cap) {
        size_t cap = g_vfs_idx_file_cap ? g_vfs_idx_file_cap * 2 : 1024;
        VfsIdxFile *tab = calloc(cap, sizeof *tab);
        if (!tab) return 0;
        for (size_t i = 0; i < g_vfs_idx_file_cap; i++) {
            VfsIdxFile *e = &g_vfs_idx_files[i];
            if (!e->key) continue;
            size_t j = vfs_idx_probe(e->hash, cap - 1);
            while (tab[j].key) j = (j + 1) & (cap - 1);
            tab[j] = *e;
        }
        free(g_vfs_idx_files);
        g_vfs_idx_files = tab; g_vfs_idx_file_cap = cap;
    }
    size_t j = vfs_idx_probe(hash, g_vfs_idx_file_cap - 1);
    while (g_vfs_idx_files[j].key) {
        if (g_vfs_idx_files[j].hash == hash && !strcmp(g_vfs_idx_files[j].key, key)) return 0;
        j = (j + 1) & (g_vfs_idx_file_cap - 1);
    }
    g_vfs_idx_files[j].key = key;
    g_vfs_idx_files[j].host_path = host_path;
    g_vfs_idx_files[j].hash = hash;
    g_vfs_idx_files[j].is_dir = (uint8_t)(is_dir != 0);
    g_vfs_idx_file_count++;
    return 1;
}

static VfsIdxFile *vfs_idx_file_find(const char *key) {
    if (!g_vfs_idx_file_cap) return NULL;
    uint64_t hash = vfs_idx_hash(key);
    size_t j = vfs_idx_probe(hash, g_vfs_idx_file_cap - 1);
    while (g_vfs_idx_files[j].key) {
        if (g_vfs_idx_files[j].hash == hash && !strcmp(g_vfs_idx_files[j].key, key)) return &g_vfs_idx_files[j];
        j = (j + 1) & (g_vfs_idx_file_cap - 1);
    }
    return NULL;
}

static VfsIdxDir *vfs_idx_dir_find(const char *key) {
    if (!g_vfs_idx_dir_cap) return NULL;
    size_t j = vfs_idx_probe(vfs_idx_hash(key), g_vfs_idx_dir_cap - 1);
    while (g_vfs_idx_dirs[j].key) {
        if (!strcmp(g_vfs_idx_dirs[j].key, key)) return &g_vfs_idx_dirs[j];
        j = (j + 1) & (g_vfs_idx_dir_cap - 1);
    }
    return NULL;
}

// Find-or-create the directory entry for parent_rel ("" = the Data/ root).
static VfsIdxDir *vfs_idx_dir_slot(const char *parent_rel) {
    if ((g_vfs_idx_dir_count + 1) * 2 > g_vfs_idx_dir_cap) {
        size_t cap = g_vfs_idx_dir_cap ? g_vfs_idx_dir_cap * 2 : 64;
        VfsIdxDir *tab = calloc(cap, sizeof *tab);
        if (!tab) return NULL;
        for (size_t i = 0; i < g_vfs_idx_dir_cap; i++) {
            VfsIdxDir *e = &g_vfs_idx_dirs[i];
            if (!e->key) continue;
            uint64_t h = vfs_idx_hash(e->key);
            size_t j = vfs_idx_probe(h, cap - 1);
            while (tab[j].key) j = (j + 1) & (cap - 1);
            tab[j] = *e;
        }
        free(g_vfs_idx_dirs);
        g_vfs_idx_dirs = tab; g_vfs_idx_dir_cap = cap;
    }
    uint64_t hash = vfs_idx_hash(parent_rel);
    size_t j = vfs_idx_probe(hash, g_vfs_idx_dir_cap - 1);
    while (g_vfs_idx_dirs[j].key) {
        if (!strcmp(g_vfs_idx_dirs[j].key, parent_rel)) return &g_vfs_idx_dirs[j];
        j = (j + 1) & (g_vfs_idx_dir_cap - 1);
    }
    char *copy = strdup(parent_rel);
    if (!copy) return NULL;
    g_vfs_idx_dirs[j].key = copy;
    g_vfs_idx_dir_count++;
    return &g_vfs_idx_dirs[j];
}

static int vfs_idx_dir_append(VfsIdxDir *dir, const char *name, const char *host_path, int is_dir) {
    if (!dir) return 0;
    if (dir->count >= dir->cap) {
        int cap = dir->cap ? dir->cap * 2 : 16;
        VfsIdxChild *kids = realloc(dir->children, (size_t)cap * sizeof *kids);
        if (!kids) return 0;
        dir->children = kids; dir->cap = cap;
    }
    char *ncopy = strdup(name), *pcopy = strdup(host_path);
    if (!ncopy || !pcopy) { free(ncopy); free(pcopy); return 0; }
    dir->children[dir->count].name = ncopy;
    dir->children[dir->count].host_path = pcopy;
    dir->children[dir->count].is_dir = (uint8_t)(is_dir != 0);
    dir->count++;
    return 1;
}

// Walk one mod layer into the tables. Only the first (highest-priority) insertion of a key is linked
// into its parent's child list, which deduplicates case-insensitively across every layer for free.
// Subdirectories are always recursed into, even when a higher-priority layer already claimed the
// directory key, so files from lower-priority layers inside it still merge.
static void vfs_idx_scan_dir(const char *host_dir, const char *rel, int depth) {
    if (depth > 32) return;
    char parent_key[1024]; vfs_fold_rel(parent_key, sizeof parent_key, rel);
    DIR *d = opendir(host_dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (e->d_name[0] == '.' && e->d_name[1] == '_') continue;      // exFAT AppleDouble junk
        if (is_mohidden_name(e->d_name)) continue;                     // renamed away by the mod manager
        char host_path[1400]; struct stat st;
        snprintf(host_path, sizeof host_path, "%s/%s", host_dir, e->d_name);
        if (stat(host_path, &st)) continue;                            // also drops broken symlinks
        int is_dir = S_ISDIR(st.st_mode);
        char child_rel[1024];
        if (rel[0]) snprintf(child_rel, sizeof child_rel, "%s/%s", rel, e->d_name);
        else snprintf(child_rel, sizeof child_rel, "%s", e->d_name);
        char key[1024]; vfs_fold_rel(key, sizeof key, child_rel);
        char *lower = strdup(key);
        if (!lower) break;
        char *path_copy = strdup(host_path);
        if (!path_copy) { free(lower); break; }
        uint64_t hash = vfs_idx_hash(lower);
        int fresh = vfs_idx_file_insert(lower, path_copy, hash, is_dir);
        if (!fresh) { free(lower); free(path_copy); }
        else vfs_idx_dir_append(vfs_idx_dir_slot(parent_key), e->d_name, host_path, is_dir);
        if (is_dir) vfs_idx_scan_dir(host_path, child_rel, depth + 1);
    }
    closedir(d);
}

// Build the tables from the current g_vfs_mods[] (caller holds the write lock). Highest priority first.
static void vfs_build_index_locked(void) {
    vfs_idx_free();
    for (int i = g_vfs_mod_count - 1; i >= 0; i--) if (g_vfs_mods[i][0]) vfs_idx_scan_dir(g_vfs_mods[i], "", 0);
    vfs_idx_dir_slot("");                       // the Data/ root always exists once the layers do
    __atomic_store_n(&g_vfs_idx_ready, 1, __ATOMIC_RELEASE);
}

// Callers hold g_vfs_lock for reading. Upgrades to the write lock to build the tables on first use.
static void vfs_ensure_index_rdlocked(void) {
    if (__atomic_load_n(&g_vfs_idx_ready, __ATOMIC_ACQUIRE)) return;
    if (g_vfs_mod_count <= 0) return;
    pthread_rwlock_unlock(&g_vfs_lock);
    pthread_rwlock_wrlock(&g_vfs_lock);
    if (!__atomic_load_n(&g_vfs_idx_ready, __ATOMIC_ACQUIRE) && g_vfs_mod_count > 0) vfs_build_index_locked();
    pthread_rwlock_unlock(&g_vfs_lock);
    pthread_rwlock_rdlock(&g_vfs_lock);
}

static const char *path_basename(const char *p) {
    const char *base = p ? p : "";
    for (const char *q = base; *q; q++) if (*q == '/' || *q == '\\') base = q + 1;
    return base;
}
// Does this host path come from the overwrite directory or one of the mod directories?
static int vfs_layer_file(const char *host_p) {
    for (int i = -1; i < g_vfs_mod_count; i++) {
        const char *dir = i < 0 ? g_vfs_overwrite : g_vfs_mods[i];
        size_t l = strlen(dir);
        if (l && !strncmp(host_p, dir, l) && (host_p[l] == '/' || host_p[l] == 0)) return 1;
    }
    return 0;
}
// Virtual FILETIME: load-order timestamps for plugins, a floor for loose mod files.
static uint64_t host_vfs_file_ft(const char *host_p, time_t real_mtime) {
    const char *base = path_basename(host_p);
    int plugin = ends_with_ci(base, ".esm") || ends_with_ci(base, ".esp");
    uint64_t ft = unix_to_ft(real_mtime);
    pthread_rwlock_rdlock(&g_vfs_lock);
    if (plugin && g_vfs_plugin_count > 0) {
        for (int i = 0; i < g_vfs_plugin_count; i++) {
            if (!strcasecmp(g_vfs_plugins[i], base)) {
                ft = unix_to_ft((time_t)(VFS_PLUGIN_EPOCH + (long long)i * 60));
                break;
            }
        }
    } else if (g_vfs_loose_newer && !plugin && !ends_with_ci(base, ".bsa") &&
               (long long)real_mtime < VFS_LOOSE_EPOCH && vfs_layer_file(host_p)) {
        ft = unix_to_ft((time_t)VFS_LOOSE_EPOCH);
    }
    pthread_rwlock_unlock(&g_vfs_lock);
    return ft;
}

void host_vfs_clear(void) {
    pthread_rwlock_wrlock(&g_vfs_lock);
    memset(g_vfs_mods, 0, sizeof g_vfs_mods);
    g_vfs_mod_count = 0;
    g_vfs_overwrite[0] = 0;
    memset(g_vfs_plugins, 0, sizeof g_vfs_plugins);
    g_vfs_plugin_count = 0;
    g_vfs_loose_newer = 0;
    vfs_idx_free();                       // drop the mod-layer index; it rebuilds lazily on demand
    pthread_rwlock_unlock(&g_vfs_lock);
}
void host_vfs_add_mod_dir(const char *abs_dir) {
    if (!abs_dir || !abs_dir[0]) return;
    char dir[VFS_PATH_MAX];
    vfs_store_dir(dir, sizeof dir, abs_dir);
    if (!dir[0]) return;
    pthread_rwlock_wrlock(&g_vfs_lock);
    if (g_vfs_mod_count < VFS_MAX_MODS) {
        snprintf(g_vfs_mods[g_vfs_mod_count], VFS_PATH_MAX, "%s", dir);
        g_vfs_mod_count++;
        vfs_idx_free();                   // a new layer changes both tables; rebuild on next lookup
        fprintf(stderr, "[vfs] mod layer %d (priority %d): %s\n", g_vfs_mod_count - 1, g_vfs_mod_count, dir);
    }
    pthread_rwlock_unlock(&g_vfs_lock);
}
void host_vfs_set_overwrite_dir(const char *abs_dir) {
    pthread_rwlock_wrlock(&g_vfs_lock);
    if (abs_dir && abs_dir[0]) vfs_store_dir(g_vfs_overwrite, sizeof g_vfs_overwrite, abs_dir);
    else g_vfs_overwrite[0] = 0;
    pthread_rwlock_unlock(&g_vfs_lock);
}
void host_vfs_set_plugin_order(const char *const *names, int count) {
    pthread_rwlock_wrlock(&g_vfs_lock);
    g_vfs_plugin_count = 0;
    for (int i = 0; names && i < count && g_vfs_plugin_count < VFS_MAX_PLUGINS; i++) {
        const char *base = path_basename(names[i]);
        if (!base[0]) continue;
        snprintf(g_vfs_plugins[g_vfs_plugin_count], VFS_NAME_MAX, "%s", base);
        g_vfs_plugin_count++;
    }
    if (g_vfs_plugin_count) {
        fprintf(stderr, "[vfs] load order (%d):", g_vfs_plugin_count);
        for (int i = 0; i < g_vfs_plugin_count && i < 8; i++) fprintf(stderr, " %s", g_vfs_plugins[i]);
        fprintf(stderr, "%s\n", g_vfs_plugin_count > 8 ? " ..." : "");
    }
    pthread_rwlock_unlock(&g_vfs_lock);
}
void host_vfs_set_loose_newer(int enabled) {
    pthread_rwlock_wrlock(&g_vfs_lock);
    g_vfs_loose_newer = enabled != 0;
    pthread_rwlock_unlock(&g_vfs_lock);
}

// Optional per-profile saves & INI isolation. Everything under UserDocuments/ routes through
// normalize_win_path() — reads, writes, CreateFile, GetFileAttributes, FindFirstFile and the
// profile INI calls — so redirecting the base path here covers all of them at once:
//
//   FNV_SAVES_DIR        My Games/<game>/Saves[/<rest>]   -> $FNV_SAVES_DIR[/<rest>]
//   FNV_PROFILE_INI_DIR  My Games/<game>/<leaf>.ini        -> $FNV_PROFILE_INI_DIR/<leaf>
//
// Both are unset by default, so the resolver keeps its historical behaviour unless the manager
// asks for profile-specific saves/INIs.
static int user_profile_redirect(const char *rel, char *out, size_t n) {
    if (!out || !n) return 0;
    const char *r = rel ? rel : "";
    if (strncasecmp(r, "My Games", 8) || (r[8] && r[8] != '/')) return 0;
    r += 8;
    if (*r == '/') r++;
    const char *game_end = strchr(r, '/');          // "<game>" must be a real segment
    if (!game_end || game_end == r) return 0;
    const char *leaf = game_end + 1;

    const char *saves = getenv("FNV_SAVES_DIR");
    if (saves && saves[0] && !strncasecmp(leaf, "Saves", 5) && (!leaf[5] || leaf[5] == '/')) {
        const char *rest = leaf[5] == '/' ? leaf + 6 : leaf + 5;
        if (*rest) snprintf(out, n, "%s/%s", saves, rest);
        else snprintf(out, n, "%s", saves);
        return 1;
    }

    const char *ini = getenv("FNV_PROFILE_INI_DIR");
    if (ini && ini[0] && leaf[0] && !strchr(leaf, '/') && ends_with_ci(leaf, ".ini")) {
        snprintf(out, n, "%s/%s", ini, leaf);
        return 1;
    }
    return 0;
}

// Map a Win32 path onto the host exactly as before, and also report the game-relative part (after
// the install root / UserDocuments prefix) so the overlay can recognise paths under Data/.
static void normalize_win_path(const char *win, char *rel_out, size_t rel_n, int *is_user_dir,
                               char *base_out, size_t base_n) {
    if (rel_n) rel_out[0] = 0;
    if (base_n) base_out[0] = 0;
    if (is_user_dir) *is_user_dir = 0;
    if (!win) return;
    const char *root = getenv("SKYRIM_ROOT");
    if (!root || !root[0]) root = getenv("FNV_ROOT");
    const char *user_dir = getenv("SKYRIM_USER_DIR");
    if (!user_dir || !user_dir[0]) user_dir = getenv("FNV_USER_DIR");
    const char *p = win;
    const char *prefix = NULL;                       // NULL: already host-relative
    int user = 0;
    if (p[0] && p[1] == ':') {                       // "C:\Games\{FalloutNV,Fallout3,Skyrim}\Data\x" -> root + rest
        p += 2;
        const char *game=NULL; size_t glen=0;
        for (const char *q=p;*q;q++) if (q==p||q[-1]=='\\'||q[-1]=='/') {
            if (!strncasecmp(q,"FalloutNV",9) && (!q[9]||q[9]=='\\'||q[9]=='/')) { game=q; glen=9; break; }
            if (!strncasecmp(q,"Fallout3",8) && (!q[8]||q[8]=='\\'||q[8]=='/')) { game=q; glen=8; break; }
            if (!strncasecmp(q,"Oblivion",8) && (!q[8]||q[8]=='\\'||q[8]=='/')) { game=q; glen=8; break; }
            if (!strncasecmp(q,"Skyrim",6) && (!q[6]||q[6]=='\\'||q[6]=='/')) { game=q; glen=6; break; }
        }
        if (game) { p=game+glen; if (*p) p++; }
        else if (*p == '\\' || *p == '/') p++;
        if (user_dir && user_dir[0] && !strncasecmp(p, "UserDocuments", 13) &&
            (!p[13] || p[13] == '\\' || p[13] == '/')) {
            p += 13;
            if (*p == '\\' || *p == '/') p++;
            prefix = user_dir; user = 1;
        } else prefix = root ? root : ".";
    } else if (user_dir && user_dir[0] && !strncasecmp(p, "UserDocuments", 13) &&
               (!p[13] || p[13] == '\\' || p[13] == '/')) {
        p += 13;
        if (*p == '\\' || *p == '/') p++;
        prefix = user_dir; user = 1;
    }
    char rel[1024]; size_t k = 0;
    for (; *p && k < sizeof rel - 1; p++) rel[k++] = *p == '\\' ? '/' : *p;
    rel[k] = 0;
    if (rel_n) snprintf(rel_out, rel_n, "%s", rel);
    if (is_user_dir) *is_user_dir = user;
    // Optional per-profile isolation of the user directory (see user_profile_redirect).
    if (user && user_profile_redirect(rel, base_out, base_n)) return;
    // Exactly the historical spelling: the install root always keeps its trailing slash, while a
    // user directory only does when something follows it.
    if (prefix) {
        if (!rel[0] && user) snprintf(base_out, base_n, "%s", prefix);
        else snprintf(base_out, base_n, "%s/%s", prefix, rel);
    } else snprintf(base_out, base_n, "%s", rel);
}

// "Data" or "Data/<sub>" (case-insensitively, tolerating a leading "./"); fills sub.
static int data_subpath(const char *rel, char *sub, size_t sub_n) {
    const char *r = rel ? rel : "";
    while (r[0] == '.' && r[1] == '/') r += 2;
    if (strncasecmp(r, "Data", 4) || (r[4] && r[4] != '/')) return 0;
    if (sub && sub_n) snprintf(sub, sub_n, "%s", r[4] ? r + 5 : "");
    return 1;
}

// Callers hold g_vfs_lock.
static void host_path_locked(const char *win, char *out, size_t n) {
    char base[1024], rel[1024], sub[1024]; int user = 0;
    normalize_win_path(win, rel, sizeof rel, &user, base, sizeof base);
    if (!n) return;
    if (!user && data_subpath(rel, sub, sizeof sub) && sub[0] && !strpbrk(sub, "*?") && vfs_active()) {
        char cand[1400]; struct stat st;
        if (g_vfs_overwrite[0]) {                         // overwrite/ is the highest-priority layer
            snprintf(cand, sizeof cand, "%s/%s", g_vfs_overwrite, sub);
            existing_path_case(cand, out, n);
            if (!stat(out, &st)) return;
        }
        if (g_vfs_mod_count > 0) {
            vfs_ensure_index_rdlocked();                  // may drop/re-take the lock: g_vfs_mod_count is re-read
            if (g_vfs_mod_count > 0 && !is_mohidden_name(sub)) {
                // Indexed lookup: a hit needs no syscall at all, and a miss skips every mod layer.
                char key[1024];
                vfs_fold_rel(key, sizeof key, sub);
                VfsIdxFile *hit = vfs_idx_file_find(key);
                if (hit) { snprintf(out, n, "%s", hit->host_path); return; }
            } else if (g_vfs_mod_count > 0) {
                // An explicit "<name>.mohidden" lookup: the index hides those, so scan directly.
                for (int i = g_vfs_mod_count - 1; i >= 0; i--) {
                    if (!g_vfs_mods[i][0]) continue;
                    snprintf(cand, sizeof cand, "%s/%s", g_vfs_mods[i], sub);
                    existing_path_case(cand, out, n);
                    if (!stat(out, &st)) return;
                }
            }
        }
    }
    existing_path_case(base, out, n);                    // vanilla Data/, or anything outside it
}
void host_path(const char *win, char *out, size_t n) {
    if (!n) return;
    pthread_rwlock_rdlock(&g_vfs_lock);
    host_path_locked(win, out, n);
    pthread_rwlock_unlock(&g_vfs_lock);
}

static void mkdir_p(const char *path) {
    char tmp[1400]; snprintf(tmp, sizeof tmp, "%s", path);
    for (char *q = tmp + 1; *q; q++) {
        if (*q != '/') continue;
        *q = 0; mkdir(tmp, 0755); *q = '/';
    }
    mkdir(tmp, 0755);
}
// Writes under Data/ go into the overwrite directory: installed game files are never modified.
static void host_path_for_write_locked(const char *win, char *out, size_t n) {
    char base[1024], rel[1024], sub[1024]; int user = 0;
    normalize_win_path(win, rel, sizeof rel, &user, base, sizeof base);
    if (!n) return;
    if (!user && g_vfs_overwrite[0] && data_subpath(rel, sub, sizeof sub) && sub[0] && !strpbrk(sub, "*?")) {
        char cand[1400];
        snprintf(cand, sizeof cand, "%s/%s", g_vfs_overwrite, sub);
        existing_path_case(cand, out, n);
        char parent[1400]; snprintf(parent, sizeof parent, "%s", out);
        char *slash = strrchr(parent, '/');
        if (slash && slash != parent) { *slash = 0; mkdir_p(parent); }
        return;
    }
    host_path_locked(win, out, n);
}
void host_path_for_write(const char *win, char *out, size_t n) {
    if (!n) return;
    pthread_rwlock_rdlock(&g_vfs_lock);
    host_path_for_write_locked(win, out, n);
    pthread_rwlock_unlock(&g_vfs_lock);
}

// ---- Data/-relative VFS helpers ----------------------------------------------------------------
// The native script extension (upstream/fme/) opens files below Data/ through the overlay with paths
// it builds itself ("Textures/skin.dds", no drive letter), so the resolution needs a Data/-relative
// entry point rather than the Win32 path spelling host_path()/host_path_for_write() take. These three
// helpers are that entry point; the semantics are exactly the shims': overwrite/ -> mods (highest
// priority first) -> vanilla Data/, case-insensitive, .mohidden hidden.
static void vfs_data_win(const char *rel, char *out, size_t n) {
    const char *r = rel ? rel : "";
    while (*r == '/' || *r == '\\') r++;
    snprintf(out, n, "Data/%s", r);
    for (char *q = out; *q; q++) if (*q == '\\') *q = '/';
}

void host_vfs_resolve_read(const char *rel_data_path, char *out, size_t n) {
    if (!out || !n) return;
    char win[1024];
    vfs_data_win(rel_data_path, win, sizeof win);
    pthread_rwlock_rdlock(&g_vfs_lock);
    host_path_locked(win, out, n);
    pthread_rwlock_unlock(&g_vfs_lock);
}

// The vanilla Data/<sub> directory alone, with the right case: the last layer a listing merges, and
// the one an overlay resolution deliberately skips.
static void vfs_data_dir_vanilla(const char *sub, char *out, size_t n) {
    char win[1024], rel[1024], base[1024];
    int user = 0;
    vfs_data_win(sub, win, sizeof win);
    normalize_win_path(win, rel, sizeof rel, &user, base, sizeof base);
    existing_path_case(base, out, n);
}

void host_vfs_resolve_write(const char *rel_data_path, char *out, size_t n, int copy_existing) {
    if (!out || !n) return;
    char win[1024], read_path[1024];
    vfs_data_win(rel_data_path, win, sizeof win);
    pthread_rwlock_rdlock(&g_vfs_lock);
    host_path_for_write_locked(win, out, n);
    host_path_locked(win, read_path, sizeof read_path);
    pthread_rwlock_unlock(&g_vfs_lock);
    // Copy-on-write: an INI edit or an append has to start from the file the game would have read.
    if (copy_existing && strcmp(out, read_path)) {
        struct stat sw, sr;
        if (stat(out, &sw) != 0 && stat(read_path, &sr) == 0) {
            FILE *in = fopen(read_path, "rb"), *to = in ? fopen(out, "wb") : NULL;
            int ok = in && to;
            char buf[65536]; size_t got;
            while (ok && (got = fread(buf, 1, sizeof buf, in)) > 0)
                if (fwrite(buf, 1, got, to) != got) ok = 0;
            if (in) fclose(in);
            if (to) fclose(to);
        }
    }
}

typedef struct { char *name; int is_dir; } VfsListEntry;
// Collect one layer's entries into a case-insensitively deduplicated list (callers hold g_vfs_lock
// for the mod layers; vanilla Data/ is scanned after unlocking, exactly as the FindFirstFile merge does).
static void vfs_list_collect(VfsListEntry *entries, int *count, int cap, const char *dir) {
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (*count >= cap) break;
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        if (e->d_name[0] == '.' && e->d_name[1] == '_') continue;     // exFAT AppleDouble junk
        if (is_mohidden_name(e->d_name)) continue;                    // renamed away by the mod manager
        int seen = 0;
        for (int i = 0; i < *count; i++) if (!strcasecmp(entries[i].name, e->d_name)) { seen = 1; break; }
        if (seen) continue;                                           // a higher-priority layer already won
        char full[1400]; struct stat st;
        snprintf(full, sizeof full, "%s/%s", dir, e->d_name);
        if (stat(full, &st)) continue;
        char *copy = strdup(e->d_name);
        if (!copy) break;
        entries[*count].name = copy;
        entries[*count].is_dir = S_ISDIR(st.st_mode);
        (*count)++;
    }
    closedir(d);
}

void host_vfs_list_dir(const char *rel_data_dir, void (*cb)(const char *name, int is_dir, void *ctx), void *ctx) {
    if (!cb) return;
    char sub[1024];
    const char *r = rel_data_dir ? rel_data_dir : "";
    while (*r == '/' || *r == '\\') r++;
    snprintf(sub, sizeof sub, "%s", r);
    for (char *q = sub; *q; q++) if (*q == '\\') *q = '/';
    for (size_t l = strlen(sub); l && sub[l - 1] == '/'; l--) sub[l - 1] = 0;
    enum { VFS_LIST_MAX = 8192 };
    VfsListEntry *entries = calloc(VFS_LIST_MAX, sizeof *entries);
    if (!entries) return;
    int count = 0;
    char layer[1400];
    pthread_rwlock_rdlock(&g_vfs_lock);
    if (g_vfs_overwrite[0]) {
        snprintf(layer, sizeof layer, sub[0] ? "%s/%s" : "%s", g_vfs_overwrite, sub);
        vfs_list_collect(entries, &count, VFS_LIST_MAX, layer);
    }
    if (g_vfs_mod_count > 0) {
        vfs_ensure_index_rdlocked();          // may drop/re-take the lock: re-read g_vfs_mod_count below
        if (g_vfs_mod_count > 0) {
            char key[1024];
            vfs_fold_rel(key, sizeof key, sub);
            VfsIdxDir *dir = vfs_idx_dir_find(key);
            for (int i = 0; dir && i < dir->count && count < VFS_LIST_MAX; i++) {
                VfsIdxChild *kid = &dir->children[i];
                int seen = 0;
                for (int k = 0; k < count; k++) if (!strcasecmp(entries[k].name, kid->name)) { seen = 1; break; }
                if (seen) continue;           // overwrite/ already won
                char *copy = strdup(kid->name);
                if (!copy) break;
                entries[count].name = copy;
                entries[count].is_dir = kid->is_dir;
                count++;
            }
        }
    }
    pthread_rwlock_unlock(&g_vfs_lock);
    // Vanilla Data/ fills the gaps. It is resolved directly rather than through the overlay, which
    // would find the overwrite copy that was already merged above.
    char base[1024];
    vfs_data_dir_vanilla(sub, base, sizeof base);
    vfs_list_collect(entries, &count, VFS_LIST_MAX, base);
    for (int i = 0; i < count; i++) {
        cb(entries[i].name, entries[i].is_dir, ctx);
        free(entries[i].name);
    }
    free(entries);
}

void w2a(uint32_t w, char *out, size_t n) {
    size_t i = 0; uint16_t ch;
    for (; i < n - 1; i++) { memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) break; out[i] = ch < 0x80 ? (char)ch : '?'; }
    out[i] = 0;
}
uint32_t wlen(uint32_t w) { uint32_t i = 0; uint16_t ch; for (;; i++) { memcpy(&ch, MEM + w + 2 * i, 2); if (!ch) return i; } }

static int trace_files(void) { static int t = -1; if (t < 0) t = getenv("FNV_TRACE_FILES") != NULL; return t; }

// ---- files -----------------------------------------------------------------------------------
// A file object is referenced by its handle-table slot and by every shim call using it.
// CloseHandle drops the slot's reference; the descriptor is closed when the last one goes,
// so a read racing a close on another thread finishes on its own file instead of on
// whatever file reuses the fd number.
typedef struct { int fd; int refs; uint64_t ft; int ft_virtual; } FileObj;   // ft: the FILETIME the game sees
static int files_open;                             // descriptors held by file objects (for the failure log)
static void file_ref(void *obj) { __atomic_fetch_add(&((FileObj *)obj)->refs, 1, __ATOMIC_RELAXED); }
static void file_put(FileObj *f) {
    if (f && __atomic_sub_fetch(&f->refs, 1, __ATOMIC_ACQ_REL) == 0) { close(f->fd); free(f); __atomic_fetch_sub(&files_open, 1, __ATOMIC_RELAXED); }
}
void file_close_obj(void *obj) { file_put(obj); }

static int copy_file_contents(const char *from, const char *to) {
    FILE *in = fopen(from, "rb"), *out = in ? fopen(to, "wb") : NULL;
    int ok = in && out;
    char buf[65536]; size_t n;
    while (ok && (n = fread(buf, 1, sizeof buf, in)) > 0) if (fwrite(buf, 1, n, out) != n) ok = 0;
    if (in) fclose(in);
    if (out) fclose(out);
    return ok;
}
static uint32_t open_file(const char *winpath, uint32_t access, uint32_t disp) {
    char read_path[1024], write_path[1024], path[1024];
    host_path(winpath, read_path, sizeof read_path);
    snprintf(path, sizeof path, "%s", read_path);
    if ((access & 0x40000000u) || disp == 1 || disp == 2 || disp == 4 || disp == 5) {
        host_path_for_write(winpath, write_path, sizeof write_path);
        snprintf(path, sizeof path, "%s", write_path);
        // Copy-on-write: editing a vanilla Data/ file first materialises it in overwrite/ so
        // O_RDWR / OPEN_ALWAYS callers still see the original contents. CREATE_NEW and CREATE_ALWAYS
        // want a fresh file, so they never copy.
        if (disp != 1 && disp != 2 && strcmp(write_path, read_path)) {
            struct stat sw, sr;
            if (stat(write_path, &sw) != 0 && stat(read_path, &sr) == 0) copy_file_contents(read_path, write_path);
        }
    }
    int fl = 0;
    if ((access & 0x40000000u) && (access & 0x80000000u)) fl = O_RDWR;
    else if (access & 0x40000000u) fl = O_WRONLY;
    else fl = O_RDONLY;
    switch (disp) {
    case 1: fl |= O_CREAT | O_EXCL; break;        // CREATE_NEW
    case 2: fl |= O_CREAT | O_TRUNC; break;       // CREATE_ALWAYS
    case 3: break;                                // OPEN_EXISTING
    case 4: fl |= O_CREAT; break;                 // OPEN_ALWAYS
    case 5: fl |= O_TRUNC; break;                 // TRUNCATE_EXISTING
    }
    int fd = open(path, fl, 0644);
    int error=fd<0?errno:0;
    if (trace_files()) fprintf(stderr, "[file] open %s (%s) -> %d errno=%d\n", winpath, path, fd,error);
    if (fd < 0 && error != ENOENT) {                 // "not there" is routine; anything else is worth seeing
        static unsigned other, exhausted;              // separate caps: path noise must not hide fd exhaustion
        int emfile = error == EMFILE || error == ENFILE;
        if (__atomic_fetch_add(emfile ? &exhausted : &other, 1, __ATOMIC_RELAXED) < 16)
            fprintf(stderr, "[file] open failed: %s (%s) errno=%d (%s), %d files open\n", winpath, path, error, strerror(error),
                    __atomic_load_n(&files_open, __ATOMIC_RELAXED));
    }
    if (fd < 0) {
        SETERR(error == EEXIST ? 80 : (error == EMFILE || error == ENFILE) ? 4 : (error == EACCES || error == EPERM) ? 5 : 2);
        return 0xFFFFFFFFu;
    }
    FileObj *f = malloc(sizeof *f);
    if (!f) { close(fd); SETERR(8); return 0xFFFFFFFFu; }
    struct stat fst;
    f->ft = unix_to_ft(0); f->ft_virtual = 0;
    if (!fstat(fd, &fst)) {
        f->ft = host_vfs_file_ft(path, fst.st_mtime);
        f->ft_virtual = f->ft != unix_to_ft(fst.st_mtime);
    }
    f->fd = fd; f->refs = 1; __atomic_fetch_add(&files_open, 1, __ATOMIC_RELAXED);
    uint32_t h = handle_new(H_FILE, f);
    if (!h) { close(fd); free(f); __atomic_fetch_sub(&files_open, 1, __ATOMIC_RELAXED); SETERR(4); return 0xFFFFFFFFu; }
    return h;
}
SHIM(CreateFileA) { RET(c, open_file(GSTR(ARG(c, 0)), ARG(c, 1), ARG(c, 4)), 7); }
SHIM(CreateFileW) { char p[1024]; w2a(ARG(c, 0), p, sizeof p); RET(c, open_file(p, ARG(c, 1), ARG(c, 4)), 7); }
static FileObj *fobj(uint32_t h) { return handle_get_ref(h, H_FILE, file_ref); }   // release with file_put
SHIM(ReadFile) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), got = ARG(c, 3);
    ssize_t r = f ? read(f->fd, MEM + buf, n) : -1;
    file_put(f);
    if (got) P32(got, r > 0 ? (uint32_t)r : 0);
    RET(c, r >= 0, 5);
}
SHIM(WriteFile) {
    uint32_t h = ARG(c, 0), buf = ARG(c, 1), n = ARG(c, 2), put = ARG(c, 3);
    ssize_t r;
    if (h >= 0x10 && h <= 0x13) r = write(2, MEM + buf, n);        // std handles -> stderr
    else { FileObj *f = fobj(h); r = f ? write(f->fd, MEM + buf, n) : -1; file_put(f); }
    if (put) P32(put, r > 0 ? (uint32_t)r : 0);
    RET(c, r >= 0, 5);
}
SHIM(ReadFileEx) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), ov = ARG(c, 3), cb = ARG(c, 4);
    if (!f || !ov) { file_put(f); SETERR(6); RET(c, 0, 5); return; }
    off_t off = (off_t)(((uint64_t)G32(ov + 12) << 32) | G32(ov + 8));
    ssize_t r = pread(f->fd, MEM + buf, n, off);
    file_put(f);
    if (r < 0) { SETERR(38); RET(c, 0, 5); return; }
    P32(ov, 0); P32(ov + 4, (uint32_t)r);
    host_queue_io_apc(cb, 0, (uint32_t)r, ov);
    SETERR(0); RET(c, 1, 5);
}
SHIM(WriteFileEx) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t buf = ARG(c, 1), n = ARG(c, 2), ov = ARG(c, 3), cb = ARG(c, 4);
    if (!f || !ov) { file_put(f); SETERR(6); RET(c, 0, 5); return; }
    off_t off = (off_t)(((uint64_t)G32(ov + 12) << 32) | G32(ov + 8));
    ssize_t r = pwrite(f->fd, MEM + buf, n, off);
    file_put(f);
    if (r < 0) { SETERR(29); RET(c, 0, 5); return; }
    P32(ov, 0); P32(ov + 4, (uint32_t)r);
    host_queue_io_apc(cb, 0, (uint32_t)r, ov);
    SETERR(0); RET(c, 1, 5);
}
SHIM(PeekNamedPipe) { SETERR(6); RET(c, 0, 6); }
SHIM(GetFileTime) {
    FileObj *f = fobj(ARG(c, 0)); struct stat st;
    int bad = !f || fstat(f->fd, &st);
    uint64_t ct = f ? f->ft : 0; int virt = f ? f->ft_virtual : 0;
    file_put(f);
    if (bad) { SETERR(6); RET(c, 0, 4); return; }
    uint64_t at = virt ? ct : unix_to_ft(st.st_atime), wt = ct;
    if (ARG(c, 1)) memcpy(MEM + ARG(c, 1), &ct, 8);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), &at, 8);
    if (ARG(c, 3)) memcpy(MEM + ARG(c, 3), &wt, 8);
    RET(c, 1, 4);
}
SHIM(SetFileTime) { FileObj *f = fobj(ARG(c, 0)); int ok = f != NULL; file_put(f); RET(c, ok, 4); }
SHIM(GetFileInformationByHandle) {
    FileObj *f = fobj(ARG(c, 0)); uint32_t out = ARG(c, 1); struct stat st;
    int bad = !f || !out || fstat(f->fd, &st);
    uint64_t ft = f ? f->ft : 0;
    file_put(f);
    if (bad) { SETERR(6); RET(c, 0, 2); return; }
    memset(MEM + out, 0, 52);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)st.st_dev);
    P32(out + 32, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 36, (uint32_t)st.st_size);
    P32(out + 40, (uint32_t)st.st_nlink);
    P32(out + 44, (uint32_t)(st.st_ino >> 32)); P32(out + 48, (uint32_t)st.st_ino);
    RET(c, 1, 2);
}
SHIM(GetFileSize) {
    FileObj *f = fobj(ARG(c, 0)); struct stat st;
    int bad = !f || fstat(f->fd, &st); file_put(f);
    if (bad) { RET(c, 0xFFFFFFFFu, 2); return; }
    if (ARG(c, 1)) P32(ARG(c, 1), (uint32_t)((uint64_t)st.st_size >> 32));
    RET(c, (uint32_t)st.st_size, 2);
}
SHIM(GetFileSizeEx) {
    FileObj *f = fobj(ARG(c, 0)); struct stat st;
    int bad = !f || fstat(f->fd, &st); file_put(f);
    if (bad) { RET(c, 0, 2); return; }
    uint64_t sz = (uint64_t)st.st_size; memcpy(MEM + ARG(c, 1), &sz, 8);
    RET(c, 1, 2);
}
SHIM(SetFilePointer) {
    FileObj *f = fobj(ARG(c, 0)); int64_t d = (int32_t)ARG(c, 1);
    if (ARG(c, 2)) d = (int64_t)(((uint64_t)G32(ARG(c, 2)) << 32) | (uint32_t)ARG(c, 1));
    off_t r = f ? lseek(f->fd, d, (int)ARG(c, 3)) : -1;
    file_put(f);
    if (ARG(c, 2) && r >= 0) P32(ARG(c, 2), (uint32_t)((uint64_t)r >> 32));
    RET(c, r < 0 ? 0xFFFFFFFFu : (uint32_t)r, 4);
}
SHIM(SetFilePointerEx) {
    FileObj *f = fobj(ARG(c, 0));
    int64_t d = (int64_t)(((uint64_t)ARG(c, 2) << 32) | ARG(c, 1));
    off_t r = f ? lseek(f->fd, d, (int)ARG(c, 4)) : -1;
    file_put(f);
    if (ARG(c, 3) && r >= 0) { uint64_t v = (uint64_t)r; memcpy(MEM + ARG(c, 3), &v, 8); }
    RET(c, r >= 0, 5);
}
SHIM(SetEndOfFile) { FileObj *f = fobj(ARG(c, 0)); int ok = f && ftruncate(f->fd, lseek(f->fd, 0, SEEK_CUR)) == 0; file_put(f); RET(c, ok, 1); }
SHIM(FlushFileBuffers) { RET(c, 1, 1); }
SHIM(DeleteFileA) { char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); RET(c, unlink(p) == 0, 1); }
SHIM(MoveFileA) { char a[1024], b[1024]; host_path(GSTR(ARG(c, 0)), a, sizeof a); host_path(GSTR(ARG(c, 1)), b, sizeof b); RET(c, rename(a, b) == 0, 2); }
SHIM(MoveFileExW) { char wa[1024], wb[1024], a[1024], b[1024]; w2a(ARG(c, 0), wa, sizeof wa); w2a(ARG(c, 1), wb, sizeof wb); host_path(wa, a, sizeof a); host_path(wb, b, sizeof b); RET(c, rename(a, b) == 0, 3); }
SHIM(CopyFileA) {
    char a[1024], b[1024]; host_path(GSTR(ARG(c, 0)), a, sizeof a); host_path(GSTR(ARG(c, 1)), b, sizeof b);
    FILE *in = fopen(a, "rb"), *out = in ? fopen(b, "wb") : NULL; int ok = in && out;
    char buf[65536]; size_t n;
    while (ok && (n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
    if (in) fclose(in); if (out) fclose(out);
    RET(c, ok, 3);
}
SHIM(CreateDirectoryA) { char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); int r = mkdir(p, 0755); RET(c, r == 0, 2); }
SHIM(GetFileAttributesA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); struct stat st;
    if (stat(p, &st)) { SETERR(2); RET(c, 0xFFFFFFFFu, 1); return; }
    RET(c, S_ISDIR(st.st_mode) ? 0x10 : 0x80, 1);
}
SHIM(GetFileAttributesW) {
    char wp[1024], p[1024]; w2a(ARG(c, 0), wp, sizeof wp); host_path(wp, p, sizeof p); struct stat st;
    if (stat(p, &st)) { SETERR(2); RET(c, 0xFFFFFFFFu, 1); return; }
    RET(c, S_ISDIR(st.st_mode) ? 0x10 : 0x80, 1);
}
SHIM(GetFileAttributesExW) {
    char wp[1024], p[1024]; w2a(ARG(c, 0), wp, sizeof wp); host_path(wp, p, sizeof p);
    uint32_t out = ARG(c, 2); struct stat st;
    if (ARG(c, 1) != 0 || !out || stat(p, &st)) { SETERR(2); RET(c, 0, 3); return; }
    memset(MEM + out, 0, 36);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = host_vfs_file_ft(p, st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
    RET(c, 1, 3);
}
SHIM(GetFileAttributesExA) {
    char p[1024]; host_path(GSTR(ARG(c, 0)), p, sizeof p); uint32_t out = ARG(c, 2); struct stat st;
    if (!out || stat(p, &st)) { SETERR(2); RET(c, 0, 3); return; }
    memset(MEM + out, 0, 36);
    P32(out, S_ISDIR(st.st_mode) ? 0x10 : 0x80);
    uint64_t ft = host_vfs_file_ft(p, st.st_mtime);
    memcpy(MEM + out + 4, &ft, 8); memcpy(MEM + out + 12, &ft, 8); memcpy(MEM + out + 20, &ft, 8);
    P32(out + 28, (uint32_t)((uint64_t)st.st_size >> 32)); P32(out + 32, (uint32_t)st.st_size);
    RET(c, 1, 3);
}
SHIM(GetDiskFreeSpaceExA) {
    char p[1024]; const char *dir = GSTR(ARG(c, 0));
    if (dir && dir[0]) host_path(dir, p, sizeof p); else snprintf(p, sizeof p, ".");
    struct statvfs vfs;
    if (statvfs(p, &vfs) && statvfs(".", &vfs)) { SETERR(3); RET(c, 0, 4); return; }
    uint64_t avail = (uint64_t)vfs.f_bavail * vfs.f_frsize;
    uint64_t total = (uint64_t)vfs.f_blocks * vfs.f_frsize;
    uint64_t freeb = (uint64_t)vfs.f_bfree * vfs.f_frsize;
    if (ARG(c, 1)) memcpy(MEM + ARG(c, 1), &avail, 8);
    if (ARG(c, 2)) memcpy(MEM + ARG(c, 2), &total, 8);
    if (ARG(c, 3)) memcpy(MEM + ARG(c, 3), &freeb, 8);
    RET(c, 1, 4);
}
SHIM(GetCurrentDirectoryA) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    char d[128]; snprintf(d, sizeof d, "C:\\Games\\%s", game_dir_name());
    uint32_t l = (uint32_t)strlen(d);
    if (n > l) { memcpy(MEM + buf, d, l + 1); RET(c, l, 2); } else RET(c, l + 1, 2);
}
SHIM(GetCurrentDirectoryW) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    char d[128]; snprintf(d, sizeof d, "C:\\Games\\%s", game_dir_name());
    uint32_t l = (uint32_t)strlen(d);
    if (n > l) { a2w_write(buf, d, n); RET(c, l, 2); } else RET(c, l + 1, 2);
}
SHIM(GetFullPathNameA) {
    const char *in = GSTR(ARG(c, 0)); uint32_t n = ARG(c, 1), buf = ARG(c, 2), fp = ARG(c, 3);
    char out[1024];
    if (in[0] && in[1] == ':') snprintf(out, sizeof out, "%s", in);
    else snprintf(out, sizeof out, "C:\\Games\\%s\\%s", game_dir_name(), in);
    uint32_t l = (uint32_t)strlen(out);
    if (n > l) { memcpy(MEM + buf, out, l + 1); if (fp) { char *s = strrchr((char *)MEM + buf, '\\'); P32(fp, s ? buf + (uint32_t)(s - (char *)(MEM + buf)) + 1 : buf); } RET(c, l, 4); }
    else RET(c, l + 1, 4);
}
SHIM(GetFullPathNameW) {
    char in[1024], out[1024]; w2a(ARG(c, 0), in, sizeof in);
    uint32_t n = ARG(c, 1), buf = ARG(c, 2), fp = ARG(c, 3);
    if (in[0] && in[1] == ':') snprintf(out, sizeof out, "%s", in);
    else snprintf(out, sizeof out, "C:\\Games\\%s\\%s", game_dir_name(), in);
    uint32_t l = (uint32_t)strlen(out);
    if (n > l) {
        a2w_write(buf, out, n);
        if (fp) { char *s = strrchr(out, '\\'); P32(fp, s ? buf + 2u * (uint32_t)(s - out + 1) : buf); }
        RET(c, l, 4);
    } else RET(c, l + 1, 4);
}
SHIM(GetDriveTypeA) { RET(c, 3, 1); }   // DRIVE_FIXED

// Oblivion enumerates drive roots at startup to locate its install/save volumes. Report a single
// fixed C: drive; returning an empty list makes the engine abort before creating its window.
SHIM(GetLogicalDriveStringsA) {
    uint32_t n = ARG(c, 0), buf = ARG(c, 1);
    if (buf && n) MEM[buf] = 0;             // empty drive list: Oblivion skips its launcher probe
    (void)n;
    RET(c, 0, 2);
}

// DuplicateHandle is used by the save/load path. Return a new slot that keeps the same underlying
// object alive (FILE handles carry a refcount; other handle kinds are shared by pointer).
SHIM(DuplicateHandle) {
    uint32_t src = ARG(c, 1), out = ARG(c, 3);
    int type = handle_type(src);
    void *obj = type ? handle_get(src, type) : NULL;
    if (!obj || !out) { SETERR(6 /* ERROR_INVALID_HANDLE */); RET(c, 0, 7); return; }
    if (type == H_FILE) file_ref(obj);
    uint32_t dup = handle_new(type, obj);
    if (!dup) { if (type == H_FILE) file_put(obj); SETERR(8 /* ERROR_NOT_ENOUGH_MEMORY */); RET(c, 0, 7); return; }
    P32(out, dup);
    RET(c, 1, 7);
}
SHIM(GetDriveTypeW) { RET(c, 3, 1); }   // DRIVE_FIXED
SHIM(CompareFileTime) {
    uint64_t a, b; memcpy(&a, MEM + ARG(c, 0), 8); memcpy(&b, MEM + ARG(c, 1), 8);
    RET(c, a < b ? 0xFFFFFFFFu : a > b, 2);
}

// ---- FindFirstFile / FindNextFile ------------------------------------------------------------
// A FindObj either streams a single directory (the pre-overlay behaviour) or, for paths under Data/
// with the overlay active, walks a pre-merged snapshot: overwrite/ first, then the mod layers from
// highest priority down, then vanilla Data/. Names are deduplicated case-insensitively, so the
// highest-priority layer providing a name wins.
typedef struct { char name[260]; uint32_t attr; uint64_t ft; uint64_t size; } FindEntry;
typedef struct {
    DIR *d;
    char dir[1024];
    char pat[256];
    FindEntry *entries;               // merged snapshot; NULL while streaming f->d
    int count, cursor;
} FindObj;
static void find_entry_fill(const FindEntry *en, uint32_t out, int wide) {
    memset(MEM + out, 0, wide ? 592 : 320);
    P32(out, en->attr);
    memcpy(MEM + out + 4, &en->ft, 8); memcpy(MEM + out + 12, &en->ft, 8); memcpy(MEM + out + 20, &en->ft, 8);
    P32(out + 28, (uint32_t)(en->size >> 32)); P32(out + 32, (uint32_t)en->size);
    if (wide) a2w_write(out + 44, en->name, 260);
    else snprintf((char *)MEM + out + 44, 260, "%s", en->name);
}
static int find_fill_common(FindObj *f, uint32_t out, int wide) {
    if (f->entries) {
        if (f->cursor >= f->count) return 0;
        find_entry_fill(&f->entries[f->cursor++], out, wide);
        return 1;
    }
    struct dirent *e;
    while ((e = readdir(f->d))) {
        if (e->d_name[0] == '.' && e->d_name[1] == '_') continue;     // exFAT AppleDouble junk
        if (is_mohidden_name(e->d_name) && !ends_with_ci(f->pat, ".mohidden")) continue;
        if (fnmatch(f->pat, e->d_name, FNM_CASEFOLD)) continue;
        char full[1400]; snprintf(full, sizeof full, "%s/%s", f->dir, e->d_name);
        struct stat st; if (stat(full, &st)) continue;
        FindEntry en;
        snprintf(en.name, sizeof en.name, "%s", e->d_name);
        en.attr = S_ISDIR(st.st_mode) ? 0x10 : 0x80;
        en.ft = host_vfs_file_ft(full, st.st_mtime);
        en.size = (uint64_t)st.st_size;
        find_entry_fill(&en, out, wide);
        return 1;
    }
    return 0;
}
static int find_entry_seen(const FindEntry *entries, int count, const char *name) {
    for (int i = 0; i < count; i++) if (!strcasecmp(entries[i].name, name)) return 1;
    return 0;
}
// Data/-relative path -> the directory part alone (its last component may be a find pattern).
static void rel_dirname(const char *sub, char *dir_out, size_t dir_n) {
    const char *slash = strrchr(sub, '/');
    size_t n = slash ? (size_t)(slash - sub) : 0;
    if (n >= dir_n) n = dir_n - 1;
    memcpy(dir_out, sub, n);
    dir_out[n] = 0;
}
static void find_collect_layer(FindEntry *entries, int *count, int cap, const char *dir, const char *pat) {
    DIR *d = opendir(dir);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (*count >= cap) break;
        if (e->d_name[0] == '.' && e->d_name[1] == '_') continue;     // exFAT AppleDouble junk
        // Hiding a file (MO2's "<name>.mohidden") must not shadow a lower layer's copy of it.
        if (is_mohidden_name(e->d_name) && !ends_with_ci(pat, ".mohidden")) continue;
        if (fnmatch(pat, e->d_name, FNM_CASEFOLD)) continue;
        if (find_entry_seen(entries, *count, e->d_name)) continue;     // a higher-priority layer already won
        char full[1400]; snprintf(full, sizeof full, "%s/%s", dir, e->d_name);
        struct stat st; if (stat(full, &st)) continue;
        FindEntry *en = &entries[(*count)++];
        snprintf(en->name, sizeof en->name, "%s", e->d_name);
        en->attr = S_ISDIR(st.st_mode) ? 0x10 : 0x80;
        en->ft = host_vfs_file_ft(full, st.st_mtime);
        en->size = (uint64_t)st.st_size;
    }
    closedir(d);
}
static uint32_t find_open(const char *win, uint32_t out, int wide) {
    char p[1024]; host_path(win, p, sizeof p);
    FindObj *f = calloc(1, sizeof *f);
    if (!f) return 0xFFFFFFFFu;
    char *slash = strrchr(p, '/');
    if (slash) { *slash = 0; snprintf(f->dir, sizeof f->dir, "%s", p[0] ? p : "/"); snprintf(f->pat, sizeof f->pat, "%s", slash + 1); }
    else { snprintf(f->dir, sizeof f->dir, "."); snprintf(f->pat, sizeof f->pat, "%s", p); }
    // f->dir came from host_path(), so it is already the vanilla Data/ directory with the right case.
    char base[1024], rel[1024], sub[1024], subdir[1024];
    int user = 0;
    normalize_win_path(win, rel, sizeof rel, &user, base, sizeof base);
    if (!user && data_subpath(rel, sub, sizeof sub) && vfs_active()) {
        rel_dirname(sub, subdir, sizeof subdir);   // the directory below Data/, without the pattern
        enum { FIND_MAX = 8192 };
        FindEntry *entries = calloc(FIND_MAX, sizeof *entries);
        int count = 0;
        char layer[1400];
        pthread_rwlock_rdlock(&g_vfs_lock);
        if (entries && g_vfs_overwrite[0]) {                            // highest priority first
            snprintf(layer, sizeof layer, subdir[0] ? "%s/%s" : "%s", g_vfs_overwrite, subdir);
            find_collect_layer(entries, &count, FIND_MAX, layer, f->pat);
        }
        if (entries && g_vfs_mod_count > 0) {                            // then the indexed mod layers
            vfs_ensure_index_rdlocked();                                 // may drop/re-take the lock
            if (g_vfs_mod_count > 0 && ends_with_ci(f->pat, ".mohidden")) {
                // The index drops .mohidden entries, so an explicit pattern still scans directly.
                for (int i = g_vfs_mod_count - 1; entries && i >= 0; i--) {
                    if (!g_vfs_mods[i][0]) continue;
                    snprintf(layer, sizeof layer, subdir[0] ? "%s/%s" : "%s", g_vfs_mods[i], subdir);
                    find_collect_layer(entries, &count, FIND_MAX, layer, f->pat);
                }
            } else if (g_vfs_mod_count > 0) {
                char key[1024];
                vfs_fold_rel(key, sizeof key, subdir);
                VfsIdxDir *dir = vfs_idx_dir_find(key);
                for (int i = 0; dir && i < dir->count && count < FIND_MAX; i++) {
                    VfsIdxChild *kid = &dir->children[i];
                    if (fnmatch(f->pat, kid->name, FNM_CASEFOLD)) continue;
                    if (find_entry_seen(entries, count, kid->name)) continue;   // overwrite/ already won
                    struct stat st;
                    if (stat(kid->host_path, &st)) continue;
                    FindEntry *en = &entries[count++];
                    snprintf(en->name, sizeof en->name, "%s", kid->name);
                    en->attr = S_ISDIR(st.st_mode) ? 0x10 : 0x80;
                    en->ft = host_vfs_file_ft(kid->host_path, st.st_mtime);
                    en->size = (uint64_t)st.st_size;
                }
            }
        }
        pthread_rwlock_unlock(&g_vfs_lock);
        find_collect_layer(entries, &count, FIND_MAX, f->dir, f->pat);   // vanilla Data/ fills the gaps
        if (!entries || !count) { free(entries); free(f); SETERR(2); return 0xFFFFFFFFu; }
        f->entries = entries; f->count = count;
        find_entry_fill(&f->entries[f->cursor++], out, wide);
        return handle_new(H_FIND, f);
    }
    f->d = opendir(f->dir);
    if (!f->d || !find_fill_common(f, out, wide)) { if (f->d) closedir(f->d); free(f); SETERR(2); return 0xFFFFFFFFu; }
    return handle_new(H_FIND, f);
}
SHIM(FindFirstFileA) { RET(c, find_open(GSTR(ARG(c, 0)), ARG(c, 1), 0), 2); }
SHIM(FindFirstFileExW) { char p[1024]; w2a(ARG(c, 0), p, sizeof p); RET(c, find_open(p, ARG(c, 2), 1), 6); }
SHIM(FindNextFileA) {
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    int ok = f && find_fill_common(f, ARG(c, 1), 0);
    if (!ok) SETERR(18);    // ERROR_NO_MORE_FILES
    RET(c, ok, 2);
}
SHIM(FindNextFileW) {
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    int ok = f && find_fill_common(f, ARG(c, 1), 1);
    if (!ok) SETERR(18);    // ERROR_NO_MORE_FILES
    RET(c, ok, 2);
}
SHIM(FindClose) {
    FindObj *f = handle_get(ARG(c, 0), H_FIND);
    if (f) { if (f->d) closedir(f->d); free(f->entries); free(f); handle_close(ARG(c, 0)); }
    RET(c, 1, 1);
}

// ---- INI profile functions (Fallout.ini & friends) -------------------------------------------
static int ini_read_host(const char *p, const char *sec, const char *key, char *out, size_t n) {
    FILE *f = fopen(p, "r");
    if (!f) return 0;
    char line[2048], cur[256] = ""; int found = 0;
    while (fgets(line, sizeof line, f)) {
        char *s = line; while (*s == ' ' || *s == '\t') s++;
        if (*s == '[') { char *e = strchr(s, ']'); if (e) { *e = 0; snprintf(cur, sizeof cur, "%s", s + 1); } continue; }
        if (strcasecmp(cur, sec)) continue;
        char *eq = strchr(s, '='); if (!eq) continue;
        *eq = 0; char *k = s, *v = eq + 1;
        for (char *t = eq - 1; t >= k && (*t == ' ' || *t == '\t'); t--) *t = 0;
        if (strcasecmp(k, key)) continue;
        v[strcspn(v, "\r\n")] = 0;
        while (*v == ' ' || *v == '\t') v++;
        size_t vl = strlen(v);
        while (vl && (v[vl - 1] == ' ' || v[vl - 1] == '\t')) v[--vl] = 0;
        // Windows strips one pair of matching surrounding quotes from profile values
        if (vl >= 2 && (v[0] == '"' || v[0] == '\'') && v[vl - 1] == v[0]) { v[vl - 1] = 0; v++; }
        snprintf(out, n, "%s", v); found = 1; break;
    }
    fclose(f);
    return found;
}
static int ini_get(const char *file, const char *sec, const char *key, char *out, size_t n) {
    char p[1024]; host_path(file, p, sizeof p);
    const char *slash = strrchr(p, '/');
    const char *leaf = slash ? slash + 1 : p;
    // JIP LN NVSE FalloutCustom.ini override: keys in a sibling FalloutCustom.ini take precedence over
    // FALLOUT.INI and FalloutPrefs.ini while writes continue targeting the original INI file.
    if (!strcasecmp(leaf, "FALLOUT.INI") || !strcasecmp(leaf, "FalloutPrefs.ini")) {
        char custom_p[1024];
        if (slash) snprintf(custom_p, sizeof custom_p, "%.*s/FalloutCustom.ini", (int)(slash - p), p);
        else snprintf(custom_p, sizeof custom_p, "FalloutCustom.ini");
        if (ini_read_host(custom_p, sec, key, out, n)) {
            if (trace_files()) fprintf(stderr, "[ini] read %s -> FalloutCustom.ini (%s) section=%s key=%s\n", file, custom_p, sec, key);
            return 1;
        }
    }
    int found = ini_read_host(p, sec, key, out, n);
    if (trace_files()) fprintf(stderr,"[ini] read %s (%s) section=%s key=%s found=%d\n",file,p,sec,key,found);
    return found;
}
SHIM(GetPrivateProfileStringA) {
    const char *sec = GSTR(ARG(c, 0)), *key = GSTR(ARG(c, 1)), *def = GSTR(ARG(c, 2));
    uint32_t buf = ARG(c, 3), n = ARG(c, 4); const char *file = GSTR(ARG(c, 5));
    char v[2048];
    if (!sec || !key || !ini_get(file, sec, key, v, sizeof v)) snprintf(v, sizeof v, "%s", def ? def : "");
    uint32_t l = (uint32_t)strlen(v); if (l >= n) l = n - 1;
    memcpy(MEM + buf, v, l); MEM[buf + l] = 0;
    RET(c, l, 6);
}
SHIM(GetPrivateProfileIntA) {
    char v[256];
    uint32_t r = ini_get(GSTR(ARG(c, 3)), GSTR(ARG(c, 0)), GSTR(ARG(c, 1)), v, sizeof v) ? (uint32_t)strtol(v, NULL, 0) : ARG(c, 2);
    RET(c, r, 4);
}
// Under the static recompiler, Fallout 3's float formatting occasionally emits non-numeric
// strings (e.g. 0.000D, ?00.0000, D0.0000, I000.0000, <5000.0000) when writing INI settings.
// Guard all Bethesda float keys (f[A-Z]*) so corrupted values never overwrite valid settings
// (keeping the previous valid value, a stock default, or skipping the corrupted write).
static int is_float_ini_key(const char *key) {
    return key && key[0] == 'f' && key[1] >= 'A' && key[1] <= 'Z';
}

static int float_setting_valid(const char *s) {
    if (!s || !*s) return 0;
    char *end = NULL;
    errno = 0;
    (void)strtod(s, &end);
    if (end == s || errno == ERANGE) return 0;
    while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') end++;
    return *end == 0;
}

static const char *float_setting_default(const char *key) {
    if (!strcasecmp(key, "fMouseSensitivity")) return "0.0020";
    if (!strcasecmp(key, "fXenonVertLookSpeed")) return "1200.0000";
    if (!strcasecmp(key, "fXenonHorizLookSpeed")) return "1500.0000";
    return NULL;
}

// INI write: replace key in its section, or append to the section, or append a new section.
// A NULL key deletes the section, a NULL value deletes the key (Windows semantics).
SHIM(WritePrivateProfileStringA) {
    const char *sec = GSTR(ARG(c, 0)), *key = GSTR(ARG(c, 1)), *val = GSTR(ARG(c, 2)), *file = GSTR(ARG(c, 3));
    char valbuf[64];
    if (key && val && file && is_float_ini_key(key) && !float_setting_valid(val)) {
        char previous[64];
        const char *fallback = float_setting_default(key);
        if (sec && ini_get(file, sec, key, previous, sizeof previous) && float_setting_valid(previous)) {
            snprintf(valbuf, sizeof valbuf, "%s", previous);
            if (trace_files()) fprintf(stderr, "[ini] preserved %s=%s (rejected %s)\n", key, valbuf, val);
            val = valbuf;
        } else if (fallback) {
            snprintf(valbuf, sizeof valbuf, "%s", fallback);
            if (trace_files()) fprintf(stderr, "[ini] repaired %s=%s -> %s\n", key, val, valbuf);
            val = valbuf;
        } else {
            if (trace_files()) fprintf(stderr, "[ini] skipped corrupted float %s=%s\n", key, val);
            RET(c, 1, 4);
            return;
        }
    }
    char read_p[1024], write_p[1024];
    host_path(file, read_p, sizeof read_p);
    host_path_for_write(file, write_p, sizeof write_p);
    FILE *f = fopen(read_p, "r");
    size_t cap = 1 << 16, len = 0; char *out = malloc(cap); out[0] = 0;
#define APPEND(str) do { size_t l_ = strlen(str); while (len + l_ + 1 > cap) { cap *= 2; out = realloc(out, cap); } memcpy(out + len, str, l_ + 1); len += l_; } while (0)
    char line[2048], cur[256] = ""; int in_sec = 0, done = 0, seen_sec = 0;
    while (f && fgets(line, sizeof line, f)) {
        char *t = line; while (*t == ' ' || *t == '\t') t++;
        if (*t == '[') {
            if (in_sec && !done && key && val) { char kv[2300]; snprintf(kv, sizeof kv, "%s=%s\n", key, val); APPEND(kv); done = 1; }
            char *e = strchr(t, ']'); if (e) { size_t n = (size_t)(e - t - 1); if (n >= sizeof cur) n = sizeof cur - 1; memcpy(cur, t + 1, n); cur[n] = 0; }
            in_sec = !strcasecmp(cur, sec); if (in_sec) seen_sec = 1;
            if (in_sec && !key) continue;                       // deleting the section header
            APPEND(line); continue;
        }
        if (in_sec) {
            if (!key) continue;                                 // deleting the whole section
            char *eq = strchr(t, '=');
            if (eq) {
                char k[256]; size_t n = (size_t)(eq - t); while (n && (t[n - 1] == ' ' || t[n - 1] == '\t')) n--;
                if (n >= sizeof k) n = sizeof k - 1;
                memcpy(k, t, n); k[n] = 0;
                if (!strcasecmp(k, key)) {
                    if (val && !done) { char kv[2300]; snprintf(kv, sizeof kv, "%s=%s\n", key, val); APPEND(kv); }
                    done = 1; continue;
                }
            }
        }
        APPEND(line);
    }
    if (f) fclose(f);
    if (key && val && !done) {
        char kv[2600];
        if (in_sec) snprintf(kv, sizeof kv, "%s=%s\n", key, val);
        else snprintf(kv, sizeof kv, "%s[%s]\n%s=%s\n", len && out[len - 1] != '\n' ? "\n" : "", sec, key, val);
        if (seen_sec && !in_sec) {
            // section exists but was not the last one: rewrite by inserting after its header
            char hdr[300]; snprintf(hdr, sizeof hdr, "[%s]", sec);
            char *h = strcasestr(out, hdr);
            if (h) { char *nl = strchr(h, '\n'); size_t at = nl ? (size_t)(nl - out) + 1 : len; char ins[2300]; snprintf(ins, sizeof ins, "%s=%s\n", key, val);
                     size_t il = strlen(ins); while (len + il + 1 > cap) { cap *= 2; out = realloc(out, cap); }
                     memmove(out + at + il, out + at, len - at + 1); memcpy(out + at, ins, il); len += il; }
        } else APPEND(kv);
    }
#undef APPEND
    FILE *w = fopen(write_p, "w");
    if (w) { fwrite(out, 1, len, w); fclose(w); }
    free(out);
    RET(c, w != NULL, 4);
}

SHIM_TABLE(file_shims,
    E(CreateFileA) E(CreateFileW) E(ReadFile) E(WriteFile) E(ReadFileEx) E(WriteFileEx) E(PeekNamedPipe)
    E(GetFileTime) E(SetFileTime) E(GetFileInformationByHandle) E(GetFileSize) E(GetFileSizeEx) E(SetFilePointer)
    E(SetFilePointerEx) E(SetEndOfFile) E(FlushFileBuffers) E(DeleteFileA) E(MoveFileA) E(MoveFileExW) E(CopyFileA)
    E(CreateDirectoryA) E(GetFileAttributesA) E(GetFileAttributesW) E(GetFileAttributesExA) E(GetFileAttributesExW)
    E(GetDiskFreeSpaceExA) E(GetCurrentDirectoryA) E(GetCurrentDirectoryW) E(GetFullPathNameA) E(GetFullPathNameW)
    E(GetDriveTypeA) E(GetDriveTypeW)
    E(CompareFileTime) E(FindFirstFileA) E(FindFirstFileExW) E(FindNextFileA) E(FindNextFileW) E(FindClose)
    E(GetPrivateProfileStringA) E(GetPrivateProfileIntA) E(WritePrivateProfileStringA)
    E(DuplicateHandle) E(GetLogicalDriveStringsA))
