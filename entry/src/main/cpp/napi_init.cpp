// hmRime：librime 的 NAPI 封装
//
// 线程模型（对应设计文档 D3）：
//   - 按键/取上下文/上屏：在 JS 线程同步执行，必须快（目标 P95 ≤ 30ms）。
//   - 部署/编译词典：走 napi_async_work，在 worker 线程执行，返回 Promise。
//   - 所有 API 调用由 g_mutex 串行化，避免部署与按键并发访问 librime 内部状态。

#include <cstring>
#include <unistd.h>
#include <mutex>
#include <string>
#include <vector>

#include "napi/native_api.h"
#include "rime_api.h"
#include <opencc/Config.hpp>
#include <opencc/Converter.hpp>
#include <opencc/Exception.hpp>

// 用户词典导入导出：直接复用官方 rime_dict_manager 的实现（UserDictManager），
// 这样导出的文本与桌面版 `rime_dict_manager -e` 完全同格式，可跨平台互导。
#include <rime/deployer.h>
#include <rime/registry.h>
#include <rime/setup.h>
#include <rime/module.h>
#include <rime/service.h>
#include <rime/dict/level_db.h>
#include <rime/dict/user_db.h>
#include <rime/lever/user_dict_manager.h>

namespace {

std::mutex g_mutex;
RimeApi* g_api = nullptr;
RimeSessionId g_session = 0;
bool g_ready = false;
std::string g_last_error;

// 初始化参数必须留到部署完成后复用：librime 的 start_maintenance 会 finalize 引擎，
// 部署结束后重新 initialize 时若不带 shared/user/log 目录，会退回到默认路径导致“方案未加载”。
std::string g_shared_dir;
std::string g_user_dir;
std::string g_log_dir;
// 上次部署失败的真实原因（部署在 worker 线程里跑，JS 只拿到 false，原因从这里取）
std::string g_deploy_error;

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
  // 组合串元信息（面板高亮分段/光标点击用）；cursor 字段保留兼容
  json += "\"length\":" + std::to_string(ctx.composition.length) + ",";
  json += "\"selStart\":" + std::to_string(ctx.composition.sel_start) + ",";
  json += "\"selEnd\":" + std::to_string(ctx.composition.sel_end) + ",";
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

// 统一的 traits 构造：所有 initialize 调用都必须走这里，避免路径丢失。
void FillTraits(RimeTraits* traits) {
  traits->shared_data_dir = g_shared_dir.c_str();
  traits->user_data_dir = g_user_dir.c_str();
  traits->log_dir = g_log_dir.empty() ? nullptr : g_log_dir.c_str();
  traits->distribution_name = "HmRime";
  traits->distribution_code_name = "hmrime";
  traits->distribution_version = "0.1.0";
  traits->app_name = "rime.hmrime";
  traits->min_log_level = 0;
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

  g_shared_dir = shared_dir;
  g_user_dir = user_dir;
  g_log_dir = log_dir;

  RIME_STRUCT(RimeTraits, traits);
  FillTraits(&traits);

  api->setup(&traits);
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

// 同步跑一遍 RIME 的部署任务链，返回**真实**结果。
//
// 不能再用 start_maintenance() + join_maintenance_thread()：那条路只回答「维护线程起没起」，
// 任务自己的 false 被 Deployer 吞进一行日志（"3 tasks ran: 2 success, 1 failure"），
// 于是 workspace_update 报 "schema list not defined" 也照样被当成部署成功。
// 真机 2026-12-11 卸载重装后首次部署就是这种假成功：deployEngine=true 145ms，
// build/default.yaml 没编出来，打字没反应，第二次点输入框（新进程）才自愈。
static bool RunDeployTasks() {
  rime::Deployer& deployer = rime::Service::instance().deployer();
  // 与 RimeDeployWorkspace() 完全一致的任务顺序（librime 的 && 短路语义保持不变）
  return deployer.RunTask("installation_update") &&
         deployer.RunTask("workspace_update") &&
         deployer.RunTask("user_dict_upgrade") &&
         deployer.RunTask("cleanup_trash");
}

void DeployExecute(napi_env /*env*/, void* data) {
  auto* ctx = static_cast<DeployContext*>(data);
  std::lock_guard<std::mutex> lock(g_mutex);
  RimeApi* api = Api();
  if (api == nullptr) {
    ctx->error = "librime unavailable";
    g_deploy_error = ctx->error;
    return;
  }
  g_deploy_error.clear();
  RIME_STRUCT(RimeTraits, traits);
  FillTraits(&traits);
  // 部署前先复位一次：Config 组件按 resource id 缓存 weak<ConfigData>，
  // 进程里若已经因为「build/default.yaml 还不存在」读过一次 default，
  // 那份**空** Config 会被存活对象顶住不再失效，部署写盘后再读仍旧是空的
  // ——这正是首次安装报 "schema list not defined" 的现场。
  // Registry::Clear() 会把组件（连同缓存）一起丢掉，所以每次尝试前都清一遍。
  api->finalize();
  api->setup(&traits);
  bool ok = false;
  for (int attempt = 0; attempt < 2 && !ok; ++attempt) {
    if (attempt > 0) {
      api->finalize();
      api->setup(&traits);
    }
    // deployer_initialize = SetupDeployer + LoadModules(kDeployerModules)，
    // 也就是把 workspace_update / user_dict_upgrade 这些任务组件注册进来。
    api->deployer_initialize(&traits);
    rime::Service::instance().deployer().RunTask("clean_old_log_files");
    ok = RunDeployTasks();
    if (!ok) {
      g_deploy_error = attempt == 0 ? "部署任务未全部成功（第一次）" : "部署任务未全部成功（重试后仍失败）";
    }
  }
  // 无论成败都要重新初始化：失败时也要有 session，面板才能把错误与「重试」显示出来。
  // traits 必须与原初始化一致，否则 lua/资源路径会换一份。
  api->finalize();
  api->setup(&traits);
  api->initialize(&traits);
  g_session = api->create_session();
  g_ready = g_session != 0;
  if (!ok) {
    ctx->error = g_deploy_error;
  }
  if (!g_ready) {
    ctx->error = "create_session() failed after deploy";
    g_deploy_error = ctx->error;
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

napi_value DeployLastError(napi_env env, napi_callback_info /*info*/) {
  napi_value out = nullptr;
  napi_create_string_utf8(env, g_deploy_error.c_str(), NAPI_AUTO_LENGTH, &out);
  return out;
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

// ---------------------------------------------------------------- getOption

napi_value GetOption(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  std::string name;
  if (argc < 1 || TypeOf(env, args[0]) != napi_string) {
    napi_throw_type_error(env, nullptr, "getOption(name) requires a string");
    return nullptr;
  }
  size_t len = 0;
  napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
  std::vector<char> buf(len + 1, '\0');
  napi_get_value_string_utf8(env, args[0], buf.data(), buf.size(), &len);
  name.assign(buf.data(), len);

  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  return MakeBool(env, Api()->get_option(g_session, name.c_str()) != 0);
}

// ---------------------------------------------------------------- setOption

napi_value SetOption(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  if (argc < 2 || TypeOf(env, args[0]) != napi_string) {
    napi_throw_type_error(env, nullptr, "setOption(name, value) requires a string and a boolean");
    return nullptr;
  }
  size_t len = 0;
  napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
  std::vector<char> buf(len + 1, '\0');
  napi_get_value_string_utf8(env, args[0], buf.data(), buf.size(), &len);
  std::string name(buf.data(), len);

  bool value = false;
  napi_valuetype vt = TypeOf(env, args[1]);
  if (vt == napi_boolean) {
    napi_get_value_bool(env, args[1], &value);
  } else if (vt == napi_number) {
    int32_t num = 0;
    napi_get_value_int32(env, args[1], &num);
    value = num != 0;
  }

  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  Api()->set_option(g_session, name.c_str(), value ? 1 : 0);
  return MakeBool(env, true);
}

// ---------------------------------------------------------------- processKey

// 切换输入方案：schemaId 为空表示回到默认方案（luna_pinyin）
napi_value SelectSchema(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  std::string schema;
  if (argc >= 1 && TypeOf(env, args[0]) == napi_string) {
    size_t len = 0;
    napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
    std::vector<char> buf(len + 1, '\0');
    napi_get_value_string_utf8(env, args[0], buf.data(), buf.size(), &len);
    schema.assign(buf.data(), len);
  }

  std::lock_guard<std::mutex> lock(g_mutex);
  if (!g_ready || g_session == 0) {
    g_last_error = "engine not ready";
    return MakeBool(env, false);
  }
  const char* id = schema.empty() ? nullptr : schema.c_str();
  bool ok = Api()->select_schema(g_session, id) != 0;
  if (ok) {
    g_last_error.clear();
  } else {
    g_last_error = "select_schema failed: " + schema;
  }
  return MakeBool(env, ok);
}
// 当前生效的方案 id（空字符串表示还没选方案）
napi_value SchemaId(napi_env env, napi_callback_info info) {
  (void)info;
  char buf[256] = {0};
  {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_ready || g_session == 0) {
      napi_value empty = nullptr;
      napi_create_string_utf8(env, "", 0, &empty);
      return empty;
    }
    Api()->get_current_schema(g_session, buf, sizeof(buf));
  }
  napi_value out = nullptr;
  napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &out);
  return out;
}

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

// ---------------------------------------------------------------- getInput / caret
//
// 组合串与光标位置：面板要做「当前段高亮 + 点字符移动光标」时必须走这几条。
// get_input 返回的指针归 librime 所有（不要 free）；set_caret_pos 无返回值。

napi_value GetInput(napi_env env, napi_callback_info /*info*/) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeString(env, "");
  }
  const char* input = Api()->get_input(g_session);
  return MakeString(env, input != nullptr ? input : "");
}

napi_value GetCaretPos(napi_env env, napi_callback_info /*info*/) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    napi_value zero = nullptr;
    napi_create_int32(env, 0, &zero);
    return zero;
  }
  size_t pos = Api()->get_caret_pos(g_session);
  napi_value result = nullptr;
  napi_create_int32(env, static_cast<int32_t>(pos), &result);
  return result;
}

