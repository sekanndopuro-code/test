// LuaCBridge.h — 公式 Lua 5.4 と Swift をつなぐ C 層の公開ヘッダー。
//
// ・このヘッダーは lua.h を include しない (lua.h のマクロを Swift に見せず、Clang モジュールの衝突を避けるため)。
//   lua_State は不透明ポインタとして扱う (Swift 側では OpaquePointer)。
// ・Swift から呼ぶ関数 (mlua_*) は、Lua のエラー (longjmp) を投げない。
//   Swift のフレームの上で longjmp すると ARC の解放が飛んでリーク / クラッシュするため。
//   (メモリ不足だけは Lua の仕様上 longjmp し得るが、実質起こらない)
// ・Lua から Swift への呼び出しは、必ず C のトランポリン (mlua_editor_trampoline) を通る。
//   Swift は戻り値 (-1 / -2) とエラー文字列で結果を返し、Swift が return した「後」に C 側で luaL_error を呼ぶ。

#ifndef LUA_CBRIDGE_H
#define LUA_CBRIDGE_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

typedef struct lua_State lua_State;
typedef struct MLuaCancelToken MLuaCancelToken;

// lua_type の値 (Swift から使う)
#define MLUA_TNONE     (-1)
#define MLUA_TNIL      0
#define MLUA_TBOOLEAN  1
#define MLUA_TNUMBER   3
#define MLUA_TSTRING   4
#define MLUA_TTABLE    5
#define MLUA_TFUNCTION 6
#define MLUA_TUSERDATA 7

// pcall 系の戻り値
#define MLUA_OK      0
#define MLUA_ERROR   1
#define MLUA_ABORTED 2

// dispatch の戻り値: 0 以上 = Lua に返す値の個数 / -1 = 通常のエラー (errBuf にメッセージ) / -2 = 中断 (停止ボタン)
typedef int32_t (*MLuaDispatchFn)(void *swiftBridge, int32_t methodID, lua_State *L, char *errBuf, int32_t errBufSize);
typedef void (*MLuaLogFn)(void *swiftBridge, const char *bytes, size_t len);
typedef void (*MLuaSpriteSetFn)(void *swiftBridge, const char *spriteName, const char *propKey, lua_State *L, int32_t valueIndex);
typedef void (*MLuaBlobReleaseFn)(void *swiftBridge, uint64_t handleID);
typedef const uint8_t *(*MLuaBlobAccessFn)(void *swiftBridge, uint64_t handleID, size_t *outLen);

// ---- 中断フラグ (C11 アトミック。別スレッドから安全に立てられる) ----
MLuaCancelToken *mlua_cancel_create(void);
void mlua_cancel_destroy(MLuaCancelToken *tok);
void mlua_cancel_set(MLuaCancelToken *tok);
bool mlua_cancel_is_set(const MLuaCancelToken *tok);

/// 単調増加時計の現在時刻 (秒)。タイムアウト判定や os.clock() の経過時間計測に使用する
double mlua_abs_time_now(void);

// ---- VM の作成・破棄 ----
lua_State *mlua_create(void *swiftBridge,
                       MLuaCancelToken *cancelToken,
                       MLuaDispatchFn dispatchFn,
                       MLuaLogFn logFn,
                       MLuaSpriteSetFn spriteSetFn,
                       MLuaBlobReleaseFn blobReleaseFn,
                       MLuaBlobAccessFn blobAccessFn);
/// VM 単位のメモリ上限 (バイト) を設定する (0 は無制限。既定は 192MB)
void mlua_set_memory_limit(lua_State *L, size_t maxBytes);
/// lua_close (全 MLuaBlob の __gc が走る) → その後に内部コンテキストを解放する
void mlua_destroy(lua_State *L);

