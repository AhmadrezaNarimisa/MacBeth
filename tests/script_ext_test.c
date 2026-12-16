#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "FNVGuestMemory.h"
#include "host.h"
#include "input.h"
#include "script_bridge.h"
#include "script_ext.h"

extern void script_ext_set_fnv_extras(uint32_t input_globals_ptr,
                                      uint32_t ini_get_fn,
                                      uint32_t ini_pref_get_fn,
                                      uint32_t setting_lookup_fn);
extern void script_ext_set_mcm_extras(uint32_t data_handler_ptr,
                                      uint32_t menu_table_ptr,
                                      uint32_t menu_table_count_ptr,
                                      uint32_t tile_trait_id_fn,
                                      uint32_t tile_get_value_fn,
                                      uint32_t tile_set_float_fn,
                                      uint32_t tile_set_string_fn,
                                      uint32_t get_fullname_fn,
                                      uint32_t get_container_fn,
                                      uint32_t get_container_changes_fn,
                                      uint32_t rtdynamic_cast_fn,
                                      uint32_t rtti_tesform,
                                      uint32_t rtti_tesvalueform);
extern void host_script_apply_goto(uint32_t runner_ebp);
extern void host_script_apply_goto_main(uint32_t runner_ebp);
extern void host_script_on_game_loaded(void);
extern void input_dinput_keyboard_state(uint8_t out[256]);
extern void input_dinput_mouse_state(int32_t *dx, int32_t *dy, int32_t *dz, uint8_t b[8]);

uint8_t *MEM;
uint32_t host_image_base = 0x400000u;
uint32_t host_text_start = 0x401000u;
uint32_t host_text_end = 0x1000000u;

// script_ext.c resolves the GetModINISetting / SetModINISetting files through the shims' host file
// layer (shims_files.c), which this test does not link. The game runs with its root as the working
// directory, so a drive-less "Data\Config\x.ini" lands under the root: mirror that with FNV_ROOT.
static void test_host_path(const char *win, char *out, size_t n) {
    if (!n) return;
    const char *root = getenv("FNV_ROOT");
    snprintf(out, n, "%s/%s", root && root[0] ? root : ".", win);
    for (char *q = out; *q; q++) if (*q == '\\') *q = '/';
}
void host_path(const char *win, char *out, size_t n) { test_host_path(win, out, n); }
void host_path_for_write(const char *win, char *out, size_t n) { test_host_path(win, out, n); }

static int trap_hit;
void rt_trap(CPU *c, int code, uint32_t addr) {
    (void)c;
    fprintf(stderr, "unexpected trap code=%d addr=%#x\n", code, addr);
    trap_hit = code;
    abort();
}

// ---- synthetic guest functions -------------------------------------------------------------
enum {
    FN_ADD_CDECL = 0x00410000u,
    FN_THIS_SUB = 0x00410010u,
    FN_INI_GET = 0x0044f560u,
    FN_GET_FULLNAME = 0x00482720u,
    FN_LOOKUP_FORM = 0x004839c0u,
    FN_GET_CONTAINER_CHANGES = 0x004bf220u,
    FN_INI_PREF_GET = 0x004de490u,
    FN_GET_CONTAINER = 0x0055d310u,
    FN_EXTRACT = 0x005accb0u,
    FN_PARSE = 0x005b1ba0u,
    FN_SETTING_LOOKUP = 0x005e02b0u,
    FN_CONSOLE_PRINT = 0x00703c00u,
    FN_TILE_GET_VALUE = 0x00a00f30u,
    FN_TILE_SET_FLOAT = 0x00a012d0u,
    FN_TILE_SET_STRING = 0x00a01350u,
    FN_TILE_TRAIT_ID = 0x00a01860u,
    FN_RTDYNAMIC_CAST = 0x00ec43fbu,
};

static char last_console_msg[512];
static uint32_t expected_param_info;
static uint32_t expected_this_obj;
static uint32_t expected_script_obj = 0x30040000u;
static uint32_t fake_extract_mode;
static uint32_t fake_extract_u0;
static uint32_t fake_extract_u1;
static uint32_t fake_extract_u2;
static uint32_t fake_extract_u3;
static uint32_t fake_extract_u4;
static float fake_extract_f0;
static const char *fake_extract_str;
static const char *fake_extract_str2;
static float fake_extract_floats[9];
static int fake_extract_nfloats;

static void g_add_cdecl(CPU *c) {
    uint32_t sp = REG(c, R_ESP);
    assert(G32(sp) == HOST_EXIT_THUNK);
    uint32_t a = G32(sp + 4u);
    uint32_t b = G32(sp + 8u);
    // Clobber caller registers, flags, TOP, and ST0 to verify guest_call_cdecl saves CPU.
    SETREG(c, R_EAX, a + b);
    SETREG(c, R_ECX, 0xdeadbeefu);
    SETREG(c, R_EDX, 0xcafebabeu);
    c->r[REG_TOP] = 5;
    double garbage = -999.5;
    memcpy(c->r + 4352, &garbage, 8);
}

static void g_this_sub(CPU *c) {
    uint32_t sp = REG(c, R_ESP);
    assert(G32(sp) == HOST_EXIT_THUNK);
    uint32_t self = REG(c, R_ECX);
    uint32_t a = G32(sp + 4u);
    uint32_t b = G32(sp + 8u);
    SETREG(c, R_EAX, self + a - b);
}

static void g_parse(CPU *c) { SETREG(c, R_EAX, 1u); }

static void g_extract(CPU *c) {
    uint32_t sp = REG(c, R_ESP);
    assert(G32(sp + 4u + 0u) == expected_param_info && expected_param_info != 0u);
    assert(G32(sp + 4u + 4u) == 0x30030000u);
    assert(G32(sp + 4u + 8u) == 0x30031000u);
    assert(G32(sp + 4u + 12u) == expected_this_obj);
    assert(G32(sp + 4u + 16u) == 0x30035000u);
    assert(G32(sp + 4u + 20u) == expected_script_obj);
    assert(G32(sp + 4u + 24u) == 0x30045000u);
    if (fake_extract_mode == 1) {
        P32(G32(sp + 4u + 28u), fake_extract_u0);
    } else if (fake_extract_mode == 2) {
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
    } else if (fake_extract_mode == 3) {
        uint32_t str_out = G32(sp + 4u + 28u);
        snprintf((char *)MEM + str_out, 512, "%s", fake_extract_str ? fake_extract_str : "");
        for (int i = 0; i < fake_extract_nfloats && i < 9; i++) {
            uint32_t f_out = G32(sp + 4u + 32u + 4u * (uint32_t)i);
            memcpy(MEM + f_out, &fake_extract_floats[i], 4);
        }
    } else if (fake_extract_mode == 4) {
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        P32(G32(sp + 4u + 36u), fake_extract_u2);
    } else if (fake_extract_mode == 5) {
        // (int u0, int u1, str s0) for GetMCMFloat
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        snprintf((char *)MEM + G32(sp + 4u + 36u), 512, "%s", fake_extract_str ? fake_extract_str : "");
    } else if (fake_extract_mode == 6) {
        // (int u0, int u1, str s0, float f0) for SetMCMFloat
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        snprintf((char *)MEM + G32(sp + 4u + 36u), 512, "%s", fake_extract_str ? fake_extract_str : "");
        memcpy(MEM + G32(sp + 4u + 40u), &fake_extract_f0, 4);
    } else if (fake_extract_mode == 7) {
        // (int u0, int u1, int u2, str s0, float f0) for SetMCMFloatMass
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        P32(G32(sp + 4u + 36u), fake_extract_u2);
        snprintf((char *)MEM + G32(sp + 4u + 40u), 512, "%s", fake_extract_str ? fake_extract_str : "");
        memcpy(MEM + G32(sp + 4u + 44u), &fake_extract_f0, 4);
    } else if (fake_extract_mode == 8) {
        // (int u0, int u1, str trait, str fmt, floats...) for SetMCMString
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        snprintf((char *)MEM + G32(sp + 4u + 36u), 512, "%s", fake_extract_str ? fake_extract_str : "");
        snprintf((char *)MEM + G32(sp + 4u + 40u), 512, "%s", fake_extract_str2 ? fake_extract_str2 : "");
        for (int i = 0; i < fake_extract_nfloats && i < 9; i++) {
            uint32_t f_out = G32(sp + 4u + 44u + 4u * (uint32_t)i);
            memcpy(MEM + f_out, &fake_extract_floats[i], 4);
        }
    } else if (fake_extract_mode == 9) {
        // (int u0, int u1, int u2, str trait, str fmt, floats...) for SetMCMStringMass
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        P32(G32(sp + 4u + 36u), fake_extract_u2);
        snprintf((char *)MEM + G32(sp + 4u + 40u), 512, "%s", fake_extract_str ? fake_extract_str : "");
        snprintf((char *)MEM + G32(sp + 4u + 44u), 512, "%s", fake_extract_str2 ? fake_extract_str2 : "");
        for (int i = 0; i < fake_extract_nfloats && i < 9; i++) {
            uint32_t f_out = G32(sp + 4u + 48u + 4u * (uint32_t)i);
            memcpy(MEM + f_out, &fake_extract_floats[i], 4);
        }
    } else if (fake_extract_mode == 10) {
        // (int u0..u3, form u4) for SetMCMModList
        P32(G32(sp + 4u + 28u), fake_extract_u0);
        P32(G32(sp + 4u + 32u), fake_extract_u1);
        P32(G32(sp + 4u + 36u), fake_extract_u2);
        P32(G32(sp + 4u + 40u), fake_extract_u3);
        P32(G32(sp + 4u + 44u), fake_extract_u4);
    } else if (fake_extract_mode == 11) {
        // (float f0, float f1) stored in fake_extract_floats[0..1]
        memcpy(MEM + G32(sp + 4u + 28u), &fake_extract_floats[0], 4);
        memcpy(MEM + G32(sp + 4u + 32u), &fake_extract_floats[1], 4);
    } else if (fake_extract_mode == 12) {
        // (str s0, str s1) for SetUIString
        snprintf((char *)MEM + G32(sp + 4u + 28u), 512, "%s", fake_extract_str ? fake_extract_str : "");
        snprintf((char *)MEM + G32(sp + 4u + 32u), 512, "%s", fake_extract_str2 ? fake_extract_str2 : "");
    } else if (fake_extract_mode == 13) {
        // (str s0, str fmt, floats...) for SetUIStringEx
        snprintf((char *)MEM + G32(sp + 4u + 28u), 512, "%s", fake_extract_str ? fake_extract_str : "");
        snprintf((char *)MEM + G32(sp + 4u + 32u), 512, "%s", fake_extract_str2 ? fake_extract_str2 : "");
        for (int i = 0; i < fake_extract_nfloats && i < 20; i++) {
            uint32_t f_out = G32(sp + 4u + 36u + 4u * (uint32_t)i);
            memcpy(MEM + f_out, &fake_extract_floats[i], 4);
        }
    }
    SETREG(c, R_EAX, 1u);
}