napi_value SetCaretPos(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int32_t pos = 0;
  if (argc < 1 || !GetNumberArg(env, args[0], &pos) || pos < 0) {
    napi_throw_type_error(env, nullptr, "setCaretPos(pos) requires a non-negative number");
    return nullptr;
  }
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  Api()->set_caret_pos(g_session, static_cast<size_t>(pos));
  return MakeBool(env, true);
}

napi_value SetInput(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1 || TypeOf(env, args[0]) != napi_string) {
    napi_throw_type_error(env, nullptr, "setInput(text) requires a string");
    return nullptr;
  }
  size_t len = 0;
  if (napi_get_value_string_utf8(env, args[0], nullptr, 0, &len) != napi_ok) {
    return MakeBool(env, false);
  }
  std::vector<char> buf(len + 1, '\0');
  if (napi_get_value_string_utf8(env, args[0], buf.data(), buf.size(), &len) != napi_ok) {
    return MakeBool(env, false);
  }
  std::string text(buf.data(), len);
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  return MakeBool(env, Api()->set_input(g_session, text.c_str()) != 0);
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

// ---------------------------------------------------------------- selectCandidateOnCurrentPage

// 与 selectCandidate 的区别（librime rime_api_impl.h:986-1003）：
//   select_candidate(index)                  —— index 是**整个上下文**的全局序号；
//   select_candidate_on_current_page(index)  —— index 是**当前页内**序号（page_start + index）。
// 面板显示的是「本页第 n 个」，所以数字键/点选必须走这个，否则第 2 页按 2 会选到第 1 页第 2 个。
napi_value SelectCandidateOnCurrentPage(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

  int32_t index = -1;
  if (argc < 1 || !GetNumberArg(env, args[0], &index)) {
    napi_throw_type_error(env, nullptr, "selectCandidateOnCurrentPage(index) requires a number");
    return nullptr;
  }

  std::lock_guard<std::mutex> lock(g_mutex);
  if (!EnsureReady()) {
    return MakeBool(env, false);
  }
  return MakeBool(env,
    Api()->select_candidate_on_current_page(g_session, static_cast<size_t>(index)) != 0);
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

// 诊断用：直接调用 opencc 加载指定配置并转换「擬」，返回结果或异常文本。
napi_value OpenccProbe(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  size_t len = 0;
  napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
  std::string path(len, '\0');
  napi_get_value_string_utf8(env, args[0], &path[0], len + 1, &len);
  opencc::ConverterPtr converter;
  try {
    opencc::Config config;
    converter = config.NewFromFile(path);
  } catch (const opencc::Exception& e) {
    return MakeString(env, (std::string("load opencc-exception: ") + e.what()).c_str());
  } catch (const std::exception& e) {
    return MakeString(env, (std::string("load std-exception: ") + e.what()).c_str());
  } catch (...) {
    return MakeString(env, "load non-std exception");
  }
  if (converter == nullptr) {
    return MakeString(env, "converter is null");
  }
  try {
    const std::string out = converter->Convert("擬");
    return MakeString(env, ("ok: " + out).c_str());
  } catch (const std::exception& e) {
    return MakeString(env, (std::string("convert std-exception: ") + e.what()).c_str());
  } catch (...) {
    return MakeString(env, "convert non-std exception");
  }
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

static 
// ---------------------------------------------------------------- 用户词典导入导出
//
// 对齐官方 rime_dict_manager：
//   - Export(dict, txt)：把 <user>/<dict>.userdb 导出成文本（每行 `文字\t编码\t权重\t提交次数`）
//   - Import(dict, txt)：把文本合并回 <user>/<dict>.userdb
// 两个文件都能在桌面版 rime（小狼毫/鼠须管/ibus-rime）之间直接搬。
//
// 注意：调用方应在同一个进程里（扩展进程），LevelDB 是进程内 fcntl 锁，跨进程会拿不到锁。

std::string ArgString(napi_env env, napi_value value) {
  size_t len = 0;
  napi_get_value_string_utf8(env, value, nullptr, 0, &len);
  std::string buf(len, '\0');
  size_t written = 0;
  napi_get_value_string_utf8(env, value, &buf[0], len + 1, &written);
  buf.resize(written);
  return buf;
}

bool EnsureUserDictManagerReady() {
  // rime_dict_manager 启动时会注册 userdb 组件，这里保持一致（重复注册会替换旧实例，安全）。
  rime::Registry::instance().Register("userdb",
      new rime::UserDbComponent<rime::LevelDb>);
  rime::Deployer& deployer = rime::Service::instance().deployer();
  if (!g_user_dir.empty()) {
    deployer.user_data_dir = rime::path(g_user_dir);
  }
  if (!g_shared_dir.empty()) {
    deployer.shared_data_dir = rime::path(g_shared_dir);
  }
  return true;
}

napi_value UserDictExport(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 2) {
    napi_throw_error(env, nullptr, "usage: userDictExport(dict, textPath)");
    return nullptr;
  }
  std::lock_guard<std::mutex> guard(g_mutex);
  if (!g_ready) {
    napi_throw_error(env, nullptr, "engine not ready");
    return nullptr;
  }
  const std::string dict = ArgString(env, args[0]);
  const std::string out = ArgString(env, args[1]);
  EnsureUserDictManagerReady();
  rime::UserDictManager mgr(&rime::Service::instance().deployer());
  const int n = mgr.Export(dict, rime::path(out));
  if (n < 0) {
    g_last_error = "export failed: " + dict;
    napi_throw_error(env, nullptr, g_last_error.c_str());
    return nullptr;
  }
  napi_value result = nullptr;
  napi_create_int32(env, n, &result);
  return result;
}

napi_value UserDictImport(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 2) {
    napi_throw_error(env, nullptr, "usage: userDictImport(dict, textPath)");
    return nullptr;
  }
  std::lock_guard<std::mutex> guard(g_mutex);
  if (!g_ready) {
    napi_throw_error(env, nullptr, "engine not ready");
    return nullptr;
  }
  const std::string dict = ArgString(env, args[0]);
  const std::string in = ArgString(env, args[1]);
  EnsureUserDictManagerReady();
  rime::UserDictManager mgr(&rime::Service::instance().deployer());
  const int n = mgr.Import(dict, rime::path(in));
  if (n < 0) {
    g_last_error = "import failed: " + dict;
    napi_throw_error(env, nullptr, g_last_error.c_str());
    return nullptr;
  }
  napi_value result = nullptr;
  napi_create_int32(env, n, &result);
  return result;
}

