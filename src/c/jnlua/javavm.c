#include <stdlib.h>
#include <string.h>
#include <jni.h>
#include <lauxlib.h>
#ifdef LUA_WIN
#include <stddef.h>
#pragma warning(disable : 4996)
#endif
#ifdef LUA_USE_POSIX
#include <stdint.h>
#endif
#include "javavm.h"

#define JAVAVM_METATABLE "javavm.metatable"
#define JAVAVM_VM "javavm.vm"
#define JAVAVM_MAXOPTIONS 128
#define JAVAVM_JNIVERSION JNI_VERSION_1_8

JavaVM *java_vm = NULL;

typedef struct vm_rec
{
	JavaVM *vm;
	jobject luastate;
	int num_options;
	JavaVMOption options[JAVAVM_MAXOPTIONS];
} vm_rec;

static jclass luastate_class = NULL;
static jclass library_class = NULL;
static jobject java_library = NULL;
static jmethodID init_id = NULL;
static jmethodID openlib_id = NULL;
static jmethodID close_id = NULL;
static jmethodID trace_id = NULL;

static void clearRefs(JNIEnv *env);
static void set_trace(lua_State *L, JNIEnv *env, jobject luastate_obj);
static char *strdup1(const char *src);
static int stopping;

static char *take_error(JNIEnv *env)
{
	jthrowable throwable = (*env)->ExceptionOccurred(env);
	if (!throwable) return NULL;
	(*env)->ExceptionClear(env);
	char *detail = NULL;
	jclass cls = (*env)->GetObjectClass(env, throwable);
	if (cls) {
		jmethodID id = (*env)->GetMethodID(env, cls, "toString", "()Ljava/lang/String;");
		if (id) {
			jstring text = (*env)->CallObjectMethod(env, throwable, id);
			if (!(*env)->ExceptionCheck(env) && text) {
				const char *chars = (*env)->GetStringUTFChars(env, text, NULL);
				if (chars) {
					detail = strdup1(chars);
					(*env)->ReleaseStringUTFChars(env, text, chars);
				}
				(*env)->DeleteLocalRef(env, text);
			}
		}
		if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
		id = (*env)->GetMethodID(env, cls, "printStackTrace", "()V");
		if (id) (*env)->CallVoidMethod(env, throwable, id);
		(*env)->DeleteLocalRef(env, cls);
	}
	if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
	(*env)->DeleteLocalRef(env, throwable);
	return detail;
}

static int raise_vm_error(lua_State *L, const char *message, char *detail)
{
	if (!detail) return luaL_error(L, "%s", message);
	lua_pushstring(L, detail);
	free(detail);
	return luaL_error(L, "%s (%s)", message, lua_tostring(L, -1));
}

static void free_options(vm_rec *vm)
{
	while (vm->num_options > 0) {
		JavaVMOption *option = &vm->options[--vm->num_options];
		free(option->optionString);
		option->optionString = NULL;
	}
}

static int stop_vm(lua_State *L, vm_rec *vm, JNIEnv *env, jobject local,
                   int frame, const char *failure, int gc)
{
	stopping = 1;
	java_vm = NULL;
	char *detail = failure ? take_error(env) : NULL;
	jobject state = vm->luastate ? vm->luastate : local;
	if (state && close_id) {
		(*env)->CallVoidMethod(env, state, close_id);
		if ((*env)->ExceptionCheck(env)) {
			if (failure) (*env)->ExceptionClear(env);
			else {
				failure = "error closing LuaState";
				detail = take_error(env);
			}
		}
	}
	if (vm->luastate) (*env)->DeleteGlobalRef(env, vm->luastate);
	vm->luastate = NULL;
	clearRefs(env);
	init_id = openlib_id = close_id = trace_id = NULL;
	if (frame) (*env)->PopLocalFrame(env, NULL);

	lua_pushliteral(L, JNLUA_VM_CLOSED);
	lua_pushboolean(L, 1);
	lua_rawset(L, LUA_REGISTRYINDEX);
	lua_pushliteral(L, JAVAVM_VM);
	lua_pushnil(L);
	lua_rawset(L, LUA_REGISTRYINDEX);
	jint rc = (*vm->vm)->DestroyJavaVM(vm->vm);
	vm->vm = NULL;
	free_options(vm);
	if (gc) { free(detail); return 0; }
	if (failure) return raise_vm_error(L, failure, detail);
	if (rc != JNI_OK) return luaL_error(L, "error destroying Java VM: %d", rc);
	return 0;
}

