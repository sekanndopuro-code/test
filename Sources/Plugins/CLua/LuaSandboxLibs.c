// LuaSandboxLibs.c — 安全な標準ライブラリ (iOS で system() を持つ loslib.c / liolib.c などは使わない) と、
// Lua 5.1 / 5.2 互換シム (bit32・unpack・loadstring・math.atan2/pow/log10・table.getn)、画像データの不透明ハンドル MLuaBlob。

// Linux (開発時のテスト用) でも clock_gettime / localtime_r などが使えるようにする。Apple のヘッダーは既定で使える
#if !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "LuaCBridgeInternal.h"

#include <ctype.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// ============================================================
// 出力 (print / io.write → logFn)
// ============================================================

static void mlua_log(lua_State *L, const char *s, size_t len) {
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->logFn && len > 0) ctx->logFn(ctx->swiftBridge, s, len);
}

static int mlua_print(lua_State *L) {
    int n = lua_gettop(L);
    for (int i = 1; i <= n; i++) {
        size_t len;
        const char *s = luaL_tolstring(L, i, &len);   // __tostring も効く。値が 1 つスタックに増える
        if (i > 1) mlua_log(L, "\t", 1);
        mlua_log(L, s, len);
        lua_pop(L, 1);
    }
    mlua_log(L, "\n", 1);
    return 0;
}

/// io.write / file:write の本体。first = 文字列にし始める引数の位置
static void mlua_write_args(lua_State *L, int first) {
    int n = lua_gettop(L);
    for (int i = first; i <= n; i++) {
        size_t len;
        const char *s;
        if (lua_type(L, i) == LUA_TNUMBER) {
            lua_pushvalue(L, i);
            s = lua_tolstring(L, -1, &len);
            mlua_log(L, s, len);
            lua_pop(L, 1);
        } else {
            s = luaL_checklstring(L, i, &len);
            mlua_log(L, s, len);
        }
    }
}

static int mlua_io_write(lua_State *L) {
    mlua_write_args(L, 1);
    lua_getglobal(L, "io");
    lua_getfield(L, -1, "stdout");
    return 1;
}

static int mlua_file_write(lua_State *L) {
    // io.stdout:write(...) — 第 1 引数は self
    mlua_write_args(L, 2);
    lua_settop(L, 1);
    return 1;
}

static int mlua_io_read(lua_State *L) {
    (void)L;
    lua_pushnil(L);
    return 1;
}

// ============================================================
// _G のサニタイズ
// ============================================================

static int mlua_dofile(lua_State *L) {
    return luaL_error(L, "dofile is not supported");
}

static int mlua_require(lua_State *L) {
    const char *name = luaL_optstring(L, 1, "");
    return luaL_error(L, "module '%s' not found (require is not supported)", name);
}

/// load(chunk [, chunkname [, mode [, env]]]) — 常にテキストモード。バイナリチャンクは拒否する
static int mlua_load(lua_State *L) {
    int status;
    size_t l;
    const char *s = lua_tolstring(L, 1, &l);
    int hasEnv = !lua_isnone(L, 4);
    if (s != NULL) {
        const char *chunkname = luaL_optstring(L, 2, s);
        if (l > 0 && s[0] == LUA_SIGNATURE[0]) {
            lua_pushnil(L);
            lua_pushstring(L, "binary chunks are not allowed");
            return 2;
        }
        status = luaL_loadbufferx(L, s, l, chunkname, "t");
    } else {
        // 読み出し関数: 空文字列 / nil が返るまで呼んで、全部つなげてから読み込む (上限 64MB)
        const char *chunkname = luaL_optstring(L, 2, "=(load)");
        luaL_checktype(L, 1, LUA_TFUNCTION);
        luaL_Buffer b;
        luaL_buffinit(L, &b);
        size_t total = 0;
        for (;;) {
            lua_pushvalue(L, 1);
            lua_call(L, 0, 1);
            if (lua_isnil(L, -1)) { lua_pop(L, 1); break; }
            if (!lua_isstring(L, -1)) {
                lua_pushnil(L);
                lua_pushstring(L, "reader function must return a string");
                return 2;
            }
            size_t pl;
            const char *piece = lua_tolstring(L, -1, &pl);
            if (pl == 0) { lua_pop(L, 1); break; }
            total += pl;
            if (total > 64u * 1024u * 1024u) {
                lua_pushnil(L);
                lua_pushstring(L, "chunk is too large");
                return 2;
            }
            if (total == pl && piece[0] == LUA_SIGNATURE[0]) {
                lua_pushnil(L);
                lua_pushstring(L, "binary chunks are not allowed");
                return 2;
            }
            luaL_addvalue(&b);
        }
        luaL_pushresult(&b);
        size_t cl;
        const char *code = lua_tolstring(L, -1, &cl);
        status = luaL_loadbufferx(L, code, cl, chunkname, "t");
        lua_remove(L, -2);
    }
    if (status == LUA_OK) {
        if (hasEnv) {
            lua_pushvalue(L, 4);
            if (lua_setupvalue(L, -2, 1) == NULL) lua_pop(L, 1);
        }
        return 1;
    }
    lua_pushnil(L);
    lua_insert(L, -2);
    return 2;
}

