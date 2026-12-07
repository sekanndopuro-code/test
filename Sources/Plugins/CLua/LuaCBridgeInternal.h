// LuaCBridgeInternal.h — C 層の内部ヘッダー (Swift には公開しない。module.modulemap に含めない)。
#ifndef LUA_CBRIDGE_INTERNAL_H
#define LUA_CBRIDGE_INTERNAL_H

#include <stdatomic.h>
#include "LuaCBridge.h"
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

struct MLuaCancelToken {
    _Atomic bool cancelled;
};

typedef struct MLuaContext {
    void *swiftBridge;
    MLuaCancelToken *cancelToken;
    MLuaDispatchFn dispatchFn;
    MLuaLogFn logFn;
    MLuaSpriteSetFn spriteSetFn;
    MLuaBlobReleaseFn blobReleaseFn;
    MLuaBlobAccessFn blobAccessFn;
    lua_State *mainL;
    bool aborted;
    bool oom;
    size_t memUsed;
    size_t memLimit;
    double deadlineCFAbsTime;
    double startTime;
} MLuaContext;

#define MLUA_DEFAULT_MEM_LIMIT ((size_t)192u * 1024u * 1024u)

/// Lua の extra space (スレッド作成時に、メインスレッドのものがコピーされる) からコンテキストを取り出す
static inline MLuaContext *mlua_ctx(lua_State *L) {
    return *(MLuaContext **)lua_getextraspace(L);
}

/// 中断状態にして、フックを「次の 1 命令ごとに発火」へ切り替える (pcall に捕まっても次の命令で再発火して貫通する)
void mlua_arm_abort(lua_State *L);
void mlua_count_hook(lua_State *L, lua_Debug *ar);

/// サンドボックス標準ライブラリ (LuaSandboxLibs.c)
void mlua_open_sandbox_libs(lua_State *L);

/// C 側で保護呼び出しを行い、Lua の longjmp (LUA_ERRMEM 等) が Swift スタックフレームを跨ぐのを防ぐ
bool mlua_safe_call(lua_State *L, lua_CFunction fn, void *arg, int nresults);

#endif
