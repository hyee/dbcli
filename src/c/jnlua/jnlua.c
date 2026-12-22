#include <stdlib.h>
#include <string.h>
#include <jni.h>
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#include <stdbool.h>
#include "javavm.h"

#ifdef LUA_WIN
#include <stddef.h>
#if __STDC_VERSION__ >= 201112 && !defined __STDC_NO_THREADS__
#define JNLUA_THREADLOCAL _Thread_local
#elif defined _WIN32 && (defined _MSC_VER || \
                         defined __ICL ||    \
                         defined __DMC__ ||  \
                         defined __BORLANDC__)
#define JNLUA_THREADLOCAL __declspec(thread)
#else
#define JNLUA_THREADLOCAL __thread
#endif
#endif

#if !defined(LUA_ERRGCMM)

#define LUA_ERRGCMM (LUA_ERRERR + 2)
#endif

#ifdef LUA_USE_POSIX
#include <stdint.h>
#define JNLUA_THREADLOCAL static __thread
#endif

#include <sys/time.h>
static void println(const char *format, ...);
JNLUA_THREADLOCAL struct timeval stop_clock, start_clock;
int trace = 0;

static void time_start()
{
    gettimeofday(&start_clock, NULL);
}
static void time_stop(int type, const char *func, const char *key)
{
    gettimeofday(&stop_clock, NULL);
    long cost = (stop_clock.tv_sec - start_clock.tv_sec) * 1000000 + (stop_clock.tv_usec - start_clock.tv_usec);
    if (trace & 1 && cost >= 1)
        println("[%s] %s(%s) => %ld us\n", type == 0 ? "JNI" : "JVM", func, key == NULL ? "" : key, cost);
}

#define JNLUA_APIVERSION 2
#define JNLUA_JNIVERSION JNI_VERSION_1_8
#define LUA_TJAVAFUNCTION LUA_TFUNCTION + 3
#define LUA_TJAVAOBJECT LUA_TUSERDATA + 3
#define JNLUA_JAVASTATE "jnlua.JavaState"
#define JNLUA_PAIRS "JNLUA.Pairs"
#define JNLUA_ARGS "JNLUA.Args"
#define JNLUA_OBJECT "jnlua.Object"
#define JNLUA_OBJECT_INDEX "jnlua.Object.Index"
#define JNLUA_OBJECT_META "jnlua.Object.Meta"
#define JNLUA_OBJECT_REF "jnlua.Object.Refs"
#define JNLUA_NEGATIVE_CACHE "jnlua.NegativeCache"
#define JNLUA_MINSTACK LUA_MINSTACK

#define LOCALFRAME_SMALL    32
#define LOCALFRAME_MEDIUM   64
#define LOCALFRAME_LARGE    256
#define LOCALFRAME_HUGE     512

static JavaVM *java_vm = NULL;
JNLUA_THREADLOCAL int JNLUA_CONTROL = 0;
JNLUA_THREADLOCAL JNIEnv *thread_env = NULL;

#define pending() ((*thread_env)->ExceptionCheck(thread_env))
#define JNLUA_ENV                                                                                                  \
    jint envStat = 0;                                                                                              \
    if (!JNLUA_CONTROL)                                                                                            \
    {                                                                                                              \
        JNLUA_CONTROL += 1;                                                                                        \
        thread_env = env;                                                                                         \
        if (trace > 0 && !(trace & 8))                                                                             \
        {                                                                                                          \
            if (trace & 2)                                                                                         \
                time_start();                                                                                      \
            if (trace & 1)                                                                                         \
                println("[JNI] %s", __func__);                                                                     \
        }                                                                                                          \
    }                                                                                                              \
    else                                                                                                           \
        envStat += 10;

#define JNLUA_ENV_L \
    JNLUA_ENV;      \
    lua_State *L = (lua_State *)(uintptr_t)lua;

#define JNLUA_DETACH                                  \
    if (envStat < 10)                                 \
    {                                                 \
        JNLUA_CONTROL = 0;                            \
        if ((trace & 10) == 2)                        \
            time_stop(1, __func__, NULL);             \
    }

#define JNLUA_DETACH_L                                  \
    if (envStat < 10)                                   \
        (*thread_env)->DeleteLocalRef(thread_env, obj); \
    JNLUA_DETACH;

#define JNLUA_PCALL(L, nargs, nresults)                          \
    {                                                            \
        const int status = lua_pcall(L, (nargs), (nresults), 0); \
        if (status != 0)                                         \
        {                                                        \
            throw(L, status);                                    \
        }                                                        \
    }
#define lua_absindex(L, index) ((index) > 0 || (index) <= LUA_REGISTRYINDEX ? (index) : lua_gettop(L) + (index) + 1)

#define JNLUA_PROT_BASE 0x40000000

enum
{
    PROT_bytes2string_protected = 1,
    PROT_messagehandler,
    PROT_getglobal_protected,
    PROT_setglobal_protected,
    PROT_pushstring_protected,
    PROT_tostring_protected,
    PROT_gettable_protected,
    PROT_settable_protected,
    PROT_rawset_protected,
    PROT_next_protected,
    PROT_rawseti_protected,
    PROT_equal_protected,
    PROT_lessthan_protected,
    PROT_concat_protected,
    PROT_tojavaobject_protected,
    PROT_tojavafunction_protected,
    PROT_isjavaobject_protected,
    PROT_createtable_protected,
    PROT_newtable_protected,
    PROT_tablesize_protected,
    PROT_tablemove_protected,
    PROT_getmetafield_protected,
    PROT_findtable_protected,
    PROT_ref_protected,
    PROT_pcall_table_pair_push,
    PROT_pcall_table_pair_get,
    PROT_packed_array_protected,
    PROT_LAST
};

static void push_protected(lua_State *L, int slot, lua_CFunction fn)
{
    lua_rawgeti(L, LUA_REGISTRYINDEX, JNLUA_PROT_BASE + slot);
    if (!lua_isfunction(L, -1))
    {
        lua_pop(L, 1);
        lua_pushcfunction(L, fn);
        if (lua_checkstack(L, 1))
        {
            lua_pushvalue(L, -1);
            lua_rawseti(L, LUA_REGISTRYINDEX, JNLUA_PROT_BASE + slot);
        }
    }
}

#define PROT(L, fn) push_protected((L), PROT_##fn, (fn))

#define TRACE_LOG(format, ...) \
    do { \
        if (trace & 1) { \
            println("[JNI] " format, ##__VA_ARGS__); \
        } \
    } while(0)

#define TRACE_ERROR(format, ...) \
    do { \
        if (trace & 1) { \
            println("[JNI] ERROR: " format, ##__VA_ARGS__); \
        } \
    } while(0)

static inline void clear_jni_exception_with_log() {
    if ((*thread_env)->ExceptionCheck(thread_env)) {
        (*thread_env)->ExceptionDescribe(thread_env);
        (*thread_env)->ExceptionClear(thread_env);
    }
}

static inline void get_jnlua_metafield(lua_State *L, const char *field) {
    luaL_getmetatable(L, JNLUA_OBJECT);
    lua_pushstring(L, field);
    lua_rawget(L, -2);
    lua_remove(L, -2);
}

static inline void set_jnlua_metatable(lua_State *L, int index) {
    luaL_getmetatable(L, JNLUA_OBJECT);
    lua_setmetatable(L, index > 0 ? index : index - 1);
}

static inline int has_jnlua_metatable(lua_State *L, int index) {
    if (!lua_getmetatable(L, index)) {
        return 0;
    }
    luaL_getmetatable(L, JNLUA_OBJECT);
    int result = lua_rawequal(L, -1, -2);
    lua_pop(L, 2);
    return result;
}

#define JNLUA_STREAM_BUFFER_SIZE 1024

typedef struct StreamStruct
{
    jobject stream;
    jbyteArray byte_array;
    jbyte *bytes;
    jboolean is_copy;
    jthrowable exception;
} Stream;

static jclass referenceclass(JNIEnv *env, const char *className);
static jbyteArray newbytearray(jsize length);
static const char *getstringchars(jstring string);
static void releasestringchars(jstring string, const char *chars);

static lua_State *getluastate(jobject javastate);
static void setluastate(jobject javastate, lua_State *L);
static void setluathread(jobject javastate, lua_State *L);
static int getyield(jobject javastate);
static void setyield(jobject javastate, int yield);
static lua_Debug *getluadebug(jobject javadebug);
static void setluadebug(jobject javadebug, lua_Debug *ar);

static void getluamemory(jint *total, jint *used);
static void setluamemoryused(jint used);

static int validindex(lua_State *L, int index);
static int checkstack(lua_State *L, int space);
static int checkindex(lua_State *L, int index);
static int checkrealindex(lua_State *L, int index);
static int checktype(lua_State *L, int index, int type);
static int checknil(lua_State *L, int index);
static int checknelems(lua_State *L, int n);
static int checknotnull(void *object);
static int checkarg(int cond, const char *msg);
static int checkstate(int cond, const char *msg);
static int check(int cond, jthrowable throwable_class, const char *msg);

static void pushjavaobject(lua_State *L, jobject object, const char *class, jbyte type);
static jobject tojavaobject(lua_State *L, int index, jclass class);
static jstring tostring(lua_State *L, int index);
static int gcjavaobject(lua_State *L);
static int vm_closed(lua_State *L);
static int calljavafunction(lua_State *L);

jint jcall_isjavafunction(JNIEnv *env, jobject obj, jlong lua, jint index);
jobject jcall_tojavafunction(JNIEnv *env, jobject obj, jlong lua, jint index);
jobject jcall_tojavaobject(JNIEnv *env, jobject obj, jlong lua, jint index);
jobject jcall_tonumberx(JNIEnv *env, jobject obj, jlong lua, jint index);
void jcall_pushjavaobject(JNIEnv *env, jobject obj, jlong lua, jobject object, jbyteArray class);
void jcall_pushjavafunction(JNIEnv *env, jobject obj, jlong lua, jobject f, jbyteArray fname);
jbyteArray jcall_tobytearray(JNIEnv *env, jobject obj, jlong lua, jint index);

static int messagehandler(lua_State *L);
static int isrelevant(lua_Debug *ar);
static void throw(lua_State * L, int status);

static const char *readhandler(lua_State *L, void *ud, size_t *size);
static int writehandler(lua_State *L, const void *data, size_t size, void *ud);

static jclass luastate_class = NULL;
static jclass luadebug_class = NULL;
static jclass javafunction_interface = NULL;
static jclass luaruntimeexception_class = NULL;
static jclass luasyntaxexception_class = NULL;
static jclass luamemoryallocationexception_class = NULL;
static jclass luagcmetamethodexception_class = NULL;
static jclass luamessagehandlerexception_class = NULL;
static jclass luastacktraceelement_class = NULL;
static jclass luaerror_class = NULL;
static jclass nullpointerexception_class = NULL;
static jclass illegalargumentexception_class = NULL;
static jclass illegalstateexception_class = NULL;
static jclass error_class = NULL;
static jclass integer_class = NULL;
static jclass double_class = NULL;
static jclass inputstream_class = NULL;
static jclass outputstream_class = NULL;
static jclass ioexception_class = NULL;

static jfieldID luastate_id = 0;
static jfieldID luathread_id = 0;
static jfieldID luamemorytotal_id = 0;
static jfieldID luamemoryused_id = 0;
static jfieldID yield_id = 0;

static jmethodID classname_id = 0;
static jmethodID luadebug_init_id = 0;
static jfieldID luadebug_field_id = 0;
static jmethodID invoke_id = 0;
static jmethodID luaruntimeexception_id = 0;
static jmethodID setluaerror_id = 0;
static jmethodID luasyntaxexception_id = 0;
static jmethodID luamemoryallocationexception_id = 0;
static jmethodID luagcmetamethodexception_id = 0;
static jmethodID luamessagehandlerexception_id = 0;
static jmethodID luastacktraceelement_id = 0;
static jmethodID luaerror_id = 0;
static jmethodID setluastacktrace_id = 0;
static jmethodID valueof_integer_id = 0;
static jmethodID valueof_double_id = 0;
static jmethodID read_id = 0;
static jmethodID write_id = 0;
static jmethodID print_id = 0;

static jbyteArray boolean_true_bytes = NULL;
static jbyteArray boolean_false_bytes = NULL;

static const char REGISTRY_KEY_JAVASTATE = 0;
static const char REGISTRY_KEY_ARGS = 0;
static const char REGISTRY_KEY_PAIRS = 0;
static const char REGISTRY_KEY_OBJECT_META = 0;
static const char REGISTRY_KEY_OBJECT_INDEX = 0;
static const char REGISTRY_KEY_NEGATIVE_CACHE = 0;

static int initialized = 0;

JNLUA_THREADLOCAL jobject luastate_obj;
JNLUA_THREADLOCAL JNIEnv *env_;

JNIEnv *get_jni_env()
{
    env_ = NULL;
    if (!env_ && java_vm)
    {
        (*java_vm)->GetEnv(java_vm, (void **)&env_, JNLUA_JNIVERSION);
    }
    return env_;
}

void jcall_trace(JNIEnv *env, jobject obj, jint level)
{
    trace = level;
}

static void println(const char *format, ...)
{
    if (thread_env && pending()) return;
    char message[256];
    va_list args;
    va_start(args, format);
    vsnprintf(message, sizeof(message), format, args);
    va_end(args);
    if (print_id && thread_env)
    {
        jstring msg = (*thread_env)->NewStringUTF(thread_env, message);
        if (msg)
        {
            (*thread_env)->CallStaticVoidMethod(thread_env, luastate_class, print_id, msg);
            clear_jni_exception_with_log();
            (*thread_env)->DeleteLocalRef(thread_env, msg);
        }
        else
        {
            if ((*thread_env)->ExceptionCheck(thread_env)) {
                (*thread_env)->ExceptionClear(thread_env);
            }
            printf("%s\n", message);
        }
    }
    else
    {
        printf("%s\n", message);
    }
}

typedef struct { const char *ptr; size_t len; } ByteSpan;
typedef struct { jbyte *data; int capacity, busy; } StringBuffer;
static StringBuffer *borrow_string_buffer(lua_State *L, int len);

static int bytes2string_protected(lua_State *L)
{
    const ByteSpan *span = lua_touserdata(L, 1);
    lua_pushlstring(L, span->ptr, span->len);
    return 1;
}

static int bytes2string(lua_State *L, jbyteArray bytes, int len, const char **out)
{
    JNIEnv *env = thread_env;
    const int base = lua_gettop(L);
    if (!checknotnull(bytes) || !checkstack(L, JNLUA_MINSTACK)) goto fail;
    jsize capacity = (*env)->GetArrayLength(env, bytes);
    if (len < 0) len = capacity;
    if (!checkarg(len <= capacity, "invalid byte array length")) goto fail;

    jbyte local[512];
    int large = len > (int)sizeof(local);
    PROT(L, bytes2string_protected);
    StringBuffer *slot = large ? borrow_string_buffer(L, len) : NULL;
    jbyte *ptr = !large ? local : slot ? slot->data : malloc((size_t)len);
    if (!ptr) {
        (*env)->ThrowNew(env, luamemoryallocationexception_class, "cannot allocate string buffer");
        goto fail;
    }
    if (len) (*env)->GetByteArrayRegion(env, bytes, 0, len, ptr);
    if (pending()) {
        if (slot) slot->busy = 0;
        else if (large) free(ptr);
        goto fail;
    }
    ByteSpan span = {(const char *)ptr, (size_t)len};
    lua_pushlightuserdata(L, &span);
    int status = lua_pcall(L, 1, 1, 0);
    if (slot) {
        slot->busy = 0;
        lua_remove(L, -2);
    } else if (large) free(ptr);
    if (status) {
        throw(L, status);
        goto fail;
    }
    (*env)->DeleteLocalRef(env, bytes);
    if (out) *out = lua_tostring(L, -1);
    return 1;
fail:
    if (bytes) (*env)->DeleteLocalRef(env, bytes);
    lua_settop(L, base);
    return 0;
}

static const jbyteArray string2bytes(lua_State *L, int index, int pop)
{
    jbyteArray ba = NULL;
    const char *str = NULL;
    size_t len;

    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index))
    {
        if (lua_type(L, index) == LUA_TNUMBER)
        {
            lua_pushvalue(L, index);
            str = lua_tolstring(L, -1, &len);
            lua_pop(L, 1);
        }
        else
            str = lua_tolstring(L, index, &len);
        if (pop)
            lua_remove(L, index);
        if (str)
        {
            ba = (*thread_env)->NewByteArray(thread_env, (jsize)len);
            if (ba) (*thread_env)->SetByteArrayRegion(thread_env, ba, 0, len, (jbyte *)str);
        }
    }
    return ba;
}

JNLUA_THREADLOCAL int exception_handling_depth = 0;
#define MAX_EXCEPTION_DEPTH 3