napi_value UserDictList(napi_env env, napi_callback_info info) {
  std::lock_guard<std::mutex> guard(g_mutex);
  if (!g_ready) {
    napi_throw_error(env, nullptr, "engine not ready");
    return nullptr;
  }
  EnsureUserDictManagerReady();
  rime::UserDictManager mgr(&rime::Service::instance().deployer());
  rime::UserDictList list;
  mgr.GetUserDictList(&list);
  napi_value arr = nullptr;
  napi_create_array_with_length(env, list.size(), &arr);
  uint32_t i = 0;
  for (const auto& name : list) {
    napi_set_element(env, arr, i++, MakeString(env, name));
  }
  return arr;
}

napi_value UserDictBackup(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    napi_throw_error(env, nullptr, "usage: userDictBackup(dict)");
    return nullptr;
  }
  std::lock_guard<std::mutex> guard(g_mutex);
  if (!g_ready) {
    napi_throw_error(env, nullptr, "engine not ready");
    return nullptr;
  }
  EnsureUserDictManagerReady();
  rime::UserDictManager mgr(&rime::Service::instance().deployer());
  return MakeBool(env, mgr.Backup(ArgString(env, args[0])));
}

// 探测 librime 里注册的组件是否存在（验证 lua 插件是否编进引擎）
static napi_value HasComponent(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {nullptr};
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  size_t len = 0;
  napi_get_value_string_utf8(env, args[0], nullptr, 0, &len);
  std::string name(len, '\0');
  napi_get_value_string_utf8(env, args[0], name.data(), len + 1, &len);
  bool found = rime::Registry::instance().Find(name) != nullptr;
  napi_value out = nullptr;
  napi_get_boolean(env, found, &out);
  return out;
}