// ---- Editor テーブルの組み立て ----
/// 新しい Editor テーブルを作って、Beat 計算 (MakeBeat / BeatAdd / BeatMinus。純 C) を登録し、スタックに積む。そのスタック位置を返す
int32_t mlua_editor_begin(lua_State *L);
/// Editor.<name> を、Swift の dispatchFn(methodID) に届く関数として登録する
void mlua_register_editor_method(lua_State *L, int32_t editorIdx, const char *name, int32_t methodID);
/// スタックの Editor テーブルを、グローバル Editor に代入して取り除く
void mlua_editor_end(lua_State *L);

// ---- 実行 (すべて lua_pcall + メッセージハンドラで保護。longjmp しない) ----
/// テキストのチャンクを読み込む。0 = 成功 (関数をスタックに積む) / 1 = 構文エラーなど (errBuf にメッセージ)
int32_t mlua_load_chunk(lua_State *L, const char *src, size_t srcLen, const char *chunkName, char *errBuf, int32_t errBufSize);
/// スタックの関数 (と引数) を保護呼び出しする。MLUA_OK / MLUA_ERROR / MLUA_ABORTED。deadline = CFAbsoluteTime (0 なら期限なし)
int32_t mlua_pcall_guarded(lua_State *L, int32_t nargs, int32_t nresults, double deadlineCFAbsTime, bool *outAborted, char *errBuf, int32_t errBufSize);
/// グローバル関数 funcName を引数なしで呼ぶ。関数でなければ何もしない (*outCalled = false)
int32_t mlua_call_global(lua_State *L, const char *funcName, double deadlineCFAbsTime, bool *outCalled, bool *outAborted, char *errBuf, int32_t errBufSize);
/// dispatch の中 (Swift) から Lua のコールバックを呼ぶ。fnStackIdx の関数のコピーを、すでに積んである nargs 個の引数の下に差し込んで呼ぶ (戻り値は捨てる)
int32_t mlua_pcall_callback(lua_State *L, int32_t fnStackIdx, int32_t nargs, bool *outAborted, char *errBuf, int32_t errBufSize);
/// 値 (主にコールバック関数) を Lua レジストリへ退避し、参照番号を返す (nil や失敗時は負値)
int32_t mlua_ref_value(lua_State *L, int32_t idx);
/// mlua_ref_value で退避した参照を解放する
void mlua_unref_value(lua_State *L, int32_t ref);
/// 退避したコールバック関数に文字列引数 1 つを渡して保護呼び出しし、参照を解放する
int32_t mlua_call_ref_string(lua_State *L, int32_t ref, const char *arg, size_t argLen, double deadlineCFAbsTime, bool *outAborted, char *errBuf, int32_t errBufSize);
/// 中断状態か (フックが立てた / 停止ボタン / 期限切れ)
bool mlua_is_aborted(lua_State *L);

// ---- スタック操作 (longjmp しないラッパー) ----
int32_t mlua_gettop(lua_State *L);
int32_t mlua_absindex(lua_State *L, int32_t idx);
int32_t mlua_type(lua_State *L, int32_t idx);
const char *mlua_typename_at(lua_State *L, int32_t idx);   // "nil" / "number" / … / 引数が無いとき "no value"
bool mlua_isnil(lua_State *L, int32_t idx);                // nil または引数なし
bool mlua_isboolean(lua_State *L, int32_t idx);
bool mlua_isnumber(lua_State *L, int32_t idx);             // 数 (数字の文字列は含めない)
bool mlua_isstring(lua_State *L, int32_t idx);             // 文字列 (数は含めない)
bool mlua_istable(lua_State *L, int32_t idx);
bool mlua_isfunction(lua_State *L, int32_t idx);
bool mlua_toboolean(lua_State *L, int32_t idx);
double mlua_tonumber(lua_State *L, int32_t idx);           // 数または数字の文字列。だめなら 0
bool mlua_tonumber_strict(lua_State *L, int32_t idx, double *out);   // 数または数字の文字列のとき true
/// 整数に直す: 数でないとき false。有限でなければ 0、[-1e9, 1e9] に収めて 0 方向へ切り捨て (現行の checkInt と同じ)
bool mlua_toint_trunc(lua_State *L, int32_t idx, int64_t *out);
/// ノーツ番号など: 整数 (または整数値の小数) のとき true
bool mlua_tohandle(lua_State *L, int32_t idx, int64_t *out);
/// 文字列 (または数) のバイト列 (長さ付き)。数は文字列に変換される (スタックの値が書き換わる)
const char *mlua_tolstring(lua_State *L, int32_t idx, size_t *len);
size_t mlua_rawlen(lua_State *L, int32_t idx);
/// 値を文字列にして、malloc したコピーを返す (数・真偽・nil も可。メタメソッドは呼ばない)。mlua_free で解放する
char *mlua_tostring_copy(lua_State *L, int32_t idx, size_t *outLen);
void mlua_free(void *p);