static int handlejavaexception(lua_State *L, int raise)
{
    if ((*thread_env)->ExceptionCheck(thread_env))
    {
        if (exception_handling_depth >= MAX_EXCEPTION_DEPTH)
        {
            TRACE_ERROR("Exception handling depth limit reached (%d), aborting to prevent crash", exception_handling_depth);
            (*thread_env)->ExceptionClear(thread_env);
            lua_pushliteral(L, "JNI error: Exception handling recursion limit exceeded");
            if (raise & 1)
                return lua_error(L);
            return 1;
        }

        int use_simple_message = (exception_handling_depth >= 2);

        exception_handling_depth++;

        jthrowable throwable = (raise & 2) ? NULL : (*thread_env)->ExceptionOccurred(thread_env);
        (*thread_env)->ExceptionClear(thread_env);
        if ((*thread_env)->PushLocalFrame(thread_env, LOCALFRAME_SMALL) < 0) {
            if (throwable) (*thread_env)->DeleteLocalRef(thread_env, throwable);
            (*thread_env)->ExceptionClear(thread_env);
            exception_handling_depth--;
            lua_pushliteral(L, "JNI error: cannot allocate exception frame");
            return (raise & 1) ? lua_error(L) : 1;
        }
        luaL_where(L, 1);
        jstring where = tostring(L, -1);
        if (pending()) (*thread_env)->ExceptionClear(thread_env);

        if ((trace & 1) && throwable) {
            TRACE_LOG("Java Exception Caught (raise=%d)", raise);
        }

        if (throwable)
        {
            if (use_simple_message)
            {
                TRACE_LOG("Exception at depth %d, using simple message to avoid crash", exception_handling_depth);
                (*thread_env)->PopLocalFrame(thread_env, NULL);
                lua_pushliteral(L, "Java exception occurred (nested, details suppressed to prevent crash).");
                lua_concat(L, 2);
            }
            else
            {
                jobject luaerror = (*thread_env)->NewObject(thread_env, luaerror_class, luaerror_id, where, throwable);
                if (luaerror)
                {
                    jobject global_luaerror = (*thread_env)->NewGlobalRef(thread_env, luaerror);

                    TRACE_LOG("Exception GlobalRef created: %p", global_luaerror);

                    (*thread_env)->PopLocalFrame(thread_env, NULL);

                    if (global_luaerror)
                    {
                        lua_pop(L, 1);

                        pushjavaobject(L, global_luaerror, "com.naef.jnlua.LuaError", 1);

                        (*thread_env)->DeleteGlobalRef(thread_env, global_luaerror);

                        TRACE_LOG("Exception GlobalRef deleted: %p", global_luaerror);
                    }
                    else
                    {
                        TRACE_ERROR("NewGlobalRef() failed for Lua error");
                        lua_pushliteral(L, "JNI error: NewGlobalRef() failed for Lua error");
                        lua_concat(L, 2);
                    }
                }
                else
                {
                    TRACE_ERROR("NewObject(LuaError) failed");
                    (*thread_env)->PopLocalFrame(thread_env, NULL);
                    lua_pushliteral(L, "JNI error: NewObject() failed creating Lua error");
                    lua_concat(L, 2);
                }
            }
        }
        else
        {
            TRACE_LOG("Exception occurred but no throwable object available (raise=%d)", raise);
            (*thread_env)->PopLocalFrame(thread_env, NULL);
            lua_pushliteral(L, "Java exception occurred.");
            lua_concat(L, 2);
        }
        if (throwable) (*thread_env)->DeleteLocalRef(thread_env, throwable);

        exception_handling_depth--;
        if (raise & 1)
            return lua_error(L);
        return 1;
    }
    return 0;
}

jint jcall_registryindex(JNIEnv *env, jobject obj, jlong lua)
{
    return (jint)LUA_REGISTRYINDEX;
}

jstring jcall_version(JNIEnv *env, jobject obj)
{
    const char *luaVersion;

    luaVersion = LUA_VERSION;
    if (strncmp(luaVersion, "Lua ", 4) == 0)
    {
        luaVersion += 4;
    }
    (*env)->DeleteLocalRef(env, obj);
    return (*env)->NewStringUTF(env, luaVersion);
}

jbyteArray jcall_where(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    luaL_where(L, 1);
    jbyteArray ja = jcall_tobytearray(env, obj, lua, -1);
    lua_pop(L, 1);
    JNLUA_DETACH_L;
    return ja;
}

JNLUA_THREADLOCAL jobject newstate_obj;
JNLUA_THREADLOCAL jlong newstate_own;
static int newstate_protected(lua_State *L)
{
    jobject *ref;

    ref = lua_newuserdata(L, sizeof(jobject));
    *ref = (*thread_env)->NewGlobalRef(thread_env, newstate_obj);
    if (!*ref)
    {
        return 0;
    }
    if (!newstate_own)
    {
        lua_createtable(L, 0, 1);
        lua_pushstring(L, "__gc");
        lua_pushcfunction(L, gcjavaobject);
        lua_rawset(L, -3);
        lua_setmetatable(L, -2);
    }

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_JAVASTATE);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
    lua_pop(L, 1);

#ifndef LUA_RIDX_MAINTHREAD
    lua_pushthread(L);
    lua_rawseti(L, LUA_REGISTRYINDEX, 1);
#endif
#ifndef LUA_RIDX_GLOBALS
#ifdef LUA_GLOBALSINDEX
    lua_pushvalue(L, LUA_GLOBALSINDEX);
    lua_rawseti(L, LUA_REGISTRYINDEX, 2);
#endif
#endif

    luaL_newmetatable(L, JNLUA_OBJECT_REF);
    lua_newtable(L);
    lua_pushstring(L, "__mode");
    lua_pushstring(L, "k");
    lua_rawset(L, -3);
    lua_setmetatable(L, -2);
    lua_pop(L, 1);

    luaL_newmetatable(L, JNLUA_OBJECT);
    lua_pushstring(L, "__gc");
    lua_pushcfunction(L, gcjavaobject);
    lua_rawset(L, -3);
    return 1;
}

static void *l_alloc(void *ud, void *ptr, size_t osize, size_t nsize)
{
    jint total, used;
    (void)ud;
    getluamemory(&total, &used);
    if (nsize == 0)
    {
        free(ptr);
        setluamemoryused(used - osize);
    }
    else
    {
        if (ptr == NULL)
        {
            if (total >= 0 && total - nsize >= used)
            {
                setluamemoryused(used + nsize);
                return malloc(nsize);
            }
        }
        else
        {
            if (nsize <= osize || (total - (nsize - osize) >= used))
            {
                setluamemoryused(used + (nsize - osize));
                return realloc(ptr, nsize);
            }
        }
    }
    return NULL;
}
static int panic(lua_State *L)
{
    (void)L;
    fprintf(stderr, "PANIC: unprotected error in call to Lua API (%s)\n",
            lua_tostring(L, -1));
    return 0;
}
static lua_State *controlled_newstate(void)
{
    jint total, used;
    getluamemory(&total, &used);
    if (total <= 0)
    {
        return luaL_newstate();
    }
    else
    {
        lua_State *L = lua_newstate(l_alloc, NULL);
        if (L)
            lua_atpanic(L, &panic);
        return L;
    }
}

static int close_protected(lua_State *L)
{
    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_JAVASTATE);
    lua_pushnil(L);
    lua_rawset(L, LUA_REGISTRYINDEX);

    return 0;
}
void jcall_close(JNIEnv *env, jobject obj, jlong lua, jboolean ownstate)
{
    JNLUA_ENV_L;
    lua_State *T;
    lua_Debug ar;

    if (ownstate)
    {
        T = getluastate(obj);
        if (L != T || lua_getstack(L, 0, &ar))
        {
            goto END;
        }
        lua_pushcfunction(L, close_protected);
        JNLUA_PCALL(L, 0, 0);
        if (pending()) goto END;

        setluastate(obj, NULL);
        setluathread(obj, NULL);
        lua_settop(L, 0);

        lua_close(L);
    }
    else
    {
        if (!lua_checkstack(L, JNLUA_MINSTACK))
        {
            goto END;
        }

        lua_pushcfunction(L, close_protected);
        JNLUA_PCALL(L, 0, 0);
        if ((*thread_env)->ExceptionCheck(thread_env))
        {
            goto END;
        }

        setluastate(obj, NULL);
        setluathread(obj, NULL);
    }
END:
    JNLUA_DETACH_L;
}

jint jcall_newstate(JNIEnv *env, jobject obj, int apiversion, jlong lua)
{
    int ref = -1;

    if (!initialized)
    {
        return ref;
    }
    JNLUA_ENV;
    if ((*thread_env)->EnsureLocalCapacity(thread_env, 512) < 0) goto END;

    if (apiversion != JNLUA_APIVERSION)
    {
        goto END;
    }

    newstate_obj = NULL;
    luastate_obj = obj;
    lua_State *L = !lua ? controlled_newstate() : (lua_State *)(uintptr_t)lua;
    if (!L)
    {
        goto END;
    }

    if (checkstack(L, JNLUA_MINSTACK))
    {
        newstate_obj = obj;
        newstate_own = lua;
        lua_pushcfunction(L, newstate_protected);
        JNLUA_PCALL(L, 0, 1);
    }
    if ((*thread_env)->ExceptionCheck(thread_env))
    {
        if (!lua)
        {
            jthrowable original = (*env)->ExceptionOccurred(env);
            (*env)->ExceptionClear(env);
            lua_pushcfunction(L, close_protected);
            JNLUA_PCALL(L, 0, 0);
            if (pending()) (*env)->ExceptionClear(env);
            lua_close(L);
            if (pending()) (*env)->ExceptionClear(env);
            (*env)->Throw(env, original);
            (*env)->DeleteLocalRef(env, original);
        }
        newstate_obj = NULL;
        goto END;
    }

    setluathread(obj, L);
    setluastate(obj, L);
    lua_createtable(L, 0, 512);
    lua_setglobal(L, "JNLUA_OBJECT");
    lua_getglobal(L, "JNLUA_OBJECT");

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_OBJECT_META);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
    lua_pop(L, 1);

    lua_pushlightuserdata(L, (void *)&JNLUA_NEGATIVE_CACHE);

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_NEGATIVE_CACHE);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
    lua_pop(L, 1);
END:
    JNLUA_DETACH;
    return 1;
}
static const char *JNI_GC = "JNI_GC";
static const char *CLASS_NAME = "java_class_name";
static const char *FIELD_LIST = "java_fields";
static const char *METHOD_LIST = "java_methods";
static const char *PROPERTIES = "java_properties";
static const char *TO_TABLE = "to_table";
static const char *TO_LUA = "to_lua";

static int findjavafunction(lua_State *L)
{
    if (lua_type(L, -1) == LUA_TSTRING)
    {
        const char *func = lua_tostring(L, -1);

        jobject obj = tojavaobject(L, -2, NULL);
        const char *class = NULL;

        const int debug = (trace & 9) == 1;
        if (debug && vm_closed(L)) return luaL_error(L, "no Java state");

        if (obj)
        {
            lua_getfenv(L, -2);

            if (debug || strcmp(func, CLASS_NAME) == 0)
            {
                lua_pushstring(L, CLASS_NAME);
                lua_rawget(L, -2);
                class = lua_tostring(L, -1);

                if (strcmp(func, CLASS_NAME) == 0)
                {
                    lua_pop(L, 4);
                    lua_pushstring(L, class);
                    return 1;
                }
                lua_pop(L, 1);
            }

            lua_pushstring(L, func);
            lua_rawget(L, -2);
            lua_remove(L, -2);

            if (lua_islightuserdata(L, -1))
            {
                void *marker = lua_touserdata(L, -1);

                lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_NEGATIVE_CACHE);
                lua_rawget(L, LUA_REGISTRYINDEX);
                void *negative_marker = lua_touserdata(L, -1);
                lua_pop(L, 1);
                if (marker == negative_marker)
                {
                    if (debug)
                        println("[JNI] FindJavaFunction: %s.%s => negative cache hit", class, func);
                    lua_pop(L, 3);
                    lua_pushnil(L);
                    return 1;
                }
            }

            if (lua_iscfunction(L, -1))
            {
                if (lua_getupvalue(L, -1, 2))
                {
                    const int call_type = lua_toboolean(L, -1);
                    lua_pop(L, 1);

                    if (call_type)
                    {
                        lua_insert(L, -3);
                        if (debug)
                            println("[JNI] FindJavaFunction: %s.%s => found field", class, func);
                        lua_call(L, 2, 1);
                        return 1;
                    }
                }
                if (debug)
                    println("[JNI] FindJavaFunction: %s.%s => found method", class, func);

                lua_remove(L, -2);
                lua_remove(L, -2);
                return 1;
            }

            if (debug)
                println("[JNI] FindJavaFunction: %s(%s) => cache miss, fallback to Java", class, func);
            lua_pop(L, 1);
        }
    }

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_OBJECT_INDEX);
    lua_rawget(L, LUA_REGISTRYINDEX);
    lua_insert(L, -3);
    lua_call(L, 2, 1);
    return 1;
}

const char *iname = "__index";

static void cache_metafield(lua_State *L, const char *cache_key, const char *meta_key) {
    lua_pushstring(L, cache_key);
    get_jnlua_metafield(L, meta_key);
    lua_rawset(L, -3);
}

static void cache_global_function(lua_State *L, const char *cache_key,
                                   const char *table_name, const char *func_name) {
    lua_pushstring(L, cache_key);
    lua_pushstring(L, table_name);
    lua_rawget(L, LUA_GLOBALSINDEX);
    if (lua_istable(L, -1)) {
        lua_pushstring(L, func_name);
        lua_rawget(L, -2);
        lua_remove(L, -2);
        lua_rawset(L, -3);
    } else {
        lua_pop(L, 2);
    }
}

static void precache_metadata_functions(lua_State *L, const char *className)
{
    lua_pushstring(L, className);
    lua_rawget(L, LUA_REGISTRYINDEX);
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);
        return;
    }

    cache_metafield(L, JNI_GC, "__gc");
    cache_metafield(L, FIELD_LIST, "__javafields");
    cache_metafield(L, METHOD_LIST, "__javamethods");
    cache_metafield(L, PROPERTIES, "__javaproperties");
    cache_global_function(L, TO_TABLE, "java", "totable");
    cache_global_function(L, TO_LUA, "java", "tolua");

    lua_pop(L, 1);
}

void jcall_newstate_done(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    get_jnlua_metafield(L, iname);

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_OBJECT_INDEX);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
    lua_pop(L, 1);

    luaL_getmetatable(L, JNLUA_OBJECT);
    lua_pushstring(L, iname);
    lua_pushnil(L);
    lua_pushnil(L);
    lua_pushcclosure(L, findjavafunction, 2);
    lua_rawset(L, -3);
    lua_pop(L, 1);
    JNLUA_DETACH_L;
}

static void pushjavaobject(lua_State *L, jobject object, const char *class, jbyte type)
{
    jobject *user_data;

    user_data = (jobject *)lua_newuserdata(L, sizeof(jobject));

    set_jnlua_metatable(L, -1);

    *user_data = (*thread_env)->NewGlobalRef(thread_env, object);

    if (!*user_data)
    {
        lua_pushliteral(L, "JNI error: NewGlobalRef() failed pushing Java object");
        lua_error(L);
    }

    if (type > 1)
    {
        lua_pushboolean(L, type == 3);
        lua_pushstring(L, class);
        lua_pushcclosure(L, calljavafunction, 3);
    }
    else if (class)
    {
        lua_pushstring(L, class);
        lua_rawget(L, LUA_REGISTRYINDEX);
        if (!lua_isnil(L, -1))
            lua_setfenv(L, -2);
        else
            lua_pop(L, 1);
    }
}

typedef struct {
    jbyteArray class_name, method;
    jobject object;
    jbyte call_type;
} MetaCall;

static int pushmetafunction_protected(lua_State *L)
{
    const MetaCall *call = lua_touserdata(L, 1);
    const jbyteArray meta_class = call->class_name, meta_method = call->method;
    const jobject meta_obj = call->object;
    const jbyte meta_call_type = call->call_type;
    lua_pop(L, 1);
    jobject classObj = NULL;

    if(!meta_class) {
        classObj = (*thread_env)->CallStaticObjectMethod(thread_env, luastate_class, classname_id, meta_obj);
        if (pending()) return 0;
    }

    const char *className;
    if (!bytes2string(L, meta_class ? meta_class : classObj, -1, &className)) return 0;
    const int nameIdx = lua_gettop(L);

    lua_pushstring(L, className);
    lua_rawget(L, LUA_REGISTRYINDEX);

    if (lua_isnil(L, -1) && (meta_call_type != 2 || meta_method))
    {
        lua_pop(L, 1);

        luaL_getmetatable(L, JNLUA_OBJECT);

        lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_OBJECT_META);
        lua_rawget(L, LUA_REGISTRYINDEX);

        lua_pushstring(L, className);
        lua_createtable(L, 0, 16);

        lua_pushstring(L, className);
        lua_pushvalue(L, -2);
        lua_rawset(L, LUA_REGISTRYINDEX);

        lua_rawset(L, -3);

        lua_pushstring(L, className);
        lua_rawget(L, LUA_REGISTRYINDEX);

        lua_pushstring(L, CLASS_NAME);
        lua_pushstring(L, className);
        lua_rawset(L, -3);

        lua_remove(L, -2);

        lua_remove(L, -2);

        precache_metadata_functions(L, className);

        lua_pushstring(L, className);
        lua_rawget(L, LUA_REGISTRYINDEX);
    }

    if (!meta_method)
    {
        lua_pop(L, 1);

        pushjavaobject(L, meta_obj, className, meta_call_type);
    }
    else
    {
        const char *key;
        if (!bytes2string(L, meta_method, -1, &key)) return 0;

        const char *full_name = lua_pushfstring(L, "%s.%s", className, key);
        lua_pushvalue(L, -2);

        pushjavaobject(L, meta_obj, full_name, meta_call_type);

        lua_settable(L, -5);
        lua_pop(L, 1);
        lua_rawget(L, -2);

        lua_remove(L, -2);
    }

    if (meta_call_type == 3)
    {
        lua_pop(L, 1);
        if (nameIdx)
            lua_remove(L, nameIdx);
        return 0;
    }

    if (nameIdx)
        lua_remove(L, nameIdx);
    return 1;
}

