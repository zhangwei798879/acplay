# ACPlay 安卓原生层：chiaki-ng 的 C 核心库原样引用（不改上游），
# JNI 胶水层从上游 android/app/src/main/cpp 复制到 chiaki/，改动：
#   1. chiaki-jni.h 里的包名宏改成 com.anyplay.chiaki
#   2. 视频回调签名补上 frames_lost / frame_recovered（上游安卓层落后于核心库，NDK 27 下直接报错）
# 编译选项和上游安卓版一致（CHIAKI_ENABLE_ANDROID=ON，由 app/build.gradle.kts 传入）。
# 这个开关也会把上游自己的 chiaki-jni 目标定义出来，Gradle 只编我们的 acplay-jni，上游那个不编
cmake_minimum_required(VERSION 3.22)
project(acplay-native C CXX)
set(CMAKE_CXX_STANDARD 14)

set(CHIAKI_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../ChiakiCore/chiaki-ng")
add_subdirectory("${CHIAKI_ROOT}" chiaki-ng)

add_library(acplay-jni SHARED
        chiaki/chiaki-jni.c
        chiaki/acplay-tunnel.c
        chiaki/log.c
        chiaki/video-decoder.c
        chiaki/audio-decoder.c
        chiaki/audio-output.cpp)
target_link_libraries(acplay-jni chiaki-lib)
# 隧道实现和苹果共用一份（App/Shared/Bridge/APTunnelImpl.h）
target_include_directories(acplay-jni PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../App/Shared/Bridge)

find_library(ANDROID_LIB_LOG log)
find_library(ANDROID_LIB_MEDIANDK mediandk)
find_library(ANDROID_LIB_ANDROID android)
target_link_libraries(acplay-jni "${ANDROID_LIB_LOG}" "${ANDROID_LIB_MEDIANDK}" "${ANDROID_LIB_ANDROID}")

find_package(oboe REQUIRED CONFIG)
target_link_libraries(acplay-jni oboe::oboe)

# Google Play 要求 target 35+ 的 App 支持 16 KB 内存页
target_link_options(acplay-jni PRIVATE "-Wl,-z,max-page-size=16384")

# 最低支持 Android 6（店里小米电视）：chiaki 外网打洞代码（remote/holepunch.c）用到的 getifaddrs 是 Android 7 才有的。
# 给 chiaki-lib 强制包含一份弱引用声明（compat/ifaddrs_compat.h），上游代码不动
target_compile_options(chiaki-lib PRIVATE "SHELL:-include ${CMAKE_CURRENT_SOURCE_DIR}/compat/ifaddrs_compat.h")
