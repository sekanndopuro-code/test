// LuaCBridge.c — 公式 Lua 5.4 と Swift をつなぐ C 層 (longjmp 安全トランポリン・中断フック・Beat 計算・スプライト表)

// Linux (開発時のテスト用) でも clock_gettime / localtime_r などが使えるようにする。Apple のヘッダーは既定で使える
#if !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "LuaCBridgeInternal.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// ============================================================
// 時刻 / 中断フラグ
// ============================================================

double mlua_abs_time_now(void) {
    struct timespec ts;
    // NTP 時刻補正で逆行・ジャンプしない単調増加時計を使う (タイムアウト監視・os.clock 用)
#if defined(__APPLE__) && defined(CLOCK_UPTIME_RAW)
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

MLuaCancelToken *mlua_cancel_create(void) {
    MLuaCancelToken *t = (MLuaCancelToken *)calloc(1, sizeof(MLuaCancelToken));
    if (t) atomic_init(&t->cancelled, false);
    return t;
}

void mlua_cancel_destroy(MLuaCancelToken *tok) {
    free(tok);
}

void mlua_cancel_set(MLuaCancelToken *tok) {
    if (tok) atomic_store_explicit(&tok->cancelled, true, memory_order_relaxed);
}

bool mlua_cancel_is_set(const MLuaCancelToken *tok) {
    if (!tok) return false;
    return atomic_load_explicit(&((MLuaCancelToken *)tok)->cancelled, memory_order_relaxed);
}

// ============================================================
// 中断フック
// ============================================================

void mlua_count_hook(lua_State *L, lua_Debug *ar);

void mlua_arm_abort(lua_State *L) {
    MLuaContext *ctx = mlua_ctx(L);
    ctx->aborted = true;
    lua_sethook(L, mlua_count_hook, LUA_MASKCOUNT, 1);
    // コルーチンの中で中断が起きたとき、あとでメインスレッドに戻っても止まるように、メインスレッドにも張る
    if (ctx->mainL && ctx->mainL != L) lua_sethook(ctx->mainL, mlua_count_hook, LUA_MASKCOUNT, 1);
}

void mlua_count_hook(lua_State *L, lua_Debug *ar) {
    (void)ar;
    MLuaContext *ctx = mlua_ctx(L);
    bool stop = ctx->aborted;
    if (!stop && ctx->cancelToken &&
        atomic_load_explicit(&ctx->cancelToken->cancelled, memory_order_relaxed)) {
        stop = true;
    }
    if (!stop && ctx->deadlineCFAbsTime > 0 && mlua_abs_time_now() > ctx->deadlineCFAbsTime) {
        stop = true;
    }
    if (stop) {
        mlua_arm_abort(L);
        luaL_error(L, "__MLUA_ABORT__");
    }
}

bool mlua_is_aborted(lua_State *L) {
    return mlua_ctx(L)->aborted;
}

// ============================================================
// カスタムアロケータ (VM 単位のメモリ上限) & longjmp 安全ヘルパー
// ============================================================

static void *mlua_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
    MLuaContext *ctx = (MLuaContext *)ud;
    size_t oldSize = (ptr == NULL) ? 0 : osize;
    if (nsize == 0) {
        if (ptr != NULL) {
            if (ctx->memUsed >= oldSize) ctx->memUsed -= oldSize;
            else ctx->memUsed = 0;
            free(ptr);
        }
        return NULL;
    }
    if (nsize > oldSize) {
        size_t delta = nsize - oldSize;
        if (ctx->memLimit > 0 && (delta > ctx->memLimit || ctx->memUsed > ctx->memLimit - delta)) {
            return NULL;
        }
    }
    void *np = realloc(ptr, nsize);
    if (np != NULL) {
        if (nsize >= oldSize) {
            ctx->memUsed += (nsize - oldSize);
        } else {
            size_t diff = oldSize - nsize;
            if (ctx->memUsed >= diff) ctx->memUsed -= diff;
            else ctx->memUsed = 0;
        }
    }
    return np;
}

bool mlua_safe_call(lua_State *L, lua_CFunction fn, void *arg, int nresults) {
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->oom) return false;
    if (!lua_checkstack(L, 4 + nresults)) {
        ctx->oom = true;
        return false;
    }
    lua_pushcfunction(L, fn);
    lua_pushlightuserdata(L, arg);
    int st = lua_pcall(L, 1, nresults, 0);
    if (st != LUA_OK) {
        if (st == LUA_ERRMEM) ctx->oom = true;
        lua_pop(L, 1);
        return false;
    }
    return true;
}

static void mlua_push_nil_safe(lua_State *L) {
    if (lua_checkstack(L, 1)) lua_pushnil(L);
}

// ============================================================
// VM の作成・破棄
// ============================================================

lua_State *mlua_create(void *swiftBridge,
                       MLuaCancelToken *cancelToken,
                       MLuaDispatchFn dispatchFn,
                       MLuaLogFn logFn,
                       MLuaSpriteSetFn spriteSetFn,
                       MLuaBlobReleaseFn blobReleaseFn,
                       MLuaBlobAccessFn blobAccessFn) {
    MLuaContext *ctx = (MLuaContext *)calloc(1, sizeof(MLuaContext));
    if (!ctx) return NULL;
    ctx->memLimit = MLUA_DEFAULT_MEM_LIMIT;
    ctx->memUsed = 0;
    ctx->oom = false;
    lua_State *L = lua_newstate(mlua_alloc, ctx);
    if (!L) {
        free(ctx);
        return NULL;
    }
    ctx->swiftBridge = swiftBridge;
    ctx->cancelToken = cancelToken;
    ctx->dispatchFn = dispatchFn;
    ctx->logFn = logFn;
    ctx->spriteSetFn = spriteSetFn;
    ctx->blobReleaseFn = blobReleaseFn;
    ctx->blobAccessFn = blobAccessFn;
    ctx->mainL = L;
    ctx->aborted = false;
    ctx->deadlineCFAbsTime = 0;
    ctx->startTime = mlua_abs_time_now();
    *(MLuaContext **)lua_getextraspace(L) = ctx;

    mlua_open_sandbox_libs(L);

    // スプライトのモジュール表を入れておく表
    lua_newtable(L);
    lua_setfield(L, LUA_REGISTRYINDEX, "MLUA_MODULES");
    return L;
}