jint jcall_pushmetafunction(JNIEnv *env, jobject obj, jlong lua, jbyteArray class, jbyteArray method, jobject object, jbyte call_type)
{
    JNLUA_ENV_L;
    jint nresults = 0;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        const int base = lua_gettop(L);
        MetaCall call = {class, method, object, call_type};
        lua_pushcfunction(L, pushmetafunction_protected);
        if ((*env)->PushLocalFrame(env, LOCALFRAME_SMALL) == 0) {
            lua_pushlightuserdata(L, &call);
            JNLUA_PCALL(L, 1, LUA_MULTRET);
            (*env)->PopLocalFrame(env, NULL);
            nresults = lua_gettop(L) - base;
        } else {
            lua_pop(L, 1);
        }
    }
    JNLUA_DETACH_L;
    return nresults;
}

void jcall_pushjavaobject(JNIEnv *env, jobject obj, jlong lua, jobject jobj, jbyteArray class)
{
    JNLUA_ENV;
    jcall_pushmetafunction(env, obj, lua, class, NULL, jobj, 1);
    JNLUA_DETACH;
}

void jcall_pushjavafunction(JNIEnv *env, jobject obj, jlong lua, jobject jfunc, jbyteArray fname)
{
    JNLUA_ENV;
    jcall_pushmetafunction(env, obj, lua, fname, NULL, jfunc, 2);
    JNLUA_DETACH;
}

void jcall_set_negative_cache(JNIEnv *env, jobject obj, jlong lua, jbyteArray class, jbyteArray key)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        if (!bytes2string(L, key, -1, NULL)) goto END;
        if (!bytes2string(L, class, -1, NULL)) {
            lua_pop(L, 1);
            goto END;
        }

        lua_rawget(L, LUA_REGISTRYINDEX);

        if (!lua_isnil(L, -1))
        {
            lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_NEGATIVE_CACHE);
            lua_rawget(L, LUA_REGISTRYINDEX);

            lua_pushvalue(L, -3);
            lua_pushvalue(L, -2);

            lua_rawset(L, -4);

            lua_pop(L, 3);
        }
        else
        {
            lua_pop(L, 2);
        }
    }
END:
    JNLUA_DETACH_L;
}

static jobject tojavaobject(lua_State *L, int index, jclass class)
{
    if (!lua_isuserdata(L, index) || !has_jnlua_metatable(L, index)) {
        return NULL;
    }

    jobject object = *(jobject *)lua_touserdata(L, index);

    if (class && !(*thread_env)->IsInstanceOf(thread_env, object, class)) {
        return NULL;
    }
    return object;
}

JNLUA_THREADLOCAL int gc_what;
JNLUA_THREADLOCAL int gc_data;
JNLUA_THREADLOCAL int gc_result;
static int gc_protected(lua_State *L)
{
    gc_result = lua_gc(L, gc_what, gc_data);
    return 0;
}
jint jcall_gc(JNIEnv *env, jobject obj, jlong lua, jint what, jint data)
{
    JNLUA_ENV_L;
    gc_result = 0;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        gc_what = what;
        gc_data = data;
        lua_pushcfunction(L, gc_protected);
        JNLUA_PCALL(L, 0, 0);
    }
    JNLUA_DETACH_L;
    return (jint)gc_result;
}

JNLUA_THREADLOCAL int openlib_lib;
static int openlib_protected(lua_State *L)
{
    lua_CFunction openfunc;
    const char *libname;

    switch (openlib_lib)
    {
    case 0:
        openfunc = luaopen_base;
        libname = "_G";
        break;
    case 1:
        openfunc = luaopen_table;
        libname = LUA_TABLIBNAME;
        break;
    case 2:
        openfunc = luaopen_io;
        libname = LUA_IOLIBNAME;
        break;
    case 3:
        openfunc = luaopen_os;
        libname = LUA_OSLIBNAME;
        break;
    case 4:
        openfunc = luaopen_string;
        libname = LUA_STRLIBNAME;
        break;
    case 5:
        openfunc = luaopen_math;
        libname = LUA_MATHLIBNAME;
        break;
    case 6:
        openfunc = luaopen_debug;
        libname = LUA_DBLIBNAME;
        break;
    case 7:
        openfunc = luaopen_package;
        libname = LUA_LOADLIBNAME;
        break;
    case 8:
        openfunc = luaopen_bit;
        libname = LUA_LOADLIBNAME;
        break;
    case 9:
        openfunc = luaopen_jit;
        libname = LUA_LOADLIBNAME;
        break;
    case 10:
        openfunc = luaopen_ffi;
        libname = LUA_LOADLIBNAME;
        break;
    default:
        return 0;
    }
    lua_pushcfunction(L, openfunc);
    lua_pushstring(L, libname);
    lua_call(L, 1, 0);
    return 0;
}
void jcall_openlib(JNIEnv *env, jobject obj, jlong lua, jint lib)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checkarg(lib >= 0 && lib <= 10, "illegal library"))
    {
        openlib_lib = lib;
        lua_pushcfunction(L, openlib_protected);
        JNLUA_PCALL(L, 0, 0);
    }
    JNLUA_DETACH_L;
}

void jcall_openlibs(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    luaL_openlibs(L);
    JNLUA_DETACH_L;
}

static void stream_release_buffer(Stream *stream)
{
    if (stream->bytes)
    {
        (*thread_env)->ReleaseByteArrayElements(thread_env, stream->byte_array, stream->bytes, JNI_ABORT);
    }
    if (stream->byte_array)
    {
        (*thread_env)->DeleteLocalRef(thread_env, stream->byte_array);
    }
}

void jcall_load(JNIEnv *env, jobject obj, jlong lua, jobject inputStream, jstring chunkname, jstring mode)
{
    JNLUA_ENV_L;
    const char *chunkname_utf = NULL;
    Stream stream = {inputStream, NULL, NULL, 0, NULL};
    int status;

    if (checkstack(L, JNLUA_MINSTACK) && checknotnull(inputStream) && (chunkname_utf = getstringchars(chunkname)) && (stream.byte_array = newbytearray(JNLUA_STREAM_BUFFER_SIZE)))
    {
        status = lua_load(L, readhandler, &stream, chunkname_utf);
        if (status != 0 && !stream.exception)
        {
            throw(L, status);
        }
    }
    stream_release_buffer(&stream);
    if (chunkname_utf)
    {
        releasestringchars(chunkname, chunkname_utf);
    }
    if (stream.exception)
    {
        (*thread_env)->Throw(thread_env, stream.exception);
        (*thread_env)->DeleteLocalRef(thread_env, stream.exception);
    }
    (*thread_env)->DeleteLocalRef(thread_env, inputStream);
    JNLUA_DETACH_L;
}

void jcall_dump(JNIEnv *env, jobject obj, jlong lua, jobject outputStream)
{
    JNLUA_ENV_L;
    Stream stream = {outputStream, NULL, NULL, 0, NULL};
    if (checkstack(L, JNLUA_MINSTACK) && checknelems(L, 1) && checknotnull(outputStream) && (stream.byte_array = newbytearray(JNLUA_STREAM_BUFFER_SIZE)))
    {
        int status = lua_dump(L, writehandler, &stream);
        if (status != 0 && !stream.exception)
        {
            throw(L, status);
        }
    }
    stream_release_buffer(&stream);
    if (stream.exception)
    {
        (*thread_env)->Throw(thread_env, stream.exception);
        (*thread_env)->DeleteLocalRef(thread_env, stream.exception);
    }
    (*thread_env)->DeleteLocalRef(thread_env, outputStream);
    JNLUA_DETACH_L;
}

jint jcall_call(JNIEnv *env, jobject obj, jlong lua, jint nargs, jint nresults)
{
    JNLUA_ENV_L;
    int index = 0;
    if (checkarg(nargs >= 0, "illegal argument count") && checknelems(L, nargs + 1) &&
        checkarg(nresults >= 0 || nresults == LUA_MULTRET, "illegal return count") &&
       (nresults == LUA_MULTRET || nresults <= nargs + 1 || checkstack(L, nresults - (nargs + 1))))
    {
        const int top = lua_gettop(L) - 1 - nargs;
        index = lua_absindex(L, -nargs - 1);
        PROT(L, messagehandler);
        lua_insert(L, index);
        const int status = lua_pcall(L, nargs, nresults, index);
        lua_remove(L, index);
        if (status != 0)
        {
            throw(L, status);
        }
        index = lua_gettop(L) - top;
    }
    JNLUA_DETACH_L;
    return index;
}

JNLUA_THREADLOCAL int getglobal_result;

static int getglobal_protected(lua_State *L)
{
    lua_getglobal(L, lua_tostring(L, 1));
    getglobal_result = lua_type(L, -1);
    return 1;
}

int jcall_getglobal(JNIEnv *env, jobject obj, jlong lua, jbyteArray name)
{
    JNLUA_ENV_L;
    int res = -1;
    if (bytes2string(L, name, -1, NULL))
    {
        getglobal_result = -1;
        PROT(L, getglobal_protected);
        lua_insert(L, -2);
        JNLUA_PCALL(L, 1, 1);
        res = getglobal_result;
    }
    JNLUA_DETACH_L;
    return res;
}

static int setglobal_protected(lua_State *L)
{
    lua_setglobal(L, lua_tostring(L, 1));
    return 0;
}

void jcall_setglobal(JNIEnv *env, jobject obj, jlong lua, jbyteArray name)
{
    JNLUA_ENV_L;
    if (checknelems(L, 1) && bytes2string(L, name, -1, NULL))
    {
        lua_insert(L, -2);
        PROT(L, setglobal_protected);
        lua_insert(L, -3);
        JNLUA_PCALL(L, 2, 0);
    }
    JNLUA_DETACH_L;
}

void jcall_pushboolean(JNIEnv *env, jobject obj, jlong lua, jint b)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        lua_pushboolean(L, b);
    }
    JNLUA_DETACH_L;
}

void jcall_pushinteger(JNIEnv *env, jobject obj, jlong lua, jlong n)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        lua_pushnumber(L, (lua_Number)n);
    }
    JNLUA_DETACH_L;
}

void jcall_pushnil(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        lua_pushnil(L);
    }
    JNLUA_DETACH_L;
}

void jcall_pushnumber(JNIEnv *env, jobject obj, jlong lua, jdouble n)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        if (n == (lua_Integer)n)
            lua_pushinteger(L, (lua_Integer)n);
        else
            lua_pushnumber(L, (lua_Number)n);
    }
    JNLUA_DETACH_L;
}

void jcall_pushbytearray(JNIEnv *env, jobject obj, jlong lua, jbyteArray ba, jint bl)
{
    JNLUA_ENV_L;
    bytes2string(L, ba, bl, NULL);
    JNLUA_DETACH_L;
}

JNLUA_THREADLOCAL const char *pushstring_str = NULL;
JNLUA_THREADLOCAL jsize pushstring_len = 0;

static int pushstring_protected(lua_State *L)
{
    lua_pushlstring(L, pushstring_str, pushstring_len);
    return 1;
}

void jcall_pushstring(JNIEnv *env, jobject obj, jlong lua, jstring s)
{
    JNLUA_ENV_L;
    const char *str = NULL;
    if (checkstack(L, JNLUA_MINSTACK) && (str = getstringchars(s)))
    {
        jsize len = (*thread_env)->GetStringUTFLength(thread_env, s);

        pushstring_str = str;
        pushstring_len = len;
        PROT(L, pushstring_protected);
        int pcall_result = lua_pcall(L, 0, 1, 0);

        releasestringchars(s, str);

        if (pcall_result != 0) {
            if ((trace & 1)) {
                TRACE_ERROR("jcall_pushstring lua_pushlstring failed (error code: %d)", pcall_result);
            }
            lua_pop(L, 1);
        }
    }
    JNLUA_DETACH_L;
}

void jcall_pushstr2num(JNIEnv *env, jobject obj, jlong lua, jbyteArray ba, jint bl)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        if (bl == 0)
        {
            lua_pushnil(L);
            (*thread_env)->DeleteLocalRef(thread_env, ba);
        }
        else
        {
            int isnum;
            const char *str;
            if (!bytes2string(L, ba, bl, &str)) {
                JNLUA_DETACH_L;
                return;
            }
            const lua_Number num = lua_tonumberx(L, -1, &isnum);
            if (!isnum)
            {
                char *buf = NULL;
                int len = snprintf(NULL, 0, "Cannot convert String '%s' to number.", str);
                if (len > 0)
                {
                    buf = malloc(len + 1);
                    if (buf)
                    {
                        snprintf(buf, len + 1, "Cannot convert String '%s' to number.", str);
                        (*thread_env)->ThrowNew(thread_env, error_class, buf);
                        free(buf);
                    }
                    else
                    {
                        (*thread_env)->ThrowNew(thread_env, error_class,
                                              "Cannot convert String to number.");
                    }
                }
                lua_pop(L, 1);
            }
            else
            {
                lua_pop(L, 1);
                lua_pushnumber(L, num);
            }
        }
    }
    JNLUA_DETACH_L;
}