// ============================================================
// os (安全な部分だけ)
// ============================================================

static int mlua_os_time(lua_State *L) {
    if (lua_isnoneornil(L, 1)) {
        lua_pushinteger(L, (lua_Integer)time(NULL));
        return 1;
    }
    luaL_checktype(L, 1, LUA_TTABLE);
    struct tm ts;
    memset(&ts, 0, sizeof(ts));
    int ok;
    lua_Integer v;
    #define FIELD(key, dflt, offset, required) \
        lua_getfield(L, 1, key); \
        v = lua_tointegerx(L, -1, &ok); \
        if (!ok) { \
            if (required) return luaL_error(L, "field '%s' missing in date table", key); \
            v = (dflt); \
        } \
        lua_pop(L, 1);
    FIELD("year", 0, 1900, 1);   ts.tm_year = (int)(v - 1900);
    FIELD("month", 0, 1, 1);     ts.tm_mon = (int)(v - 1);
    FIELD("day", 0, 0, 1);       ts.tm_mday = (int)v;
    FIELD("hour", 12, 0, 0);     ts.tm_hour = (int)v;
    FIELD("min", 0, 0, 0);       ts.tm_min = (int)v;
    FIELD("sec", 0, 0, 0);       ts.tm_sec = (int)v;
    #undef FIELD
    ts.tm_isdst = -1;
    time_t t = mktime(&ts);
    if (t == (time_t)-1) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushinteger(L, (lua_Integer)t);
    return 1;
}

static int mlua_os_clock(lua_State *L) {
    MLuaContext *ctx = mlua_ctx(L);
    lua_pushnumber(L, (lua_Number)(mlua_abs_time_now() - ctx->startTime));
    return 1;
}

static void mlua_setfield_int(lua_State *L, const char *key, int value) {
    lua_pushinteger(L, value);
    lua_setfield(L, -2, key);
}