void mlua_set_memory_limit(lua_State *L, size_t maxBytes) {
    if (!L) return;
    mlua_ctx(L)->memLimit = maxBytes;
}

void mlua_destroy(lua_State *L) {
    if (!L) return;
    MLuaContext *ctx = mlua_ctx(L);
    // 後始末 (__gc) の最中に中断フックが発火しないようにしてから閉じる
    lua_sethook(L, NULL, 0, 0);
    if (ctx) {
        ctx->cancelToken = NULL;
        ctx->deadlineCFAbsTime = 0;
        ctx->aborted = false;
    }
    lua_close(L);
    free(ctx);
}

// ============================================================
// longjmp 安全トランポリン
// ============================================================

static int mlua_editor_trampoline(lua_State *L) {
    MLuaContext *ctx = mlua_ctx(L);
    int32_t methodID = (int32_t)lua_tointeger(L, lua_upvalueindex(1));
    char errBuf[512];
    errBuf[0] = '\0';
    // Swift が戻ってくる「前」に luaL_error を呼ぶと Swift のフレームが巻き戻されないので、必ず戻り値を見てから投げる
    int32_t rc = ctx->dispatchFn(ctx->swiftBridge, methodID, L, errBuf, (int32_t)sizeof(errBuf));
    if (ctx->oom) {
        ctx->oom = false;
        return luaL_error(L, "メモリ上限を超えたためプラグインを停止しました");
    }
    if (rc >= 0) return (int)rc;
    if (rc == -2) {
        mlua_arm_abort(L);
        return luaL_error(L, "__MLUA_ABORT__");
    }
    return luaL_error(L, "%s", errBuf[0] ? errBuf : "Editor API error");
}

int32_t mlua_editor_begin(lua_State *L) {
    lua_newtable(L);
    int32_t idx = lua_gettop(L);
    extern void mlua_register_beat_methods(lua_State *L, int editorIdx);
    mlua_register_beat_methods(L, idx);
    return idx;
}

void mlua_register_editor_method(lua_State *L, int32_t editorIdx, const char *name, int32_t methodID) {
    int abs = lua_absindex(L, editorIdx);
    lua_pushinteger(L, (lua_Integer)methodID);
    lua_pushcclosure(L, mlua_editor_trampoline, 1);
    lua_setfield(L, abs, name);
}

void mlua_editor_end(lua_State *L) {
    lua_setglobal(L, "Editor");
}

// ============================================================
// 実行 (保護呼び出し)
// ============================================================

static void mlua_copy_err(char *errBuf, int32_t errBufSize, const char *msg, size_t len) {
    if (!errBuf || errBufSize <= 0) return;
    size_t cap = (size_t)errBufSize - 1;
    if (len > cap) len = cap;
    memcpy(errBuf, msg, len);
    errBuf[len] = '\0';
}

/// エラー値を、人が読める 1 つの文字列にする (表のエラーは message / msg を使う)。スタックの先頭にそれを残す
static int mlua_msgh(lua_State *L) {
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->aborted) {
        // ここへ来るのは、どの pcall にも捕まらずに最上位まで届いた中断だけ。巻き戻す前に、フックを外しておく
        lua_sethook(L, NULL, 0, 0);
        lua_pushstring(L, "__MLUA_ABORT__");
        return 1;
    }
    const char *msg = lua_tostring(L, 1);
    if (msg == NULL) {
        if (lua_istable(L, 1)) {
            const char *keys[2] = {"message", "msg"};
            for (int i = 0; i < 2 && msg == NULL; i++) {
                lua_pushstring(L, keys[i]);
                lua_rawget(L, 1);
                if (lua_type(L, -1) == LUA_TSTRING) {
                    msg = lua_tostring(L, -1);
                } else {
                    lua_pop(L, 1);
                }
            }
            if (msg == NULL) msg = "(error object is a table value)";
        } else {
            msg = lua_pushfstring(L, "(error object is a %s value)", luaL_typename(L, 1));
        }
    }
    luaL_traceback(L, L, msg, 1);
    return 1;
}

/// pcall が失敗したとき、スタックの先頭のエラー文字列 (メッセージ + トレースバック) を、メッセージ部分は errBuf へ、トレースバックはログへ
static void mlua_report_error(lua_State *L, char *errBuf, int32_t errBufSize) {
    MLuaContext *ctx = mlua_ctx(L);
    size_t len = 0;
    const char *s = lua_tolstring(L, -1, &len);
    if (s == NULL) {
        mlua_copy_err(errBuf, errBufSize, "unknown error", 13);
        lua_pop(L, 1);
        return;
    }
    const char *tb = strstr(s, "\nstack traceback:");
    size_t msgLen = tb ? (size_t)(tb - s) : len;
    mlua_copy_err(errBuf, errBufSize, s, msgLen);
    if (tb && ctx->logFn && !ctx->aborted) {
        ctx->logFn(ctx->swiftBridge, tb + 1, len - msgLen - 1);
        ctx->logFn(ctx->swiftBridge, "\n", 1);
    }
    lua_pop(L, 1);
}