static void g_console_print(CPU *c) {
    uint32_t sp = REG(c, R_ESP);
    const char *fmt = GSTR(G32(sp + 4u));
    const char *msg = GSTR(G32(sp + 8u));
    assert(strcmp(fmt, "%s") == 0);
    snprintf(last_console_msg, sizeof last_console_msg, "%s", msg ? msg : "");
    SETREG(c, R_EAX, 1u);
}

static void g_lookup_form(CPU *c) {
    uint32_t fid = G32(REG(c, R_ESP) + 4u);
    SETREG(c, R_EAX, fid == 0x02001234u ? 0x31001000u : 0u);
}

static void g_get_fullname(CPU *c) {
    uint32_t form = G32(REG(c, R_ESP) + 4u);
    uint32_t res = 0u;
    if (form) res = G32(form + 0x24u); // test convention: store full name ptr at +0x24
    SETREG(c, R_EAX, res);
}

static void g_get_container(CPU *c) {
    uint32_t obj = REG(c, R_ECX);
    SETREG(c, R_EAX, obj ? G32(obj + 0x40u) : 0u); // test convention: base TESContainer* at +0x40
}

static void g_get_container_changes(CPU *c) {
    uint32_t obj = G32(REG(c, R_ESP) + 4u);
    SETREG(c, R_EAX, obj ? G32(obj + 0x44u) : 0u); // test convention: ExtraContainerChanges::Data* at +0x44
}

static void g_rtdynamic_cast(CPU *c) {
    uint32_t sp = REG(c, R_ESP);
    uint32_t ptr = G32(sp + 4u);
    uint32_t dst_rtti = G32(sp + 16u);
    if (ptr && dst_rtti == 0x01186b6cu) {
        SETREG(c, R_EAX, G32(ptr + 0x30u)); // test convention: TESValueForm subobject ptr at +0x30
    } else {
        SETREG(c, R_EAX, 0u);
    }
}

// Fake Tile::Value table for synthetic UI tests
enum { MAX_FAKE_UI_VALS = 128 };
typedef struct {
    uint32_t tile;
    uint32_t tid;
    float fval;
    uint32_t str_addr;
    uint32_t val_obj;
} FakeTileVal;
static FakeTileVal g_fake_ui_vals[MAX_FAKE_UI_VALS];
static int g_fake_ui_val_count;
static uint32_t g_fake_ui_alloc = 0x35200000u;

static const char *const k_trait_names[] = {
    "_MCM", "_offset", "width", "visible", "_enable", "_modIndex", "_modIndex2", "string", "_suffixText", "_meter", "_buttonB", "childcount_ignored"
};

static void g_tile_trait_id(CPU *c) {
    const char *name = GSTR(G32(REG(c, R_ESP) + 4u));
    if (name && strcmp(name, "childcount") == 0) {
        SETREG(c, R_EAX, 0x80000000u); // force fallback to Tile->childCount
        return;
    }
    for (uint32_t i = 0; i < sizeof k_trait_names / sizeof *k_trait_names; i++) {
        if (name && strcasecmp(name, k_trait_names[i]) == 0) {
            SETREG(c, R_EAX, 0x100u + i);
            return;
        }
    }
    SETREG(c, R_EAX, 0x80000000u);
}

static FakeTileVal *find_or_add_ui_val(uint32_t tile, uint32_t tid, int create) {
    for (int i = 0; i < g_fake_ui_val_count; i++) {
        if (g_fake_ui_vals[i].tile == tile && g_fake_ui_vals[i].tid == tid) {
            return &g_fake_ui_vals[i];
        }
    }
    if (!create || g_fake_ui_val_count >= MAX_FAKE_UI_VALS) return NULL;
    FakeTileVal *v = &g_fake_ui_vals[g_fake_ui_val_count++];
    v->tile = tile;
    v->tid = tid;
    v->fval = 0.0f;
    v->str_addr = 0u;
    v->val_obj = g_fake_ui_alloc;
    g_fake_ui_alloc += 32u;
    memset(MEM + v->val_obj, 0, 32u);
    return v;
}

static void g_tile_get_value(CPU *c) {
    uint32_t tile = REG(c, R_ECX);
    uint32_t tid = G32(REG(c, R_ESP) + 4u);
    FakeTileVal *v = find_or_add_ui_val(tile, tid, 0);
    if (!v) { SETREG(c, R_EAX, 0u); return; }
    memcpy(MEM + v->val_obj + 0x08u, &v->fval, 4);
    P32(v->val_obj + 0x0cu, v->str_addr);
    SETREG(c, R_EAX, v->val_obj);
}

static void g_tile_set_float(CPU *c) {
    uint32_t tile = REG(c, R_ECX);
    uint32_t sp = REG(c, R_ESP);
    uint32_t tid = G32(sp + 4u);
    float fv = 0.0f;
    memcpy(&fv, MEM + sp + 8u, 4);
    FakeTileVal *v = find_or_add_ui_val(tile, tid, 1);
    if (v) {
        v->fval = fv;
        memcpy(MEM + v->val_obj + 0x08u, &fv, 4);
    }
    SETREG(c, R_EAX, 1u);
}

static void g_tile_set_string(CPU *c) {
    uint32_t tile = REG(c, R_ECX);
    uint32_t sp = REG(c, R_ESP);
    uint32_t tid = G32(sp + 4u);
    const char *s = GSTR(G32(sp + 8u));
    FakeTileVal *v = find_or_add_ui_val(tile, tid, 1);
    if (v) {
        if (!v->str_addr) {
            v->str_addr = g_fake_ui_alloc;
            g_fake_ui_alloc += 256u;
        }
        snprintf((char *)MEM + v->str_addr, 256, "%s", s ? s : "");
        P32(v->val_obj + 0x0cu, v->str_addr);
    }
    SETREG(c, R_EAX, 1u);
}

enum {
    FAKE_INI_COL = 0x33000000u,
    FAKE_INI_PREF_COL = 0x33001000u,
    FAKE_SET_SENS = 0x33010000u,
    FAKE_SET_BOOL = 0x33010100u,
    FAKE_SET_INT = 0x33010200u,
};

static void g_ini_get(CPU *c) { SETREG(c, R_EAX, FAKE_INI_COL); }
static void g_ini_pref_get(CPU *c) { SETREG(c, R_EAX, FAKE_INI_PREF_COL); }
static void g_setting_lookup(CPU *c) {
    uint32_t col = REG(c, R_ECX);
    const char *name = GSTR(G32(REG(c, R_ESP) + 4u));
    uint32_t res = 0u;
    if (col == FAKE_INI_COL) {
        if (strcasecmp(name, "bFlag:General") == 0) res = FAKE_SET_BOOL;
        else if (strcasecmp(name, "iCount:General") == 0) res = FAKE_SET_INT;
    } else if (col == FAKE_INI_PREF_COL) {
        if (strcasecmp(name, "fMouseSensitivity:Controls") == 0) res = FAKE_SET_SENS;
    }
    SETREG(c, R_EAX, res);
}

