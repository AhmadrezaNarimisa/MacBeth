// The MacBeth side of FME's mod-compatibility scanner (upstream/recomp/host/fme_macbeth_shim.c).
//
// Builds synthetic TES4 plugins in a scratch directory and scans them through the bridge the mod
// manager uses, checking the four verdicts FME's scanner can return plus the last-run reader for
// fme_missing.tsv. The same binary is built twice by fme_compat_bridge_test.py: once as a WITH_FME
// build linked against the real upstream/fme sources, and once without WITH_FME, where the bridge
// must report itself unavailable and never claim to have scanned anything.
#include <assert.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stddef.h>
#include "FNVGuestMemory.h"
#include "host.h"
#include "fme_macbeth_shim.h"
// The two headers never meet in the build (fme_compat.h belongs to the extension's own runtime view),
// but the scan does hand one struct to the other, so their layouts and verdict values are pinned here.
#include "fme_compat.h"
_Static_assert(sizeof(FmeMacbethCompat) == sizeof(FMECompat), "FmeMacbethCompat must match FMECompat");
_Static_assert(offsetof(FmeMacbethCompat, report) == offsetof(FMECompat, report),
               "the report must sit at the same offset");
_Static_assert(FME_MACBETH_COMPAT_PLAIN == FME_COMPAT_PLAIN, "PLAIN must be FME's PLAIN");
_Static_assert(FME_MACBETH_COMPAT_OK == FME_COMPAT_OK, "OK must be FME's OK");
_Static_assert(FME_MACBETH_COMPAT_PARTIAL == FME_COMPAT_PARTIAL, "PARTIAL must be FME's PARTIAL");
_Static_assert(FME_MACBETH_COMPAT_NO == FME_COMPAT_NO, "NO must be FME's NO");

uint8_t *MEM;
int64_t rt_budget = INT64_MAX;
int host_import_count;
HostImport host_imports[MAX_IMPORTS];

static int failed;
static void check(const char *what, int good) {
    printf("%s: %s\n", good ? "PASS" : "FAIL", what);
    failed += !good;
}

// ---- stubs for the parts of the runtime a compatibility scan never reaches --------------------------
// A scan reads the plugin file and walks its SCRIPT/SCDA sub-records; it touches no guest memory, no
// guest code and no host function, so every guest-facing entry point here is a trap.
void rt_import_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void rt_script_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void rt_fallback(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void rt_call(CPU *c, uint32_t a) { rt_trap(c, TRAP_NOFN, a); }
void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    fprintf(stderr, "unexpected trap %d at %#x\n", code, addr);
    abort();
}
uint64_t rt_rdtsc(void) { return 0; }
void rt_cpuid(CPU *c) { (void)c; }
void rt_lock(void) {}
void rt_unlock(void) {}
void rt_calltrace_dump(void) {}
int rt_has_fn(uint32_t a) { (void)a; return 0; }
uint32_t gmalloc(uint32_t n) {
    static uint32_t at = 0x1000;
    uint32_t p = at;
    at += (n + 15) & ~15u;
    memset(MEM + p, 0, n);
    return p;
}
void gfree(uint32_t p) { (void)p; }
uint32_t grealloc(uint32_t p, uint32_t n) { (void)p; return gmalloc(n); }
static struct { uint32_t lo, hi; } reservations[8];
static int reservations_n;
int gheap_reserve_fixed(uint32_t lo, uint32_t hi) {
    if (lo >= hi) return 0;
    for (int i = 0; i < reservations_n; i++)
        if (lo < reservations[i].hi && reservations[i].lo < hi) return 0;
    if (reservations_n == 8) return 0;
    reservations[reservations_n].lo = lo;
    reservations[reservations_n].hi = hi;
    reservations_n++;
    return 1;
}
int host_vm_reserve_fixed(uint32_t lo, uint32_t hi) { return gheap_reserve_fixed(lo, hi); }
const char *host_game_dir(void) { return "/tmp/fme-compat-bridge-fixture"; }
void host_path(const char *win, char *out, size_t n) { snprintf(out, n, "%s", win); }
void host_vfs_resolve_read(const char *rel, char *out, size_t n) { snprintf(out, n, "READ:%s", rel); }
void host_vfs_resolve_write(const char *rel, char *out, size_t n, int copy) {
    snprintf(out, n, "WRITE%s:%s", copy ? "+COPY" : "", rel);
}
void host_vfs_list_dir(const char *rel, void (*cb)(const char *, int, void *), void *ctx) {
    (void)rel;
    (void)cb;
    (void)ctx;
}
void input_keyboard_state(uint8_t out[256]) { memset(out, 0, 256); }
void input_mouse_buttons(uint8_t out[8]) { memset(out, 0, 8); }
void input_set_scancode_disabled(int sc, int disabled) { (void)sc; (void)disabled; }
int input_is_scancode_disabled(int sc) { (void)sc; return 0; }
int input_is_script_held(int sc) { (void)sc; return 0; }
void input_script_hold_scancode(int sc) { (void)sc; }
void input_script_release_scancode(int sc) { (void)sc; }
void input_script_tap_buffered(int sc) { (void)sc; }