jint jcall_isboolean(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_isboolean(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_iscfunction(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    lua_CFunction c_function = !validindex(L, index) ? NULL : lua_tocfunction(L, index);
    JNLUA_DETACH_L;
    return (jint)(c_function != NULL && c_function != calljavafunction);
}

jint jcall_isfunction(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_isfunction(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_isjavafunction(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_tocfunction(L, index) == calljavafunction);
    JNLUA_DETACH_L;
    return rtn;
}

JNLUA_THREADLOCAL int isjavaobject_result;
static int isjavaobject_protected(lua_State *L)
{
    isjavaobject_result = tojavaobject(L, 1, NULL) != NULL;
    return 0;
}
jint jcall_isjavaobject(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    isjavaobject_result = 0;
    if (!validindex(L, index))
    {
        isjavaobject_result = 0;
    }
    else if (checkstack(L, JNLUA_MINSTACK))
    {
        index = lua_absindex(L, index);
        PROT(L, isjavaobject_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, 0);
    }
    JNLUA_DETACH_L;
    return (jint)isjavaobject_result;
}

jint jcall_isnil(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_isnil(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_isnone(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)!validindex(L, index);
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_isnoneornil(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 1 : lua_isnil(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_isnumber(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_isnumber(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_isstring(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_isstring(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_istable(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_istable(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_isthread(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_isthread(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

JNLUA_THREADLOCAL int equal_result;
static int equal_protected(lua_State *L)
{
    equal_result = lua_equal(L, 1, 2);
    return 0;
}
jint jcall_equal(JNIEnv *env, jobject obj, jlong lua, jint index1, jint index2)
{
    JNLUA_ENV_L;
    equal_result = 0;
    if (!validindex(L, index1) || !validindex(L, index2))
    {
        equal_result = 0;
    }
    else if (checkstack(L, JNLUA_MINSTACK))
    {
        index1 = lua_absindex(L, index1);
        index2 = lua_absindex(L, index2);
        PROT(L, equal_protected);
        lua_pushvalue(L, index1);
        lua_pushvalue(L, index2);
        JNLUA_PCALL(L, 2, 0);
    }
    JNLUA_DETACH_L;
    return (jint)equal_result;
}

JNLUA_THREADLOCAL int lessthan_result;
static int lessthan_protected(lua_State *L)
{
    lessthan_result = lua_lessthan(L, 1, 2);
    return 0;
}
jint jcall_lessthan(JNIEnv *env, jobject obj, jlong lua, jint index1, jint index2)
{
    JNLUA_ENV_L;
    lessthan_result = 0;
    if (!validindex(L, index1) || !validindex(L, index2))
    {
        lessthan_result = 0;
    }
    else if (checkstack(L, JNLUA_MINSTACK))
    {
        index1 = lua_absindex(L, index1);
        index2 = lua_absindex(L, index2);
        PROT(L, lessthan_protected);
        lua_pushvalue(L, index1);
        lua_pushvalue(L, index2);
        JNLUA_PCALL(L, 2, 0);
    }
    JNLUA_DETACH_L;
    return (jint)lessthan_result;
}

jint jcall_objlen(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    size_t result = 0;
    if (checkindex(L, index))
    {
        result = lua_objlen(L, index);
    }
    JNLUA_DETACH_L;
    return (jint)result;
}

jint jcall_rawequal(JNIEnv *env, jobject obj, jlong lua, jint index1, jint index2)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index1) || !validindex(L, index2) ? 0 : lua_rawequal(L, index1, index2));
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_toboolean(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? 0 : lua_toboolean(L, index));
    JNLUA_DETACH_L;
    return rtn;
}

jbyteArray jcall_tobytearray(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jbyteArray ba = string2bytes(L, index, 0);
    JNLUA_DETACH_L;
    return ba;
}

static int decimal_long(lua_State *L, int index, jlong *out)
{
    if (lua_type(L, index) != LUA_TSTRING) return 0;
    size_t len;
    const char *s = lua_tolstring(L, index, &len);
    if (len < 16 || len > 20) return 0;
    int negative = s[0] == '-';
    unsigned long long value = 0;
    const unsigned long long limit = 0x7fffffffffffffffULL + negative;
    for (size_t i = negative; i < len; ++i) {
        unsigned digit = (unsigned)(s[i] - '0');
        if (digit > 9 || value > (limit - digit) / 10) return 0;
        value = value * 10 + digit;
    }
    *out = value == (1ULL << 63) ? (-0x7fffffffffffffffLL - 1) : negative ? -(jlong)value : (jlong)value;
    return 1;
}

jlong jcall_tointeger(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jlong result = 0;
    if (checkindex(L, index) && !decimal_long(L, index, &result))
    {
        result = (jlong)lua_tonumber(L, index);
    }
    JNLUA_DETACH_L;
    return result;
}

jobject jcall_tointegerx(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;

    jlong result = 0;
    int isnum = 0;

    if (checkindex(L, index))
    {
        isnum = decimal_long(L, index, &result);
        if (!isnum) result = (jlong)lua_tonumberx(L, index, &isnum);
    }
    if (isnum)
    {
        jobject obj1 = (*thread_env)->CallStaticObjectMethod(thread_env, integer_class, valueof_integer_id, (jlong)result);
        if (!obj1) {
            (*thread_env)->ExceptionDescribe(thread_env);
            (*thread_env)->ExceptionClear(thread_env);
        }
        handlejavaexception(L, 1);
        JNLUA_DETACH_L;
        return obj1;
    }
    JNLUA_DETACH_L;
    return NULL;
}

JNLUA_THREADLOCAL jobject tojavafunction_result;
static int tojavafunction_protected(lua_State *L)
{
    tojavafunction_result = NULL;
    if (lua_tocfunction(L, 1) == calljavafunction)
    {
        if (lua_getupvalue(L, 1, 1))
        {
            tojavafunction_result = tojavaobject(L, -1, javafunction_interface);
        }
    }
    return 0;
}
jobject jcall_tojavafunction(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    tojavafunction_result = NULL;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index))
    {
        index = lua_absindex(L, index);
        PROT(L, tojavafunction_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, 0);
    }
    JNLUA_DETACH_L;
    return tojavafunction_result;
}

JNLUA_THREADLOCAL jobject tojavaobject_result;
static int tojavaobject_protected(lua_State *L)
{
    tojavaobject_result = tojavaobject(L, 1, NULL);
    return 0;
}
jobject jcall_tojavaobject(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    tojavaobject_result = NULL;
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index))
    {
        index = lua_absindex(L, index);
        PROT(L, tojavaobject_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, 0);
    }
    JNLUA_DETACH_L;
    return tojavaobject_result;
}

jdouble jcall_tonumber(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;

    lua_Number result = 0.0;

    if (checkindex(L, index))
    {
        result = lua_tonumber(L, index);
    }
    JNLUA_DETACH_L;
    return (jdouble)result;
}

jobject jcall_tonumberx(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    lua_Number result = 0.0;
    int isnum = 0;

    if (checkindex(L, index))
    {
        result = lua_tonumberx(L, index, &isnum);
    }
    if (isnum)
    {
        jobject obj1 = (*thread_env)->CallStaticObjectMethod(thread_env, double_class, valueof_double_id, (jdouble)result);
        if (!obj1) {
            (*thread_env)->ExceptionDescribe(thread_env);
            (*thread_env)->ExceptionClear(thread_env);
        }
        handlejavaexception(L, 1);
        JNLUA_DETACH_L;
        return obj1;
    }
    JNLUA_DETACH_L;
    return NULL;
}

jlong jcall_topointer(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    const void *result = NULL;

    if (checkindex(L, index))
    {
        int type = lua_type(L, index);
        if (type == LUA_TTABLE || type == LUA_TTHREAD ||
            type == LUA_TFUNCTION || type == LUA_TUSERDATA) {
            result = lua_topointer(L, index);
        }
    }
    JNLUA_DETACH_L;
    return (jlong)(uintptr_t)result;
}

JNLUA_THREADLOCAL const char *tostring_result;
static int tostring_protected(lua_State *L)
{
    tostring_result = lua_tostring(L, 1);
    return 0;
}
jstring jcall_tostring(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    tostring_result = NULL;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index))
    {
        index = lua_absindex(L, index);
        PROT(L, tostring_protected);
        lua_pushvalue(L, index);

        int pcall_result = lua_pcall(L, 1, 0, 0);
        if (pcall_result != 0)
        {
            if ((trace & 1))
            {
                TRACE_ERROR("jcall_tostring pcall failed (error code: %d)", pcall_result);
            }
            lua_pop(L, 1);
            tostring_result = NULL;
        }
    }
    jstring rtn = tostring_result ? (*thread_env)->NewStringUTF(thread_env, tostring_result) : NULL;
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_type(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)(!validindex(L, index) ? LUA_TNONE : lua_type(L, index));
    if (rtn == LUA_TFUNCTION && jcall_isjavafunction(env, obj, lua, index))
        rtn = LUA_TJAVAFUNCTION;
    else if (rtn == LUA_TUSERDATA && jcall_isjavaobject(env, obj, lua, index))
        rtn = LUA_TJAVAOBJECT;
    JNLUA_DETACH_L;
    return rtn;
}

jint jcall_absindex(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    jint rtn = (jint)lua_absindex(L, index);

    JNLUA_DETACH_L;
    return rtn;
}

JNLUA_THREADLOCAL int concat_n;
static int concat_protected(lua_State *L)
{
    lua_concat(L, concat_n);
    return 1;
}
void jcall_concat(JNIEnv *env, jobject obj, jlong lua, jint n)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checkarg(n >= 0, "illegal count") && checknelems(L, n))
    {
        concat_n = n;
        PROT(L, concat_protected);
        lua_insert(L, -n - 1);
        JNLUA_PCALL(L, n, 1);
    }
    JNLUA_DETACH_L;
}

void jcall_copy(JNIEnv *env, jobject obj, jlong lua, jint from_index, jint to_index)
{
    JNLUA_ENV_L;
    if (checkindex(L, from_index) && checkindex(L, to_index))
    {
        lua_copy(L, from_index, to_index);
    }
    JNLUA_DETACH_L;
}

jint jcall_gettop(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    jint rtn = (jint)lua_gettop(L);

    JNLUA_DETACH_L;
    return rtn;
}

void jcall_insert(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkrealindex(L, index))
    {
        lua_insert(L, index);
    }
    JNLUA_DETACH_L;
}

void jcall_pop(JNIEnv *env, jobject obj, jlong lua, jint n)
{
    JNLUA_ENV_L;
    if (checkarg(n >= 0 && n <= lua_gettop(L), "illegal count"))
    {
        lua_pop(L, n);
    }
    JNLUA_DETACH_L;
}

void jcall_pushvalue(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index))
    {
        lua_pushvalue(L, index);
    }
    JNLUA_DETACH_L;
}

void jcall_remove(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkrealindex(L, index))
    {
        lua_remove(L, index);
    }
    JNLUA_DETACH_L;
}

void jcall_replace(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkindex(L, index) && checknelems(L, 1))
    {
        lua_replace(L, index);
    }
    JNLUA_DETACH_L;
}

void jcall_settop(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if ((index >= 0 && (index <= lua_gettop(L) || checkstack(L, index - lua_gettop(L)))) || (index < 0 && checkrealindex(L, index)))
    {
        lua_settop(L, index);
    }
    JNLUA_DETACH_L;
}

JNLUA_THREADLOCAL int createtable_narr;
JNLUA_THREADLOCAL int createtable_nrec;
static int createtable_protected(lua_State *L)
{
    lua_createtable(L, createtable_narr, createtable_nrec);
    return 1;
}
void jcall_createtable(JNIEnv *env, jobject obj, jlong lua, jint narr, jint nrec)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checkarg(narr >= 0, "illegal array count") && checkarg(nrec >= 0, "illegal record count"))
    {
        createtable_narr = narr;
        createtable_nrec = nrec;
        PROT(L, createtable_protected);
        JNLUA_PCALL(L, 0, 1);
    }
    JNLUA_DETACH_L;
}

JNLUA_THREADLOCAL const char *findtable_fname;
JNLUA_THREADLOCAL int findtable_szhint;
JNLUA_THREADLOCAL const char *findtable_result;
static int findtable_protected(lua_State *L)
{
    findtable_result = luaL_findtable(L, 1, findtable_fname, findtable_szhint);
    return findtable_result ? 0 : 1;
}
jstring jcall_findtable(JNIEnv *env, jobject obj, jlong lua, jint index, jstring fname, int szhint)
{
    JNLUA_ENV_L;
    findtable_fname = NULL;
    findtable_result = NULL;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index) && (findtable_fname = getstringchars(fname)) && checkarg(szhint >= 0, "illegal size hint"))
    {
        findtable_szhint = szhint;
        index = lua_absindex(L, index);
        PROT(L, findtable_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, LUA_MULTRET);
    }
    jstring rtn = findtable_result && !pending() ? (*thread_env)->NewStringUTF(thread_env, findtable_result) : NULL;
    if (findtable_fname)
    {
        releasestringchars(fname, findtable_fname);
    }
    JNLUA_DETACH_L;
    return rtn;
}

JNLUA_THREADLOCAL int table_result;

static int gettable_protected(lua_State *L)
{
    lua_gettable(L, 1);
    table_result = lua_type(L, -1);
    return 1;
}

static int settable_protected(lua_State *L)
{
    lua_settable(L, 1);
    return 0;
}

static int rawset_protected(lua_State *L)
{
    lua_rawset(L, 1);
    return 0;
}

static void push_table_op(lua_State *L, int index, int slot, lua_CFunction fn, int noperands)
{
    index = lua_absindex(L, index);
    push_protected(L, slot, fn);
    lua_insert(L, -(noperands + 1));
    lua_pushvalue(L, index);
    lua_insert(L, -(noperands + 1));
}

#define PUSH_TABLE_OP(L, index, fn, noperands) push_table_op((L), (index), PROT_##fn, (fn), (noperands))

int jcall_getfield(JNIEnv *env, jobject obj, jlong lua, jint index, jbyteArray k)
{
    JNLUA_ENV_L;
    int res = -1;
    index = lua_absindex(L, index);
    if (checktype(L, index, LUA_TTABLE) && bytes2string(L, k, -1, NULL))
    {
        table_result = -1;
        PUSH_TABLE_OP(L, index, gettable_protected, 1);
        JNLUA_PCALL(L, 2, 1);
        res = table_result;
    }
    JNLUA_DETACH_L;
    return res;
}

int jcall_gettable(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    int res = -1;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE) && checknil(L, -1))
    {
        table_result = -1;
        PUSH_TABLE_OP(L, index, gettable_protected, 1);
        JNLUA_PCALL(L, 2, 1);
        res = table_result;
    }
    JNLUA_DETACH_L;
    return res;
}

static int newtable_protected(lua_State *L)
{
    lua_newtable(L);
    return 1;
}
void jcall_newtable(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        PROT(L, newtable_protected);
        JNLUA_PCALL(L, 0, 1);
    }
    JNLUA_DETACH_L;
}

JNLUA_THREADLOCAL int next_result;
static int next_protected(lua_State *L)
{
    next_result = lua_next(L, 1);
    return next_result ? 2 : 0;
}
jint jcall_next(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    next_result = 0;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE))
    {
        index = lua_absindex(L, index);
        PROT(L, next_protected);
        lua_insert(L, -2);
        lua_pushvalue(L, index);
        lua_insert(L, -2);
        JNLUA_PCALL(L, 2, LUA_MULTRET);
    }
    JNLUA_DETACH_L;
    return (jint)next_result;
}

int jcall_rawget(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    int res = -1;
    if (checktype(L, index, LUA_TTABLE) && checknil(L, -1))
    {
        lua_rawget(L, index);
        res = lua_type(L, -1);
    }
    JNLUA_DETACH_L;
    return res;
}

int jcall_rawgeti(JNIEnv *env, jobject obj, jlong lua, jint index, jint n)
{
    JNLUA_ENV_L;
    int res = -1;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE))
    {
        lua_rawgeti(L, index, n);
        res = lua_type(L, -1);
    }
    JNLUA_DETACH_L;
    return res;
}

void jcall_rawset(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE) && checknelems(L, 2) && checknil(L, -2))
    {
        PUSH_TABLE_OP(L, index, rawset_protected, 2);
        JNLUA_PCALL(L, 3, 0);
    }
    JNLUA_DETACH_L;
}

JNLUA_THREADLOCAL int rawseti_n;
static int rawseti_protected(lua_State *L)
{
    lua_rawseti(L, 1, rawseti_n);
    return 0;
}
void jcall_rawseti(JNIEnv *env, jobject obj, jlong lua, jint index, jint n)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE))
    {
        rawseti_n = n;
        index = lua_absindex(L, index);
        PROT(L, rawseti_protected);
        lua_insert(L, -2);
        lua_pushvalue(L, index);
        lua_insert(L, -2);
        JNLUA_PCALL(L, 2, 0);
    }
    JNLUA_DETACH_L;
}

void jcall_settable(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE) && checknil(L, -2) && checknelems(L, 2))
    {
        PUSH_TABLE_OP(L, index, settable_protected, 2);
        JNLUA_PCALL(L, 3, 0);
    }
    JNLUA_DETACH_L;
}

void jcall_setfield(JNIEnv *env, jobject obj, jlong lua, jint index, jbyteArray k)
{
    JNLUA_ENV_L;
    index = lua_absindex(L, index);
    if (checktype(L, index, LUA_TTABLE) && checknelems(L, 1) && bytes2string(L, k, -1, NULL))
    {
        lua_insert(L, -2);
        PUSH_TABLE_OP(L, index, settable_protected, 2);
        JNLUA_PCALL(L, 3, 0);
    }
    JNLUA_DETACH_L;
}

int jcall_getmetatable(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    int result = 0;
    if (lua_checkstack(L, JNLUA_MINSTACK) && checkindex(L, index) && checknil(L, index))
    {
        result = lua_getmetatable(L, index);
    }
    JNLUA_DETACH_L;
    return (jint)result;
}

void jcall_setmetatable(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    const int type = lua_type(L, -1);
    if (checkindex(L, index) && checknelems(L, 1) && checknil(L, index) && checkarg(type == LUA_TTABLE || type == LUA_TNIL, "illegal type"))
    {
        lua_setmetatable(L, index);
    }
    JNLUA_DETACH_L;
}

JNLUA_THREADLOCAL const char *getmetafield_k;
JNLUA_THREADLOCAL int getmetafield_result;
static int getmetafield_protected(lua_State *L)
{
    getmetafield_result = luaL_getmetafield(L, 1, getmetafield_k);
    return getmetafield_result ? 1 : 0;
}
jint jcall_getmetafield(JNIEnv *env, jobject obj, jlong lua, jint index, jstring k)
{
    JNLUA_ENV_L;
    getmetafield_result = 0;
    getmetafield_k = NULL;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index) && (getmetafield_k = getstringchars(k)))
    {
        index = lua_absindex(L, index);
        PROT(L, getmetafield_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, LUA_MULTRET);
    }
    if (getmetafield_k)
    {
        releasestringchars(k, getmetafield_k);
    }
    JNLUA_DETACH_L;
    return (jint)getmetafield_result;
}

void jcall_getfenv(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checkindex(L, index) && checknil(L, index))
    {
        lua_getfenv(L, index);
    }
    JNLUA_DETACH_L;
}

jint jcall_setfenv(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    int result = 0;
    if (checkindex(L, index) && checktype(L, -1, LUA_TTABLE) && checknil(L, index))
    {
        result = lua_setfenv(L, index);
    }
    JNLUA_DETACH_L;
    return (jint)result;
}

static int newthread_protected(lua_State *L)
{
    lua_State *T;

    T = lua_newthread(L);
    lua_insert(L, 1);
    lua_xmove(L, T, 1);
    return 1;
}
void jcall_newthread(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, -1, LUA_TFUNCTION))
    {
        lua_pushcfunction(L, newthread_protected);
        lua_insert(L, -2);
        JNLUA_PCALL(L, 1, 1);
    }
    JNLUA_DETACH_L;
}