int32_t mlua_load_chunk(lua_State *L, const char *src, size_t srcLen, const char *chunkName, char *errBuf, int32_t errBufSize) {
    char name[256];
    snprintf(name, sizeof(name), "=%s", chunkName ? chunkName : "chunk");
    // テキストチャンク限定: 細工されたバイトコードで C の VM を壊されないように
    int st = luaL_loadbufferx(L, src, srcLen, name, "t");
    if (st != LUA_OK) {
        size_t len = 0;
        const char *m = lua_tolstring(L, -1, &len);
        mlua_copy_err(errBuf, errBufSize, m ? m : "load error", m ? len : 10);
        lua_pop(L, 1);
        return MLUA_ERROR;
    }
    return MLUA_OK;
}

int32_t mlua_pcall_guarded(lua_State *L, int32_t nargs, int32_t nresults, double deadlineCFAbsTime,
                           bool *outAborted, char *errBuf, int32_t errBufSize) {
    MLuaContext *ctx = mlua_ctx(L);
    ctx->aborted = false;
    ctx->deadlineCFAbsTime = deadlineCFAbsTime;
    lua_sethook(L, mlua_count_hook, LUA_MASKCOUNT, 10000);

    int base = lua_gettop(L) - nargs;
    lua_pushcfunction(L, mlua_msgh);
    lua_insert(L, base);
    int st = lua_pcall(L, nargs, nresults, base);
    lua_remove(L, base);

    bool aborted = ctx->aborted;
    if (outAborted) *outAborted = aborted;
    lua_sethook(L, NULL, 0, 0);
    ctx->deadlineCFAbsTime = 0;
    if (st == LUA_OK) {
        return MLUA_OK;
    }
    if (aborted) {
        lua_pop(L, 1);
        mlua_copy_err(errBuf, errBufSize, "", 0);
        return MLUA_ABORTED;
    }
    if (st == LUA_ERRMEM || ctx->oom) {
        ctx->oom = false;
        lua_pop(L, 1);
        const char *oomMsg = "メモリ上限を超えたためプラグインを停止しました";
        mlua_copy_err(errBuf, errBufSize, oomMsg, strlen(oomMsg));
        return MLUA_ERROR;
    }
    mlua_report_error(L, errBuf, errBufSize);
    return MLUA_ERROR;
}

int32_t mlua_call_global(lua_State *L, const char *funcName, double deadlineCFAbsTime,
                         bool *outCalled, bool *outAborted, char *errBuf, int32_t errBufSize) {
    if (outCalled) *outCalled = false;
    if (outAborted) *outAborted = false;
    int32_t t = mlua_getglobal_raw(L, funcName);
    if (t != LUA_TFUNCTION) {
        lua_pop(L, 1);
        return MLUA_OK;
    }
    if (outCalled) *outCalled = true;
    return mlua_pcall_guarded(L, 0, 0, deadlineCFAbsTime, outAborted, errBuf, errBufSize);
}

int32_t mlua_pcall_callback(lua_State *L, int32_t fnStackIdx, int32_t nargs, bool *outAborted,
                            char *errBuf, int32_t errBufSize) {
    MLuaContext *ctx = mlua_ctx(L);
    if (outAborted) *outAborted = false;

    // コールバック内での無限ループも確実に止められるよう、フックとデッドラインを保護する
    lua_Hook prevHook = lua_gethook(L);
    int prevMask = lua_gethookmask(L);
    int prevCount = lua_gethookcount(L);
    double prevDeadline = ctx->deadlineCFAbsTime;
    if (prevHook == NULL && ctx->deadlineCFAbsTime <= 0) {
        ctx->deadlineCFAbsTime = mlua_abs_time_now() + 10.0;
    }
    if (!ctx->aborted) {
        lua_sethook(L, mlua_count_hook, LUA_MASKCOUNT, 10000);
    }

    int fnIdx = lua_absindex(L, fnStackIdx);
    // 引数の下に、関数のコピーとメッセージハンドラを差し込む
    int base = lua_gettop(L) - nargs + 1;
    lua_pushvalue(L, fnIdx);
    lua_insert(L, base);
    lua_pushcfunction(L, mlua_msgh);
    lua_insert(L, base);
    int st = lua_pcall(L, nargs, 0, base);
    lua_remove(L, base);

    ctx->deadlineCFAbsTime = prevDeadline;
    if (!ctx->aborted) {
        lua_sethook(L, prevHook, prevMask, prevCount);
    }

    if (st == LUA_OK) return MLUA_OK;
    if (ctx->aborted) {
        if (outAborted) *outAborted = true;
        lua_pop(L, 1);
        return MLUA_ABORTED;
    }
    mlua_report_error(L, errBuf, errBufSize);
    return MLUA_ERROR;
}

static int mlua_do_ref(lua_State *L) {
    int32_t *outRef = (int32_t *)lua_touserdata(L, 1);
    lua_pushvalue(L, 2);
    *outRef = (int32_t)luaL_ref(L, LUA_REGISTRYINDEX);
    return 0;
}

int32_t mlua_ref_value(lua_State *L, int32_t idx) {
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->oom || lua_type(L, idx) <= LUA_TNIL) return LUA_NOREF;
    int absIdx = lua_absindex(L, idx);
    if (!lua_checkstack(L, 4)) {
        ctx->oom = true;
        return LUA_NOREF;
    }
    int32_t ref = LUA_NOREF;
    lua_pushcfunction(L, mlua_do_ref);
    lua_pushlightuserdata(L, &ref);
    lua_pushvalue(L, absIdx);
    int st = lua_pcall(L, 2, 0, 0);
    if (st != LUA_OK) {
        if (st == LUA_ERRMEM) ctx->oom = true;
        lua_pop(L, 1);
        return LUA_NOREF;
    }
    return ref;
}

void mlua_unref_value(lua_State *L, int32_t ref) {
    if (ref < 0) return;
    luaL_unref(L, LUA_REGISTRYINDEX, (int)ref);
}

