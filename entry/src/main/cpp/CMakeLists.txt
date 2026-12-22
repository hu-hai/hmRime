cmake_minimum_required(VERSION 3.16)
project(hmrime_napi C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(NOT DEFINED OHOS_ARCH)
  set(OHOS_ARCH "arm64-v8a")
endif()

set(PREBUILT_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../third_party/rime-prebuilt/${OHOS_ARCH}")

if(NOT EXISTS "${PREBUILT_ROOT}/lib/librime.a")
  message(FATAL_ERROR "librime prebuilt not found at ${PREBUILT_ROOT}. Run scripts/build-rime-deps.ps1 first.")
endif()

include_directories(${PREBUILT_ROOT}/include)

add_library(hmrime SHARED napi_init.cpp)

target_compile_options(hmrime PRIVATE
  -Wall
  -Wno-unused-parameter
  -Wno-error=unused-command-line-argument)

# 新版 glog 的头文件要求调用方显式声明导出宏来源（librime 构建时也是这么编的），
# 否则 include <glog/logging.h> 直接 #error。
target_compile_definitions(hmrime PRIVATE GLOG_USE_GLOG_EXPORT)

# 静态库顺序敏感：librime 依赖 glog / opencc / marisa / leveldb / yaml-cpp；
# lua 插件（librime-lua）依赖 liblua.a，必须排在 librime.a 之后。
# --whole-archive 强制链接 librime.a 的全部对象文件，
# 避免 lua/octagram 插件的静态构造函数被优化掉
target_link_libraries(hmrime PRIVATE
  ${PREBUILT_ROOT}/lib/librime.a
  ${PREBUILT_ROOT}/lib/liblua.a
  ${PREBUILT_ROOT}/lib/libglog.a
  ${PREBUILT_ROOT}/lib/libopencc.a
  ${PREBUILT_ROOT}/lib/libmarisa.a
  ${PREBUILT_ROOT}/lib/libleveldb.a
  ${PREBUILT_ROOT}/lib/libyaml-cpp.a
  ${PREBUILT_ROOT}/lib/libspdlog.a
  libace_napi.z.so
  libhilog_ndk.z.so
  m
  dl)

set_target_properties(hmrime PROPERTIES OUTPUT_NAME "hmrime")