jint jcall_resume(JNIEnv *env, jobject obj, jlong lua, jint index, jint nargs)
{
    JNLUA_ENV_L;
    lua_State *T;
    int status;
    int nresults = 0;
    if (checktype(L, index, LUA_TTHREAD) && checkarg(nargs >= 0, "illegal argument count") && checknelems(L, nargs + 1))
    {
        T = lua_tothread(L, index);
        if (checkstack(T, nargs))
        {
            lua_xmove(L, T, nargs);
            status = lua_resume(T, nargs);
            switch (status)
            {
            case 0:
            case LUA_YIELD:
                if (checkstack(L, lua_gettop(T)))
                {
                    nresults = lua_gettop(T);
                    lua_xmove(T, L, nresults);
                }
                break;
            default:

                if (checkstack(L, 1)) {
                    if (lua_gettop(T)) lua_xmove(T, L, 1);
                    else lua_pushliteral(L, "coroutine failed without an error object");
                    throw(L, status);
                }
            }
        }
    }
    JNLUA_DETACH_L;
    return (jint)nresults;
}

jint jcall_status(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    int result = 0;
    if (checktype(L, index, LUA_TTHREAD))
    {
        result = lua_status(lua_tothread(L, index));
    }
    JNLUA_DETACH_L;
    return (jint)result;
}

jint jcall_yield(JNIEnv *env, jobject obj, jlong lua, int nresults)
{
    JNLUA_ENV_L;
    int result = 0;
    if (checkarg(nresults >= 0, "illegal return count") && checknelems(L, nresults) && checkstate(L != getluastate(obj), "not in a thread"))
    {
        result = lua_yield(L, nresults);
    }
    JNLUA_DETACH_L;
    return (jint)result;
}

JNLUA_THREADLOCAL int ref_result;
static int ref_protected(lua_State *L)
{
    ref_result = luaL_ref(L, 1);
    return 0;
}
jint jcall_ref(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    ref_result = LUA_NOREF;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE))
    {
        index = lua_absindex(L, index);
        PROT(L, ref_protected);
        lua_insert(L, -2);
        lua_pushvalue(L, index);
        lua_insert(L, -2);

        int pcall_result = lua_pcall(L, 2, 0, 0);
        if (pcall_result != 0)
        {
            if ((trace & 1))
            {
                TRACE_ERROR("jcall_ref pcall failed (error code: %d)", pcall_result);
            }
            lua_pop(L, 1);
            ref_result = LUA_NOREF;
        }
    }
    JNLUA_DETACH_L;
    return (jint)ref_result;
}

void jcall_unref(JNIEnv *env, jobject obj, jlong lua, jint index, jint ref)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE))
    {
        if (ref >= 0)
        {
            luaL_unref(L, index, ref);
        }
    }
    JNLUA_DETACH_L;
}

jobject jcall_getstack(JNIEnv *env, jobject obj, jlong lua, jint level)
{
    JNLUA_ENV_L;
    lua_Debug *ar = NULL;
    jobject result = NULL;
    if (checkarg(level >= 0, "illegal level"))
    {
        ar = malloc(sizeof(lua_Debug));
        if (ar)
        {
            memset(ar, 0, sizeof(lua_Debug));
            if (lua_getstack(L, level, ar))
            {
                result = (*thread_env)->NewObject(thread_env, luadebug_class, luadebug_init_id, (jlong)(uintptr_t)ar, JNI_TRUE);
            }
        }
    }
    if (!result)
    {
        free(ar);
    }
    JNLUA_DETACH_L;
    return result;
}

JNLUA_THREADLOCAL const char *getinfo_what;
JNLUA_THREADLOCAL jobject getinfo_ar;
JNLUA_THREADLOCAL int getinfo_result;

static lua_Debug *getluadebug(jobject javadebug)
{
    return (lua_Debug *)(uintptr_t)(*thread_env)->GetLongField(thread_env, javadebug, luadebug_field_id);
}
static int getinfo_protected(lua_State *L)
{
    getinfo_result = lua_getinfo(L, getinfo_what, getluadebug(getinfo_ar));
    return 0;
}
jint jcall_getinfo(JNIEnv *env, jobject obj, jlong lua, jstring what, jobject ar)
{
    JNLUA_ENV_L;
    getinfo_result = 0;
    getinfo_what = NULL;
    if (checkstack(L, JNLUA_MINSTACK) && (getinfo_what = getstringchars(what)) && checknotnull(ar))
    {
        getinfo_ar = ar;
        lua_pushcfunction(L, getinfo_protected);
        JNLUA_PCALL(L, 0, 0);
    }
    if (getinfo_what)
    {
        releasestringchars(what, getinfo_what);
    }
    JNLUA_DETACH_L;
    return getinfo_result;
}

JNLUA_THREADLOCAL const char *funcname_result;
static int funcname_protected(lua_State *L)
{
    lua_Debug ar;

    if (lua_getstack(L, 1, &ar) && lua_getinfo(L, "n", &ar))
    {
        funcname_result = ar.name;
    }
    return 0;
}
jstring jcall_funcname(JNIEnv *env, jobject obj, jlong lua)
{
    JNLUA_ENV_L;
    funcname_result = NULL;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        lua_pushcfunction(L, funcname_protected);
        JNLUA_PCALL(L, 0, 0);
    }
    jstring rtn = funcname_result && !pending() ? (*thread_env)->NewStringUTF(thread_env, funcname_result) : NULL;
    JNLUA_DETACH_L;
    return rtn;
}

JNLUA_THREADLOCAL int narg_result;
static int narg_protected(lua_State *L)
{
    lua_Debug ar;

    if (lua_getstack(L, 1, &ar) && lua_getinfo(L, "n", &ar))
    {
        if (ar.namewhat && strcmp(ar.namewhat, "method") == 0)
        {
            narg_result--;
        }
    }
    return 0;
}
jint jcall_narg(JNIEnv *env, jobject obj, jlong lua, jint narg)
{
    JNLUA_ENV_L;
    narg_result = narg;
    if (checkstack(L, JNLUA_MINSTACK))
    {
        lua_pushcfunction(L, narg_protected);
        JNLUA_PCALL(L, 0, 0);
    }
    JNLUA_DETACH_L;
    return (jint)narg_result;
}

JNLUA_THREADLOCAL int tablesize_result;
static int tablesize_protected(lua_State *L)
{
    int count = 0;

    lua_pushnil(L);
    while (lua_next(L, -2))
    {
        lua_pop(L, 1);
        count++;
    }
    tablesize_result = count;
    return 0;
}
jint jcall_tablesize(JNIEnv *env, jobject obj, jlong lua, jint index)
{
    JNLUA_ENV_L;
    tablesize_result = 0;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE))
    {
        index = lua_absindex(L, index);
        PROT(L, tablesize_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, 0);
    }
    JNLUA_DETACH_L;
    return (jint)tablesize_result;
}

JNLUA_THREADLOCAL int tablemove_from;
JNLUA_THREADLOCAL int tablemove_to;
JNLUA_THREADLOCAL int tablemove_count;
static int tablemove_protected(lua_State *L)
{
    int from = tablemove_from, to = tablemove_to;
    int count = tablemove_count, i;

    if (from < to)
    {
        for (i = count - 1; i >= 0; i--)
        {
            lua_rawgeti(L, 1, from + i);
            lua_rawseti(L, 1, to + i);
        }
    }
    else if (from > to)
    {
        for (i = 0; i < count; i++)
        {
            lua_rawgeti(L, 1, from + i);
            lua_rawseti(L, 1, to + i);
        }
    }
    return 0;
}
void jcall_tablemove(JNIEnv *env, jobject obj, jlong lua, jint index, jint from, jint to, jint count)
{
    JNLUA_ENV_L;
    if (checkstack(L, JNLUA_MINSTACK) && checktype(L, index, LUA_TTABLE) && checkarg(count >= 0, "illegal count"))
    {
        tablemove_from = from;
        tablemove_to = to;
        tablemove_count = count;
        index = lua_absindex(L, index);
        PROT(L, tablemove_protected);
        lua_pushvalue(L, index);
        JNLUA_PCALL(L, 1, 0);
    }
    JNLUA_DETACH_L;
}

static void setluadebug(jobject javadebug, lua_Debug *ar)
{
    (*thread_env)->SetLongField(thread_env, javadebug, luadebug_field_id, (jlong)(uintptr_t)ar);
}

void jcall_debugfree(JNIEnv *env, jobject obj)
{
    lua_Debug *ar;

    JNLUA_ENV;
    ar = getluadebug(obj);
    setluadebug(obj, NULL);
    free(ar);
    JNLUA_DETACH;
}

jstring jcall_debugname(JNIEnv *env, jobject obj)
{
    lua_Debug *ar;

    JNLUA_ENV;
    ar = getluadebug(obj);
    jstring rtn = ar != NULL && ar->name != NULL ? (*thread_env)->NewStringUTF(thread_env, ar->name) : NULL;
    JNLUA_DETACH;
    return rtn;
}

jstring jcall_debugnamewhat(JNIEnv *env, jobject obj)
{
    lua_Debug *ar;

    JNLUA_ENV;
    ar = getluadebug(obj);
    jstring rtn = ar != NULL && ar->namewhat != NULL ? (*thread_env)->NewStringUTF(thread_env, ar->namewhat) : NULL;
    JNLUA_DETACH;
    return rtn;
}

#define ARGS_CACHE_POOL_SIZE 33

typedef struct ArgStruct
{
    jobjectArray values;
    jbyteArray types;
    jbyte * bytes_buffer;
    StringBuffer strings;

    jbyteArray number_cache_pool[ARGS_CACHE_POOL_SIZE];
    jbyteArray ref_cache_pool[ARGS_CACHE_POOL_SIZE];
} Args;

static StringBuffer *borrow_string_buffer(lua_State *L, int len)
{
    if (len > 128 * 1024) return NULL;
    lua_pushlightuserdata(L, (void *)&REGISTRY_KEY_ARGS);
    lua_rawget(L, LUA_REGISTRYINDEX);
    Args *owner = lua_touserdata(L, -1);
    if (!owner || owner->strings.busy) {
        lua_pop(L, 1);
        return NULL;
    }
    StringBuffer *slot = &owner->strings;
    if (slot->capacity < len) {
        int cap = 1024;
        while (cap < len) cap *= 2;
        jbyte *data = realloc(slot->data, (size_t)cap);
        if (!data) {
            lua_pop(L, 1);
            return NULL;
        }
        slot->data = data;
        slot->capacity = cap;
    }
    lua_insert(L, -2);
    slot->busy = 1;
    return slot;
}

static inline void put_be32(jbyte *p, jint v)
{
    p[0] = (jbyte)(v >> 24);
    p[1] = (jbyte)(v >> 16);
    p[2] = (jbyte)(v >> 8);
    p[3] = (jbyte)v;
}

static inline void put_be64(jbyte *p, jlong v)
{
    p[0] = (jbyte)(v >> 56);
    p[1] = (jbyte)(v >> 48);
    p[2] = (jbyte)(v >> 40);
    p[3] = (jbyte)(v >> 32);
    p[4] = (jbyte)(v >> 24);
    p[5] = (jbyte)(v >> 16);
    p[6] = (jbyte)(v >> 8);
    p[7] = (jbyte)v;
}

static inline jint get_be32(const jbyte *p)
{
    return ((jint)(unsigned char)p[0] << 24) | ((jint)(unsigned char)p[1] << 16) |
           ((jint)(unsigned char)p[2] << 8) | (jint)(unsigned char)p[3];
}

static inline jlong get_be64(const jbyte *p)
{
    return ((jlong)(unsigned char)p[0] << 56) | ((jlong)(unsigned char)p[1] << 48) |
           ((jlong)(unsigned char)p[2] << 40) | ((jlong)(unsigned char)p[3] << 32) |
           ((jlong)(unsigned char)p[4] << 24) | ((jlong)(unsigned char)p[5] << 16) |
           ((jlong)(unsigned char)p[6] << 8) | (jlong)(unsigned char)p[7];
}

static jbyteArray cache_slot(jbyteArray *pool, int idx, jsize width)
{
    jbyteArray slot = pool[idx];
    return slot ? slot : (*thread_env)->NewByteArray(thread_env, width);
}

#define JNLUA_REF_TABLE LUA_REGISTRYINDEX

static void set_ref_arg(lua_State *L, int i, int idx, Args *args_ctx)
{
    jbyteArray slot = cache_slot(args_ctx->ref_cache_pool, idx, 4);
    if (!slot) return;
    lua_pushvalue(L, i);
    const int ref = luaL_ref(L, JNLUA_REF_TABLE);
    jbyte buf[4];

    put_be32(buf, (jint)ref);
    (*thread_env)->SetByteArrayRegion(thread_env, slot, 0, 4, buf);
    (*thread_env)->SetObjectArrayElement(thread_env, args_ctx->values, idx, slot);
}

static void build_args(lua_State *L, int start, int stop, Args *args_ctx, jbyte *bytes_, bool pushtable)
{
    jobject obj;
    jobjectArray args = args_ctx->values;
    jbyteArray types = args_ctx->types;
    for (int i = start, idx = 0; i <= stop; i++, idx++)
    {
        bytes_[idx] = lua_type(L, i);

        switch (bytes_[idx])
        {
        case LUA_TSTRING:
            obj = string2bytes(L, i, 0);
            if (!obj) return;
            (*thread_env)->SetObjectArrayElement(thread_env, args, idx, obj);
            break;
        case LUA_TBOOLEAN:

            (*thread_env)->SetObjectArrayElement(thread_env, args, idx,
                lua_toboolean(L, i) ? boolean_true_bytes : boolean_false_bytes);
            break;
        case LUA_TFUNCTION:
        case LUA_TUSERDATA:
            obj = tojavaobject(L, i, NULL);
            if (obj)
            {
                bytes_[idx] += 3;
                (*thread_env)->SetObjectArrayElement(thread_env, args, idx, obj);
            }
            else if (pushtable)
            {
                set_ref_arg(L, i, idx, args_ctx);
            }
            else
            {
                (*thread_env)->SetObjectArrayElement(thread_env, args, idx, NULL);
            }
            break;
        case LUA_TNUMBER:

            {
                jdouble num = lua_tonumber(L, i);
                jlong bits;
                memcpy(&bits, &num, sizeof(jlong));
                jbyte buf[8];
                jbyteArray slot = cache_slot(args_ctx->number_cache_pool, idx, 8);
                if (!slot) return;

                put_be64(buf, bits);
                (*thread_env)->SetByteArrayRegion(thread_env, slot, 0, 8, buf);
                (*thread_env)->SetObjectArrayElement(thread_env, args, idx, slot);
            }
            break;
        case LUA_TTABLE:
            if (pushtable)
            {
                set_ref_arg(L, i, idx, args_ctx);
            } else {
                (*thread_env)->SetObjectArrayElement(thread_env, args, idx, NULL);
            }
            break;
        default:
            (*thread_env)->SetObjectArrayElement(thread_env, args, idx, NULL);
            break;
        }

        if (pushtable && pending()) return;
    }
    (*thread_env)->SetByteArrayRegion(thread_env, types, 0, stop - start + 1, bytes_);
}

#define LUA_TPACKED_ARRAY 15
#define PACK_NIL 0
#define PACK_BOOLEAN 1
#define PACK_NUMBER 3
#define PACK_STRING 4
#define PACK_ARRAY 16
#define PACK_MAP 32

#define PACK_OBJECT 64

#define PACK_MAX_DEPTH 1000
#define PACK_MAX_PREALLOC 100000

JNLUA_THREADLOCAL const jbyte *packed_ptr;
JNLUA_THREADLOCAL jint packed_len;

static int read_be32(const jbyte **pp, const jbyte *end, jint *out)
{
    if (*pp + 4 > end)
        return 0;
    *out = get_be32(*pp);
    *pp += 4;
    return 1;
}

static int read_be64(const jbyte **pp, const jbyte *end, jlong *out)
{
    if (*pp + 8 > end)
        return 0;
    *out = get_be64(*pp);
    *pp += 8;
    return 1;
}

static int push_packed_element(lua_State *L, const jbyte **pp, const jbyte *end, int depth)
{
    const jbyte *p = *pp;
    jbyte tag;

    if (depth >= PACK_MAX_DEPTH)
        return 0;

    if (!lua_checkstack(L, 3))
        return 0;
    if (p >= end)
        return 0;
    tag = *p++;

    switch (tag)
    {
    case PACK_NIL:
        lua_pushnil(L);
        break;
    case PACK_BOOLEAN:
        if (p >= end)
            return 0;
        lua_pushboolean(L, (*p++) != 0);
        break;
    case PACK_NUMBER:
    {
        union { jlong l; double d; } u;
        if (!read_be64(&p, end, &u.l))
            return 0;

        {
            lua_Integer iv = (lua_Integer)u.d;
            if (u.d == (double)iv)
                lua_pushinteger(L, iv);
            else
                lua_pushnumber(L, u.d);
        }
        break;
    }
    case PACK_STRING:
    {
        jint len;
        if (!read_be32(&p, end, &len))
            return 0;

        if (len < 0 || (jlong)(end - p) < (jlong)len)
            return 0;
        lua_pushlstring(L, (const char *)p, (size_t)len);
        p += len;
        break;
    }
    case PACK_OBJECT:
    {
        jint ref;
        if (!read_be32(&p, end, &ref) || ref < 0)
            return 0;
        lua_rawgeti(L, LUA_REGISTRYINDEX, ref);
        break;
    }
    case PACK_ARRAY:
    {
        jint count, j;
        if (!read_be32(&p, end, &count) || count < 0)
            return 0;

        lua_createtable(L, count > PACK_MAX_PREALLOC ? PACK_MAX_PREALLOC : count, 0);
        for (j = 0; j < count; j++)
        {
            if (!push_packed_element(L, &p, end, depth + 1))
                return 0;
            lua_rawseti(L, -2, j + 1);
        }
        break;
    }
    case PACK_MAP:
    {
        jint count, j;
        if (!read_be32(&p, end, &count) || count < 0)
            return 0;

        lua_createtable(L, 0, count > PACK_MAX_PREALLOC ? PACK_MAX_PREALLOC : count);
        for (j = 0; j < count; j++)
        {
            if (!push_packed_element(L, &p, end, depth + 1))
                return 0;
            if (!push_packed_element(L, &p, end, depth + 1))
                return 0;
            lua_rawset(L, -3);
        }
        break;
    }
    default:
        lua_pushnil(L);
        break;
    }

    *pp = p;
    return 1;
}