int32_t mlua_call_ref_string(lua_State *L, int32_t ref, const char *arg, size_t argLen,
                             double deadlineCFAbsTime, bool *outAborted,
                             char *errBuf, int32_t errBufSize) {
    if (outAborted) *outAborted = false;
    if (ref < 0) return MLUA_OK;
    int t = lua_rawgeti(L, LUA_REGISTRYINDEX, (lua_Integer)ref);
    luaL_unref(L, LUA_REGISTRYINDEX, (int)ref);
    if (t != LUA_TFUNCTION) {
        lua_pop(L, 1);
        return MLUA_OK;
    }
    if (arg != NULL) {
        mlua_pushlstring(L, arg, argLen);
    } else {
        mlua_pushnil(L);
    }
    return mlua_pcall_guarded(L, 1, 0, deadlineCFAbsTime, outAborted, errBuf, errBufSize);
}

// ============================================================
// スタック操作 (longjmp しないラッパー)
// ============================================================

int32_t mlua_gettop(lua_State *L) { return lua_gettop(L); }
int32_t mlua_absindex(lua_State *L, int32_t idx) { return lua_absindex(L, idx); }
int32_t mlua_type(lua_State *L, int32_t idx) { return lua_type(L, idx); }

const char *mlua_typename_at(lua_State *L, int32_t idx) {
    int t = lua_type(L, idx);
    if (t == LUA_TNONE) return "no value";
    return lua_typename(L, t);
}

bool mlua_isnil(lua_State *L, int32_t idx) { return lua_type(L, idx) <= LUA_TNIL; }
bool mlua_isboolean(lua_State *L, int32_t idx) { return lua_type(L, idx) == LUA_TBOOLEAN; }
bool mlua_isnumber(lua_State *L, int32_t idx) { return lua_type(L, idx) == LUA_TNUMBER; }
bool mlua_isstring(lua_State *L, int32_t idx) { return lua_type(L, idx) == LUA_TSTRING; }
bool mlua_istable(lua_State *L, int32_t idx) { return lua_type(L, idx) == LUA_TTABLE; }
bool mlua_isfunction(lua_State *L, int32_t idx) { return lua_type(L, idx) == LUA_TFUNCTION; }
bool mlua_toboolean(lua_State *L, int32_t idx) { return lua_toboolean(L, idx) != 0; }

double mlua_tonumber(lua_State *L, int32_t idx) { return (double)lua_tonumber(L, idx); }

bool mlua_tonumber_strict(lua_State *L, int32_t idx, double *out) {
    int ok = 0;
    lua_Number v = lua_tonumberx(L, idx, &ok);
    if (!ok) return false;
    if (out) *out = (double)v;
    return true;
}

bool mlua_toint_trunc(lua_State *L, int32_t idx, int64_t *out) {
    double d = 0;
    if (!mlua_tonumber_strict(L, idx, &d)) return false;
    if (!isfinite(d)) d = 0;
    if (d > 1e9) d = 1e9;
    if (d < -1e9) d = -1e9;
    if (out) *out = (int64_t)trunc(d);
    return true;
}

bool mlua_tohandle(lua_State *L, int32_t idx, int64_t *out) {
    if (lua_type(L, idx) != LUA_TNUMBER) return false;
    if (lua_isinteger(L, idx)) {
        if (out) *out = (int64_t)lua_tointeger(L, idx);
        return true;
    }
    double d = (double)lua_tonumber(L, idx);
    if (!isfinite(d) || d != floor(d) || fabs(d) > 9e15) return false;
    if (out) *out = (int64_t)d;
    return true;
}

static int mlua_do_tolstring(lua_State *L) {
    size_t n = 0;
    const char *s = lua_tolstring(L, 1, &n);
    if (!s) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushvalue(L, 1);
    return 1;
}
const char *mlua_tolstring(lua_State *L, int32_t idx, size_t *len) {
    if (lua_type(L, idx) == LUA_TSTRING) {
        return lua_tolstring(L, idx, len);
    }
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->oom || !lua_checkstack(L, 4)) {
        if (!ctx->oom) ctx->oom = true;
        if (len) *len = 0;
        return NULL;
    }
    int abs = lua_absindex(L, idx);
    lua_pushcfunction(L, mlua_do_tolstring);
    lua_pushvalue(L, abs);
    int st = lua_pcall(L, 1, 1, 0);
    if (st != LUA_OK) {
        if (st == LUA_ERRMEM) ctx->oom = true;
        lua_pop(L, 1);
        if (len) *len = 0;
        return NULL;
    }
    if (lua_type(L, -1) != LUA_TSTRING) {
        lua_pop(L, 1);
        if (len) *len = 0;
        return NULL;
    }
    lua_replace(L, abs);
    return lua_tolstring(L, abs, len);
}

size_t mlua_rawlen(lua_State *L, int32_t idx) { return (size_t)lua_rawlen(L, idx); }

char *mlua_tostring_copy(lua_State *L, int32_t idx, size_t *outLen) {
    int abs = lua_absindex(L, idx);
    const char *s = NULL;
    size_t len = 0;
    int top = lua_gettop(L);
    char fmtBuf[96];
    switch (lua_type(L, abs)) {
        case LUA_TNIL:
        case LUA_TNONE:
            s = "nil"; len = 3; break;
        case LUA_TBOOLEAN:
            if (lua_toboolean(L, abs)) { s = "true"; len = 4; } else { s = "false"; len = 5; }
            break;
        case LUA_TSTRING:
            s = lua_tolstring(L, abs, &len);
            break;
        case LUA_TNUMBER: {
            int n = 0;
            if (lua_isinteger(L, abs)) {
                n = snprintf(fmtBuf, sizeof(fmtBuf), "%lld", (long long)lua_tointeger(L, abs));
            } else {
                n = snprintf(fmtBuf, sizeof(fmtBuf), "%.14g", (double)lua_tonumber(L, abs));
            }
            if (n < 0) n = 0;
            if ((size_t)n >= sizeof(fmtBuf)) n = (int)sizeof(fmtBuf) - 1;
            s = fmtBuf;
            len = (size_t)n;
            break;
        }
        default: {
            int n = snprintf(fmtBuf, sizeof(fmtBuf), "%s: %p", luaL_typename(L, abs), lua_topointer(L, abs));
            if (n < 0) n = 0;
            if ((size_t)n >= sizeof(fmtBuf)) n = (int)sizeof(fmtBuf) - 1;
            s = fmtBuf;
            len = (size_t)n;
            break;
        }
    }
    char *copy = (char *)malloc(len + 1);
    if (copy) {
        memcpy(copy, s, len);
        copy[len] = '\0';
    }
    lua_settop(L, top);
    if (outLen) *outLen = copy ? len : 0;
    return copy;
}