void mlua_pushnil(lua_State *L);
void mlua_pushboolean(lua_State *L, bool b);
void mlua_pushinteger(lua_State *L, int64_t v);
void mlua_pushnumber(lua_State *L, double v);
void mlua_pushlstring(lua_State *L, const char *p, size_t n);
void mlua_pushcstring(lua_State *L, const char *s);
void mlua_pushvalue(lua_State *L, int32_t idx);
void mlua_pop(lua_State *L, int32_t n);
void mlua_settop(lua_State *L, int32_t idx);
void mlua_createtable(lua_State *L, int32_t narr, int32_t nrec);
int32_t mlua_rawgeti(lua_State *L, int32_t idx, int64_t n);        // 積んだ値の型を返す
void mlua_rawseti(lua_State *L, int32_t idx, int64_t n);           // 先頭の値を t[n] に入れて取り除く
int32_t mlua_getfield_raw(lua_State *L, int32_t idx, const char *key);
void mlua_setfield_raw(lua_State *L, int32_t idx, const char *key); // 先頭の値を t[key] に入れて取り除く
int32_t mlua_getglobal_raw(lua_State *L, const char *name);
void mlua_setglobal_raw(lua_State *L, const char *name);
/// 1 始まりの配列部 t[1..count] の数を out に読む。数でない要素は NaN。読んだ個数を返す
size_t mlua_read_number_array(lua_State *L, int32_t idx, double *out, size_t count);
/// 整数の配列から、1 始まりの配列 + フィールド Length (= length) を持つ表を作って積む
void mlua_push_flat_table(lua_State *L, const int64_t *vals, size_t count, int64_t length);

// ---- Beat ({beat=整数部, numor=分子, denom=分母}) ----
void mlua_push_beat(lua_State *L, int64_t m, int64_t n, int64_t d);
/// テーブルでなければ false。beat / numor / denom が数でなければ 0 / 0 / 1
bool mlua_read_beat(lua_State *L, int32_t idx, double *m, double *n, double *d);
/// 純 C の Beat 計算 (m, n, d は [整数部, 分子, 分母]。結果は 0 <= 分子 < 分母 に約分済み)
void mlua_c_make_beat(double m, double n, double d, int64_t out[3]);
void mlua_c_beat_add(const int64_t a[3], const int64_t b[3], int64_t out[3]);
void mlua_c_beat_minus(const int64_t a[3], const int64_t b[3], int64_t out[3]);

// ---- スプライトのモジュール表 (AddSprite が返す表。.Beat などを書き換えると spriteSetFn が呼ばれる) ----
/// 名前のモジュール表を (無ければ作って) 積む
void mlua_sprite_module_get(lua_State *L, const char *name);
/// 名前のモジュール表を積む。無ければ nil
void mlua_sprite_module_find(lua_State *L, const char *name);
void mlua_sprite_module_remove(lua_State *L, const char *name);

// ---- 画像データの不透明ハンドル MLuaBlob (full userdata) ----
void mlua_push_blob(lua_State *L, uint64_t handleID, size_t byteLength);
bool mlua_to_blob(lua_State *L, int32_t idx, uint64_t *outHandleID, size_t *outByteLength);

#endif