static int mlua_os_date(lua_State *L) {
    size_t slen;
    const char *s = luaL_optlstring(L, 1, "%c", &slen);
    time_t t = lua_isnoneornil(L, 2) ? time(NULL) : (time_t)luaL_checkinteger(L, 2);
    struct tm tmr;
    struct tm *stm;
    if (*s == '!') {
        stm = gmtime_r(&t, &tmr);
        s++;
        slen--;
    } else {
        stm = localtime_r(&t, &tmr);
    }
    if (stm == NULL) return luaL_error(L, "date result cannot be represented in this installation");
    if (strcmp(s, "*t") == 0) {
        lua_createtable(L, 0, 9);
        mlua_setfield_int(L, "year", stm->tm_year + 1900);
        mlua_setfield_int(L, "month", stm->tm_mon + 1);
        mlua_setfield_int(L, "day", stm->tm_mday);
        mlua_setfield_int(L, "hour", stm->tm_hour);
        mlua_setfield_int(L, "min", stm->tm_min);
        mlua_setfield_int(L, "sec", stm->tm_sec);
        mlua_setfield_int(L, "yday", stm->tm_yday + 1);
        mlua_setfield_int(L, "wday", stm->tm_wday + 1);
        if (stm->tm_isdst >= 0) {
            lua_pushboolean(L, stm->tm_isdst);
            lua_setfield(L, -2, "isdst");
        }
        return 1;
    }
    // 書式文字列は、安全な変換指定子のホワイトリストだけ許す (不正な指定子で strftime が落ちないように)
    static const char allowed[] = "aAbBcdHIjmMpSUwWxXyYzZ%";
    luaL_Buffer b;
    luaL_buffinit(L, &b);
    const char *end = s + slen;
    while (s < end) {
        if (*s != '%') {
            luaL_addchar(&b, *s++);
            continue;
        }
        s++;
        if (s >= end || *s == '\0' || strchr(allowed, *s) == NULL) {
            return luaL_error(L, "invalid conversion specifier '%%%c'", (s < end && *s) ? *s : '?');
        }
        char fmt[3] = {'%', *s, '\0'};
        char buf[256];
        size_t n = strftime(buf, sizeof(buf), fmt, stm);
        luaL_addlstring(&b, buf, n);
        s++;
    }
    luaL_pushresult(&b);
    return 1;
}

static int mlua_os_difftime(lua_State *L) {
    time_t t1 = (time_t)luaL_checkinteger(L, 1);
    time_t t2 = (time_t)luaL_optinteger(L, 2, 0);
    lua_pushnumber(L, (lua_Number)difftime(t1, t2));
    return 1;
}

static int mlua_os_getenv(lua_State *L) {
    lua_pushnil(L);
    return 1;
}

static int mlua_os_tmpname(lua_State *L) {
    lua_pushstring(L, "lua_tmp");
    return 1;
}

static int mlua_os_exit(lua_State *L) {
    return luaL_error(L, "os.exit is not supported");
}

static int mlua_os_unsupported(lua_State *L) {
    lua_pushnil(L);
    lua_pushstring(L, "not supported");
    return 2;
}

// ============================================================
// bit32 (Lua 5.2 の仕様どおり。すべて 32bit の符号なし演算)
// ============================================================

typedef uint32_t b_uint;

static b_uint mlua_b_check(lua_State *L, int arg) {
    if (lua_isinteger(L, arg)) {
        return (b_uint)(lua_Unsigned)lua_tointeger(L, arg);
    }
    double d = (double)luaL_checknumber(L, arg);
    if (!isfinite(d)) return 0;
    d = rint(d);
    d = fmod(d, 4294967296.0);
    if (d < 0) d += 4294967296.0;
    return (b_uint)d;
}

static int mlua_b_push(lua_State *L, b_uint r) {
    lua_pushinteger(L, (lua_Integer)r);
    return 1;
}

static int mlua_b_shift(lua_State *L, b_uint r, lua_Integer i) {
    if (i < 0) {
        if (i <= -32) r = 0; else r >>= (int)(-i);
    } else {
        if (i >= 32) r = 0; else r <<= (int)i;
    }
    return mlua_b_push(L, r);
}

static int mlua_bit_band(lua_State *L) {
    int n = lua_gettop(L);
    b_uint r = ~(b_uint)0;
    for (int i = 1; i <= n; i++) r &= mlua_b_check(L, i);
    return mlua_b_push(L, r);
}

static int mlua_bit_bor(lua_State *L) {
    int n = lua_gettop(L);
    b_uint r = 0;
    for (int i = 1; i <= n; i++) r |= mlua_b_check(L, i);
    return mlua_b_push(L, r);
}

static int mlua_bit_bxor(lua_State *L) {
    int n = lua_gettop(L);
    b_uint r = 0;
    for (int i = 1; i <= n; i++) r ^= mlua_b_check(L, i);
    return mlua_b_push(L, r);
}

static int mlua_bit_btest(lua_State *L) {
    int n = lua_gettop(L);
    b_uint r = ~(b_uint)0;
    for (int i = 1; i <= n; i++) r &= mlua_b_check(L, i);
    lua_pushboolean(L, r != 0);
    return 1;
}

static int mlua_bit_bnot(lua_State *L) {
    return mlua_b_push(L, ~mlua_b_check(L, 1));
}

