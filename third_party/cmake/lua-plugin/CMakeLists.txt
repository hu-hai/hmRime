# librime-lua 插件的构建脚本（项目自制，覆盖上游 CMakeLists.txt）
#
# 上游版本会自己找/编 lua，我们改成链接 third_party 已交叉编译好的 liblua.a，
# 避免两套 lua（符号冲突 + 体积翻倍）。
# 由 scripts/build-rime-deps.ps1 的 lua-plugin 步骤拷贝到 librime 源码的 plugins/lua 下。

if(NOT LUA_INCLUDE_DIR OR NOT LUA_LIBRARY)
  message(FATAL_ERROR "需要 -DLUA_INCLUDE_DIR=<dir> -DLUA_LIBRARY=<liblua.a>")
endif()

aux_source_directory(. RIME_LUA_SRC)
aux_source_directory(lib RIME_LUA_LIB_SRC)

add_library(rime-lua-objs OBJECT ${RIME_LUA_SRC} ${RIME_LUA_LIB_SRC})
target_include_directories(rime-lua-objs PRIVATE "${LUA_INCLUDE_DIR}")
# musl(sys/stat.h) 不定义 S_IFDIR/S_IFREG 宏，librime-lua 的 lua_gears.cc 依赖它们
target_compile_definitions(rime-lua-objs PRIVATE S_IFDIR=_S_IFDIR S_IFREG=_S_IFREG)
if(BUILD_SHARED_LIBS)
  set_target_properties(rime-lua-objs PROPERTIES POSITION_INDEPENDENT_CODE ON)
endif()

set(plugin_name "rime-lua" PARENT_SCOPE)
set(plugin_objs $<TARGET_OBJECTS:rime-lua-objs> PARENT_SCOPE)
set(plugin_deps ${LUA_LIBRARY} ${rime_library} ${rime_gears_library} PARENT_SCOPE)
set(plugin_modules "lua" PARENT_SCOPE)

message(STATUS "rime-lua: lua=${LUA_LIBRARY} include=${LUA_INCLUDE_DIR}")