// ---- the synthetic TES4 plugin writer -------------------------------------------------------------
// A plugin is a 24-byte TES4 record header with no sub-records, followed by one GRUP holding one
// SCPT record per script. The SCPT record carries SCDA (the compiled script bytes) and its header's
// trailing "form id" word is the script's FormID; nothing else is needed for the scan.
typedef struct {
    uint8_t *p;
    size_t n, cap;
} Buf;

static void buf_need(Buf *b, size_t extra) {
    if (b->n + extra <= b->cap) return;
    size_t cap = b->cap ? b->cap : 256;
    while (cap < b->n + extra) cap *= 2;
    uint8_t *p = realloc(b->p, cap);
    if (!p) abort();
    b->p = p;
    b->cap = cap;
}
static void buf_bytes(Buf *b, const void *d, size_t n) {
    buf_need(b, n);
    memcpy(b->p + b->n, d, n);
    b->n += n;
}
static void buf_tag(Buf *b, const char *tag) { buf_bytes(b, tag, 4); }
static void buf_u16(Buf *b, uint16_t v) { buf_bytes(b, &v, 2); }
static void buf_u32(Buf *b, uint32_t v) { buf_bytes(b, &v, 4); }

// A script command inside SCDA: opcode, length, payload.
static void scda_command(Buf *b, uint16_t op, const void *payload, size_t len) {
    buf_u16(b, op);
    buf_u16(b, (uint16_t)len);
    if (len) buf_bytes(b, payload, len);
}

// Builds <dir>/<name> with one SCPT record whose single SCDA holds `cmds` copies of `op` (and, when
// `extra_op` is non-zero, one copy of that too). Returns the full path in `out_path`.
static void write_plugin(const char *dir, const char *name, const uint16_t *ops, size_t op_count,
                         char *out_path, size_t cap) {
    Buf scda = {0};
    for (size_t i = 0; i < op_count; i++) scda_command(&scda, ops[i], NULL, 0);

    // SCDA is a sub-record: 4-byte tag, 2-byte length, then the compiled script.
    Buf scpt = {0};
    buf_tag(&scpt, "SCDA");
    buf_u16(&scpt, (uint16_t)scda.n);
    buf_bytes(&scpt, scda.p, scda.n);

    // A Fallout 3 / New Vegas / Skyrim record header is 24 bytes: tag, dataSize, flags, form id,
    // version control, form version, unknown.
    Buf record = {0};
    buf_tag(&record, "SCPT");
    buf_u32(&record, (uint32_t)scpt.n);   // dataSize
    buf_u32(&record, 0);                  // flags: uncompressed
    buf_u32(&record, 0x00080000u);        // form id
    buf_u32(&record, 0);                  // version control
    buf_u16(&record, 15);                 // form version
    buf_u16(&record, 0);                  // unknown
    buf_bytes(&record, scpt.p, scpt.n);

    // ...and so is a GRUP header: tag, group size (excluding the header), label, type, stamp,
    // unknown, version, unknown.
    Buf grupHdr = {0};
    buf_tag(&grupHdr, "GRUP");
    buf_u32(&grupHdr, (uint32_t)record.n);   // dataSize
    buf_tag(&grupHdr, "SCPT");              // group label
    buf_u32(&grupHdr, 0);                    // group type
    buf_u16(&grupHdr, 0);                    // stamp
    buf_u16(&grupHdr, 0);                    // unknown
    buf_u16(&grupHdr, 15);                   // version
    buf_u16(&grupHdr, 0);                    // unknown

    Buf tes4 = {0};
    buf_tag(&tes4, "TES4");
    buf_u32(&tes4, 0);        // no sub-records in the file header
    buf_u32(&tes4, 0);        // flags
    buf_u32(&tes4, 0x00000000u);
    buf_u32(&tes4, 0);        // version control
    buf_u16(&tes4, 15);       // form version
    buf_u16(&tes4, 0);        // unknown

    Buf file = {0};
    buf_bytes(&file, tes4.p, tes4.n);
    buf_bytes(&file, grupHdr.p, grupHdr.n);
    buf_bytes(&file, record.p, record.n);

    snprintf(out_path, cap, "%s/%s", dir, name);
    FILE *f = fopen(out_path, "wb");
    if (!f) abort();
    fwrite(file.p, 1, file.n, f);
    fclose(f);

    free(scda.p);
    free(scpt.p);
    free(grupHdr.p);
    free(record.p);
    free(tes4.p);
    free(file.p);
}