// lua 插件自检：librime 的模块注册发生在 setup() 里（不是 initialize()），
// 所以只调 setup 就能把 lua_translator / lua_filter 注册进 registry，
// 不需要起引擎、不需要部署，毫秒级返回。
// 返回 "translator=1 filter=1 engine=0|1"，便于日志一行看清。
static napi_value ProbeLua(napi_env env, napi_callback_info info) {
  (void)info;
  RimeApi* api = rime_get_api();
  if (api == nullptr) {
    return MakeString(env, "no-api");
  }
  bool already = g_ready;
  if (!already) {
    // setup 只做日志/路径准备，模块注册发生在 LoadModules 里（RimeInitialize 内部调的也是它）。
    // 这里直接 LoadModules 而不调 initialize：不需要起 service、不碰沙箱里的数据。
    RIME_STRUCT(RimeTraits, traits);
    FillTraits(&traits);
    traits.shared_data_dir = g_shared_dir.empty() ? "/data/storage/el2/base/files/rime-shared" : g_shared_dir.c_str();
    traits.user_data_dir = g_user_dir.empty() ? "/data/storage/el2/base/files/rime-user" : g_user_dir.c_str();
    api->setup(&traits);
    rime::LoadModules(rime::kDefaultModules);
  }
  const bool translator = rime::Registry::instance().Find("lua_translator") != nullptr;
  const bool filter = rime::Registry::instance().Find("lua_filter") != nullptr;
  const bool processor = rime::Registry::instance().Find("lua_processor") != nullptr;
  const bool segmentor = rime::Registry::instance().Find("lua_segmentor") != nullptr;
  std::string out = "translator=";
  out += translator ? "1" : "0";
  out += " filter=";
  out += filter ? "1" : "0";
  out += " processor=";
  out += processor ? "1" : "0";
  out += " segmentor=";
  out += segmentor ? "1" : "0";
  out += " engine=";
  out += already ? "1" : "0";
  return MakeString(env, out.c_str());
}


