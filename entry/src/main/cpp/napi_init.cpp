#include <string>

#include "napi/native_api.h"
#include "rime_api.h"

namespace {

napi_value MakeString(napi_env env, const std::string& value) {
  napi_value result = nullptr;
  napi_create_string_utf8(env, value.c_str(), value.size(), &result);
  return result;
}

// 证明 librime 静态库真的被链接进了本模块：调用它的 C API。
napi_value RimeVersion(napi_env env, napi_callback_info /*info*/) {
  RimeApi* api = rime_get_api();
  if (api == nullptr || api->get_version == nullptr) {
    return MakeString(env, "unknown");
  }
  return MakeString(env, api->get_version());
}

// 一个纯本地函数，用来区分“NAPI 通了”和“librime 链接通了”。
napi_value NativePing(napi_env env, napi_callback_info /*info*/) {
  return MakeString(env, "pong");
}

}  // namespace

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    { "rimeVersion", nullptr, RimeVersion, nullptr, nullptr, nullptr, napi_default, nullptr },
    { "nativePing", nullptr, NativePing, nullptr, nullptr, nullptr, napi_default, nullptr },
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}

static napi_module g_module = {
  .nm_version = 1,
  .nm_flags = 0,
  .nm_filename = nullptr,
  .nm_register_func = Init,
  .nm_modname = "hmrime",
  .nm_priv = nullptr,
  .reserved = { 0 },
};

extern "C" __attribute__((constructor)) void RegisterHmRimeModule(void) {
  napi_module_register(&g_module);
}