static int mlua_bit_lshift(lua_State *L) {
    b_uint r = mlua_b_check(L, 1);
    return mlua_b_shift(L, r, luaL_checkinteger(L, 2));
}

static int mlua_bit_rshift(lua_State *L) {
    b_uint r = mlua_b_check(L, 1);
    lua_Integer i = luaL_checkinteger(L, 2);
    if (i == LUA_MININTEGER) return mlua_b_push(L, 0);
    return mlua_b_shift(L, r, -i);
}

static int mlua_bit_arshift(lua_State *L) {
    b_uint r = mlua_b_check(L, 1);
    lua_Integer i = luaL_checkinteger(L, 2);
    if (i < 0 || !(r & ((b_uint)1 << 31))) {
        if (i == LUA_MININTEGER) return mlua_b_push(L, 0);
        return mlua_b_shift(L, r, -i);
    }
    if (i >= 32) r = ~(b_uint)0;
    else r = (r >> i) | ~((~(b_uint)0) >> i);
    return mlua_b_push(L, r);
}

// ============================================================
// 5.1 / 5.2 互換
// ============================================================

static int mlua_math_pow(lua_State *L) {
    lua_pushnumber(L, pow((double)luaL_checknumber(L, 1), (double)luaL_checknumber(L, 2)));
    return 1;
}

static int mlua_math_log10(lua_State *L) {
    lua_pushnumber(L, log10((double)luaL_checknumber(L, 1)));
    return 1;
}

static int mlua_table_getn(lua_State *L) {
    luaL_checkany(L, 1);
    lua_pushinteger(L, (lua_Integer)luaL_len(L, 1));
    return 1;
}

// ============================================================
// MLuaBlob (Swift が持つ画像データの不透明ハンドル。Lua ヒープには 16 バイトの userdata だけ)
// ============================================================

#define MLUA_BLOB_META "MLua.Blob"

typedef struct MLuaBlob {
    uint64_t handleID;
    size_t byteLength;
} MLuaBlob;

typedef struct { uint64_t handleID; size_t byteLength; } MLuaBlobPushArg;
static int mlua_do_push_blob(lua_State *L) {
    MLuaBlobPushArg *a = (MLuaBlobPushArg *)lua_touserdata(L, 1);
    MLuaBlob *b = (MLuaBlob *)lua_newuserdatauv(L, sizeof(MLuaBlob), 0);
    b->handleID = a->handleID;
    b->byteLength = a->byteLength;
    luaL_setmetatable(L, MLUA_BLOB_META);
    return 1;
}
void mlua_push_blob(lua_State *L, uint64_t handleID, size_t byteLength) {
    MLuaBlobPushArg a = { handleID, byteLength };
    if (!mlua_safe_call(L, mlua_do_push_blob, &a, 1)) {
        if (lua_checkstack(L, 1)) lua_pushnil(L);
    }
}

bool mlua_to_blob(lua_State *L, int32_t idx, uint64_t *outHandleID, size_t *outByteLength) {
    MLuaBlob *b = (MLuaBlob *)luaL_testudata(L, idx, MLUA_BLOB_META);
    if (!b || b->handleID == 0) return false;
    if (outHandleID) *outHandleID = b->handleID;
    if (outByteLength) *outByteLength = b->byteLength;
    return true;
}

/// blob の中身へのポインタ (解放済みなら Lua エラー)
static const uint8_t *mlua_blob_data(lua_State *L, MLuaBlob *b, size_t *len) {
    MLuaContext *ctx = mlua_ctx(L);
    if (b->handleID == 0 || !ctx->blobAccessFn) {
        luaL_error(L, "blob has been released");
        return NULL;
    }
    size_t n = 0;
    const uint8_t *p = ctx->blobAccessFn(ctx->swiftBridge, b->handleID, &n);
    if (p == NULL) {
        luaL_error(L, "blob has been released");
        return NULL;
    }
    *len = n;
    return p;
}

static size_t mlua_posrelat_i(lua_Integer pos, size_t len) {
    if (pos > 0) return (size_t)pos;
    else if (pos == 0) return 1;
    else if (pos < -(lua_Integer)len) return 1;
    else return len + (size_t)pos + 1;
}