void mlua_free(void *p) { free(p); }

void mlua_pushnil(lua_State *L) { if (lua_checkstack(L, 1)) lua_pushnil(L); else mlua_ctx(L)->oom = true; }
void mlua_pushboolean(lua_State *L, bool b) { if (lua_checkstack(L, 1)) lua_pushboolean(L, b ? 1 : 0); else mlua_ctx(L)->oom = true; }
void mlua_pushinteger(lua_State *L, int64_t v) { if (lua_checkstack(L, 1)) lua_pushinteger(L, (lua_Integer)v); else mlua_ctx(L)->oom = true; }
void mlua_pushnumber(lua_State *L, double v) { if (lua_checkstack(L, 1)) lua_pushnumber(L, (lua_Number)v); else mlua_ctx(L)->oom = true; }
void mlua_pushvalue(lua_State *L, int32_t idx) { if (lua_checkstack(L, 1)) lua_pushvalue(L, idx); else mlua_ctx(L)->oom = true; }
void mlua_pop(lua_State *L, int32_t n) { lua_settop(L, -n - 1); }
void mlua_settop(lua_State *L, int32_t idx) { lua_settop(L, idx); }

typedef struct { const char *p; size_t n; } MLuaStrArg;
static int mlua_do_pushlstring(lua_State *L) {
    MLuaStrArg *a = (MLuaStrArg *)lua_touserdata(L, 1);
    lua_pushlstring(L, a->p, a->n);
    return 1;
}
void mlua_pushlstring(lua_State *L, const char *p, size_t n) {
    MLuaStrArg a = { p ? p : "", p ? n : 0 };
    if (!mlua_safe_call(L, mlua_do_pushlstring, &a, 1)) mlua_push_nil_safe(L);
}
void mlua_pushcstring(lua_State *L, const char *s) {
    const char *p = s ? s : "";
    mlua_pushlstring(L, p, strlen(p));
}

typedef struct { int32_t narr; int32_t nrec; } MLuaTblArg;
static int mlua_do_createtable(lua_State *L) {
    MLuaTblArg *a = (MLuaTblArg *)lua_touserdata(L, 1);
    lua_createtable(L, a->narr, a->nrec);
    return 1;
}
void mlua_createtable(lua_State *L, int32_t narr, int32_t nrec) {
    MLuaTblArg a = { narr, nrec };
    if (!mlua_safe_call(L, mlua_do_createtable, &a, 1)) mlua_push_nil_safe(L);
}

int32_t mlua_rawgeti(lua_State *L, int32_t idx, int64_t n) {
    if (mlua_ctx(L)->oom || lua_type(L, idx) != LUA_TTABLE || !lua_checkstack(L, 1)) {
        mlua_push_nil_safe(L);
        return MLUA_TNIL;
    }
    return lua_rawgeti(L, idx, (lua_Integer)n);
}

static int mlua_do_rawseti(lua_State *L) {
    // arg 1 = table, arg 2 = value, arg 3 = integer index
    lua_pushvalue(L, 2);
    lua_rawseti(L, 1, lua_tointeger(L, 3));
    return 0;
}
void mlua_rawseti(lua_State *L, int32_t idx, int64_t n) {
    int tblAbs = lua_absindex(L, idx);
    int valAbs = lua_gettop(L);
    MLuaContext *ctx = mlua_ctx(L);
    if (!ctx->oom && lua_type(L, tblAbs) == LUA_TTABLE) {
        if (!lua_checkstack(L, 5)) {
            ctx->oom = true;
        } else {
            lua_pushcfunction(L, mlua_do_rawseti);
            lua_pushvalue(L, tblAbs);
            lua_pushvalue(L, valAbs);
            lua_pushinteger(L, (lua_Integer)n);
            int st = lua_pcall(L, 3, 0, 0);
            if (st != LUA_OK) {
                if (st == LUA_ERRMEM) ctx->oom = true;
                lua_pop(L, 1);
            }
        }
    }
    lua_pop(L, 1);
}

static int mlua_do_getfield_raw(lua_State *L) {
    // arg 1 = table, arg 2 = key (lightuserdata const char *)
    const char *key = (const char *)lua_touserdata(L, 2);
    lua_pushstring(L, key);
    lua_rawget(L, 1);
    return 1;
}
int32_t mlua_getfield_raw(lua_State *L, int32_t idx, const char *key) {
    int abs = lua_absindex(L, idx);
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->oom || lua_type(L, abs) != LUA_TTABLE || !lua_checkstack(L, 5)) {
        if (!ctx->oom && lua_type(L, abs) == LUA_TTABLE) ctx->oom = true;
        mlua_push_nil_safe(L);
        return MLUA_TNIL;
    }
    lua_pushcfunction(L, mlua_do_getfield_raw);
    lua_pushvalue(L, abs);
    lua_pushlightuserdata(L, (void *)(key ? key : ""));
    int st = lua_pcall(L, 2, 1, 0);
    if (st != LUA_OK) {
        if (st == LUA_ERRMEM) ctx->oom = true;
        lua_pop(L, 1);
        mlua_push_nil_safe(L);
        return MLUA_TNIL;
    }
    return lua_type(L, -1);
}