static int packed_array_protected(lua_State *L)
{
    const jbyte *p = packed_ptr;
    const jbyte *end = packed_ptr + packed_len;
    if (!push_packed_element(L, &p, end, 0))
    {
        lua_pushnil(L);
    }
    return 1;
}

static int push_args(lua_State *L, JNIEnv *env, jobject obj, jlong lua, int start, int stop, jobjectArray args, jbyte *types)
{
    const int base = lua_gettop(L);
    jobject o = NULL;
    if (pending()) return 0;
    for (int i = start; i <= stop; i++)
    {
        o = (*thread_env)->GetObjectArrayElement(thread_env, args, i);
        if (pending()) goto fail;

        if (types[i] > 16)
        {
            if (!o) {
                lua_pushnil(L);
                (*thread_env)->DeleteLocalRef(thread_env, o);
                continue;
            }
            const int size = (*thread_env)->GetArrayLength(thread_env, (jobjectArray)o);

            if (size < 0 || size > 100000) {
                (*thread_env)->DeleteLocalRef(thread_env, o);
                lua_pushnil(L);
                continue;
            }
            jbyte *t = malloc(size + 1);
            if (t == NULL) {
                (*env)->ThrowNew(env, luamemoryallocationexception_class, "cannot allocate array types");
                goto fail;
            }
            lua_createtable(L, size, 0);
            for (int j = 0; j < size; j++)
            {
                t[j] = types[i] - 16;
                if (!push_args(L, env, obj, lua, j, j, (jobjectArray)o, t)) {
                    free(t);
                    goto fail;
                }
                lua_rawseti(L, -2, j + 1);
            }
            types[i] = size == 0 ? types[i] - 16 : t[0];
            free(t);
        }
        else
        {
            switch ((int)types[i])
            {
            case LUA_TPACKED_ARRAY:

                if (o)
                {
                    jbyteArray packed = (jbyteArray)o;
                    PROT(L, packed_array_protected);
                    jbyte *ptr = (*thread_env)->GetByteArrayElements(thread_env, packed, NULL);
                    if (ptr)
                    {
                        const jbyte *old_ptr = packed_ptr;
                        jint old_len = packed_len;
                        packed_ptr = ptr;
                        packed_len = (*thread_env)->GetArrayLength(thread_env, packed);

                        int pcstatus = lua_pcall(L, 0, 1, 0);
                        (*thread_env)->ReleaseByteArrayElements(thread_env, packed, ptr, JNI_ABORT);
                        packed_ptr = old_ptr;
                        packed_len = old_len;
                        if (pcstatus != 0)
                            throw(L, pcstatus);
                    }
                    else
                    {
                        if (!pending()) (*env)->ThrowNew(env, luamemoryallocationexception_class, "cannot read packed array");
                        goto fail;
                    }
                }
                else
                {
                    lua_pushnil(L);
                }
                break;
            case LUA_TNIL:
                lua_pushnil(L);
                break;
            case LUA_TBOOLEAN:;

                if (o) {
                    jbyte *ptr = (jbyte*)(*thread_env)->GetPrimitiveArrayCritical(thread_env, (jbyteArray)o, NULL);
                    if (ptr) {
                        jbyte val = ptr[0];
                        (*thread_env)->ReleasePrimitiveArrayCritical(thread_env, (jbyteArray)o, ptr, JNI_ABORT);
                        lua_pushboolean(L, val == '1');
                    } else {
                        lua_pushnil(L);
                    }
                } else {
                    lua_pushnil(L);
                }
                break;
            case LUA_TSTRING:
                if (o) {
                    int ok = bytes2string(L, (jbyteArray)o, -1, NULL);
                    o = NULL;
                    if (!ok) goto fail;
                } else {
                    lua_pushnil(L);
                }
                break;
            case LUA_TNUMBER:;

                if (o) {
                    jbyte *ptr = (jbyte*)(*thread_env)->GetPrimitiveArrayCritical(thread_env, (jbyteArray)o, NULL);
                    if (ptr) {
                        jlong bits = get_be64(ptr);
                        double value;
                        (*thread_env)->ReleasePrimitiveArrayCritical(thread_env, (jbyteArray)o, ptr, JNI_ABORT);
                        memcpy(&value, &bits, sizeof(double));
                        lua_pushnumber(L, value);
                    } else {
                        lua_pushnil(L);
                    }
                } else {
                    lua_pushnil(L);
                }
                break;
            case LUA_TJAVAFUNCTION:
                jcall_pushjavafunction(env, obj, lua, o, NULL);
                break;
            default:
                jcall_pushjavaobject(env, obj, lua, o, NULL);
                break;
            }
        }
        if (pending()) goto fail;

        if (o) (*thread_env)->DeleteLocalRef(thread_env, o);
    }
    return 1;
fail:
    if (o) (*env)->DeleteLocalRef(env, o);
    lua_settop(L, base);
    return 0;
}

static int vm_closed(lua_State *L)
{
    lua_pushliteral(L, JNLUA_VM_CLOSED);
    lua_rawget(L, LUA_REGISTRYINDEX);
    int closed = lua_toboolean(L, -1);
    lua_pop(L, 1);
    return closed;
}

static int gc_args(lua_State *L)
{
    if (!lua_isuserdata(L, 1)) {
        return 0;
    }

    Args *args = (Args *)lua_touserdata(L, 1);
    if (!args) {
        return 0;
    }
    free(args->bytes_buffer);
    args->bytes_buffer = NULL;
    free(args->strings.data);
    args->strings.data = NULL;
    args->strings.capacity = 0;
    if (!thread_env || vm_closed(L)) return 0;

    if (args->values) {
        (*thread_env)->DeleteGlobalRef(thread_env, args->values);
        args->values = NULL;
    }
    if (args->types) {
        (*thread_env)->DeleteGlobalRef(thread_env, args->types);
        args->types = NULL;
    }

    for (int i = 0; i < ARGS_CACHE_POOL_SIZE; i++) {
        if (args->number_cache_pool[i]) {
            (*thread_env)->DeleteGlobalRef(thread_env, args->number_cache_pool[i]);
            args->number_cache_pool[i] = NULL;
        }
        if (args->ref_cache_pool[i]) {
            (*thread_env)->DeleteGlobalRef(thread_env, args->ref_cache_pool[i]);
            args->ref_cache_pool[i] = NULL;
        }
    }

    if ((trace & 9) == 1 || (trace & 16)) {
        println("[JNI] GC: Args userdata cleaned up");
    }

    return 0;
}

static void set_args_metatable(lua_State *L)
{
    luaL_getmetatable(L, "jnlua.Args");
    if (lua_isnil(L, -1)) {
        lua_pop(L, 1);

        luaL_newmetatable(L, "jnlua.Args");

        lua_pushstring(L, "__gc");
        lua_pushcfunction(L, gc_args);
        lua_rawset(L, -3);
    }

    lua_setmetatable(L, -2);
}

void jcall_table_pair_init(JNIEnv *env, jobject obj, jlong lua, jobjectArray keys, jbyteArray types, jobjectArray params, jbyteArray paramTypes)
{
    JNLUA_ENV_L;

    Args *pair=lua_newuserdata(L,sizeof(Args));
    memset(pair, 0, sizeof(*pair));
    set_args_metatable(L);
    (*pair).values = (*thread_env)->NewGlobalRef(thread_env, keys);
    (*pair).types = (*thread_env)->NewGlobalRef(thread_env, types);
    (*pair).bytes_buffer = malloc(2);

    for (int i = 0; i < ARGS_CACHE_POOL_SIZE; i++) {
        (*pair).number_cache_pool[i] = NULL;
        (*pair).ref_cache_pool[i] = NULL;
    }

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_PAIRS);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
    lua_pop(L, 1);

    Args *args=lua_newuserdata(L,sizeof(Args));
    memset(args, 0, sizeof(*args));
    set_args_metatable(L);
    (*args).values = (*thread_env)->NewGlobalRef(thread_env, params);
    (*args).types = (*thread_env)->NewGlobalRef(thread_env, paramTypes);
    (*args).bytes_buffer = malloc(ARGS_CACHE_POOL_SIZE);

    for (int i = 0; i < ARGS_CACHE_POOL_SIZE; i++) {
        jbyteArray num_slot = (*thread_env)->NewByteArray(thread_env, 8);
        if (num_slot) {
            (*args).number_cache_pool[i] = (*thread_env)->NewGlobalRef(thread_env, num_slot);
            (*thread_env)->DeleteLocalRef(thread_env, num_slot);
        } else {
            (*args).number_cache_pool[i] = NULL;
        }
    }

    for (int i = 0; i < ARGS_CACHE_POOL_SIZE; i++) {
        jbyteArray ref_slot = (*thread_env)->NewByteArray(thread_env, 4);
        if (ref_slot) {
            (*args).ref_cache_pool[i] = (*thread_env)->NewGlobalRef(thread_env, ref_slot);
            (*thread_env)->DeleteLocalRef(thread_env, ref_slot);
        } else {
            (*args).ref_cache_pool[i] = NULL;
        }
    }

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_ARGS);
    lua_pushvalue(L, -2);
    lua_rawset(L, LUA_REGISTRYINDEX);
    lua_pop(L, 1);

    (*thread_env)->DeleteLocalRef(thread_env, keys);
    (*thread_env)->DeleteLocalRef(thread_env, types);
    (*thread_env)->DeleteLocalRef(thread_env, params);
    (*thread_env)->DeleteLocalRef(thread_env, paramTypes);

    JNLUA_DETACH_L;
}

static Args *table_pair(lua_State *L) {
    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_PAIRS);
    lua_rawget(L, LUA_REGISTRYINDEX);
    if (!lua_isuserdata(L,-1)) {
        lua_pop(L,1);
        return NULL;
    }
    Args *pair=(Args *)lua_touserdata(L,-1);
    lua_pop(L,1);
    return pair;
}

JNLUA_THREADLOCAL jint table_pair_index;
JNLUA_THREADLOCAL jint table_pair_options;
JNLUA_THREADLOCAL jobject table_pair_obj;
JNLUA_THREADLOCAL jlong table_pair_lua;
static int pcall_table_pair_get(lua_State *L)
{
    Args *pair=table_pair(L);
    int index = *&table_pair_index;
    int options = *&table_pair_options;

    (*thread_env)->GetByteArrayRegion(thread_env, pair->types, 0, 2, pair->bytes_buffer);
    if (!push_args(L, thread_env, table_pair_obj, table_pair_lua, 0, 0, pair->values, pair->bytes_buffer)) return 0;
    int count = 1;
    if (options & 32)
    {
        if (!lua_next(L, index))
        {
            lua_pushnil(L);
            lua_pushnil(L);
        }
        count += 1;
    }
    else
    {
        lua_gettable(L, index);
    }
    build_args(L, -1 * count, -1, pair, pair->bytes_buffer, true);
    lua_pop(L, count);
    if (options & 1)
        lua_remove(L, index);
    return 0;
}

static int pcall_table_pair_push(lua_State *L)
{
    Args *pair=table_pair(L);
    int index = table_pair_index;
    int options = table_pair_options;

    (*thread_env)->GetByteArrayRegion(thread_env, pair->types, 0, 2, pair->bytes_buffer);
    int size = 0, len = 0;
    for (int i = 0; i <= 1; i++)
    {
        if (!push_args(L, thread_env, table_pair_obj, table_pair_lua, i, i, pair->values, pair->bytes_buffer)) return 0;
        if (i == 0)
        {
            if ((options & 4) > 0)
            {
                int is_num;
                size = lua_tointegerx(L, -1, &is_num);
                if (!is_num)
                {
                    return check(0, illegalargumentexception_class, "lua_table_pair_push: Cannot use table.insert mode to append an non-integer key.");
                }
                len = lua_objlen(L, index);
                if (size <= 0)
                {
                    size += len + 1;
                    lua_pop(L, 1);
                    lua_pushinteger(L, size);
                }
                if (size < 0 || size > len + 1)
                {
                    lua_pop(L, (options & 2) > 0 ? 2 : 1);
                    check(0, illegalargumentexception_class, "lua_table_pair_push: key index out of range.");
                    return 0;
                }
            }

            if ((options & 8) > 0)
            {
                lua_pushvalue(L, -1);
                lua_gettable(L, index);
                build_args(L, -1, -1, pair, pair->bytes_buffer, true);
                lua_pop(L, 1);
                if (pending()) return 0;
            }

            if ((options & 4) > 0)
            {
                lua_pop(L, 1);
                if (len > size - 1)
                {
                    if (pair->bytes_buffer[1] == LUA_TNIL)
                    {
                        jcall_tablemove(thread_env, table_pair_obj, table_pair_lua, index, size + 1, size, 1);
                        size = len;
                    }
                    else
                    {
                        jcall_tablemove(thread_env, table_pair_obj, table_pair_lua, index, size, size + 1, 1);
                    }
                    if (pending()) return 0;
                }
            }
        }
    }
    if ((options & 4) > 0)
        lua_rawseti(L, index, size);
    else
        lua_rawset(L, index);
    return 0;
}

static void jcall_table_pair_get(JNIEnv *env, jobject obj, jlong lua, jint index, jint options)
{
    JNLUA_ENV_L;

    if (options & 2)
    {
        lua_rawgeti(L, LUA_REGISTRYINDEX, index);
        index = -1;
    }
    if (index < 0)
        index = lua_absindex(L, index);
    if (!lua_istable(L, index))
    {
        if (options & 2)
            lua_pop(L, 1);
        check(0, illegalargumentexception_class, "illegal table at the specific index.");
        JNLUA_DETACH_L;
        return;
    }

    jobject old_obj = table_pair_obj;
    jlong old_lua = table_pair_lua;
    jint old_index = table_pair_index, old_options = table_pair_options;
    if ((*env)->PushLocalFrame(env, LOCALFRAME_HUGE) < 0) goto cleanup;
    table_pair_obj = obj;

    if (options & 32768) PROT(L, pcall_table_pair_push);
    else                 PROT(L, pcall_table_pair_get);
    lua_pushvalue(L, index);
    table_pair_index = 1;
    table_pair_options = options ^ 32768;

    table_pair_lua = lua;
    JNLUA_PCALL(L, 1, 0)

    table_pair_obj = old_obj;
    table_pair_lua = old_lua;
    table_pair_index = old_index;
    table_pair_options = old_options;
    (*env)->PopLocalFrame(env, NULL);

cleanup:
    if (options & 1)
        lua_remove(L, index);
    JNLUA_DETACH_L;
}

static void jcall_table_pair_push(JNIEnv *env, jobject obj, jlong lua, jint index, jint options)
{
    JNLUA_ENV_L;
    if ((options & 192) == 192)
    {
        lua_newtable(L);
        index = lua_absindex(L, -1);
    }
    jcall_table_pair_get(env, obj, lua, index, options | 32768);
    if ((options & 192) == 192)
    {
        if (!pending()) lua_rawgeti(L, index, 1);
        lua_remove(L, index);
    }
    JNLUA_DETACH_L;
}