static size_t mlua_getendpos(lua_State *L, int arg, lua_Integer def, size_t len) {
    lua_Integer pos = luaL_optinteger(L, arg, def);
    if (pos > (lua_Integer)len) return len;
    else if (pos >= 0) return (size_t)pos;
    else if (pos < -(lua_Integer)len) return 0;
    else return len + (size_t)pos + 1;
}

static int mlua_blob_byte_impl(lua_State *L, MLuaBlob *b) {
    size_t l;
    const uint8_t *s = mlua_blob_data(L, b, &l);
    lua_Integer pi = luaL_optinteger(L, 2, 1);
    size_t posi = mlua_posrelat_i(pi, l);
    size_t pose = mlua_getendpos(L, 3, pi, l);
    if (posi > pose) return 0;
    if (pose - posi >= (size_t)INT_MAX) return luaL_error(L, "string slice too long");
    int n = (int)(pose - posi) + 1;
    luaL_checkstack(L, n, "string slice too long");
    for (int i = 0; i < n; i++) lua_pushinteger(L, s[posi + (size_t)i - 1]);
    return n;
}

static int mlua_blob_sub_impl(lua_State *L, MLuaBlob *b) {
    size_t l;
    const uint8_t *s = mlua_blob_data(L, b, &l);
    size_t start = mlua_posrelat_i(luaL_checkinteger(L, 2), l);
    size_t end = mlua_getendpos(L, 3, -1, l);
    if (start <= end) lua_pushlstring(L, (const char *)s + start - 1, (end - start) + 1);
    else lua_pushliteral(L, "");
    return 1;
}

static int mlua_blob_byte(lua_State *L) {
    return mlua_blob_byte_impl(L, (MLuaBlob *)luaL_checkudata(L, 1, MLUA_BLOB_META));
}

static int mlua_blob_sub(lua_State *L) {
    return mlua_blob_sub_impl(L, (MLuaBlob *)luaL_checkudata(L, 1, MLUA_BLOB_META));
}

static int mlua_blob_tostring(lua_State *L) {
    MLuaBlob *b = (MLuaBlob *)luaL_checkudata(L, 1, MLUA_BLOB_META);
    size_t l;
    const uint8_t *s = mlua_blob_data(L, b, &l);
    lua_pushlstring(L, (const char *)s, l);
    return 1;
}

static int mlua_blob_len(lua_State *L) {
    MLuaBlob *b = (MLuaBlob *)luaL_checkudata(L, 1, MLUA_BLOB_META);
    lua_pushinteger(L, (lua_Integer)b->byteLength);
    return 1;
}

static int mlua_blob_tostring_meta(lua_State *L) {
    MLuaBlob *b = (MLuaBlob *)luaL_checkudata(L, 1, MLUA_BLOB_META);
    lua_pushfstring(L, "blob(%I bytes)", (lua_Integer)b->byteLength);
    return 1;
}

static int mlua_blob_gc(lua_State *L) {
    MLuaBlob *b = (MLuaBlob *)luaL_testudata(L, 1, MLUA_BLOB_META);
    if (b && b->handleID != 0) {
        MLuaContext *ctx = mlua_ctx(L);
        uint64_t id = b->handleID;
        b->handleID = 0;
        if (ctx && ctx->blobReleaseFn) ctx->blobReleaseFn(ctx->swiftBridge, id);
    }
    return 0;
}

/// string.byte / string.sub / string.len の MLuaBlob 透過ラッパー。upvalue 1 = 元の C 関数、upvalue 2 = 種類 (0 byte / 1 sub / 2 len)
static int mlua_string_wrap(lua_State *L) {
    lua_CFunction orig = lua_tocfunction(L, lua_upvalueindex(1));
    if (lua_type(L, 1) == LUA_TUSERDATA) {
        MLuaBlob *b = (MLuaBlob *)luaL_testudata(L, 1, MLUA_BLOB_META);
        if (b) {
            switch ((int)lua_tointeger(L, lua_upvalueindex(2))) {
                case 0: return mlua_blob_byte_impl(L, b);
                case 1: return mlua_blob_sub_impl(L, b);
                default:
                    lua_pushinteger(L, (lua_Integer)b->byteLength);
                    return 1;
            }
        }
    }
    // 普通の文字列は、元の C 関数へそのまま (余計な呼び出しの層を作らず、直接呼ぶ)
    return orig(L);
}