static int release_vm(lua_State *L, int gc)
{
	vm_rec *vm = luaL_checkudata(L, 1, JAVAVM_METATABLE);
	JNIEnv *env;
	if (!vm->vm) { free_options(vm); return 0; }
	if (stopping) return gc ? 0 : luaL_error(L, "VM already stopping");
	if ((*vm->vm)->GetEnv(vm->vm, (void **)&env, JAVAVM_JNIVERSION) != JNI_OK)
		return gc ? 0 : luaL_error(L, "invalid thread");
	return stop_vm(L, vm, env, NULL, 0, NULL, gc);
}

static int gc_vm(lua_State *L) { return release_vm(L, 1); }

static int tostring_vm(lua_State *L)
{
	vm_rec *vm;
	int i;

	vm = luaL_checkudata(L, 1, JAVAVM_METATABLE);
	lua_pushfstring(L, "Java VM (%p)", vm->vm);
	luaL_checkstack(L, vm->num_options, NULL);
	for (i = 0; i < vm->num_options; i++)
	{
		lua_pushfstring(L, "\n\t%s", vm->options[i].optionString);
	}
	lua_concat(L, vm->num_options + 1);
	return 1;
}

static char *strdup1(const char *src)
{
	size_t len = strlen(src) + 1;
	char *s = malloc(len);
	if (s == NULL)
		return NULL;
	return (char *)memcpy(s, src, len);
}

static int trace_on = 0;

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

static void set_trace(lua_State *L, JNIEnv *env, jobject luastate_obj)
{
	if (!trace_id || !luastate_obj || !env)
		return;
	(*env)->CallIntMethod(env, luastate_obj, trace_id, trace_on);
}

static void clearRefs(JNIEnv *env) {
	if (!env) {
		return;
	}
	if (luastate_class) {
		(*env)->DeleteGlobalRef(env, luastate_class);
		luastate_class = NULL;
	}
	if (library_class) {
		(*env)->DeleteGlobalRef(env, library_class);
		library_class = NULL;
	}
	if (java_library) {
		(*env)->DeleteGlobalRef(env, java_library);
		java_library = NULL;
	}
}