napi_value Init(napi_env env, napi_value exports) {
napi_property_descriptor desc[] = {
    {"nativePing", nullptr, NativePing, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"openccProbe", nullptr, OpenccProbe, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"rimeVersion", nullptr, RimeVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"initEngine", nullptr, InitEngine, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"deployEngine", nullptr, DeployEngine, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"deployLastError", nullptr, DeployLastError, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"processKey", nullptr, ProcessKey, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getOption", nullptr, GetOption, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setOption", nullptr, SetOption, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"selectSchema", nullptr, SelectSchema, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"schemaId", nullptr, SchemaId, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getContext", nullptr, GetContext, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getCommit", nullptr, GetCommit, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getInput", nullptr, GetInput, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"getCaretPos", nullptr, GetCaretPos, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setCaretPos", nullptr, SetCaretPos, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"setInput", nullptr, SetInput, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"selectCandidate", nullptr, SelectCandidate, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"selectCandidateOnCurrentPage", nullptr, SelectCandidateOnCurrentPage, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"clearComposition", nullptr, ClearComposition, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"lastError", nullptr, LastError, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"hasComponent", nullptr, HasComponent, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"probeLua", nullptr, ProbeLua, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"userDictExport", nullptr, UserDictExport, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"userDictImport", nullptr, UserDictImport, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"userDictList", nullptr, UserDictList, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"userDictBackup", nullptr, UserDictBackup, nullptr, nullptr, nullptr, napi_default, nullptr},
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