static void mlua_wrap_string_func(lua_State *L, const char *name, int kind) {
    lua_getfield(L, -1, name);                 // string.<name>
    lua_pushinteger(L, kind);
    lua_pushcclosure(L, mlua_string_wrap, 2);
    lua_setfield(L, -2, name);
}

// ============================================================
// 登録
// ============================================================

static void mlua_set_cfunc(lua_State *L, const char *name, lua_CFunction f) {
    lua_pushcfunction(L, f);
    lua_setfield(L, -2, name);
}

static int mlua_cocreate(lua_State *L) {
    // upvalue(1): 元の coroutine.create
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_pushvalue(L, 1);
    lua_call(L, 1, 1);
    lua_State *nl = lua_tothread(L, -1);
    if (nl) {
        lua_sethook(nl, mlua_count_hook, LUA_MASKCOUNT, 10000);
    }
    return 1;
}

static int mlua_cowrap_aux(lua_State *L) {
    // upvalue(1): 元の coroutine.resume, upvalue(2): co
    int nargs = lua_gettop(L);
    luaL_checkstack(L, nargs + 3, "too many arguments");
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_pushvalue(L, lua_upvalueindex(2));
    for (int i = 1; i <= nargs; i++) {
        lua_pushvalue(L, i);
    }
    lua_call(L, nargs + 1, LUA_MULTRET);
    int nres = lua_gettop(L) - nargs;
    int ok = lua_toboolean(L, nargs + 1);
    if (!ok) {
        if (nres >= 2) {
            lua_pushvalue(L, nargs + 2);
            return lua_error(L);
        }
        return luaL_error(L, "coroutine error");
    }
    return nres - 1;
}

static int mlua_cowrap(lua_State *L) {
    // upvalue(1): 元の coroutine.create, upvalue(2): 元の coroutine.resume
    lua_pushvalue(L, lua_upvalueindex(1));
    lua_pushvalue(L, 1);
    lua_call(L, 1, 1);
    lua_State *nl = lua_tothread(L, -1);
    if (nl) {
        lua_sethook(nl, mlua_count_hook, LUA_MASKCOUNT, 10000);
    }
    lua_pushvalue(L, lua_upvalueindex(2));
    lua_insert(L, -2); // [resume, co]
    lua_pushcclosure(L, mlua_cowrap_aux, 2);
    return 1;
}