static int create_vm(lua_State *L)
{
	vm_rec *vm;
	JNIEnv *env;
	jobject luastate_obj = NULL;
	jobject library;
	JavaVM *created = NULL;
	const char *failure;
	int frame = 0;
	const int count = lua_gettop(L);
	jfieldID java_id;
	int i;
	const char *option;
	JavaVMInitArgs vm_args;
	int res;

	if (count > JAVAVM_MAXOPTIONS)
		return luaL_error(L, "%d options limit, got %d", JAVAVM_MAXOPTIONS, count);
	for (i = 1; i <= count; i++) {
		option = luaL_checkstring(L, i);
		if (!strcmp(option, "vfprintf") || !strcmp(option, "exit") || !strcmp(option, "abort"))
			return luaL_error(L, "unsupported option '%s'", option);
	}
	if (stopping) return luaL_error(L, "VM already stopped");
	lua_getfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);
	if (java_vm || !lua_isnil(L, -1))
	{
		return luaL_error(L, "VM already created");
	}
	lua_pop(L, 1);

	vm = lua_newuserdata(L, sizeof(vm_rec));
	memset(vm, 0, sizeof(vm_rec));
	luaL_getmetatable(L, JAVAVM_METATABLE);
	lua_setmetatable(L, -2);
	const int vm_index = lua_gettop(L);
	lua_pushliteral(L, JNLUA_VM_CLOSED);
	lua_pushboolean(L, 0);
	lua_rawset(L, LUA_REGISTRYINDEX);
	for (i = 1; i <= count; i++)
	{
		option = lua_tostring(L, i);
		vm->options[i - 1].optionString = strdup1(option);
		if (!vm->options[i - 1].optionString)
		{
			free_options(vm);
			return luaL_error(L, "out of memory");
		}
		vm->num_options++;
	}

	vm_args.version = JAVAVM_JNIVERSION;
	vm_args.options = vm->options;
	vm_args.nOptions = vm->num_options;
	vm_args.ignoreUnrecognized = JNI_TRUE;
	res = JNI_CreateJavaVM(&created, (void **)&env, &vm_args);
	if (res != JNI_OK)
	{
		free_options(vm);
		return luaL_error(L, "error creating Java VM: %d (%s)", res,
			res == JNI_ERR ? "JNI_ERR" :
			res == JNI_EDETACHED ? "JNI_EDETACHED" :
			res == JNI_EVERSION ? "JNI_EVERSION" : "Unknown error");
	}

	vm->vm = created;
	failure = "Failed to ensure local capacity";
	if ((*env)->EnsureLocalCapacity(env, 512) < 0) goto rollback;
	failure = "Failed to push local frame";
	if ((*env)->PushLocalFrame(env, 128) < 0) goto rollback;
	frame = 1;
	failure = "LuaState not found";
	if (!(luastate_class = referenceclass(env, "com/naef/jnlua/LuaState"))
		|| !(init_id  = (*env)->GetMethodID(env, luastate_class, "<init>", "(JI)V"))
		|| !(close_id = (*env)->GetMethodID(env, luastate_class, "close", "()V")))
		goto rollback;
	failure = "Java module not found";
	if (!(library_class = referenceclass(env, "com/naef/jnlua/LuaState$Library"))
		|| !(openlib_id = (*env)->GetMethodID(env, luastate_class, "openLib", "(Lcom/naef/jnlua/LuaState$Library;)V"))
		|| !(java_id = (*env)->GetStaticFieldID(env, library_class, "JAVA", "Lcom/naef/jnlua/LuaState$Library;"))
		|| !(library = (*env)->GetStaticObjectField(env, library_class, java_id))
		|| !(java_library = (*env)->NewGlobalRef(env, library)))
		goto rollback;

	failure = "error creating LuaState";
	luastate_obj = (*env)->NewObject(env, luastate_class, init_id, (jlong)(uintptr_t)L, (jint)0);
	if ((*env)->ExceptionCheck(env) || !luastate_obj) {
		luastate_obj = NULL;
		goto rollback;
	}
	failure = "error initializing trace";
	trace_id = (*env)->GetMethodID(env, luastate_class, "trace", "(I)I");
	if (!trace_id) goto rollback;
	if (trace_on > 0) set_trace(L, env, luastate_obj);
	if ((*env)->ExceptionCheck(env)) goto rollback;
	failure = "error loading Java module";
	(*env)->CallVoidMethod(env, luastate_obj, openlib_id, java_library);
	if ((*env)->ExceptionCheck(env)) goto rollback;
	failure = "error creating global reference for LuaState";
	vm->luastate = (*env)->NewGlobalRef(env, luastate_obj);
	if (!vm->luastate) goto rollback;
	(*env)->PopLocalFrame(env, NULL);
	lua_settop(L, vm_index);
	lua_pushvalue(L, -1);
	lua_setfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);
	java_vm = created;
	return 1;

rollback:
	return stop_vm(L, vm, env, luastate_obj, frame, failure, 0);
}