static void write_text(const char *path, const char *text) {
    FILE *f = fopen(path, "wb");
    if (!f) abort();
    fputs(text, f);
    fclose(f);
}

// The statuses FME uses, restated so the test does not need upstream/fme/fme_compat.h.
enum { PLAIN = 0, OK = 1, PARTIAL = 2, NO = 3 };

// Opcodes the scan treats differently:
//   0x1400 GetNVSEVersion  - NVSE, implemented natively by FME.
//   0x2200 GetLNVersion     - JIP LN NVSE's first command: catalogued, not implemented (a report stub).
//   0x7f00+                - FME's own command range, always available.
// The three extender plugins the last two batches complete, at the opcodes each registers them at: Project Nevada's
// pn_nvse.dll from 0x2125, and the JIP LN NVSE / JohnnyGuitar NVSE commands Just Assorted Mods calls. The opcodes are
// JIP's own registration comments in jip_nvse.cpp (/*2741*/REG_CMD(StopIdle), /*284B*/REG_CMD_ARR(GetNifBlockTranslation))
// and plugin_names.txt, which lists them the same way.
#define OP_NVSE_VERSION 0x1400u
#define OP_JIP_VERSION 0x2200u
#define OP_PN_BASE 0x2125u              /* PN_GetProjectileExplosion, with PN_GetConditionDamagePenalty at 0x212B */
#define OP_PN_SET_EXPL_FORCE 0x2129u
#define OP_PN_LISTCLEAR 0x212Au
#define OP_PN_SET_COND_DMG 0x212Cu
#define OP_JIP_STOPIDLE 0x2741u                /* JIP LN NVSE */
#define OP_JIP_NIFBLOCKTRANSLATION 0x284Bu
#define OP_JG_HIGHLIGHTBODYPARTALT 0x317Au     /* JohnnyGuitar NVSE */

