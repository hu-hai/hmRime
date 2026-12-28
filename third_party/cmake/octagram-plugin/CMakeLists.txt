# librime-octagram 插件的构建脚本（项目自制，覆盖上游 CMakeLists.txt）
#
# 上游版本会在根目录下 add_subdirectory(tools)，我们不编译工具。
# 由 scripts/build-rime-deps.ps1 的 octagram-plugin 步骤拷贝到 librime 源码的 plugins/octagram 下。
#
# 依赖：darts-clone（header-only，librime 自带 darts.h）、utf8cpp（header-only，librime 自带 utf8.h）。

aux_source_directory(. octagram_src)

add_library(rime-octagram-objs OBJECT ${octagram_src})
if(BUILD_SHARED_LIBS)
  set_target_properties(rime-octagram-objs
    PROPERTIES
    POSITION_INDEPENDENT_CODE ON)
endif()

set(plugin_name rime-octagram PARENT_SCOPE)
set(plugin_objs $<TARGET_OBJECTS:rime-octagram-objs> PARENT_SCOPE)
set(plugin_deps ${rime_library} PARENT_SCOPE)
set(plugin_modules "octagram" PARENT_SCOPE)