static JNINativeMethod luastate_native_map[] = {
    {"lua_absindex", "(JI)I", (void *)jcall_absindex},
    {"lua_call", "(JII)I", (void *)jcall_call},
    {"lua_close", "(JZ)V", (void *)jcall_close},
    {"lua_concat", "(JI)V", (void *)jcall_concat},
    {"lua_copy", "(JII)V", (void *)jcall_copy},
    {"lua_createtable", "(JII)V", (void *)jcall_createtable},
    {"lua_dump", "(JLjava/io/OutputStream;)V", (void *)jcall_dump},
    {"lua_equal", "(JII)I", (void *)jcall_equal},
    {"lua_findtable", "(JILjava/lang/String;I)Ljava/lang/String;", (void *)jcall_findtable},
    {"lua_funcname", "(J)Ljava/lang/String;", (void *)jcall_funcname},
    {"lua_gc", "(JII)I", (void *)jcall_gc},
    {"lua_getfenv", "(JI)V", (void *)jcall_getfenv},
    {"lua_getfield", "(JI[B)I", (void *)jcall_getfield},
    {"lua_getglobal", "(J[B)I", (void *)jcall_getglobal},
    {"lua_getinfo", "(JLjava/lang/String;Lcom/naef/jnlua/LuaState$LuaDebug;)I", (void *)jcall_getinfo},
    {"lua_getmetafield", "(JILjava/lang/String;)I", (void *)jcall_getmetafield},
    {"lua_getmetatable", "(JI)I", (void *)jcall_getmetatable},
    {"lua_getstack", "(JI)Lcom/naef/jnlua/LuaState$LuaDebug;", (void *)jcall_getstack},
    {"lua_gettable", "(JI)I", (void *)jcall_gettable},
    {"lua_gettop", "(J)I", (void *)jcall_gettop},
    {"lua_insert", "(JI)V", (void *)jcall_insert},
    {"lua_isboolean", "(JI)I", (void *)jcall_isboolean},
    {"lua_iscfunction", "(JI)I", (void *)jcall_iscfunction},
    {"lua_isfunction", "(JI)I", (void *)jcall_isfunction},
    {"lua_isjavafunction", "(JI)I", (void *)jcall_isjavafunction},
    {"lua_isjavaobject", "(JI)I", (void *)jcall_isjavaobject},
    {"lua_isnil", "(JI)I", (void *)jcall_isnil},
    {"lua_isnone", "(JI)I", (void *)jcall_isnone},
    {"lua_isnoneornil", "(JI)I", (void *)jcall_isnoneornil},
    {"lua_isnumber", "(JI)I", (void *)jcall_isnumber},
    {"lua_isstring", "(JI)I", (void *)jcall_isstring},
    {"lua_istable", "(JI)I", (void *)jcall_istable},
    {"lua_isthread", "(JI)I", (void *)jcall_isthread},
    {"lua_lessthan", "(JII)I", (void *)jcall_lessthan},
    {"lua_load", "(JLjava/io/InputStream;Ljava/lang/String;Ljava/lang/String;)V", (void *)jcall_load},
    {"lua_narg", "(JI)I", (void *)jcall_narg},
    {"lua_newstate", "(IJ)I", (void *)jcall_newstate},
    {"lua_newstate_done", "(J)V", (void *)jcall_newstate_done},
    {"lua_newtable", "(J)V", (void *)jcall_newtable},
    {"lua_newthread", "(J)V", (void *)jcall_newthread},
    {"lua_next", "(JI)I", (void *)jcall_next},
    {"lua_objlen", "(JI)I", (void *)jcall_objlen},
    {"lua_openlib", "(JI)V", (void *)jcall_openlib},
    {"lua_openlibs", "(J)V", (void *)jcall_openlibs},
    {"lua_pop", "(JI)V", (void *)jcall_pop},
    {"lua_pushboolean", "(JI)V", (void *)jcall_pushboolean},
    {"lua_pushbytearray", "(J[BI)V", (void *)jcall_pushbytearray},
    {"lua_pushinteger", "(JJ)V", (void *)jcall_pushinteger},
    {"lua_pushjavafunction", "(JLcom/naef/jnlua/JavaFunction;[B)V", (void *)jcall_pushjavafunction},
    {"lua_pushjavaobject", "(JLjava/lang/Object;[B)V", (void *)jcall_pushjavaobject},
    {"lua_pushnil", "(J)V", (void *)jcall_pushnil},
    {"lua_pushnumber", "(JD)V", (void *)jcall_pushnumber},
    {"lua_pushstring", "(JLjava/lang/String;)V", (void *)jcall_pushstring},
    {"lua_pushstr2num", "(J[BI)V", (void *)jcall_pushstr2num},
    {"lua_pushvalue", "(JI)V", (void *)jcall_pushvalue},
    {"lua_rawequal", "(JII)I", (void *)jcall_rawequal},
    {"lua_rawget", "(JI)I", (void *)jcall_rawget},
    {"lua_rawgeti", "(JII)I", (void *)jcall_rawgeti},
    {"lua_rawset", "(JI)V", (void *)jcall_rawset},
    {"lua_rawseti", "(JII)V", (void *)jcall_rawseti},
    {"lua_ref", "(JI)I", (void *)jcall_ref},
    {"lua_registryindex", "(J)I", (void *)jcall_registryindex},
    {"lua_remove", "(JI)V", (void *)jcall_remove},
    {"lua_replace", "(JI)V", (void *)jcall_replace},
    {"lua_resume", "(JII)I", (void *)jcall_resume},
    {"lua_setfenv", "(JI)I", (void *)jcall_setfenv},
    {"lua_setfield", "(JI[B)V", (void *)jcall_setfield},
    {"lua_setglobal", "(J[B)V", (void *)jcall_setglobal},
    {"lua_setmetatable", "(JI)V", (void *)jcall_setmetatable},
    {"lua_settable", "(JI)V", (void *)jcall_settable},
    {"lua_settop", "(JI)V", (void *)jcall_settop},
    {"lua_pushmetafunction", "(J[B[BLcom/naef/jnlua/JavaFunction;B)I", (void *)jcall_pushmetafunction},

    {"lua_set_negative_cache", "(J[B[B)V", (void *)jcall_set_negative_cache},
    {"lua_status", "(JI)I", (void *)jcall_status},
    {"lua_tablemove", "(JIIII)V", (void *)jcall_tablemove},
    {"lua_tablesize", "(JI)I", (void *)jcall_tablesize},
	{"lua_table_pair_init", "(J[Ljava/lang/Object;[B[Ljava/lang/Object;[B)V", (void *)jcall_table_pair_init},
    {"lua_table_pair_get", "(JII)V", (void *)jcall_table_pair_get},
    {"lua_table_pair_push", "(JII)V", (void *)jcall_table_pair_push},
    {"lua_toboolean", "(JI)I", (void *)jcall_toboolean},
    {"lua_tobytearray", "(JI)[B", (void *)jcall_tobytearray},
    {"lua_tointeger", "(JI)J", (void *)jcall_tointeger},
    {"lua_tointegerx", "(JI)Ljava/lang/Long;", (void *)jcall_tointegerx},
    {"lua_tojavafunction", "(JI)Lcom/naef/jnlua/JavaFunction;", (void *)jcall_tojavafunction},
    {"lua_tojavaobject", "(JI)Ljava/lang/Object;", (void *)jcall_tojavaobject},
    {"lua_tonumber", "(JI)D", (void *)jcall_tonumber},
    {"lua_tonumberx", "(JI)Ljava/lang/Double;", (void *)jcall_tonumberx},
    {"lua_topointer", "(JI)J", (void *)jcall_topointer},
    {"lua_tostring", "(JI)Ljava/lang/String;", (void *)jcall_tostring},
    {"lua_trace", "(I)V", (void *)jcall_trace},
    {"lua_type", "(JI)I", (void *)jcall_type},
    {"lua_unref", "(JII)V", (void *)jcall_unref},
    {"lua_version", "()Ljava/lang/String;", (void *)jcall_version},
    {"lua_where", "(JI)[B", (void *)jcall_where},
    {"lua_yield", "(JI)I", (void *)jcall_yield}};

static JNINativeMethod luadebug_native_map[] = {
    {"lua_debugfree", "()V", (void *)jcall_debugfree},
    {"lua_debugname", "()Ljava/lang/String;", (void *)jcall_debugname},
    {"lua_debugnamewhat", "()Ljava/lang/String;", (void *)jcall_debugnamewhat}};

typedef struct
{
    jclass *slot;
    const char *name;
} JniClassEntry;

typedef struct
{
    void **slot;
    jclass *owner;
    const char *name;
    const char *signature;
    char kind;
} JniMemberEntry;

static const JniClassEntry jni_classes[] =
{
    { &luastate_class, "com/naef/jnlua/LuaState" },
    { &luadebug_class, "com/naef/jnlua/LuaState$LuaDebug" },
    { &javafunction_interface, "com/naef/jnlua/JavaFunction" },
    { &luaruntimeexception_class, "com/naef/jnlua/LuaRuntimeException" },
    { &luasyntaxexception_class, "com/naef/jnlua/LuaSyntaxException" },
    { &luamemoryallocationexception_class, "com/naef/jnlua/LuaMemoryAllocationException" },
    { &luagcmetamethodexception_class, "com/naef/jnlua/LuaGcMetamethodException" },
    { &luamessagehandlerexception_class, "com/naef/jnlua/LuaMessageHandlerException" },
    { &luastacktraceelement_class, "com/naef/jnlua/LuaStackTraceElement" },
    { &luaerror_class, "com/naef/jnlua/LuaError" },
    { &nullpointerexception_class, "java/lang/NullPointerException" },
    { &illegalargumentexception_class, "java/lang/IllegalArgumentException" },
    { &illegalstateexception_class, "java/lang/IllegalStateException" },
    { &error_class, "java/lang/Error" },
    { &integer_class, "java/lang/Long" },
    { &double_class, "java/lang/Double" },
    { &inputstream_class, "java/io/InputStream" },
    { &outputstream_class, "java/io/OutputStream" },
    { &ioexception_class, "java/io/IOException" }
};

static const JniMemberEntry jni_members[] =
{
    { (void **)&luastate_id, &luastate_class, "luaState", "J", 'f' },
    { (void **)&luathread_id, &luastate_class, "luaThread", "J", 'f' },
    { (void **)&luamemorytotal_id, &luastate_class, "luaMemoryTotal", "I", 'f' },
    { (void **)&luamemoryused_id, &luastate_class, "luaMemoryUsed", "I", 'f' },
    { (void **)&yield_id, &luastate_class, "yield", "Z", 'f' },
    { (void **)&print_id, &luastate_class, "println", "(Ljava/lang/String;)V", 's' },
    { (void **)&classname_id, &luastate_class, "getCanonicalName", "(Ljava/lang/Object;)[B", 's' },

    { (void **)&luadebug_init_id, &luadebug_class, "<init>", "(JZ)V", 'm' },
    { (void **)&luadebug_field_id, &luadebug_class, "luaDebug", "J", 'f' },

    { (void **)&invoke_id, &javafunction_interface, "JNI_call", "(Lcom/naef/jnlua/LuaState;JI)I", 'm' },

    { (void **)&luaruntimeexception_id, &luaruntimeexception_class, "<init>", "(Ljava/lang/String;)V", 'm' },
    { (void **)&setluaerror_id, &luaruntimeexception_class, "setLuaError", "(Lcom/naef/jnlua/LuaError;)V", 'm' },
    { (void **)&luasyntaxexception_id, &luasyntaxexception_class, "<init>", "(Ljava/lang/String;)V", 'm' },
    { (void **)&luamemoryallocationexception_id, &luamemoryallocationexception_class, "<init>", "(Ljava/lang/String;)V", 'm' },
    { (void **)&luagcmetamethodexception_id, &luagcmetamethodexception_class, "<init>", "(Ljava/lang/String;)V", 'm' },
    { (void **)&luamessagehandlerexception_id, &luamessagehandlerexception_class, "<init>", "(Ljava/lang/String;)V", 'm' },
    { (void **)&luastacktraceelement_id, &luastacktraceelement_class, "<init>", "(Ljava/lang/String;Ljava/lang/String;I)V", 'm' },
    { (void **)&luaerror_id, &luaerror_class, "<init>", "(Ljava/lang/String;Ljava/lang/Throwable;)V", 'm' },
    { (void **)&setluastacktrace_id, &luaerror_class, "setLuaStackTrace", "([Lcom/naef/jnlua/LuaStackTraceElement;)V", 'm' },

    { (void **)&valueof_integer_id, &integer_class, "valueOf", "(J)Ljava/lang/Long;", 's' },
    { (void **)&valueof_double_id, &double_class, "valueOf", "(D)Ljava/lang/Double;", 's' },

    { (void **)&read_id, &inputstream_class, "read", "([B)I", 'm' },
    { (void **)&write_id, &outputstream_class, "write", "([BII)V", 'm' }
};

static int jni_new_boolean_bytes(JNIEnv *env, jbyteArray *slot, jbyte value)
{
    jbyteArray array = (*env)->NewByteArray(env, 1);
    if (!array)
        return 0;
    (*env)->SetByteArrayRegion(env, array, 0, 1, &value);
    *slot = (*env)->NewGlobalRef(env, array);
    (*env)->DeleteLocalRef(env, array);
    return *slot != NULL;
}

static int jni_cache_init(JNIEnv *env)
{
    size_t i;

    for (i = 0; i < sizeof(jni_classes) / sizeof(jni_classes[0]); i++)
    {
        jclass cached = referenceclass(env, jni_classes[i].name);
        if (!cached)
            return 0;
        *jni_classes[i].slot = cached;
    }

    for (i = 0; i < sizeof(jni_members) / sizeof(jni_members[0]); i++)
    {
        const JniMemberEntry *entry = &jni_members[i];
        void *member;

        if (!*entry->owner)
            return 0;
        switch (entry->kind)
        {
        case 'f':
            member = (*env)->GetFieldID(env, *entry->owner, entry->name, entry->signature);
            break;
        case 'm':
            member = (*env)->GetMethodID(env, *entry->owner, entry->name, entry->signature);
            break;
        default:
            member = (*env)->GetStaticMethodID(env, *entry->owner, entry->name, entry->signature);
            break;
        }
        if (!member)
            return 0;
        *entry->slot = member;
    }

    return jni_new_boolean_bytes(env, &boolean_true_bytes, '1') &&
           jni_new_boolean_bytes(env, &boolean_false_bytes, '0');
}

static void jni_cache_free(JNIEnv *env)
{
    size_t i;

    for (i = 0; i < sizeof(jni_classes) / sizeof(jni_classes[0]); i++)
    {
        if (*jni_classes[i].slot)
        {
            (*env)->DeleteGlobalRef(env, *jni_classes[i].slot);
            *jni_classes[i].slot = NULL;
        }
    }
    if (boolean_true_bytes)
    {
        (*env)->DeleteGlobalRef(env, boolean_true_bytes);
        boolean_true_bytes = NULL;
    }
    if (boolean_false_bytes)
    {
        (*env)->DeleteGlobalRef(env, boolean_false_bytes);
        boolean_false_bytes = NULL;
    }
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved)
{
    JNIEnv *env;

    java_vm = vm;

    env = get_jni_env();
    if (!env)
        return JNI_ERR;

    (*env)->EnsureLocalCapacity(env, 512);
    (*env)->PushLocalFrame(env, LOCALFRAME_LARGE);

    if (!jni_cache_init(env))
        goto fail;
    if ((*env)->RegisterNatives(env, luastate_class, luastate_native_map,
                                sizeof(luastate_native_map) / sizeof(luastate_native_map[0])) != 0)
        goto fail;
    if ((*env)->RegisterNatives(env, luadebug_class, luadebug_native_map,
                                sizeof(luadebug_native_map) / sizeof(luadebug_native_map[0])) != 0)
        goto fail;

    (*env)->PopLocalFrame(env, NULL);
    initialized = 1;
    return JNLUA_JNIVERSION;

fail:
    jni_cache_free(env);
    (*env)->PopLocalFrame(env, NULL);
    java_vm = NULL;
    return JNI_ERR;
}

JNIEXPORT void JNICALL JNI_OnUnload(JavaVM *vm, void *reserved)
{
    JNIEnv *env = get_jni_env();

    if (!env)
        return;

    if (luastate_class)
        (*env)->UnregisterNatives(env, luastate_class);
    if (luadebug_class)
        (*env)->UnregisterNatives(env, luadebug_class);

    jni_cache_free(env);
    initialized = 0;
    java_vm = NULL;
}

static jclass referenceclass(JNIEnv *env, const char *className)
{
    jclass clazz;

    clazz = (*env)->FindClass(env, className);
    if (!clazz)
    {
        return NULL;
    }
    return (*env)->NewGlobalRef(env, clazz);
}

static jbyteArray newbytearray(jsize length)
{
    jbyteArray array;

    array = (*thread_env)->NewByteArray(thread_env, length);
    if (!check(array != NULL, luamemoryallocationexception_class, "JNI error: NewByteArray() failed"))
    {
        return NULL;
    }
    return array;
}

static const char *getstringchars(jstring string)
{
    const char *utf;

    if (!checknotnull(string))
    {
        return NULL;
    }
    utf = (*thread_env)->GetStringUTFChars(thread_env, string, NULL);
    if (!check(utf != NULL, luamemoryallocationexception_class, "JNI error: GetStringUTFChars() failed"))
    {
        return NULL;
    }
    return utf;
}

static void releasestringchars(jstring string, const char *chars)
{
    (*thread_env)->ReleaseStringUTFChars(thread_env, string, chars);
}

static lua_State *getluastate(jobject javastate)
{
    luastate_obj = javastate;
    return (lua_State *)(uintptr_t)(*thread_env)->GetLongField(thread_env, javastate, luastate_id);
}

static void setluastate(jobject javastate, lua_State *L)
{
    (*thread_env)->SetLongField(thread_env, javastate, luastate_id, (jlong)(uintptr_t)L);
}

static void setluathread(jobject javastate, lua_State *L)
{
    (*thread_env)->SetLongField(thread_env, javastate, luathread_id, (jlong)(uintptr_t)L);
}

