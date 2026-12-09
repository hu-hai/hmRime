# 只为 HarmonyOS 交叉编译 lua 5.4 静态库（librime-lua 插件需要）
# 调用方：scripts/build-rime-deps.ps1 的 lua 步骤，源码由 third_party/src/lua-5.4.7 提供
cmake_minimum_required(VERSION 3.16)
project(lua C)

set(LUA_SRC_DIR "${CMAKE_CURRENT_LIST_DIR}/../../../third_party/src/lua-5.4.7/src"
    CACHE PATH "lua 源码目录")

if(NOT EXISTS "${LUA_SRC_DIR}/lapi.c")
  message(FATAL_ERROR "lua 源码不在 ${LUA_SRC_DIR}，请先下载解压 lua-5.4.7")
endif()

# 核心解释器：去掉 lua.c(REPL)/luac.c(编译器)/ltests.c(仅测试用)
file(GLOB LUA_CORE "${LUA_SRC_DIR}/l*.c")
list(FILTER LUA_CORE EXCLUDE REGEX "/(lua|luac|ltests)\\.c$")

add_library(lua STATIC ${LUA_CORE})
target_include_directories(lua PUBLIC "${LUA_SRC_DIR}")
target_compile_definitions(lua PRIVATE LUA_USE_POSIX LUA_USE_LINUX LUA_COMPAT_5_3)
set_target_properties(lua PROPERTIES OUTPUT_NAME lua POSITION_INDEPENDENT_CODE ON)