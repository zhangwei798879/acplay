// ACPlay：最低支持 Android 6（API 23）时补上 getifaddrs / freeifaddrs 的弱引用声明。
// 这两个函数 Android 7（API 24）才进 libc，NDK 头文件在 API 23 下不声明；
// chiaki 只在外网打洞（remote/holepunch.c）里用，局域网串流不会调用。
// 弱引用：Android 7+ 上由系统 libc 提供；Android 6 上为空指针（走到这里会崩，但局域网走不到）。
#pragma once
#include <android/api-level.h>
#if __ANDROID_API__ < 24
#include <ifaddrs.h>
int getifaddrs(struct ifaddrs **list) __attribute__((weak));
void freeifaddrs(struct ifaddrs *list) __attribute__((weak));
#endif
