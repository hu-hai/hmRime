// hmRime：librime 的 NAPI 封装
//
// 线程模型（对应设计文档 D3）：
//   - 按键/取上下文/上屏：在 JS 线程同步执行，必须快（目标 P95 ≤ 30ms）。
//   - 部署/编译词典：走 napi_async_work，在 worker 线程执行，返回 Promise。
//   - 所有 API 调用由 g_mutex 串行化，避免部署与按键并发访问 librime 内部状态。

#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "napi/native_api.h"
#include "rime_api.h"

namespace {

std::mutex g_mutex;
RimeApi* g_api = nullptr;
RimeSessionId g_session = 0;
bool g_ready = false;
std::string g_last_error;

RimeApi* Api() {
  if (g_api == nullptr) {
    g_api = rime_get_api();
  }
  return g_api;
}

napi_value MakeString(napi_env env, const std::string& value) {
  napi_value result = nullptr;
  napi_create_string_utf8(env, value.c_str(), value.size(), &result);
  return result;
}

napi_value MakeBool(napi_env env, bool value) {
  napi_value result = nullptr;
  napi_get_boolean(env, value, &result);
  return result;
}

napi_valuetype TypeOf(napi_env env, napi_value value) {
  napi_valuetype type = napi_undefined;
  napi_typeof(env, value, &type);
  return type;
}

bool GetStringArg(napi_env env, napi_value obj, const char* key, std::string* out) {
  napi_value prop = nullptr;
  if (napi_get_named_property(env, obj, key, &prop) != napi_ok) {
    return false;
  }
  if (TypeOf(env, prop) != napi_string) {
    return false;
  }
  size_t len = 0;
  if (napi_get_value_string_utf8(env, prop, nullptr, 0, &len) != napi_ok) {
    return false;
  }
  std::vector<char> buf(len + 1, '\0');
  if (napi_get_value_string_utf8(env, prop, buf.data(), buf.size(), &len) != napi_ok) {
    return false;
  }
  out->assign(buf.data(), len);
  return true;
}

bool GetNumberArg(napi_env env, napi_value value, int32_t* out) {
  if (TypeOf(env, value) != napi_number) {
    return false;
  }
  return napi_get_value_int32(env, value, out) == napi_ok;
}

std::string JsonEscape(const std::string& input) {
  std::string out;
  out.reserve(input.size() + 8);
  for (char c : input) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (static_cast<unsigned char>(c) < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned char>(c));
          out += buf;
        } else {
          out += c;
        }
    }
  }
  return out;
}

// 把 librime 的 RimeContext 转成 ArkTS 侧易用的 JSON 字符串：
// {"preedit":"zhong","cursor":5,"selectKeys":"12345",
//  "highlighted":0,"candidates":[{"text":"中","comment":"zhong"}]}
std::string ContextToJson(const RimeContext& ctx) {
  std::string json = "{";
  const char* preedit = ctx.composition.preedit != nullptr ? ctx.composition.preedit : "";
  json += "\"preedit\":\"" + JsonEscape(preedit) + "\",";
  json += "\"cursor\":" + std::to_string(ctx.composition.cursor_pos) + ",";
  const char* select_keys = ctx.menu.select_keys != nullptr ? ctx.menu.select_keys : "";
  json += "\"selectKeys\":\"" + JsonEscape(select_keys) + "\",";
  json += "\"highlighted\":" + std::to_string(ctx.menu.highlighted_candidate_index) + ",";
  json += "\"page\":" + std::to_string(ctx.menu.page_no) + ",";
  json += "\"isLastPage\":" + std::string(ctx.menu.is_last_page ? "true" : "false") + ",";
  json += "\"candidates\":[";
  for (int i = 0; i < ctx.menu.num_candidates; ++i) {
    if (i > 0) {
      json += ",";
    }
    const RimeCandidate& cand = ctx.menu.candidates[i];
    json += "{\"text\":\"" + JsonEscape(cand.text != nullptr ? cand.text : "") + "\"";
    if (cand.comment != nullptr) {
      json += ",\"comment\":\"" + JsonEscape(cand.comment) + "\"";
    }
    json += "}";
  }
  json += "]}";
  return json;
}

bool EnsureReady() {
  if (!g_ready) {
    g_last_error = "engine not initialized; call initEngine() first";
    return false;
  }
  return true;
}

// ---------------------------------------------------------------- initEngine

napi_value InitEngine(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  if (argc < 1 || TypeOf(env, args[0]) != napi_object) {
    napi_throw_type_error(env, nullptr, "initEngine(options) requires an object argument");
    return nullptr;
  }

  std::string shared_dir;
  std::string user_dir;
  std::string log_dir;
  GetStringArg(env, args[0], "sharedDataDir", &shared_dir);
  GetStringArg(env, args[0], "userDataDir", &user_dir);
  GetStringArg(env, args[0], "logDir", &log_dir);

  std::lock_guard<std::mutex> lock(g_mutex);
  RimeApi* api = Api();
  if (api == nullptr) {
    napi_throw_error(env, nullptr, "librime rime_get_api() returned null");
    return nullptr;
  }

  if (g_ready) {
    api->destroy_session(g_session);
    api->finalize();
    g_ready = false;
    g_session = 0;
  }

  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = shared_dir.c_str();
  traits.user_data_dir = user_dir.c_str();
  traits.log_dir = log_dir.empty() ? nullptr : log_dir.c_str();
  traits.distribution_name = "HmRime";
  traits.distribution_code_name = "hmrime";
  traits.distribution_version = "0.1.0";
  traits.app_name = "rime.hmrime";
  traits.min_log_level = 2;

  api->initialize(&traits);
  g_session = api->create_session();
  g_ready = g_session != 0;
  g_last_error = g_ready ? "" : "create_session() failed";
  return MakeBool(env, g_ready);
}