static int attach_vm(lua_State *L)
{
	JNIEnv *local_env;
	int needs_detach = 0;

	if (!java_vm)
	{
		return luaL_error(L, "Java VM has not been created");
	}

	if (!luastate_class || !init_id || !openlib_id || !java_library)
	{
		return luaL_error(L, "Java VM classes not initialized. Call create() first.");
	}

	lua_getfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);
	if (!lua_isnil(L, -1))
	{
		lua_pop(L, 1);
		return luaL_error(L, "VM already attached");
	}
	lua_pop(L, 1);

	const int envStat = (*java_vm)->GetEnv(java_vm, (void **)&local_env, JAVAVM_JNIVERSION);
	if (envStat == JNI_EDETACHED)
	{
		if ((*java_vm)->AttachCurrentThread(java_vm, (void **)&local_env, NULL) != 0)
		{
			return luaL_error(L, "Failed to AttachCurrentThread");
		}
		needs_detach = 1;
	}
	else if (envStat != JNI_OK)
	{
		return luaL_error(L, "Failed to GetEnv: %d", envStat);
	}

	jobject luastate_local = (*local_env)->NewObject(local_env, luastate_class, init_id, (jlong)(uintptr_t)L, (jint)0);
	if (!luastate_local)
	{
		char *detail = take_error(local_env);

		if (needs_detach)
			(*java_vm)->DetachCurrentThread(java_vm);
		return raise_vm_error(L, "error creating LuaState", detail);
	}

	(*local_env)->CallVoidMethod(local_env, luastate_local, openlib_id, java_library);
	if ((*local_env)->ExceptionCheck(local_env))
	{
		char *detail = take_error(local_env);
		(*local_env)->DeleteLocalRef(local_env, luastate_local);
		if (needs_detach)
			(*java_vm)->DetachCurrentThread(java_vm);
		return raise_vm_error(L, "error loading Java module", detail);
	}

	jobject *user_data = (jobject *)lua_newuserdata(L, sizeof(jobject));
	*user_data = (*local_env)->NewGlobalRef(local_env, luastate_local);

	(*local_env)->DeleteLocalRef(local_env, luastate_local);

	lua_setfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);

	if (needs_detach)
		(*java_vm)->DetachCurrentThread(java_vm);
	return 1;
}

static int detach_vm(lua_State *L)
{
	JNIEnv *env;
	int envStat;
	int needs_detach = 0;

	if (!java_vm)
	{
		return luaL_error(L, "Java VM has not been created");
	}

	envStat = (*java_vm)->GetEnv(java_vm, (void **)&env, JAVAVM_JNIVERSION);

	if (envStat == JNI_EDETACHED)
	{
		if ((*java_vm)->AttachCurrentThread(java_vm, (void **)&env, NULL) != 0)
		{
			return luaL_error(L, "Failed to AttachCurrentThread");
		}
		needs_detach = 1;
	}
	else if (envStat != JNI_OK)
	{
		return luaL_error(L, "Failed to GetEnv: %d", envStat);
	}

	lua_getfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);
	if (lua_isnil(L, -1))
	{
		lua_pop(L, 1);
		if (needs_detach)
			(*java_vm)->DetachCurrentThread(java_vm);
		return luaL_error(L, "VM already detached");
	}

	jobject luastate = *(jobject *)lua_touserdata(L, -1);
	lua_pop(L, 1);

	if (close_id) {
		(*env)->CallVoidMethod(env, luastate, close_id);
	}
	(*env)->DeleteGlobalRef(env, luastate);

	lua_pushnil(L);
	lua_setfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);

	if (needs_detach)
		(*java_vm)->DetachCurrentThread(java_vm);
	return 1;
}

static int destroy_vm(lua_State *L)
{
	lua_settop(L, 0);
	lua_getfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);
	if (lua_isnil(L, -1))
	{
		lua_pushboolean(L, 0);
		return 1;
	}
	release_vm(L, 0);

	lua_pushboolean(L, 1);
	return 1;
}

static int get_vm(lua_State *L)
{
	lua_getfield(L, LUA_REGISTRYINDEX, JAVAVM_VM);
	return 1;
}

static int trace(lua_State *L)
{
	if (!lua_isnumber(L, -1))
	{
		lua_pushinteger(L, trace_on);
		return 1;
	}
	trace_on = lua_tointeger(L, -1);

	lua_pushinteger(L, trace_on);
	return 1;
}

static const luaL_Reg functions[] = {
	{"trace", trace},
	{"create", create_vm},
	{"destroy", destroy_vm},
	{"attach", attach_vm},
	{"detach", detach_vm},
	{"get", get_vm},
	{NULL, NULL}};

LUALIB_API int luaopen_javavm(lua_State *L)
{
	luaL_register(L, lua_tostring(L, -1), functions);

	luaL_newmetatable(L, JAVAVM_METATABLE);
	lua_pushcfunction(L, gc_vm);
	lua_setfield(L, -2, "__gc");
	lua_pushcfunction(L, tostring_vm);
	lua_setfield(L, -2, "__tostring");
	lua_pop(L, 1);

	return 1;
}