int main(int argc, char **argv) {
    const char *dir = argc > 1 ? argv[1] : ".";
    void *window = fnv_reserve_guest();
    if (!window || window == MAP_FAILED) return 1;
    MEM = window;

    const int available = fme_macbeth_compat_available();
    printf("compat bridge available: %d\n", available);

    char path[512];
    FmeMacbethCompat r;

    if (!available) {
        // ---- non-FME build: everything reports UNAVAILABLE and never claims a scan --------------
        check("non-FME build reports the bridge unavailable", fme_macbeth_compat_available() == 0);
        const uint16_t ops[1] = {OP_NVSE_VERSION};
        write_plugin(dir, "NonFme.esp", ops, 1, path, sizeof path);
        memset(&r, 0xAB, sizeof r);
        check("a scan is refused", fme_macbeth_compat_scan_plugin(path, &r) == 0);
        check("...and the result is UNAVAILABLE", r.status == FME_MACBETH_COMPAT_UNAVAILABLE);
        check("...with no counted scripts/commands/calls",
              r.scripts == 0 && r.commands == 0 && r.calls == 0 && r.missing == 0 && r.missing_calls == 0);
        check("...and an empty report", r.report[0] == 0);
        char text[256];
        memset(text, 0xAB, sizeof text);
        check("last_run on a non-FME build reports nothing",
              fme_macbeth_compat_last_run(path, NULL, text, sizeof text) == 0 && text[0] == 0);
        char tsv[512];
        snprintf(tsv, sizeof tsv, "%s/fme_missing.tsv", dir);
        write_text(tsv, "1400\tGetNVSEVersion\tNVSE\t3\tNoExtender.esp\n");
        memset(text, 0xAB, sizeof text);
        check("last_run stays empty even with a tsv present",
              fme_macbeth_compat_last_run(tsv, NULL, text, sizeof text) == 0 && text[0] == 0);
        munmap(window, (size_t)1 << 32);
        printf("%s\n", failed ? "FAILED" : "PASS: non-FME bridge reports itself unavailable");
        return failed ? 1 : 0;
    }

    // ---- WITH_FME: the four verdicts -------------------------------------------------------------
    check("FME build reports the bridge available", available == 1);

    // PLAIN: a plugin whose scripts call only base-game opcodes.
    uint16_t plain_ops[3] = {0x0010u, 0x0011u, 0x1000u};
    write_plugin(dir, "PlainMod.esp", plain_ops, 3, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("a plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("plain plugin: PLAIN", r.status == PLAIN);
    check("plain plugin: one script found", r.scripts == 1);
    check("plain plugin: no extender commands", r.commands == 0 && r.calls == 0);
    check("plain plugin: nothing missing", r.missing == 0 && r.missing_calls == 0);
    check("plain plugin: report says it runs as on any game", strstr(r.report, "no script-extender commands") != NULL);

    // OK: NVSE's GetNVSEVersion, implemented natively.
    const uint16_t ok_ops[2] = {OP_NVSE_VERSION, 0x0010u};
    write_plugin(dir, "NvseReady.esp", ok_ops, 2, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("NVSE plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("NVSE plugin: OK", r.status == OK);
    check("NVSE plugin: one extender command, one call", r.commands == 1 && r.calls == 1);
    check("NVSE plugin: nothing missing", r.missing == 0 && r.missing_calls == 0);
    check("NVSE plugin: report counts NVSE commands", strstr(r.report, "NVSE:") != NULL);

    // PARTIAL: five implemented calls against one unimplemented (1 of 6 calls < 25%).
    const uint16_t partial_ops[6] = {OP_NVSE_VERSION, OP_NVSE_VERSION, OP_NVSE_VERSION,
                                     OP_NVSE_VERSION, OP_NVSE_VERSION, OP_JIP_VERSION};
    write_plugin(dir, "MostlyFine.esp", partial_ops, 6, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("mixed plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("mixed plugin: PARTIAL", r.status == PARTIAL);
    check("mixed plugin: two commands, six calls", r.commands == 2 && r.calls == 6);
    check("mixed plugin: one missing command, one missing call", r.missing == 1 && r.missing_calls == 1);
    check("mixed plugin: report lists the JIP owner", strstr(r.report, "JIP LN NVSE") != NULL);

    // NO: only unimplemented plugin commands (>= 25% of the calls missing).
    const uint16_t no_ops[4] = {OP_JIP_VERSION, OP_JIP_VERSION, OP_JIP_VERSION, OP_JIP_VERSION};
    write_plugin(dir, "MissingStuff.esp", no_ops, 4, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("unimplemented plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("unimplemented plugin: NO", r.status == NO);
    check("unimplemented plugin: every call is missing", r.missing_calls == r.calls && r.calls == 4);
    check("unimplemented plugin: report lists the missing command", strstr(r.report, "GetLNVersion") != NULL);

    // Unknown plugin opcodes (no registry entry) still count as "not available yet".
    const uint16_t unknown_ops[3] = {0x5a5au, 0x5a5au, 0x5a5au};
    write_plugin(dir, "UnknownOps.esp", unknown_ops, 3, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("unknown opcodes are scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("unknown opcodes: NO", r.status == NO);
    check("unknown opcodes: report names the raw opcode", strstr(r.report, "opcode 0x5A5A") != NULL);

    // ---- The batches MacBeth added: Project Nevada, and Just Assorted Mods' JIP/JohnnyGuitar commands ----
    // Every command these mods call is registered and implemented, so a plugin using them scans as OK (Ready, with
    // nothing missing). All eight of Project Nevada's opcodes: 0x2125-0x2128 are the projectile/explosion commands,
    // 0x2129 is PN_SetExplosionForce, 0x212a PN_ListClear, 0x212b PN_GetConditionDamagePenalty and 0x212c
    // PN_SetConditionDamagePenalty. The second plugin mixes JIP's StopIdle and GetNifBlockTranslation (0x2741, 0x284b),
    // JohnnyGuitar's HighlightBodyPartAlt (0x317a) with Project Nevada's ListClear, as a JAM install does.
    const uint16_t pn_ops[8] = {OP_PN_BASE,     0x2126u,        0x2127u,        0x2128u,
                                OP_PN_SET_EXPL_FORCE, OP_PN_LISTCLEAR, 0x212Bu, OP_PN_SET_COND_DMG};
    write_plugin(dir, "ProjectNevadaCore.esp", pn_ops, 8, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("Project Nevada's plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("Project Nevada: OK (Ready)", r.status == OK);
    check("Project Nevada: eight commands, eight calls", r.commands == 8 && r.calls == 8);
    check("Project Nevada: nothing missing", r.missing == 0 && r.missing_calls == 0);
    check("Project Nevada: report names the owner", strstr(r.report, "Project Nevada") != NULL);

    // Just Assorted Mods calls nine: SetIdleAnimPath (0x22ac), GetSelectedItemRef (0x270b), StopIdle (0x2741),
    // RefreshItemsList (0x27e8), ShowQuantityMenu (0x2825), GetNifBlockTranslation (0x284b), GetAnimSequenceFrequency
    // (0x285f), PlayAnimSequence (0x2904) and JohnnyGuitar's HighlightBodyPartAlt (0x317a).
    const uint16_t jam_ops[9] = {0x22acu,         0x270bu,         OP_JIP_STOPIDLE, 0x27e8u,        0x2825u,
                                 OP_JIP_NIFBLOCKTRANSLATION, 0x285fu, 0x2904u, OP_JG_HIGHLIGHTBODYPARTALT};
    write_plugin(dir, "JustAssortedMods.esp", jam_ops, 9, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("the JAM plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("JAM: OK (Ready)", r.status == OK);
    check("JAM: nine commands, nine calls", r.commands == 9 && r.calls == 9);
    check("JAM: nothing missing", r.missing == 0 && r.missing_calls == 0);
    check("JAM: report lists both extender owners", strstr(r.report, "JIP LN NVSE") != NULL &&
                                                      strstr(r.report, "JohnnyGuitar NVSE") != NULL);

    // ---- TTW Phase 0 + 1 + 2: ShowOff NVSE, TTW NVSE, JohnnyGuitar, and core JIP LN ----
    const uint16_t showoff_ops[3] = {0x3C93u, 0x3CE0u, 0x3D69u};
    write_plugin(dir, "ShowOffCheck.esp", showoff_ops, 3, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("ShowOff plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("ShowOff: catalogued under ShowOff NVSE", strstr(r.report, "ShowOff NVSE") != NULL);
    check("ShowOff: 0x3CE0 is implemented (2 of 3 missing)", r.commands == 3 && r.calls == 3 && r.missing == 2);
    check("ShowOff: not reported as raw opcode 0x3CE0", strstr(r.report, "0x3CE0") == NULL);

    const uint16_t ttw_ops[3] = {0x3800u, 0x3806u, 0x3808u};
    write_plugin(dir, "TtwCheck.esp", ttw_ops, 3, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("TTW plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("TTW: catalogued under TTW NVSE", strstr(r.report, "TTW NVSE") != NULL);
    check("TTW: SetPCYoung, TTW_GetPlugins, TTW_EnableRadioFix are OK (0 missing)",
          r.status == OK && r.commands == 3 && r.calls == 3 && r.missing == 0 && r.missing_calls == 0);

    const uint16_t yupttw_ops[2] = {0x3CE0u, 0x27F5u};
    write_plugin(dir, "YupttwCheck.esp", yupttw_ops, 2, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("YUPTTW commands are scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("YUPTTW: GetActorHasBaseFlag and GetActorValueModifier are OK (0 missing)",
          r.status == OK && r.commands == 2 && r.calls == 2 && r.missing == 0 && r.missing_calls == 0);

    const uint16_t ttw_p2_ops[15] = {0x2892u, 0x317Eu, 0x31EEu, 0x31E4u, 0x31E5u, 0x3165u, 0x2266u, 0x280Bu,
                                     0x2759u, 0x26EDu, 0x26EEu, 0x2606u, 0x224Eu, 0x286Bu, 0x26CEu};
    write_plugin(dir, "TtwPhase2.esp", ttw_p2_ops, 15, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("TTW Phase 2 plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("TTW Phase 2: all 15 commands are OK (0 missing)",
          r.status == OK && r.commands == 15 && r.calls == 15 && r.missing == 0 && r.missing_calls == 0);

    // ---- TTW Phase 2B: remaining 13 JIP LN utilities ----
    const uint16_t ttw_p2b_ops[13] = {0x283Fu, 0x2862u, 0x2863u, 0x2836u, 0x2840u, 0x2841u, 0x2822u,
                                      0x2844u, 0x2754u, 0x2755u, 0x27C9u, 0x2810u, 0x2895u};
    write_plugin(dir, "TtwPhase2B.esp", ttw_p2b_ops, 13, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("TTW Phase 2B plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("TTW Phase 2B: all 13 JIP LN utilities are OK (0 missing)",
          r.status == OK && r.commands == 13 && r.calls == 13 && r.missing == 0 && r.missing_calls == 0);

    // ---- TTW Phase 3: 6 JIP LN event handlers + GetProjectileRefImpactRef ----
    const uint16_t ttw_p3_ops[7] = {0x279Au, 0x279Bu, 0x28B0u, 0x28AFu, 0x287Bu, 0x2878u, 0x28B3u};
    write_plugin(dir, "TtwPhase3.esp", ttw_p3_ops, 7, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("TTW Phase 3 plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("TTW Phase 3: all 7 event-handler commands are OK (0 missing)",
          r.status == OK && r.commands == 7 && r.calls == 7 && r.missing == 0 && r.missing_calls == 0);

    // ---- TTW Phase 4: optional patches, unique items, Rock-It Launcher ----
    const uint16_t ttw_p4_ops[4] = {0x27EEu, 0x27EFu, 0x28A1u, 0x28D7u};
    write_plugin(dir, "TtwPhase4.esp", ttw_p4_ops, 4, path, sizeof path);
    memset(&r, 0, sizeof r);
    check("TTW Phase 4 plugin is scanned", fme_macbeth_compat_scan_plugin(path, &r) == 1);
    check("TTW Phase 4: all 4 commands are OK (0 missing)",
          r.status == OK && r.commands == 4 && r.calls == 4 && r.missing == 0 && r.missing_calls == 0);

    // Robustness: an unreadable file is refused; a readable one that is not a plugin (or is cut
    // short) reads as "no scripts", which is the truthful verdict for it.
    memset(&r, 0, sizeof r);
    snprintf(path, sizeof path, "%s/DoesNotExist.esp", dir);
    check("a missing plugin is refused", fme_macbeth_compat_scan_plugin(path, &r) == 0);
    check("...with UNAVAILABLE so the UI can tell it from PLAIN",
          r.status == FME_MACBETH_COMPAT_UNAVAILABLE);
    snprintf(path, sizeof path, "%s/Empty.esp", dir);
    write_text(path, "");
    memset(&r, 0, sizeof r);
    check("an empty file scans as PLAIN with no scripts",
          fme_macbeth_compat_scan_plugin(path, &r) == 1 && r.status == PLAIN && r.scripts == 0);
    snprintf(path, sizeof path, "%s/Truncated.esp", dir);
    write_text(path, "TES4\xff\xff\xff\x7f");
    memset(&r, 0, sizeof r);
    check("a truncated header scans as PLAIN with no scripts",
          fme_macbeth_compat_scan_plugin(path, &r) == 1 && r.status == PLAIN && r.scripts == 0);
    check("a NULL path is refused", fme_macbeth_compat_scan_plugin(NULL, &r) == 0);
    check("a NULL out is refused", fme_macbeth_compat_scan_plugin(path, NULL) == 0);

    // Repeated scans are stable: the registry is built once and the scan keeps no per-file state.
    const uint16_t again_ops[1] = {OP_NVSE_VERSION};
    write_plugin(dir, "Again.esp", again_ops, 1, path, sizeof path);
    FmeMacbethCompat first, second;
    memset(&first, 0, sizeof first);
    memset(&second, 0, sizeof second);
    fme_macbeth_compat_scan_plugin(path, &first);
    fme_macbeth_compat_scan_plugin(path, &second);
    check("a second scan of the same file gives the same verdict",
          first.status == second.status && first.commands == second.commands &&
              first.calls == second.calls && !strcmp(first.report, second.report));

    // ---- last run: fme_missing.tsv ----------------------------------------------------------------
    char tsv[512], text[4096];
    snprintf(tsv, sizeof tsv, "%s/fme_missing.tsv", dir);
    write_text(tsv,
               "2200\tGetLNVersion\tJIP LN NVSE\t12\tProject Nevada.esp\n"
               "2201\tFileExists\tJIP LN NVSE\t7\tProject Nevada.esp\n"
               "1700\tGetWeaponFlag\tJohnnyGuitar NVSE\t3\tWeapon Mods.esp\n"
               "not a valid line\n");
    memset(text, 0, sizeof text);
    int n = fme_macbeth_compat_last_run(tsv, NULL, text, sizeof text);
    check("last_run without a mod filter reports every line", n == 3);
    check("last_run lists the JIP commands", strstr(text, "GetLNVersion") != NULL &&
                                             strstr(text, "FileExists") != NULL);
    check("last_run lists the JohnnyGuitar command", strstr(text, "GetWeaponFlag") != NULL);
    check("last_run keeps the owner and count", strstr(text, "JIP LN NVSE") != NULL &&
                                                 strstr(text, "x12") != NULL);

    memset(text, 0, sizeof text);
    n = fme_macbeth_compat_last_run(tsv, "Project Nevada.esp", text, sizeof text);
    check("last_run filters by mod name", n == 2);
    check("...listing only that mod's commands", strstr(text, "GetWeaponFlag") == NULL &&
                                                  strstr(text, "GetLNVersion") != NULL);
    check("...case-insensitively", fme_macbeth_compat_last_run(tsv, "project nevada.ESP", text, sizeof text) == 2);

    memset(text, 0, sizeof text);
    check("last_run for a mod with no misses is empty",
          fme_macbeth_compat_last_run(tsv, "Some Other Mod.esp", text, sizeof text) == 0 && text[0] == 0);

    memset(text, 0, sizeof text);
    snprintf(path, sizeof path, "%s/NoSuchRun.tsv", dir);
    check("last_run without a tsv reports nothing",
          fme_macbeth_compat_last_run(path, NULL, text, sizeof text) == 0 && text[0] == 0);
    check("last_run with a NULL tsv reports nothing",
          fme_macbeth_compat_last_run(NULL, NULL, text, sizeof text) == 0 && text[0] == 0);

    // A short buffer must truncate rather than overflow.
    char tiny[16];
    memset(tiny, 0x7f, sizeof tiny);
    fme_macbeth_compat_last_run(tsv, NULL, tiny, 8);
    check("a short report buffer is respected", tiny[8] == 0x7f && strlen(tiny) < 8);

    munmap(window, (size_t)1 << 32);
    printf("%s\n", failed ? "FAILED" : "PASS: FME compatibility bridge (statuses, reports, last run)");
    return failed ? 1 : 0;
}