// ---------------------------------------------------------------- deployEngine

struct DeployContext {
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  std::string error;
};

void DeployExecute(napi_env /*env*/, void* data) {
  auto* ctx = static_cast<DeployContext*>(data);
  std::lock_guard<std::mutex> lock(g_mutex);
  RimeApi* api = Api();
  if (api == nullptr) {
    ctx->error = "librime unavailable";
    return;
  }
  if (!api->start_maintenance(/*full_check=*/1)) {
    ctx->error = "start_maintenance() failed";
    return;
  }
  api->join_maintenance_thread();
  // 部署完成后必须重新 initialize，才会加载新编译的方案
  api->finalize();
  RIME_STRUCT(RimeTraits, traits);
  traits.distribution_name = "HmRime";
  traits.distribution_code_name = "hmrime";
  traits.distribution_version = "0.1.0";
  traits.app_name = "rime.hmrime";
  traits.min_log_level = 2;
  api->initialize(&traits);
  g_session = api->create_session();
  g_ready = g_session != 0;
  if (!g_ready) {
    ctx->error = "create_session() failed after deploy";
  }
}

void DeployComplete(napi_env env, napi_status status, void* data) {
  auto* ctx = static_cast<DeployContext*>(data);
  if (status != napi_ok) {
    ctx->error = "deploy cancelled";
  }
  if (!ctx->error.empty()) {
    napi_value message = MakeString(env, ctx->error);
    napi_reject_deferred(env, ctx->deferred, message);
  } else {
    napi_value result = MakeBool(env, true);
    napi_resolve_deferred(env, ctx->deferred, result);
  }
  napi_delete_async_work(env, ctx->work);
  delete ctx;
}

napi_value DeployEngine(napi_env env, napi_callback_info /*info*/) {
  napi_value promise = nullptr;
  auto* ctx = new DeployContext();
  napi_value resource_name = MakeString(env, "hmrimeDeploy");
  napi_create_promise(env, &ctx->deferred, &promise);
  napi_create_async_work(env, nullptr, resource_name, DeployExecute, DeployComplete, ctx, &ctx->work);
  napi_queue_async_work(env, ctx->work);
  return promise;
}

// ---------------------------------------------------------------- processKey

napi_value ProcessKey(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  int32_t keycode = 0;
  int32_t mask = 0;
  if (argc < 2 || !GetNumberArg(env, args[0], &keycode) || !GetNumberArg(env, args[1], &mask)) {
    napi_throw_type_error(env, nullptr, "processKey(keycode, mask) requires two numbers");
    return nullptr;
  }

  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  return MakeBool(env, Api()->process_key(g_session, keycode, mask) != 0);
}

// ---------------------------------------------------------------- getContext

napi_value GetContext(napi_env env, napi_callback_info /*info*/) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeString(env, "{}");
  }
  RimeApi* api = Api();
  RIME_STRUCT(RimeContext, ctx);
  if (!api->get_context(g_session, &ctx)) {
    return MakeString(env, "{}");
  }
  std::string json = ContextToJson(ctx);
  api->free_context(&ctx);
  return MakeString(env, json);
}

// ---------------------------------------------------------------- getCommit

napi_value GetCommit(napi_env env, napi_callback_info /*info*/) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeString(env, "");
  }
  RimeApi* api = Api();
  RIME_STRUCT(RimeCommit, commit);
  std::string text;
  if (api->get_commit(g_session, &commit) && commit.text != nullptr) {
    text = commit.text;
    api->free_commit(&commit);
  }
  return MakeString(env, text);
}

// ---------------------------------------------------------------- selectCandidate

napi_value SelectCandidate(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  int32_t index = -1;
  if (argc < 1 || !GetNumberArg(env, args[0], &index)) {
    napi_throw_type_error(env, nullptr, "selectCandidate(index) requires a number");
    return nullptr;
  }

  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  return MakeBool(env, Api()->select_candidate(g_session, static_cast<size_t>(index)) != 0);
}

// ---------------------------------------------------------------- 其他小工具

napi_value ClearComposition(napi_env env, napi_callback_info /*info*/) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  Api()->clear_composition(g_session);
  return MakeBool(env, true);
}

napi_value NativePing(napi_env env, napi_callback_info /*info*/) {
  return MakeString(env, "pong");
}

napi_value RimeVersion(napi_env env, napi_callback_info /*info*/) {
  RimeApi* api = Api();
  if (api == nullptr || api->get_version == nullptr) {
    return MakeString(env, "unknown");
  }
  return MakeString(env, api->get_version());
}

napi_value LastError(napi_env env, napi_callback_info /*info*/) {
  std::lock_guard<std::mutex> lock(g_mutex);
  return MakeString(env, g_last_error);
}

}  // namespace

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
    {"nativePing", nullptr, NativePing, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"rimeVersion", nullptr, RimeVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"initEngine", nullptr, InitEngine, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"deployEngine", nullptr, DeployEngine, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"processKey", nullptr, ProcessKey, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getContext", nullptr, GetContext, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getCommit", nullptr, GetCommit, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"selectCandidate", nullptr, SelectCandidate, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"clearComposition", nullptr, ClearComposition, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"lastError", nullptr, LastError, nullptr, nullptr, nullptr, napi_default, nullptr},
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
  .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterHmRimeModule(void) {
  napi_module_register(&g_module);
}