static int mlua_do_setfield_raw(lua_State *L) {
    // arg 1 = table, arg 2 = value, arg 3 = key (lightuserdata const char *)
    const char *key = (const char *)lua_touserdata(L, 3);
    lua_pushstring(L, key);
    lua_pushvalue(L, 2);
    lua_rawset(L, 1);
    return 0;
}
void mlua_setfield_raw(lua_State *L, int32_t idx, const char *key) {
    int tblAbs = lua_absindex(L, idx);
    int valAbs = lua_gettop(L);
    MLuaContext *ctx = mlua_ctx(L);
    if (!ctx->oom && lua_type(L, tblAbs) == LUA_TTABLE) {
        if (!lua_checkstack(L, 5)) {
            ctx->oom = true;
        } else {
            lua_pushcfunction(L, mlua_do_setfield_raw);
            lua_pushvalue(L, tblAbs);
            lua_pushvalue(L, valAbs);
            lua_pushlightuserdata(L, (void *)(key ? key : ""));
            int st = lua_pcall(L, 3, 0, 0);
            if (st != LUA_OK) {
                if (st == LUA_ERRMEM) ctx->oom = true;
                lua_pop(L, 1);
            }
        }
    }
    lua_pop(L, 1);
}

static int mlua_do_getglobal_raw(lua_State *L) {
    const char *name = (const char *)lua_touserdata(L, 1);
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
    lua_pushstring(L, name);
    lua_rawget(L, -2);
    lua_remove(L, -2);
    return 1;
}
int32_t mlua_getglobal_raw(lua_State *L, const char *name) {
    if (!mlua_safe_call(L, mlua_do_getglobal_raw, (void *)(name ? name : ""), 1)) {
        mlua_push_nil_safe(L);
        return MLUA_TNIL;
    }
    return lua_type(L, -1);
}

static int mlua_do_setglobal_raw(lua_State *L) {
    // arg 1 = value, arg 2 = name (lightuserdata const char *)
    const char *name = (const char *)lua_touserdata(L, 2);
    lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
    lua_pushstring(L, name);
    lua_pushvalue(L, 1);
    lua_rawset(L, -3);
    lua_pop(L, 1);
    return 0;
}
void mlua_setglobal_raw(lua_State *L, const char *name) {
    int valAbs = lua_gettop(L);
    MLuaContext *ctx = mlua_ctx(L);
    if (!ctx->oom) {
        if (!lua_checkstack(L, 5)) {
            ctx->oom = true;
        } else {
            lua_pushcfunction(L, mlua_do_setglobal_raw);
            lua_pushvalue(L, valAbs);
            lua_pushlightuserdata(L, (void *)(name ? name : ""));
            int st = lua_pcall(L, 2, 0, 0);
            if (st != LUA_OK) {
                if (st == LUA_ERRMEM) ctx->oom = true;
                lua_pop(L, 1);
            }
        }
    }
    lua_pop(L, 1);
}

size_t mlua_read_number_array(lua_State *L, int32_t idx, double *out, size_t count) {
    int abs = lua_absindex(L, idx);
    if (lua_type(L, abs) != LUA_TTABLE || !lua_checkstack(L, 2)) return 0;
    size_t n = (size_t)lua_rawlen(L, abs);
    if (n > count) n = count;
    for (size_t i = 0; i < n; i++) {
        lua_rawgeti(L, abs, (lua_Integer)(i + 1));
        int ok = 0;
        lua_Number v = 0;
        if (lua_type(L, -1) == LUA_TNUMBER) v = lua_tonumberx(L, -1, &ok);
        out[i] = ok ? (double)v : NAN;
        lua_pop(L, 1);
    }
    return n;
}

typedef struct { const int64_t *vals; size_t count; int64_t length; } MLuaFlatArg;
static int mlua_do_push_flat_table(lua_State *L) {
    MLuaFlatArg *a = (MLuaFlatArg *)lua_touserdata(L, 1);
    lua_createtable(L, (int)a->count, 1);
    for (size_t i = 0; i < a->count; i++) {
        lua_pushinteger(L, (lua_Integer)a->vals[i]);
        lua_rawseti(L, -2, (lua_Integer)(i + 1));
    }
    lua_pushinteger(L, (lua_Integer)a->length);
    lua_setfield(L, -2, "Length");
    return 1;
}
void mlua_push_flat_table(lua_State *L, const int64_t *vals, size_t count, int64_t length) {
    MLuaFlatArg a = { vals, count, length };
    if (!mlua_safe_call(L, mlua_do_push_flat_table, &a, 1)) mlua_push_nil_safe(L);
}

// ============================================================
// Beat (現行 JS エンジンの beatNorm / beatCombine と完全に同じ丸め・約分)
// ============================================================

static int64_t mlua_gcd64(int64_t a, int64_t b) {
    if (a < 0) a = -a;
    if (b < 0) b = -b;
    while (b) {
        int64_t t = a % b;
        a = b;
        b = t;
    }
    return a;
}

static double mlua_trunc_clamp(double v, double lim) {
    if (!isfinite(v)) return 0;
    v = trunc(v);
    if (v > lim) v = lim;
    if (v < -lim) v = -lim;
    return v;
}

/// t / d (t は拡張整数) を「整数部 + 0 <= 分子 < 分母」に約分して out に入れる
static void mlua_beat_from_total(__int128 t, int64_t d, int64_t out[3]) {
    if (d < 1) d = 1;
    // t の絶対値と d の最大公約数で約分する
    __int128 at = t < 0 ? -t : t;
    int64_t g;
    {
        int64_t a = d;
        __int128 b = at;
        // gcd(d, |t|) を d 側 (64bit) に収めて計算する
        int64_t bm = (int64_t)(b % a);
        g = mlua_gcd64(a, bm);
        if (g == 0) g = 1;
    }
    t /= g;
    d /= g;
    __int128 q = t / d;
    __int128 r = t % d;
    if (r < 0) {
        r += d;
        q -= 1;
    }
    out[0] = (int64_t)q;
    out[1] = (int64_t)r;
    out[2] = d;
}