const uint32_t rt_fn_addr[] = {
    FN_ADD_CDECL,
    FN_THIS_SUB,
    FN_INI_GET,
    FN_GET_FULLNAME,
    FN_LOOKUP_FORM,
    FN_GET_CONTAINER_CHANGES,
    FN_INI_PREF_GET,
    FN_GET_CONTAINER,
    FN_EXTRACT,
    FN_PARSE,
    FN_SETTING_LOOKUP,
    FN_CONSOLE_PRINT,
    FN_TILE_GET_VALUE,
    FN_TILE_SET_FLOAT,
    FN_TILE_SET_STRING,
    FN_TILE_TRAIT_ID,
    FN_RTDYNAMIC_CAST,
};
const GuestFn rt_fn_ptr[] = {
    g_add_cdecl,
    g_this_sub,
    g_ini_get,
    g_get_fullname,
    g_lookup_form,
    g_get_container_changes,
    g_ini_pref_get,
    g_get_container,
    g_extract,
    g_parse,
    g_setting_lookup,
    g_console_print,
    g_tile_get_value,
    g_tile_set_float,
    g_tile_set_string,
    g_tile_trait_id,
    g_rtdynamic_cast,
};
const int rt_fn_count = (int)(sizeof rt_fn_addr / sizeof *rt_fn_addr);

// ---- test helpers --------------------------------------------------------------------------
static uint32_t cmd_slot(uint32_t opcode) {
    return host_script_cmd_base + (opcode - 0x1000u) * 0x28u;
}

static uint32_t call_exec_script(CPU *c, uint32_t opcode, uint32_t this_obj, uint32_t script_obj, uint32_t result_ptr) {
    uint32_t slot = cmd_slot(opcode);
    uint32_t exec = G32(slot + 0x18u);
    assert(exec >= SCRIPT_THUNK_BASE && exec < SCRIPT_THUNK_END);
    expected_param_info = G32(slot + 0x14u);
    expected_this_obj = this_obj;
    expected_script_obj = script_obj;
    uint32_t sp = 0x30020000u;
    P32(sp, 0x12345678u);
    P32(sp + 4u, expected_param_info); // paramInfo
    P32(sp + 8u, 0x30030000u);         // scriptData
    P32(sp + 12u, this_obj);           // thisObj
    P32(sp + 16u, 0x30035000u);        // containingObj
    P32(sp + 20u, script_obj);         // scriptObj
    P32(sp + 24u, 0x30045000u);        // eventList
    P32(sp + 28u, result_ptr);         // result
    P32(sp + 32u, 0x30031000u);        // opcodeOffsetPtr
    SETREG(c, R_ESP, sp);
    rt_call(c, exec);
    assert(REG(c, R_ESP) == sp + 4u); // __cdecl: callee leaves args for caller
    expected_script_obj = 0x30040000u;
    return REG(c, R_EAX) & 0xFFu;
}

static uint32_t call_exec(CPU *c, uint32_t opcode, uint32_t this_obj, uint32_t result_ptr) {
    return call_exec_script(c, opcode, this_obj, 0x30040000u, result_ptr);
}

static uint32_t fake_make_tile(uint32_t *bump, const char *name) {
    uint32_t tile = *bump;
    *bump += 64u;
    memset(MEM + tile, 0, 64u);
    uint32_t naddr = *bump;
    *bump += 64u;
    snprintf((char *)MEM + naddr, 64, "%s", name);
    P32(tile + 0x20u, naddr);
    return tile;
}

static void fake_tile_add_child(uint32_t *bump, uint32_t parent, uint32_t child) {
    // Match real FNV g_a0c9f0 (DList<Tile>::Add): prepend at first (+0x04), keep oldest at last (+0x08).
    uint32_t node = *bump;
    *bump += 16u;
    memset(MEM + node, 0, 16u);
    P32(node + 0x08u, child);
    P32(child + 0x28u, parent);
    uint32_t first = G32(parent + 0x04u);
    P32(node + 0x00u, first); // node->next = first
    P32(node + 0x04u, 0u);    // node->prev = NULL
    if (first) {
        P32(first + 0x04u, node); // first->prev = node
    } else {
        P32(parent + 0x08u, node); // last = node
    }
    P32(parent + 0x04u, node); // first = node
    P32(parent + 0x0cu, G32(parent + 0x0cu) + 1u);
}

static uint32_t call_eval(CPU *c, uint32_t opcode, uint32_t this_obj, uint32_t arg1, uint32_t arg2, uint32_t result_ptr) {
    uint32_t slot = cmd_slot(opcode);
    uint32_t eval = G32(slot + 0x20u);
    assert(eval >= SCRIPT_THUNK_BASE && eval < SCRIPT_THUNK_END);
    uint32_t sp = 0x30020000u;
    P32(sp, 0x12345678u);
    P32(sp + 4u, this_obj);
    P32(sp + 8u, arg1);
    P32(sp + 12u, arg2);
    P32(sp + 16u, result_ptr);
    SETREG(c, R_ESP, sp);
    rt_call(c, eval);
    assert(REG(c, R_ESP) == sp + 4u);
    return REG(c, R_EAX) & 0xFFu;
}

static double read_double(uint32_t addr) {
    double v = 0.0;
    memcpy(&v, MEM + addr, 8);
    return v;
}

static uint32_t thunk_hit;
static void test_thunk_fn(CPU *c) {
    thunk_hit++;
    RET(c, ARG(c, 0) + 7u, 0);
}