void mlua_open_sandbox_libs(lua_State *L) {
    // 公式の標準ライブラリ (os / io / package / debug は開かない)
    luaL_requiref(L, "_G", luaopen_base, 1);
    lua_pop(L, 1);
    luaL_requiref(L, "string", luaopen_string, 1);
    lua_pop(L, 1);
    luaL_requiref(L, "table", luaopen_table, 1);
    lua_pop(L, 1);
    luaL_requiref(L, "math", luaopen_math, 1);
    lua_pop(L, 1);
    luaL_requiref(L, "utf8", luaopen_utf8, 1);
    lua_pop(L, 1);
    luaL_requiref(L, "coroutine", luaopen_coroutine, 1);
    lua_getfield(L, -1, "create");
    lua_getfield(L, -2, "resume");
    // create(orig_create)
    lua_pushvalue(L, -2);
    lua_pushcclosure(L, mlua_cocreate, 1);
    lua_setfield(L, -4, "create");
    // wrap(orig_create, orig_resume)
    lua_pushvalue(L, -2);
    lua_pushvalue(L, -2);
    lua_pushcclosure(L, mlua_cowrap, 2);
    lua_setfield(L, -4, "wrap");
    lua_pop(L, 3);

    // ---- _G ----
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
    mlua_set_cfunc(L, "print", mlua_print);
    mlua_set_cfunc(L, "dofile", mlua_dofile);
    lua_pushnil(L);
    lua_setfield(L, -2, "loadfile");
    mlua_set_cfunc(L, "require", mlua_require);
    mlua_set_cfunc(L, "load", mlua_load);
    lua_getfield(L, -1, "load");
    lua_setfield(L, -2, "loadstring");
    lua_getglobal(L, "table");
    lua_getfield(L, -1, "unpack");
    lua_remove(L, -2);
    lua_setfield(L, -2, "unpack");
    lua_pop(L, 1);

    // ---- math / table の互換 ----
    lua_getglobal(L, "math");
    lua_getfield(L, -1, "atan");
    lua_setfield(L, -2, "atan2");
    mlua_set_cfunc(L, "pow", mlua_math_pow);
    mlua_set_cfunc(L, "log10", mlua_math_log10);
    lua_pop(L, 1);
    lua_getglobal(L, "table");
    mlua_set_cfunc(L, "getn", mlua_table_getn);
    lua_pop(L, 1);

    // ---- os ----
    lua_newtable(L);
    mlua_set_cfunc(L, "time", mlua_os_time);
    mlua_set_cfunc(L, "clock", mlua_os_clock);
    mlua_set_cfunc(L, "date", mlua_os_date);
    mlua_set_cfunc(L, "difftime", mlua_os_difftime);
    mlua_set_cfunc(L, "getenv", mlua_os_getenv);
    mlua_set_cfunc(L, "tmpname", mlua_os_tmpname);
    mlua_set_cfunc(L, "exit", mlua_os_exit);
    mlua_set_cfunc(L, "remove", mlua_os_unsupported);
    mlua_set_cfunc(L, "rename", mlua_os_unsupported);
    lua_setglobal(L, "os");

    // ---- io (出力は logFn へ) ----
    lua_newtable(L);
    mlua_set_cfunc(L, "write", mlua_io_write);
    mlua_set_cfunc(L, "read", mlua_io_read);
    for (int k = 0; k < 2; k++) {
        lua_newtable(L);
        mlua_set_cfunc(L, "write", mlua_file_write);
        lua_setfield(L, -2, k == 0 ? "stdout" : "stderr");
    }
    lua_setglobal(L, "io");

    // ---- bit32 ----
    lua_newtable(L);
    mlua_set_cfunc(L, "band", mlua_bit_band);
    mlua_set_cfunc(L, "bor", mlua_bit_bor);
    mlua_set_cfunc(L, "bxor", mlua_bit_bxor);
    mlua_set_cfunc(L, "bnot", mlua_bit_bnot);
    mlua_set_cfunc(L, "btest", mlua_bit_btest);
    mlua_set_cfunc(L, "lshift", mlua_bit_lshift);
    mlua_set_cfunc(L, "rshift", mlua_bit_rshift);
    mlua_set_cfunc(L, "arshift", mlua_bit_arshift);
    lua_setglobal(L, "bit32");

    // ---- MLuaBlob のメタテーブル ----
    if (luaL_newmetatable(L, MLUA_BLOB_META)) {
        mlua_set_cfunc(L, "__len", mlua_blob_len);
        mlua_set_cfunc(L, "__gc", mlua_blob_gc);
        mlua_set_cfunc(L, "__tostring", mlua_blob_tostring_meta);
        lua_pushboolean(L, 0);
        lua_setfield(L, -2, "__metatable");            // getmetatable / setmetatable で細工されないように
        lua_newtable(L);                               // __index = { byte, sub, tostring }
        mlua_set_cfunc(L, "byte", mlua_blob_byte);
        mlua_set_cfunc(L, "sub", mlua_blob_sub);
        mlua_set_cfunc(L, "tostring", mlua_blob_tostring);
        mlua_set_cfunc(L, "len", mlua_blob_len);
        lua_setfield(L, -2, "__index");
    }
    lua_pop(L, 1);

    // ---- string.byte / sub / len の MLuaBlob 透過 ----
    lua_getglobal(L, "string");
    mlua_wrap_string_func(L, "byte", 0);
    mlua_wrap_string_func(L, "sub", 1);
    mlua_wrap_string_func(L, "len", 2);
    lua_pop(L, 1);
}