void mlua_c_make_beat(double m, double n, double d, int64_t out[3]) {
    const double LIM = 1099511627776.0;   // 2^40
    double mm = mlua_trunc_clamp(m, LIM);
    double nn = mlua_trunc_clamp(n, LIM);
    double dd = mlua_trunc_clamp(d, LIM);
    if (dd < 1) dd = 1;
    __int128 t = (__int128)mm * (__int128)dd + (__int128)nn;
    mlua_beat_from_total(t, (int64_t)dd, out);
}

static double mlua_beat_value(const int64_t a[3]) {
    return (double)a[0] + (double)a[1] / (double)a[2];
}

static void mlua_beat_combine(const int64_t a[3], const int64_t b[3], int sign, int64_t out[3]) {
    int64_t g = mlua_gcd64(a[2], b[2]);
    if (g == 0) g = 1;
    __int128 l = (__int128)(a[2] / g) * (__int128)b[2];
    if (l <= 4194304) {
        __int128 ta = ((__int128)a[0] * a[2] + a[1]) * (l / a[2]);
        __int128 tb = ((__int128)b[0] * b[2] + b[1]) * (l / b[2]);
        mlua_beat_from_total(ta + (sign > 0 ? tb : -tb), (int64_t)l, out);
        return;
    }
    double v = mlua_beat_value(a) + (double)sign * mlua_beat_value(b);
    if (!isfinite(v)) v = 0;
    if (v > 8e12) v = 8e12;
    if (v < -8e12) v = -8e12;
    double r = floor(v * 1048576.0 + 0.5);            // JS の Math.round と同じ (.5 は切り上げ)
    mlua_beat_from_total((__int128)r, 1048576, out);
}

void mlua_c_beat_add(const int64_t a[3], const int64_t b[3], int64_t out[3]) { mlua_beat_combine(a, b, 1, out); }
void mlua_c_beat_minus(const int64_t a[3], const int64_t b[3], int64_t out[3]) { mlua_beat_combine(a, b, -1, out); }

typedef struct { int64_t m; int64_t n; int64_t d; } MLuaBeatArg;
static int mlua_do_push_beat(lua_State *L) {
    MLuaBeatArg *a = (MLuaBeatArg *)lua_touserdata(L, 1);
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, (lua_Integer)a->m);     // 必ず整数で積む (表示が 1.0 にならないように)
    lua_setfield(L, -2, "beat");
    lua_pushinteger(L, (lua_Integer)a->n);
    lua_setfield(L, -2, "numor");
    lua_pushinteger(L, (lua_Integer)a->d);
    lua_setfield(L, -2, "denom");
    return 1;
}
void mlua_push_beat(lua_State *L, int64_t m, int64_t n, int64_t d) {
    MLuaBeatArg a = { m, n, d };
    if (!mlua_safe_call(L, mlua_do_push_beat, &a, 1)) mlua_push_nil_safe(L);
}

static double mlua_beat_field(lua_State *L, int tbl, const char *key, double dflt) {
    lua_pushstring(L, key);
    lua_rawget(L, tbl);
    double v = dflt;
    if (lua_type(L, -1) == LUA_TNUMBER) v = (double)lua_tonumber(L, -1);
    lua_pop(L, 1);
    return v;
}

typedef struct {
    double m;
    double n;
    double d;
} MLuaReadBeatArg;

static int mlua_do_read_beat(lua_State *L) {
    // arg 1 = beat table, arg 2 = MLuaReadBeatArg* (lightuserdata)
    MLuaReadBeatArg *a = (MLuaReadBeatArg *)lua_touserdata(L, 2);
    a->m = mlua_beat_field(L, 1, "beat", 0);
    a->n = mlua_beat_field(L, 1, "numor", 0);
    a->d = mlua_beat_field(L, 1, "denom", 1);
    return 0;
}

bool mlua_read_beat(lua_State *L, int32_t idx, double *m, double *n, double *d) {
    if (lua_type(L, idx) != LUA_TTABLE) return false;
    MLuaContext *ctx = mlua_ctx(L);
    if (ctx->oom) return false;
    int absIdx = lua_absindex(L, idx);
    if (!lua_checkstack(L, 5)) {
        ctx->oom = true;
        return false;
    }
    MLuaReadBeatArg a = { 0, 0, 1 };
    lua_pushcfunction(L, mlua_do_read_beat);
    lua_pushvalue(L, absIdx);
    lua_pushlightuserdata(L, &a);
    int st = lua_pcall(L, 2, 0, 0);
    if (st != LUA_OK) {
        if (st == LUA_ERRMEM) ctx->oom = true;
        lua_pop(L, 1);
        return false;
    }
    if (m) *m = a.m;
    if (n) *n = a.n;
    if (d) *d = a.d;
    return true;
}

// ---- Editor:MakeBeat / BeatAdd / BeatMinus (lua_CFunction。Swift を経由しない) ----

static int mlua_beat_arg(lua_State *L, int idx, const char *fname, int64_t out[3]) {
    double m, n, d;
    if (!mlua_read_beat(L, idx, &m, &n, &d)) {
        return luaL_error(L, "bad argument #%d to '%s' (beat table expected, got %s)",
                          idx - 1, fname, luaL_typename(L, idx) );
    }
    mlua_c_make_beat(m, n, d, out);
    return 0;
}

