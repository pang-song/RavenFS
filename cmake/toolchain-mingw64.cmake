# MinGW-w64 交叉编译工具链（rfs_admin.exe）
#
#   cmake -S tools/rfs_win -B build_win \
#         -DCMAKE_TOOLCHAIN_FILE=cmake/toolchain-mingw64.cmake
#
# 依赖（Arch）：
#   pacman -S mingw-w64-gcc        # 已含 binutils / crt / headers / winpthreads
#   boost 头用宿主 /usr/include/boost（Intrusive 纯头文件），
#   通过 tools/rfs_win/CMakeLists.txt 的 stage 软链暴露，见该文件的说明。

set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_PROCESSOR x86_64)

set(CMAKE_C_COMPILER   x86_64-w64-mingw32-gcc)
set(CMAKE_CXX_COMPILER x86_64-w64-mingw32-g++)
set(CMAKE_RC_COMPILER  x86_64-w64-mingw32-windres)

set(CMAKE_FIND_ROOT_PATH /usr/x86_64-w64-mingw32)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)

# 目标最低版本：Win10（UCRT 是系统组件；更老的 Win7 需要额外带 api-ms-win-crt-*）
set(CMAKE_CXX_FLAGS_INIT "-O2")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-static -static-libgcc -static-libstdc++")