int main(void) {
    MEM = fnv_reserve_guest();
    assert(MEM != MAP_FAILED);

    // 1. Test script_thunk_alloc + rt_call routing on 0xFEE20000..0xFEE30000
    uint32_t th = script_thunk_alloc("test_thunk", test_thunk_fn);
    assert(th == SCRIPT_THUNK_BASE);
    CPU cpu = {0};
    SETREG(&cpu, R_ESP, 0x30010000u);
    P32(0x30010000u, 0x99999999u);
    P32(0x30010004u, 35u);
    rt_call(&cpu, th);
    assert(thunk_hit == 1 && REG(&cpu, R_EAX) == 42u && REG(&cpu, R_ESP) == 0x30010004u);

    // 2. Test guest_call_cdecl / guest_call_thiscall & full CPU state preservation
    SETREG(&cpu, R_ESP, 0x30018000u);
    SETREG(&cpu, R_ECX, 0x11223344u);
    cpu.r[REG_TOP] = 2;
    double st0_orig = 3.14159265;
    memcpy(cpu.r + 4352, &st0_orig, 8);
    uint32_t c_args[2] = {10u, 32u};
    assert(guest_call_cdecl(&cpu, FN_ADD_CDECL, 2, c_args) == 42u);
    assert(REG(&cpu, R_ESP) == 0x30018000u);
    assert(REG(&cpu, R_ECX) == 0x11223344u);
    assert(cpu.r[REG_TOP] == 2);
    double st0_after = 0.0;
    memcpy(&st0_after, cpu.r + 4352, 8);
    assert(st0_after == st0_orig);
    uint32_t t_args[2] = {20u, 5u};
    assert(guest_call_thiscall(&cpu, FN_THIS_SUB, 100u, 2, t_args) == 115u);
    assert(REG(&cpu, R_ECX) == 0x11223344u);

    // 3. Test unset and FNV_SCRIPT_EXT=0 both keep vanilla bounds
    unsetenv("FNV_SCRIPT_EXT");
    script_ext_init_table(0x01190910u, 0x0118e8e0u, 205u, FN_PARSE, FN_EXTRACT, FN_CONSOLE_PRINT, FN_LOOKUP_FORM);
    assert(host_script_cmd_base == 0x01190910u);
    assert(host_script_cmd_count == 0x280u);
    assert(host_script_cmd_max_opcode == 0x1280u);
    setenv("FNV_SCRIPT_EXT", "0", 1);
    script_ext_init_table(0x01190910u, 0x0118e8e0u, 205u, FN_PARSE, FN_EXTRACT, FN_CONSOLE_PRINT, FN_LOOKUP_FORM);
    assert(host_script_cmd_base == 0x01190910u);
    assert(host_script_cmd_count == 0x280u);
    assert(host_script_cmd_max_opcode == 0x1280u);
    setenv("FNV_SCRIPT_EXT", "1", 1);

    // 4. Populate synthetic vanilla tables in guest memory and initialize extended table
    const uint32_t v_script = 0x20000000u;
    const uint32_t v_console = 0x20100000u;
    const uint32_t str_pool = 0x20200000u;
    for (uint32_t i = 0; i < 0x280u; i++) {
        uint32_t slot = v_script + i * 0x28u;
        P32(slot + 0x08u, 0x1000u + i);
        P32(slot + 0x18u, 0x005b4b20u);
        P32(slot + 0x1cu, FN_PARSE);
    }
    static const char *const cnames[10] = {
        "SetGameSetting", "SetINISetting", "GetINISetting", "RefreshINI", "Save",
        "SaveINI", "QuitGame", "LoadGame", "CloseAllMenus", "SetVel",
    };
    uint32_t sp_off = 0;
    for (uint32_t i = 0; i < 10u; i++) {
        uint32_t saddr = str_pool + sp_off;
        size_t len = strlen(cnames[i]) + 1;
        memcpy(MEM + saddr, cnames[i], len);
        sp_off += (uint32_t)len;
        uint32_t slot = v_console + i * 0x28u;
        P32(slot + 0x00u, saddr);
        P32(slot + 0x08u, 0x0100u + i);
        P32(slot + 0x18u, 0x005c0000u + i * 0x10u);
    }

    script_thunk_reset();
    script_ext_set_fnv_extras(0x32010000u, FN_INI_GET, FN_INI_PREF_GET, FN_SETTING_LOOKUP);
    script_ext_set_mcm_extras(0x34000000u, 0x35000000u, 0x35000004u,
                              FN_TILE_TRAIT_ID, FN_TILE_GET_VALUE, FN_TILE_SET_FLOAT, FN_TILE_SET_STRING,
                              FN_GET_FULLNAME, FN_GET_CONTAINER, FN_GET_CONTAINER_CHANGES,
                              FN_RTDYNAMIC_CAST, 0x01183128u, 0x01186b6cu);
    script_ext_init_table(v_script, v_console, 10u, FN_PARSE, FN_EXTRACT, FN_CONSOLE_PRINT, FN_LOOKUP_FORM);
    assert(host_script_cmd_base != v_script);
    assert(host_script_cmd_count == 0x3000u);
    assert(host_script_cmd_max_opcode == 0x4000u);

    // Check copied vanilla entries, gap padding, and imported console commands
    assert(G32(cmd_slot(0x1001u) + 0x08u) == 0x1001u);
    assert(G32(cmd_slot(0x1280u) + 0x08u) == 0x1280u && G32(cmd_slot(0x1280u) + 0x18u) == 0u);
    assert(G32(cmd_slot(0x1435u) + 0x08u) == 0x1435u);
    assert(strcmp(GSTR(G32(cmd_slot(0x1435u))), "SetGameSetting") == 0);
    assert(G32(cmd_slot(0x143eu) + 0x08u) == 0x143eu);
    assert(strcmp(GSTR(G32(cmd_slot(0x143eu))), "SetVel") == 0);

    // 5. Execute & Eval version commands (default 2.0 beta 12 for MCM 1.5 compatibility)
    const uint32_t res_ptr = 0x30050000u;
    assert(call_exec(&cpu, 0x1400u, 0u, res_ptr) == 1u && read_double(res_ptr) == 2.0);
    setenv("FNV_NVSE_VERSION", "6", 1);
    assert(call_eval(&cpu, 0x1400u, 0u, 0u, 0u, res_ptr) == 1u && read_double(res_ptr) == 6.0);
    unsetenv("FNV_NVSE_VERSION");
    assert(call_exec(&cpu, 0x1401u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(call_exec(&cpu, 0x1402u, 0u, res_ptr) == 1u && read_double(res_ptr) == 12.0);

    // 6. GetBaseObject & GetType
    const uint32_t fake_base = 0x31002000u;
    const uint32_t fake_refr = 0x31003000u;
    MEM[fake_base + 0x04u] = 40; // kFormType_TESObjectWEAP = 40
    P32(fake_base + 0x0cu, 0x00012345u);
    MEM[fake_refr + 0x04u] = 61; // kFormType_TESObjectREFR = 61
    P32(fake_refr + 0x20u, fake_base);
    assert(call_exec(&cpu, 0x1403u, fake_refr, res_ptr) == 1u);
    assert(G32(res_ptr) == 0x00012345u && G32(res_ptr + 4u) == 0u);

    fake_extract_mode = 1;
    fake_extract_u0 = 0u; // omitted -> fallback to thisObj
    assert(call_exec(&cpu, 0x140Au, fake_refr, res_ptr) == 1u && read_double(res_ptr) == 61.0);
    fake_extract_u0 = fake_base;
    assert(call_exec(&cpu, 0x140Au, fake_refr, res_ptr) == 1u && read_double(res_ptr) == 40.0);
    assert(call_eval(&cpu, 0x140Au, fake_refr, fake_base, 0u, res_ptr) == 1u && read_double(res_ptr) == 40.0);

    // 6b. GetValue (0x1406) on base form, refr, and non-value form
    const uint32_t fake_vf = 0x34001000u;
    P32(fake_vf + 0x04u, 275u);
    P32(fake_base + 0x30u, fake_vf);
    fake_extract_mode = 1;
    fake_extract_u0 = fake_base;
    assert(call_exec(&cpu, 0x1406u, 0u, res_ptr) == 1u && read_double(res_ptr) == 275.0);
    fake_extract_u0 = 0u; // fallback to thisObj (fake_refr -> fake_base)
    assert(call_exec(&cpu, 0x1406u, fake_refr, res_ptr) == 1u && read_double(res_ptr) == 275.0);
    const uint32_t fake_noval = 0x34001100u;
    memset(MEM + fake_noval, 0, 64u);
    assert(call_eval(&cpu, 0x1406u, fake_noval, 0u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    // 6c. ListGetCount (0x143F) & ListGetNthForm (0x1440)
    const uint32_t empty_list = 0x34002000u;
    memset(MEM + empty_list, 0, 64u);
    fake_extract_mode = 1;
    fake_extract_u0 = empty_list;
    assert(call_exec(&cpu, 0x143Fu, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    const uint32_t pop_list = 0x34002100u;
    const uint32_t item_a = 0x34002200u, item_b = 0x34002240u, item_c = 0x34002280u;
    P32(item_a + 0x0cu, 0x05000001u);
    P32(item_b + 0x0cu, 0x05000002u);
    P32(item_c + 0x0cu, 0x06000003u);
    P32(pop_list + 0x18u, item_a);
    P32(pop_list + 0x1cu, 0x34002140u);
    P32(0x34002140u, item_b);
    P32(0x34002144u, 0x34002180u);
    P32(0x34002180u, item_c);
    P32(0x34002184u, 0u);
    fake_extract_mode = 1;
    fake_extract_u0 = pop_list;
    assert(call_exec(&cpu, 0x143Fu, 0u, res_ptr) == 1u && read_double(res_ptr) == 3.0);
    assert(call_eval(&cpu, 0x143Fu, 0u, pop_list, 0u, res_ptr) == 1u && read_double(res_ptr) == 3.0);

    fake_extract_mode = 2;
    fake_extract_u0 = pop_list;
    fake_extract_u1 = 1u;
    assert(call_exec(&cpu, 0x1440u, 0u, res_ptr) == 1u && G32(res_ptr) == 0x05000002u);
    fake_extract_u1 = 5u; // out of range
    assert(call_exec(&cpu, 0x1440u, 0u, res_ptr) == 1u && G32(res_ptr) == 0u);

    // 6d. GetNumItems (0x144E) combining TESContainer + ExtraContainerChanges deltas
    const uint32_t box_refr = 0x34003000u;
    const uint32_t base_cont = 0x34003100u;
    const uint32_t ecc_data = 0x34003200u;
    P32(box_refr + 0x40u, base_cont);
    P32(box_refr + 0x44u, ecc_data);
    // Base container: item_a x2, item_b x1
    P32(0x34003120u, 2u); P32(0x34003124u, item_a);
    P32(0x34003130u, 1u); P32(0x34003134u, item_b);
    P32(base_cont + 0x04u, 0x34003120u);
    P32(base_cont + 0x08u, 0x34003110u);
    P32(0x34003110u, 0x34003130u);
    P32(0x34003114u, 0u);
    // Container changes: item_b delta=-1 (total 0 -> excluded), item_c delta=+3 (total 3 -> included)
    P32(0x34003224u, (uint32_t)-1); P32(0x34003228u, item_b);
    P32(0x34003234u, 3u);           P32(0x34003238u, item_c);
    P32(0x34003240u, 0x34003220u); P32(0x34003244u, 0x34003250u);
    P32(0x34003250u, 0x34003230u); P32(0x34003254u, 0u);
    P32(ecc_data, 0x34003240u);
    assert(call_exec(&cpu, 0x144Eu, box_refr, res_ptr) == 1u && read_double(res_ptr) == 2.0);
    assert(call_eval(&cpu, 0x144Eu, box_refr, 0u, 0u, res_ptr) == 1u && read_double(res_ptr) == 2.0);

    // 7. Keyboard / mouse commands + delta non-destruction
    input_mouse_move(17, -9);
    input_mouse_button(0, 1); // scancode 256
    fake_extract_mode = 2;
    fake_extract_u0 = 256u;
    fake_extract_u1 = 0u;
    assert(call_exec(&cpu, 0x1453u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(call_exec(&cpu, 0x145Bu, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_mode = 1;
    fake_extract_u0 = 0u;
    assert(call_exec(&cpu, 0x145Cu, 0u, res_ptr) == 1u && read_double(res_ptr) == 256.0);
    // Verify mouse deltas were NOT cleared by mouse button queries!
    int32_t dx = 0, dy = 0, dz = 0;
    uint8_t mb[8] = {0};
    input_mouse_state(&dx, &dy, &dz, mb);
    assert(dx == 17 && dy == -9 && mb[0] == 0x80);

    fake_extract_mode = 1;
    fake_extract_u0 = 0x11u; // DIK_W
    assert(call_exec(&cpu, 0x1455u, 0u, res_ptr) == 1u); // HoldKey
    assert(call_exec(&cpu, 0x1459u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_u0 = 0u;
    assert(call_exec(&cpu, 0x145Au, 0u, res_ptr) == 1u && read_double(res_ptr) == (double)0x11);
    fake_extract_u0 = 0x11u;
    assert(call_exec(&cpu, 0x1456u, 0u, res_ptr) == 1u); // ReleaseKey
    assert(call_exec(&cpu, 0x1459u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    // 8. PrintToConsole (safe formatting) & BuildRef
    fake_extract_mode = 3;
    fake_extract_str = "HP=%.1f idx=%d raw=%s";
    fake_extract_floats[0] = 75.5f;
    fake_extract_floats[1] = 7.0f;
    fake_extract_nfloats = 2;
    assert(call_exec(&cpu, 0x14A0u, 0u, res_ptr) == 1u);
    assert(strcmp(last_console_msg, "HP=75.5 idx=7 raw=%s") == 0);

    fake_extract_mode = 2;
    fake_extract_u0 = 2u;
    fake_extract_u1 = 0x001234u;
    assert(call_exec(&cpu, 0x14D9u, 0u, res_ptr) == 1u && G32(res_ptr) == 0x02001234u);
    fake_extract_u1 = 0x009999u;
    assert(call_exec(&cpu, 0x14D9u, 0u, res_ptr) == 1u && G32(res_ptr) == 0u);

    // 9. DisableKey / EnableKey / IsKeyDisabled + TapKey single-frame pulse
    input_key(0x2Au, 1); // physical LShift down
    fake_extract_mode = 1;
    fake_extract_u0 = 0x2Au;
    assert(call_exec(&cpu, 0x1457u, 0u, res_ptr) == 1u); // DisableKey
    assert(call_exec(&cpu, 0x1469u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(call_eval(&cpu, 0x1469u, 0u, 0x2Au, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    uint8_t di_keys[256];
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[0x2Au] == 0); // masked from DirectInput
    fake_extract_mode = 2;
    fake_extract_u0 = 0x2Au;
    fake_extract_u1 = 0u;
    assert(call_exec(&cpu, 0x1453u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0); // IsKeyPressed still sees physical LShift!
    fake_extract_mode = 1;
    fake_extract_u0 = 0x2Au;
    assert(call_exec(&cpu, 0x1458u, 0u, res_ptr) == 1u); // EnableKey
    assert(call_exec(&cpu, 0x1469u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[0x2Au] == 0x80);
    input_key(0x2Au, 0);

    fake_extract_mode = 1;
    fake_extract_u0 = 0x13u; // DIK_R
    assert(call_exec(&cpu, 0x1454u, 0u, res_ptr) == 1u); // TapKey
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[0x13u] == 0x80);
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[0x13u] == 0);

    // 10. OSInputGlobals control commands (Sprint Mod path)
    const uint32_t ig = 0x32000000u;
    P32(0x32010000u, ig);
    memset(MEM + ig + 0x1b94u, 0xFF, 28 * 4);
    MEM[ig + 0x1b94u + 9u] = 42u;  // Run = LShift (0x2A)
    MEM[ig + 0x1b94u + 8u] = 58u;  // AlwaysRun = CapsLock (0x3A)
    MEM[ig + 0x1bb0u + 6u] = 0u;   // Attack = Mouse0 (256)

    fake_extract_mode = 2;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 0u;
    assert(call_exec(&cpu, 0x145Du, 0u, res_ptr) == 1u && read_double(res_ptr) == 42.0); // GetControl 9
    assert(call_eval(&cpu, 0x145Du, 0u, 9u, 0u, res_ptr) == 1u && read_double(res_ptr) == 42.0);
    fake_extract_mode = 1;
    fake_extract_u0 = 6u;
    assert(call_exec(&cpu, 0x145Eu, 0u, res_ptr) == 1u && read_double(res_ptr) == 256.0); // GetAltControl 6
    fake_extract_u0 = 42u;
    assert(call_exec(&cpu, 0x1468u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0); // IsControl 42
    fake_extract_u0 = 256u;
    assert(call_exec(&cpu, 0x1468u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0); // IsControl 256
    fake_extract_u0 = 99u;
    assert(call_exec(&cpu, 0x1468u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    // DisableControl 9 masks LShift from DirectInput; IsControlPressed & IsKeyPressed still see it
    input_key(42, 1);
    fake_extract_mode = 1;
    fake_extract_u0 = 9u;
    assert(call_exec(&cpu, 0x1462u, 0u, res_ptr) == 1u); // DisableControl 9
    assert(call_exec(&cpu, 0x146Au, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(call_exec(&cpu, 0x146Bu, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0); // IsControlPressed 9
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[42] == 0);
    assert(call_exec(&cpu, 0x1463u, 0u, res_ptr) == 1u); // EnableControl 9
    assert(call_exec(&cpu, 0x146Au, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[42] == 0x80);
    input_key(42, 0);

    // IsControlPressed for mouse-bound control 6
    input_mouse_button(0, 1);
    fake_extract_mode = 1;
    fake_extract_u0 = 6u;
    assert(call_exec(&cpu, 0x146Bu, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    input_mouse_button(0, 0);

    // GetKeyPress 0 and GetMouseButtonPress 0 return -1 when nothing is pressed
    fake_extract_mode = 1;
    fake_extract_u0 = 0u;
    assert(call_exec(&cpu, 0x145Au, 0u, res_ptr) == 1u && read_double(res_ptr) == -1.0);
    assert(call_exec(&cpu, 0x145Cu, 0u, res_ptr) == 1u && read_double(res_ptr) == -1.0);

    // TapControl 8 pulses CapsLock (58) for 1 frame
    fake_extract_mode = 1;
    fake_extract_u0 = 8u;
    assert(call_exec(&cpu, 0x1464u, 0u, res_ptr) == 1u);
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[58] == 0x80);
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[58] == 0);

    // SetControl 9 -1 -> GetControl 9 == -1, then restore 42; SetAltControl 6 257
    fake_extract_mode = 4;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 0xFFFFFFFFu;
    fake_extract_u2 = 0u;
    assert(call_exec(&cpu, 0x1465u, 0u, res_ptr) == 1u);
    fake_extract_mode = 2;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 0u;
    assert(call_exec(&cpu, 0x145Du, 0u, res_ptr) == 1u && read_double(res_ptr) == -1.0);
    fake_extract_mode = 4;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 42u;
    fake_extract_u2 = 0u;
    assert(call_exec(&cpu, 0x1465u, 0u, res_ptr) == 1u);
    assert(MEM[ig + 0x1b94u + 9u] == 42u);
    fake_extract_mode = 2;
    fake_extract_u0 = 6u;
    fake_extract_u1 = 257u;
    assert(call_exec(&cpu, 0x1466u, 0u, res_ptr) == 1u); // SetAltControl
    assert(MEM[ig + 0x1bb0u + 6u] == 1u);

    // DisableControl 9 + SetControl 9 -1 re-syncs disabled scancode mask cleanly
    input_key(42, 1);
    fake_extract_mode = 1;
    fake_extract_u0 = 9u;
    assert(call_exec(&cpu, 0x1462u, 0u, res_ptr) == 1u); // DisableControl 9
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[42] == 0);
    fake_extract_mode = 4;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 0xFFFFFFFFu;
    fake_extract_u2 = 0u;
    assert(call_exec(&cpu, 0x1465u, 0u, res_ptr) == 1u); // SetControl 9 -1
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[42] == 0x80);
    fake_extract_u1 = 42u;
    assert(call_exec(&cpu, 0x1465u, 0u, res_ptr) == 1u); // SetControl 9 42 (control 9 still disabled)
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[42] == 0);
    fake_extract_mode = 1;
    fake_extract_u0 = 9u;
    assert(call_exec(&cpu, 0x1463u, 0u, res_ptr) == 1u); // EnableControl 9
    input_dinput_keyboard_state(di_keys);
    assert(di_keys[42] == 0x80);
    input_key(42, 0);

    // 11. GetNumericIniSetting & SetNumericIniSetting
    const uint32_t ini_str_base = 0x33020000u;
    strcpy((char *)MEM + ini_str_base, "fMouseSensitivity:Controls");
    strcpy((char *)MEM + ini_str_base + 64u, "bFlag:General");
    strcpy((char *)MEM + ini_str_base + 128u, "iCount:General");
    float sens0 = 0.0025f;
    memcpy(MEM + FAKE_SET_SENS + 4u, &sens0, 4);
    P32(FAKE_SET_SENS + 8u, ini_str_base);
    MEM[FAKE_SET_BOOL + 4u] = 1u;
    P32(FAKE_SET_BOOL + 8u, ini_str_base + 64u);
    P32(FAKE_SET_INT + 4u, (uint32_t)-42);
    P32(FAKE_SET_INT + 8u, ini_str_base + 128u);

    fake_extract_mode = 3;
    fake_extract_nfloats = 0;
    fake_extract_str = "fMouseSensitivity:Controls";
    assert(call_exec(&cpu, 0x149Cu, 0u, res_ptr) == 1u);
    assert(fabs(read_double(res_ptr) - 0.0025) < 1e-6);
    fake_extract_str = "bFlag:General";
    assert(call_exec(&cpu, 0x149Cu, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_str = "iCount:General";
    assert(call_exec(&cpu, 0x149Cu, 0u, res_ptr) == 1u && read_double(res_ptr) == -42.0);
    fake_extract_str = "fMissing:Controls";
    assert(call_exec(&cpu, 0x149Cu, 0u, res_ptr) == 1u && read_double(res_ptr) == -1.0);

    fake_extract_str = "fMouseSensitivity:Controls";
    fake_extract_floats[0] = 0.005f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x149Du, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_nfloats = 0;
    assert(call_exec(&cpu, 0x149Cu, 0u, res_ptr) == 1u);
    assert(fabs(read_double(res_ptr) - 0.005) < 1e-6);

    // 12. Label / Goto + host_script_apply_goto (multi-Begin blocks & nested If depths)
    const uint32_t fake_scpt = 0x30040000u;
    const uint32_t scda = 0x34010000u;
    // Build SCDA bytecode:
    //   [0..3]   1D 00 00 00 (ScriptName)
    //   [4..9]   10 00 02 00 00 00 (Begin #1, len=2)
    //   [10..20] 9E 14 07 00 01 00 6E 01 00 00 00 (Label 1, len=7 -> stmt_end=21)
    //   [21..26] 11 00 02 00 00 00 (End #1)
    //   [27..32] 10 00 02 00 00 00 (Begin #2)
    //   [33..38] 16 00 02 00 00 00 (If #1 -> depth=1)
    //   [39..44] 16 00 02 00 00 00 (If #2 -> depth=2)
    //   [45..55] 9E 14 07 00 01 00 6E 01 00 00 00 (Label 1 in Begin #2, target_off=56, target_depth=2)
    //   [56..61] 19 00 02 00 00 00 (EndIf -> depth=1)
    //   [62..67] 19 00 02 00 00 00 (EndIf -> depth=0)
    //   [68..78] 9E 14 07 00 01 00 6E 02 00 00 00 (Label 2 at depth=0, target_off=79, target_depth=0)
    //   [79..89] 9F 14 07 00 01 00 6E 01 00 00 00 (Goto 1, cur_pos=83)
    //   [90..95] 11 00 02 00 00 00 (End #2)
    static const uint8_t scda_bytes[96] = {
        0x1d, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x9e, 0x14, 0x07, 0x00, 0x01, 0x00, 0x6e, 0x01, 0x00, 0x00, 0x00,
        0x11, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x16, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x16, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x9e, 0x14, 0x07, 0x00, 0x01, 0x00, 0x6e, 0x01, 0x00, 0x00, 0x00,
        0x19, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x19, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x9e, 0x14, 0x07, 0x00, 0x01, 0x00, 0x6e, 0x02, 0x00, 0x00, 0x00,
        0x9f, 0x14, 0x07, 0x00, 0x01, 0x00, 0x6e, 0x01, 0x00, 0x00, 0x00,
        0x11, 0x00, 0x02, 0x00, 0x00, 0x00,
    };
    memcpy(MEM + scda, scda_bytes, sizeof scda_bytes);
    P32(fake_scpt + 0x20u, sizeof scda_bytes);
    P32(fake_scpt + 0x30u, scda);

    const uint32_t runner_ebp = 0x34011000u;
    const uint32_t runner_obj = 0x34012000u;
    P32(runner_ebp + 0x08u, fake_scpt);
    P32(runner_ebp + 0xfffff8bcu, runner_obj);
    P32(runner_ebp - 0x24u, 79u);
    P32(runner_ebp - 0x10u, 3u);
    P32(runner_obj + 0x20u, 0u);

    fake_extract_mode = 1;
    fake_extract_u0 = 1u;
    assert(call_exec(&cpu, 0x149Eu, 0u, res_ptr) == 1u); // Label is no-op
    P32(0x30031000u, 83u); // cur_pos inside Begin #2
    fake_extract_u0 = 1u;
    assert(call_exec(&cpu, 0x149Fu, 0u, res_ptr) == 1u); // Goto 1 -> Begin #2 Label 1 (off=56, depth=2)
    host_script_apply_goto(runner_ebp);
    assert(G32(runner_ebp - 0x24u) == 56u);
    assert(G32(runner_ebp - 0x10u) == 0u);
    assert(G32(runner_obj + 0x20u) == 1u); // depth 2 -> 0-based active index 1
    assert(G32(runner_obj + 0x24u) == 3u && G32(runner_obj + 0x28u) == 3u && G32(runner_obj + 0x2cu) == 0u);

    // Jump to Label 2 at depth=0 -> ifStackDepth=0 and ifStack cleared
    P32(runner_ebp - 0x10u, 2u);
    fake_extract_u0 = 2u;
    assert(call_exec(&cpu, 0x149Fu, 0u, res_ptr) == 1u);
    host_script_apply_goto(runner_ebp);
    assert(G32(runner_ebp - 0x24u) == 79u);
    assert(G32(runner_ebp - 0x10u) == 0u);
    assert(G32(runner_obj + 0x20u) == 0u);
    assert(G32(runner_obj + 0x24u) == 0u && G32(runner_obj + 0x28u) == 0u);

    // host_script_apply_goto_main on a synthetic b_5e0d20 ScriptRunner::Run frame (-0x3c offset, +0xfffff88c sr)
    const uint32_t main_ebp = 0x34013000u;
    const uint32_t main_obj = 0x34013800u;
    P32(main_ebp + 0x08u, fake_scpt);
    P32(main_ebp + 0xfffff88cu, main_obj);
    P32(main_ebp - 0x3cu, 79u);
    P32(main_ebp - 0x10u, 4u);
    P32(main_obj + 0x20u, 0u);
    P32(0x30031000u, 83u);
    fake_extract_u0 = 1u;
    assert(call_exec(&cpu, 0x149Fu, 0u, res_ptr) == 1u);
    host_script_apply_goto_main(main_ebp);
    assert(G32(main_ebp - 0x3cu) == 56u);
    assert(G32(main_ebp - 0x10u) == 0u);
    assert(G32(main_obj + 0x20u) == 1u);
    assert(G32(main_obj + 0x24u) == 3u && G32(main_obj + 0x28u) == 3u && G32(main_obj + 0x2cu) == 0u);

    // 13. DebugPrint, SetDebugMode, and %e/%q/%r format tokens
    last_console_msg[0] = '\0';
    fake_extract_mode = 3;
    fake_extract_str = "A%eB%qC%rD=%.1f";
    fake_extract_floats[0] = 4.5f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x14A1u, 0u, res_ptr) == 1u);
    assert(last_console_msg[0] == '\0'); // suppressed while debug_mode == 0
    fake_extract_mode = 2;
    fake_extract_u0 = 1u;
    fake_extract_u1 = 0u;
    assert(call_exec(&cpu, 0x14A2u, 0u, res_ptr) == 1u); // SetDebugMode 1
    fake_extract_mode = 3;
    assert(call_exec(&cpu, 0x14A1u, 0u, res_ptr) == 1u);
    assert(strcmp(last_console_msg, "AB\"C\nD=4.5") == 0);
    fake_extract_mode = 2;
    fake_extract_u0 = 0u;
    assert(call_exec(&cpu, 0x14A2u, 0u, res_ptr) == 1u); // SetDebugMode 0

    // 14. GetGameRestarted (0x14A8) & GetGameLoaded (0x14AC) across two independent scripts
    const uint32_t scpt_b = 0x34014000u;
    assert(call_exec_script(&cpu, 0x14A8u, 0u, fake_scpt, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(call_exec_script(&cpu, 0x14A8u, 0u, fake_scpt, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(call_exec_script(&cpu, 0x14A8u, 0u, scpt_b, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    // GetGameLoaded == 0 before any FinishLoadGame
    assert(call_exec_script(&cpu, 0x14ACu, 0u, fake_scpt, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    host_script_on_game_loaded();
    assert(call_exec_script(&cpu, 0x14ACu, 0u, fake_scpt, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(call_exec_script(&cpu, 0x14ACu, 0u, fake_scpt, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(call_exec_script(&cpu, 0x14ACu, 0u, scpt_b, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    host_script_on_game_loaded();
    assert(call_exec_script(&cpu, 0x14ACu, 0u, fake_scpt, res_ptr) == 1u && read_double(res_ptr) == 1.0);

    // 15. IsModLoaded (0x14AE), GetModIndex (0x14AF), GetSourceModIndex (0x14B1), fmod (0x14D4)
    const uint32_t dh = 0x34020000u;
    const uint32_t mod0 = 0x34021000u, mod1 = 0x34022000u;
    P32(0x34000000u, dh);
    P32(dh + 0x218u, 2u);
    P32(dh + 0x21cu, mod0);
    P32(dh + 0x220u, mod1);
    strcpy((char *)MEM + mod0 + 0x20u, "FalloutNV.esm");
    strcpy((char *)MEM + mod1 + 0x20u, "The Mod Configuration Menu.esp");

    fake_extract_mode = 3;
    fake_extract_nfloats = 0;
    fake_extract_str = "the mod configuration menu.esp";
    assert(call_exec(&cpu, 0x14AEu, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(call_exec(&cpu, 0x14AFu, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_str = "MissingMod.esp";
    assert(call_exec(&cpu, 0x14AEu, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(call_exec(&cpu, 0x14AFu, 0u, res_ptr) == 1u && read_double(res_ptr) == 255.0);

    fake_extract_mode = 1;
    fake_extract_u0 = item_a; // formID 0x05000001
    assert(call_exec(&cpu, 0x14B1u, 0u, res_ptr) == 1u && read_double(res_ptr) == 5.0);
    assert(call_eval(&cpu, 0x14B1u, item_c, 0u, 0u, res_ptr) == 1u && read_double(res_ptr) == 6.0);

    fake_extract_mode = 11;
    fake_extract_floats[0] = 7.5f;
    fake_extract_floats[1] = 2.0f;
    assert(call_exec(&cpu, 0x14D4u, 0u, res_ptr) == 1u && fabs(read_double(res_ptr) - 1.5) < 1e-6);
    fake_extract_floats[1] = 0.0f;
    assert(call_exec(&cpu, 0x14D4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    // 16. UI Tile hierarchy + GetUIFloat/SetUIFloat + MCM commands (0x21C2..0x21C8)
    uint32_t ui_bump = 0x35010000u;
    uint32_t start_menu = fake_make_tile(&ui_bump, "StartMenu");
    uint32_t mcm_root = fake_make_tile(&ui_bump, "MCM");
    uint32_t mcm_opts = fake_make_tile(&ui_bump, "MCM_Options");
    uint32_t mcm_opt2 = fake_make_tile(&ui_bump, "Option2");
    uint32_t mcm_opt2_val = fake_make_tile(&ui_bump, "value");
    uint32_t mcm_opt2_txt = fake_make_tile(&ui_bump, "text");
    uint32_t mcm_scale = fake_make_tile(&ui_bump, "MCM_Scale");
    uint32_t mcm_modlist = fake_make_tile(&ui_bump, "MCM_ModList");
    uint32_t mcm_mod3 = fake_make_tile(&ui_bump, "Mod3");
    uint32_t mcm_mod3_txt = fake_make_tile(&ui_bump, "text");
    uint32_t mcm_sub2 = fake_make_tile(&ui_bump, "SubMenu2");
    uint32_t mcm_sub2_txt = fake_make_tile(&ui_bump, "text");
    uint32_t mcm_modtitle = fake_make_tile(&ui_bump, "MCM_ModTitle");
    uint32_t mcm_title3 = fake_make_tile(&ui_bump, "Title3");
    uint32_t mcm_info = fake_make_tile(&ui_bump, "MCM_Info");
    uint32_t mcm_input = fake_make_tile(&ui_bump, "MCM_Input");
    uint32_t mcm_images = fake_make_tile(&ui_bump, "MCM_Images");

    fake_tile_add_child(&ui_bump, start_menu, mcm_root);
    fake_tile_add_child(&ui_bump, mcm_root, mcm_opts);    // *:0 under MCM
    fake_tile_add_child(&ui_bump, mcm_opts, mcm_opt2);
    fake_tile_add_child(&ui_bump, mcm_opt2, mcm_opt2_val);
    fake_tile_add_child(&ui_bump, mcm_opt2_val, mcm_opt2_txt);
    fake_tile_add_child(&ui_bump, mcm_root, mcm_scale);   // *:1 under MCM
    fake_tile_add_child(&ui_bump, mcm_root, mcm_modlist); // *:2 under MCM
    fake_tile_add_child(&ui_bump, mcm_modlist, mcm_mod3);
    fake_tile_add_child(&ui_bump, mcm_mod3, mcm_mod3_txt);
    fake_tile_add_child(&ui_bump, mcm_modlist, mcm_sub2);
    fake_tile_add_child(&ui_bump, mcm_sub2, mcm_sub2_txt);
    fake_tile_add_child(&ui_bump, mcm_root, mcm_modtitle);
    fake_tile_add_child(&ui_bump, mcm_modtitle, mcm_title3);
    fake_tile_add_child(&ui_bump, mcm_root, mcm_info);
    fake_tile_add_child(&ui_bump, mcm_root, mcm_input);
    fake_tile_add_child(&ui_bump, mcm_root, mcm_images);

    P32(0x35000000u, 0x35001000u); // MenuTable array ptr
    *(uint16_t *)(MEM + 0x35000004u) = 1u;
    P32(0x35001000u, start_menu);

    // GetUIFloat/SetUIFloat + wildcard + :N + childcount
    fake_extract_mode = 3;
    fake_extract_str = "StartMenu/MCM:0/_MCM";
    fake_extract_floats[0] = 1.5f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x14A5u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_nfloats = 0;
    assert(call_exec(&cpu, 0x14A4u, 0u, res_ptr) == 1u && fabs(read_double(res_ptr) - 1.5) < 1e-6);

    fake_extract_str = "StartMenu/MCM/*:1/_offset";
    fake_extract_floats[0] = 4.0f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x14A5u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_nfloats = 0;
    assert(call_exec(&cpu, 0x14A4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 4.0);

    fake_extract_str = "StartMenu/MCM/childcount";
    assert(call_exec(&cpu, 0x14A4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 7.0);
    fake_extract_str = "StartMenu/DoesNotExist/_MCM";
    assert(call_exec(&cpu, 0x14A4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    // ListAddForm (0x1442): appends two forms into empty_list, rejects duplicates, and updates ListGetCount
    fake_extract_mode = 4;
    fake_extract_u0 = empty_list;
    fake_extract_u1 = item_a;
    fake_extract_u2 = 0xffffffffu;
    assert(call_exec(&cpu, 0x1442u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(call_exec(&cpu, 0x1442u, 0u, res_ptr) == 1u && read_double(res_ptr) == -1.0); // duplicate rejected
    fake_extract_u1 = item_b;
    assert(call_exec(&cpu, 0x1442u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_mode = 1;
    fake_extract_u0 = empty_list;
    assert(call_exec(&cpu, 0x143Fu, 0u, res_ptr) == 1u && read_double(res_ptr) == 2.0);

    // SetMCMFloat / GetMCMFloat (leading '/' stripped cleanly)
    fake_extract_mode = 6;
    fake_extract_u0 = 0u;
    fake_extract_u1 = 0u;
    fake_extract_str = "/visible";
    fake_extract_f0 = 1.0f;
    assert(call_exec(&cpu, 0x21C3u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_mode = 5;
    fake_extract_str = "visible";
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);

    // SetMCMFloatMass across Mod1..Mod3 (slot 3 hits mcm_mod3) and verify via wildcard *:3/Mod3/_enable
    fake_extract_mode = 7;
    fake_extract_u0 = 5u;
    fake_extract_u1 = 1u;
    fake_extract_u2 = 5u;
    fake_extract_str = "_enable";
    fake_extract_f0 = 1.0f;
    assert(call_exec(&cpu, 0x21C5u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_mode = 5;
    fake_extract_u0 = 5u;
    fake_extract_u1 = 3u;
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_mode = 3;
    fake_extract_nfloats = 0;
    fake_extract_str = "StartMenu/MCM/*:3/Mod3/_enable";
    assert(call_exec(&cpu, 0x14A4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);

    // SetUIString (0x14A6) across wildcard *:3 path
    fake_extract_mode = 12;
    fake_extract_str = "StartMenu/MCM/*:3/SubMenu2/text/string";
    fake_extract_str2 = "Features";
    assert(call_exec(&cpu, 0x14A6u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    FakeTileVal *sub2_txt = find_or_add_ui_val(mcm_sub2_txt, 0x107u, 0);
    assert(sub2_txt && strcmp(GSTR(sub2_txt->str_addr), "Features") == 0);

    // SetMCMString ("%e" empty + formatted float) & SetMCMStringMass
    fake_extract_mode = 8;
    fake_extract_u0 = 2u;
    fake_extract_u1 = 0u;
    fake_extract_str = "_suffixText";
    fake_extract_str2 = "%e";
    fake_extract_nfloats = 0;
    assert(call_exec(&cpu, 0x21C4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    FakeTileVal *sfx = find_or_add_ui_val(mcm_scale, 0x108u, 0);
    assert(sfx && strcmp(GSTR(sfx->str_addr), "") == 0);

    fake_extract_mode = 9;
    fake_extract_u0 = 1u;
    fake_extract_u1 = 1u;
    fake_extract_u2 = 3u;
    fake_extract_str = "value/text/string";
    fake_extract_str2 = "Val=%.2f";
    fake_extract_floats[0] = 3.25f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x21C6u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    FakeTileVal *opt_txt_v = find_or_add_ui_val(mcm_opt2_txt, 0x107u, 0);
    assert(opt_txt_v && strcmp(GSTR(opt_txt_v->str_addr), "Val=3.25") == 0);

    // SetMCMModList (0x21C7) & GetMCMListWidth (0x21C8)
    const uint32_t mcm_item_form = 0x34030000u;
    strcpy((char *)MEM + 0x34030100u, "Sprint Mod");
    P32(mcm_item_form + 0x24u, 0x34030100u);
    fake_extract_mode = 10;
    fake_extract_u0 = 3u;  // slot Mod3
    fake_extract_u1 = 1u;  // enable
    fake_extract_u2 = 7u;  // modIndex
    fake_extract_u3 = 2u;  // modIndex2
    fake_extract_u4 = mcm_item_form;
    assert(call_exec(&cpu, 0x21C7u, 0u, res_ptr) == 1u);
    FakeTileVal *m3_en = find_or_add_ui_val(mcm_mod3, 0x104u, 0);
    FakeTileVal *m3_i2 = find_or_add_ui_val(mcm_mod3, 0x106u, 0);
    FakeTileVal *m3_tx = find_or_add_ui_val(mcm_mod3_txt, 0x107u, 0);
    FakeTileVal *t3_tx = find_or_add_ui_val(mcm_title3, 0x107u, 0);
    assert(m3_en && m3_en->fval == 1.0f);
    assert(m3_i2 && m3_i2->fval == 2.0f);
    assert(m3_tx && strcmp(GSTR(m3_tx->str_addr), "Sprint Mod") == 0);
    assert(t3_tx && strcmp(GSTR(t3_tx->str_addr), "Sprint Mod") == 0);

    fake_extract_mode = 3;
    fake_extract_str = "StartMenu/MCM/MCM_ModList/Mod3/text/width";
    fake_extract_floats[0] = 142.5f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x14A5u, 0u, res_ptr) == 1u);
    fake_extract_str = "StartMenu/MCM/MCM_ModList/SubMenu2/text/width";
    fake_extract_floats[0] = 98.0f;
    assert(call_exec(&cpu, 0x14A5u, 0u, res_ptr) == 1u);

    fake_extract_mode = 2;
    fake_extract_u0 = 1u;
    fake_extract_u1 = 3u;
    assert(call_exec(&cpu, 0x21C8u, 0u, res_ptr) == 1u && read_double(res_ptr) == 142.5);
    fake_extract_u0 = 2u;
    fake_extract_u1 = 2u;
    assert(call_exec(&cpu, 0x21C8u, 0u, res_ptr) == 1u && read_double(res_ptr) == 98.0);

    // Menu 9 (MCM_Info), 15 (MCM_Input), 17 (MCM_Images); legacy 6/7/8 must return 0.0
    fake_extract_mode = 6;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 0u;
    fake_extract_str = "visible";
    fake_extract_f0 = 1.0f;
    assert(call_exec(&cpu, 0x21C3u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_u0 = 15u;
    fake_extract_str = "_buttonB";
    fake_extract_f0 = 1.0f;
    assert(call_exec(&cpu, 0x21C3u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_mode = 8;
    fake_extract_u0 = 17u;
    fake_extract_u1 = 0u;
    fake_extract_str = "_meter";
    fake_extract_str2 = "MCM\\Meter.dds";
    fake_extract_nfloats = 0;
    assert(call_exec(&cpu, 0x21C4u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    FakeTileVal *meter_v = find_or_add_ui_val(mcm_images, 0x109u, 0);
    assert(meter_v && strcmp(GSTR(meter_v->str_addr), "MCM\\Meter.dds") == 0);
    fake_extract_mode = 5;
    fake_extract_u0 = 9u;
    fake_extract_u1 = 0u;
    fake_extract_str = "visible";
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_u0 = 15u;
    fake_extract_str = "_buttonB";
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_u0 = 6u;
    fake_extract_str = "visible";
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    fake_extract_u0 = 7u;
    fake_extract_str = "_buttonB";
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    fake_extract_u0 = 8u;
    fake_extract_str = "_meter";
    assert(call_exec(&cpu, 0x21C2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);

    // SetUIStringEx (0x14E2): multipliers ("%.2f"), scancode key names ("%k"), and newlines/percent ("Defaults:%r...%%")
    fake_extract_mode = 13;
    fake_extract_str = "StartMenu/MCM/*:1/Option2/value/text/string";
    fake_extract_str2 = "%.2f";
    fake_extract_floats[0] = 3.65f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x14E2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(strcmp(GSTR(opt_txt_v->str_addr), "3.65") == 0);

    fake_extract_str2 = "%k";
    fake_extract_floats[0] = 46.0f;
    assert(call_exec(&cpu, 0x14E2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(strcmp(GSTR(opt_txt_v->str_addr), "C") == 0);
    fake_extract_floats[0] = 264.0f;
    assert(call_exec(&cpu, 0x14E2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(strcmp(GSTR(opt_txt_v->str_addr), "WheelUp") == 0);
    fake_extract_floats[0] = 42.0f;
    assert(call_exec(&cpu, 0x14E2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    assert(strcmp(GSTR(opt_txt_v->str_addr), "Left Shift") == 0);

    fake_extract_str = "StartMenu/MCM/MCM_Info/string";
    fake_extract_str2 = "Defaults:%r4.00 [Vanilla]%r%.2f%% [PN]";
    fake_extract_floats[0] = 70.0f;
    assert(call_exec(&cpu, 0x14E2u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    FakeTileVal *info_str_v = find_or_add_ui_val(mcm_info, 0x107u, 0);
    assert(info_str_v && strcmp(GSTR(info_str_v->str_addr), "Defaults:\n4.00 [Vanilla]\n70.00% [PN]") == 0);

    // 17. GetModINISetting (0x21C0) & SetModINISetting (0x21C1)
    char tmp_template[] = "/tmp/fnv_mcm_ini_XXXXXX";
    char *tmp_root = mkdtemp(tmp_template);
    assert(tmp_root != NULL);
    setenv("FNV_ROOT", tmp_root, 1);

    fake_extract_mode = 3;
    fake_extract_str = "MCM/List/MaxWidth";
    fake_extract_floats[0] = 240.0f;
    fake_extract_nfloats = 1;
    assert(call_exec(&cpu, 0x21C1u, 0u, res_ptr) == 1u && read_double(res_ptr) == 1.0);
    fake_extract_nfloats = 0;
    assert(call_exec(&cpu, 0x21C0u, 0u, res_ptr) == 1u && read_double(res_ptr) == 240.0);
    fake_extract_str = "../evil/List/MaxWidth";
    assert(call_exec(&cpu, 0x21C0u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(call_exec(&cpu, 0x21C1u, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    unsetenv("FNV_ROOT");

    // 18. Unimplemented opcode sentinel returns AL=1 and zeroes result without trapping
    double sentinel_pre = 123.0;
    memcpy(MEM + res_ptr, &sentinel_pre, 8);
    assert(call_exec(&cpu, 0x24FFu, 0u, res_ptr) == 1u && read_double(res_ptr) == 0.0);
    assert(trap_hit == 0);

    puts("PASS: script_bridge + ScriptCommands relocation + clean-room NVSE/MCM handlers");
    return 0;
}