static int mlua_ed_makebeat(lua_State *L) {
    // arg 1 = self (Editor)
    int64_t out[3];
    if (lua_type(L, 2) == LUA_TTABLE) {
        mlua_beat_arg(L, 2, "MakeBeat", out);
    } else if (lua_isnoneornil(L, 3) && lua_type(L, 2) == LUA_TNUMBER) {
        double v = (double)lua_tonumber(L, 2);
        if (!isfinite(v)) v = 0;
        if (v > 8e12) v = 8e12;
        if (v < -8e12) v = -8e12;
        double r = floor(v * 1048576.0 + 0.5);
        mlua_beat_from_total((__int128)r, 1048576, out);
    } else {
        double a = lua_isnoneornil(L, 2) ? 0 : (double)luaL_checknumber(L, 2);
        double b = lua_isnoneornil(L, 3) ? 0 : (double)luaL_checknumber(L, 3);
        double c = lua_isnoneornil(L, 4) ? 1 : (double)luaL_checknumber(L, 4);
        mlua_c_make_beat(a, b, c, out);
    }
    mlua_push_beat(L, out[0], out[1], out[2]);
    return 1;
}

static int mlua_ed_beatadd(lua_State *L) {
    int64_t a[3], b[3], out[3];
    mlua_beat_arg(L, 2, "BeatAdd", a);
    mlua_beat_arg(L, 3, "BeatAdd", b);
    mlua_c_beat_add(a, b, out);
    mlua_push_beat(L, out[0], out[1], out[2]);
    return 1;
}

static int mlua_ed_beatminus(lua_State *L) {
    int64_t a[3], b[3], out[3];
    mlua_beat_arg(L, 2, "BeatMinus", a);
    mlua_beat_arg(L, 3, "BeatMinus", b);
    mlua_c_beat_minus(a, b, out);
    mlua_push_beat(L, out[0], out[1], out[2]);
    return 1;
}

void mlua_register_beat_methods(lua_State *L, int editorIdx) {
    int abs = lua_absindex(L, editorIdx);
    lua_pushcfunction(L, mlua_ed_makebeat);
    lua_setfield(L, abs, "MakeBeat");
    lua_pushcfunction(L, mlua_ed_beatadd);
    lua_setfield(L, abs, "BeatAdd");
    lua_pushcfunction(L, mlua_ed_beatminus);
    lua_setfield(L, abs, "BeatMinus");
}

// ============================================================
// スプライトのモジュール表
//   AddSprite が返す表。中身は常に空で、.Beat / .EndBeat / .X / .Width / .Visible への代入は __newindex で受ける。
//   値は props 表に保持する (読み出しは __index = props)。代入のたびに spriteSetFn で Swift へ即反映する。
// ============================================================

static int mlua_module_newindex(lua_State *L) {
    // 引数: (表, キー, 値)。upvalue 1 = スプライト名 / upvalue 2 = props 表
    MLuaContext *ctx = mlua_ctx(L);
    lua_pushvalue(L, 2);
    lua_pushvalue(L, 3);
    lua_rawset(L, lua_upvalueindex(2));
    if (lua_type(L, 2) == LUA_TSTRING && ctx->spriteSetFn) {
        const char *name = lua_tostring(L, lua_upvalueindex(1));
        const char *key = lua_tostring(L, 2);
        ctx->spriteSetFn(ctx->swiftBridge, name, key, L, 3);
    }
    return 0;
}

static int mlua_do_sprite_find(lua_State *L) {
    const char *name = (const char *)lua_touserdata(L, 1);
    lua_getfield(L, LUA_REGISTRYINDEX, "MLUA_MODULES");
    lua_pushstring(L, name);
    lua_rawget(L, -2);
    lua_remove(L, -2);
    return 1;
}
void mlua_sprite_module_find(lua_State *L, const char *name) {
    if (!mlua_safe_call(L, mlua_do_sprite_find, (void *)(name ? name : ""), 1)) mlua_push_nil_safe(L);
}

static int mlua_do_sprite_get(lua_State *L) {
    const char *name = (const char *)lua_touserdata(L, 1);
    lua_getfield(L, LUA_REGISTRYINDEX, "MLUA_MODULES");
    lua_pushstring(L, name);
    lua_rawget(L, -2);
    if (lua_type(L, -1) == LUA_TTABLE) {
        lua_remove(L, -2);
        return 1;
    }
    lua_pop(L, 2);

    lua_newtable(L);                       // mod
    lua_newtable(L);                       // meta
    lua_newtable(L);                       // props
    lua_pushvalue(L, -1);
    lua_setfield(L, -3, "__index");        // meta.__index = props
    lua_pushstring(L, name);               // upvalue 1
    lua_pushvalue(L, -2);                  // upvalue 2 = props
    lua_pushcclosure(L, mlua_module_newindex, 2);
    lua_setfield(L, -3, "__newindex");     // meta.__newindex = closure
    lua_pop(L, 1);                         // props を捨てる (meta.__index と upvalue が持っている)
    lua_setmetatable(L, -2);               // mod の metatable = meta

    lua_getfield(L, LUA_REGISTRYINDEX, "MLUA_MODULES");
    lua_pushstring(L, name);
    lua_pushvalue(L, -3);
    lua_rawset(L, -3);
    lua_pop(L, 1);
    return 1;
}
void mlua_sprite_module_get(lua_State *L, const char *name) {
    if (!mlua_safe_call(L, mlua_do_sprite_get, (void *)(name ? name : ""), 1)) mlua_push_nil_safe(L);
}

static int mlua_do_sprite_remove(lua_State *L) {
    const char *name = (const char *)lua_touserdata(L, 1);
    lua_getfield(L, LUA_REGISTRYINDEX, "MLUA_MODULES");
    lua_pushstring(L, name);
    lua_pushnil(L);
    lua_rawset(L, -3);
    lua_pop(L, 1);
    return 0;
}
void mlua_sprite_module_remove(lua_State *L, const char *name) {
    mlua_safe_call(L, mlua_do_sprite_remove, (void *)(name ? name : ""), 0);
}