static void getluamemory(jint *total, jint *used)
{
    *total = (*thread_env)->GetIntField(thread_env, luastate_obj, luamemorytotal_id);
    *used = (*thread_env)->GetIntField(thread_env, luastate_obj, luamemoryused_id);
}

static void setluamemoryused(jint used)
{
    (*thread_env)->SetIntField(thread_env, luastate_obj, luamemoryused_id, used);
}

static int getyield(jobject javastate)
{
    return (int)(*thread_env)->GetBooleanField(thread_env, javastate, yield_id);
}

static void setyield(jobject javastate, int yield)
{
    (*thread_env)->SetBooleanField(thread_env, javastate, yield_id, (jboolean)yield);
}

static int validindex(lua_State *L, int index)
{
    int top;

    top = lua_gettop(L);
    if (index <= 0)
    {
        if (index > LUA_REGISTRYINDEX)
        {
            index = top + index + 1;
        }
        else
        {
            switch (index)
            {
            case LUA_REGISTRYINDEX:
            case LUA_ENVIRONINDEX:
            case LUA_GLOBALSINDEX:
                return 1;
            default:
                return 0;
            }
        }
    }
    return index >= 1 && index <= top;
}

static int checkstack(lua_State *L, int space)
{
    return check(lua_checkstack(L, space), illegalstateexception_class, "stack overflow");
}

static int checkindex(lua_State *L, int index)
{
    return checkarg(validindex(L, index), "illegal index");
}

static int checkrealindex(lua_State *L, int index)
{
    int top;

    top = lua_gettop(L);
    if (index <= 0)
    {
        index = top + index + 1;
    }
    return checkarg(index >= 1 && index <= top, "illegal index");
}

static int checktype(lua_State *L, int index, int type)
{
    return checkindex(L, index) && checkarg(lua_type(L, index) == type, "illegal type");
}

static int checknil(lua_State *L, int index)
{
    const int type = lua_type(L, index);
    return checkindex(L, index) && checkarg(type != LUA_TNIL && type != LUA_TNONE, "illegal type");
}

static int checknelems(lua_State *L, int n)
{
    return checkstate(lua_gettop(L) >= n, "stack underflow");
}

static int checknotnull(void *object)
{
    return check(object != NULL, nullpointerexception_class, "null");
}

static int checkarg(int cond, const char *msg)
{
    return check(cond, illegalargumentexception_class, msg);
}

static int checkstate(int cond, const char *msg)
{
    return check(cond, illegalstateexception_class, msg);
}

static int check(int cond, jthrowable throwable_class, const char *msg)
{
    if (cond)
    {
        return 1;
    }
    (*thread_env)->ThrowNew(thread_env, throwable_class, msg);
    return 0;
}

static const char *to_string(lua_State *L, int index)
{
    if (!luaL_callmeta(L, index, "__tostring"))
    {
        switch (lua_type(L, index))
        {
        case LUA_TNUMBER:
        case LUA_TSTRING:
            lua_pushvalue(L, index);
            break;
        case LUA_TBOOLEAN:
            lua_pushstring(L, lua_toboolean(L, index) ? "true" : "false");
            break;
        case LUA_TNIL:
            lua_pushliteral(L, "nil");
            break;
        default:
            lua_pushfstring(L, "%s: %p", luaL_typename(L, index), lua_topointer(L, index));
        }
    }
    const char *string = lua_tostring(L, -1);
    lua_pop(L, 1);
    return string;
}

static jstring tostring(lua_State *L, int index)
{
    return (*thread_env)->NewStringUTF(thread_env, to_string(L, index));
}

static int gcjavaobject(lua_State *L)
{
    if (!thread_env || vm_closed(L)) return 0;
    if (!lua_isuserdata(L, 1))
    {
        if ((trace & 1) || (trace & 16))
        {
            println("[JNI] GC: Skipped (not userdata)");
        }
        return 0;
    }
    jobject *pobj = (jobject *)lua_touserdata(L, 1);
    if (!pobj || !*pobj)
    {
        if ((trace & 1) || (trace & 16))
        {
            println("[JNI] GC: Skipped (null object pointer)");
        }
        return 0;
    }
    jobject obj = *pobj;
    *pobj = NULL;
    lua_newtable(L);
    lua_setmetatable(L, -2);

    if ((trace & 9) == 1 || (trace & 16))
    {
        const char *class = NULL;
        lua_getfenv(L, 1);
        lua_getfield(L, -1, CLASS_NAME);
        if (!lua_isnil(L, -1))
            class = lua_tostring(L, -1);
        lua_pop(L, 2);
        if (!class && lua_isfunction(L, -1))
        {
            class = lua_getupvalue(L, -1, 3);
        }
        println("[JNI] GC: %s %s (GlobalRef=%p)", class ? "Class" : "JavaFunction", class ? class : "<unknown>", obj);
    }

    (*thread_env)->DeleteGlobalRef(thread_env, obj);

    if ((trace & 1) || (trace & 16))
    {
        println("[JNI] GC: GlobalRef deleted successfully: %p", obj);
    }

    return 0;
}

JNLUA_THREADLOCAL int CALL_COUNT = 0;

static int calljavafunction(lua_State *L)
{
    jobject luastate_obj_old, javastate, javafunction;
    Args *args_ptr = NULL;

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_JAVASTATE);
    lua_rawget(L, LUA_REGISTRYINDEX);
    if (!lua_isuserdata(L, -1) || !thread_env || vm_closed(L))
    {
        lua_pushliteral(L, "no Java state");
        return lua_error(L);
    }
    if ((*thread_env)->PushLocalFrame(thread_env, LOCALFRAME_HUGE) < 0) {
        (*thread_env)->ExceptionClear(thread_env);
        return luaL_error(L, "cannot allocate Java callback frame");
    }
    javastate = *(jobject *)lua_touserdata(L, -1);

    lua_pushvalue(L, lua_upvalueindex(1));
    javafunction = tojavaobject(L, -1, NULL);
    int debug = trace & 11;
    if ((debug & 8) > 0)
        debug *= 0;
    if ((debug & 1) > 0)
    {
        lua_pushvalue(L, lua_upvalueindex(3));
        TRACE_LOG("CallJavaFunction: %s", lua_tostring(L, -1));
        lua_pop(L, 1);
    }

    if (!javafunction)
    {
        lua_pop(L, 2);
        lua_pushliteral(L, "no Java function");
        (*thread_env)->PopLocalFrame(thread_env, NULL);
        return lua_error(L);
    }

    lua_pushlightuserdata(L, (void*)&REGISTRY_KEY_ARGS);
    lua_rawget(L, LUA_REGISTRYINDEX);
    if (!lua_isuserdata(L, -1))
    {
        lua_pop(L, 3);
        lua_pushliteral(L, "no args");
        (*thread_env)->PopLocalFrame(thread_env, NULL);
        return lua_error(L);
    }
    args_ptr = (Args *)lua_touserdata(L, -1);
    if (!args_ptr)
    {
        lua_pop(L, 3);
        lua_pushliteral(L, "invalid args");
        (*thread_env)->PopLocalFrame(thread_env, NULL);
        return lua_error(L);
    }
    Args args = *args_ptr;
    lua_pop(L, 3);

    luastate_obj_old = luastate_obj;
    const int n = lua_gettop(L);
    const jlong lua_ptr = (jlong)(uintptr_t)L;
    int nresults, err;

    jint array_len = (*thread_env)->GetArrayLength(thread_env, args.values);

    if (n > array_len)
    {
        luastate_obj = luastate_obj_old;
        lua_pushfstring(L, "too many arguments for a Java function: %d, max is %d", n, (int)array_len);
        (*thread_env)->PopLocalFrame(thread_env, NULL);
        return lua_error(L);
    }

	++CALL_COUNT;
    if (n == 0) {
        args.bytes_buffer[0] = 0;
    } else if (n < array_len && CALL_COUNT>=300) {
        jbyte zero_bytes[33];
		CALL_COUNT *= 0;
        memset(zero_bytes, 0, sizeof(zero_bytes));
        int clear_count = (array_len - n) < 33 ? (array_len - n) : 33;
        (*thread_env)->SetByteArrayRegion(thread_env, args.types, n, clear_count, zero_bytes);
    }

    if (n > 0) {
        build_args(L, 1, n, args_ptr, args.bytes_buffer, false);
    }

    nresults = pending() ? 0 : (*thread_env)->CallIntMethod(thread_env, javafunction, invoke_id, javastate, lua_ptr, n);
    err = handlejavaexception(L, 0);
    luastate_obj = luastate_obj_old;

    if (err)
    {
        (*thread_env)->PopLocalFrame(thread_env, NULL);
        return lua_error(L);
    }

    if (nresults == -128)
    {
        nresults = lua_gettop(L) - n;
    }
    else if (nresults == -64)
    {
        nresults = 1;

        (*thread_env)->GetByteArrayRegion(thread_env, args.types, 0, 1, args.bytes_buffer);
        if (!push_args(L, thread_env, javafunction, lua_ptr, 0, 0, args.values, args.bytes_buffer)) {
            (*thread_env)->PopLocalFrame(thread_env, NULL);
            if (handlejavaexception(L, 0)) return lua_error(L);
            return luaL_error(L, "result conversion failed");
        }
    }
    (*thread_env)->PopLocalFrame(thread_env, NULL);

    if (array_len > 32)
    {
        (*thread_env)->GetByteArrayRegion(thread_env, args.types, 32, 1, args.bytes_buffer);
    }
    else
    {
        args.bytes_buffer[0] = 0;
    }

    if (args.bytes_buffer[0])
    {
        if (nresults < 0 || nresults > lua_gettop(L))
        {
            lua_pushliteral(L, "illegal return count");
            return lua_error(L);
        }
        if (L == getluastate(javastate))
        {
            lua_pushliteral(L, "not in a thread");
            return lua_error(L);
        }
        return lua_yield(L, nresults);
    }
    return nresults;
}

static int messagehandler(lua_State *L)
{
    int level, count;
    lua_Debug ar;
    jobjectArray luastacktrace;
    jstring name, source;
    jobject luastacktraceelement;
    jobject luaerror;
    jstring message;

    level = 1;
    count = 0;
    while (lua_getstack(L, level, &ar))
    {
        lua_getinfo(L, "nSl", &ar);
        if (isrelevant(&ar))
        {
            count++;
        }
        level++;
    }
    (*thread_env)->PushLocalFrame(thread_env, LOCALFRAME_MEDIUM);

    luastacktrace = (*thread_env)->NewObjectArray(thread_env, count, luastacktraceelement_class, NULL);
    if (!luastacktrace)
    {
        goto END;
    }
    level = 1;
    count = 0;
    while (lua_getstack(L, level, &ar))
    {
        lua_getinfo(L, "nSl", &ar);
        if (isrelevant(&ar))
        {
            name = ar.name ? (*thread_env)->NewStringUTF(thread_env, ar.name) : NULL;
            source = ar.source ? (*thread_env)->NewStringUTF(thread_env, ar.source) : NULL;
            luastacktraceelement = (*thread_env)->NewObject(thread_env, luastacktraceelement_class, luastacktraceelement_id, name, source, ar.currentline);
            if (!luastacktraceelement)
            {
                goto END;
            }
            (*thread_env)->SetObjectArrayElement(thread_env, luastacktrace, count, luastacktraceelement);
            if ((*thread_env)->ExceptionCheck(thread_env))
            {
                goto END;
            }
            count++;
        }
        level++;
    }

    luaerror = tojavaobject(L, -1, luaerror_class);
    if (!luaerror)
    {
        message = tostring(L, -1);
        if (!(luaerror = (*thread_env)->NewObject(thread_env, luaerror_class, luaerror_id, message, NULL)))
        {
            goto END;
        }
    }
    (*thread_env)->CallVoidMethod(thread_env, luaerror, setluastacktrace_id, luastacktrace);
    handlejavaexception(L, 3);

    pushjavaobject(L, luaerror, "com.naef.jnlua.LuaError", 1);
END:
    (*thread_env)->PopLocalFrame(thread_env, NULL);
    return 1;
}

static int isrelevant(lua_Debug *ar)
{
    if (ar->name && strlen(ar->name) == 0)
    {
        ar->name = NULL;
    }
    if (ar->what && strcmp(ar->what, "C") == 0)
    {
        ar->source = NULL;
    }
    if (ar->source)
    {
        if (*ar->source == '=' || *ar->source == '@')
        {
            ar->source++;
        }
    }
    return ar->name || ar->source;
}

JNLUA_THREADLOCAL int throw_status;
static int throw_protected(lua_State *L)
{
    jclass class;
    jmethodID id;
    jthrowable throwable;
    jobject luaerror;

    switch (throw_status)
    {
    case LUA_ERRRUN:
        class = luaruntimeexception_class;
        id = luaruntimeexception_id;
        break;
    case LUA_ERRSYNTAX:
        class = luasyntaxexception_class;
        id = luasyntaxexception_id;
        break;
    case LUA_ERRMEM:
        class = luamemoryallocationexception_class;
        id = luamemoryallocationexception_id;
        break;
    case LUA_ERRGCMM:
        class = luagcmetamethodexception_class;
        id = luagcmetamethodexception_id;
        break;
    case LUA_ERRERR:
        class = luamessagehandlerexception_class;
        id = luamessagehandlerexception_id;
        break;
    default:
        lua_pushfstring(L, "unknown Lua status %d", throw_status);
        return lua_error(L);
    }

    throwable = (*thread_env)->NewObject(thread_env, class, id, tostring(L, 1));
    if (!throwable)
    {
        lua_pushliteral(L, "JNI error: NewObject() failed creating throwable");
        return lua_error(L);
    }

    luaerror = tojavaobject(L, 1, luaerror_class);
    if (luaerror && class == luaruntimeexception_class)
    {
        (*thread_env)->CallVoidMethod(thread_env, throwable, setluaerror_id, luaerror);
        handlejavaexception(L, 3);
    }

    if ((*thread_env)->Throw(thread_env, throwable) < 0)
    {
        lua_pushliteral(L, "JNI error: Throw() failed");
        return lua_error(L);
    }

    return 0;
}
static void throw(lua_State * L, int status)
{
    const char *message;
    const int base = lua_gettop(L) - 1;

    if (!pending() && checkstack(L, JNLUA_MINSTACK))
    {
        throw_status = status;
        lua_pushcfunction(L, throw_protected);
        lua_insert(L, -2);
        if (lua_pcall(L, 1, 0, 0) != 0 && !pending())
        {
            message = lua_tostring(L, -1);
            (*thread_env)->ThrowNew(thread_env, error_class, message ? message : "error throwing Lua exception");
        }
    }
    if (base >= 0) lua_settop(L, base);
}

static const char *readhandler(lua_State *L, void *ud, size_t *size)
{
    Stream *stream;
    int read;

    stream = (Stream *)ud;
    read = (*thread_env)->CallIntMethod(thread_env, stream->stream, read_id, stream->byte_array);
    if ((*thread_env)->ExceptionCheck(thread_env))
    {
        stream->exception = (*thread_env)->ExceptionOccurred(thread_env);
        (*thread_env)->ExceptionClear(thread_env);
        return NULL;
    }
    if (read == -1)
    {
        return NULL;
    }
    if (stream->bytes && stream->is_copy)
    {
        (*thread_env)->ReleaseByteArrayElements(thread_env, stream->byte_array, stream->bytes, JNI_ABORT);
        stream->bytes = NULL;
    }
    if (!stream->bytes)
    {
        stream->bytes = (*thread_env)->GetByteArrayElements(thread_env, stream->byte_array, &stream->is_copy);
        if (!stream->bytes)
        {
            (*thread_env)->ThrowNew(thread_env, ioexception_class, "JNI error: GetByteArrayElements() failed accessing IO buffer");
            return NULL;
        }
    }
    *size = (size_t)read;
    return (const char *)stream->bytes;
}

static int writehandler(lua_State *L, const void *data, size_t size, void *ud)
{
    Stream *stream;
    const char *p = (const char *)data;

    stream = (Stream *)ud;

    while (size > 0)
    {
        const size_t chunk = size < JNLUA_STREAM_BUFFER_SIZE ? size : JNLUA_STREAM_BUFFER_SIZE;
        if (!stream->bytes)
        {
            stream->bytes = (*thread_env)->GetByteArrayElements(thread_env, stream->byte_array, &stream->is_copy);
            if (!stream->bytes)
            {
                (*thread_env)->ThrowNew(thread_env, ioexception_class, "JNI error: GetByteArrayElements() failed accessing IO buffer");
                return 1;
            }
        }
        memcpy(stream->bytes, p, chunk);
        if (stream->is_copy)
        {
            (*thread_env)->ReleaseByteArrayElements(thread_env, stream->byte_array, stream->bytes, JNI_COMMIT);

            stream->bytes = NULL;
        }
        (*thread_env)->CallVoidMethod(thread_env, stream->stream, write_id, stream->byte_array, 0, (jint)chunk);
        if ((*thread_env)->ExceptionCheck(thread_env))
        {
            stream->exception = (*thread_env)->ExceptionOccurred(thread_env);
            (*thread_env)->ExceptionClear(thread_env);
            return 1;
        }
        p += chunk;
        size -= chunk;
    }
    return 0;
}
