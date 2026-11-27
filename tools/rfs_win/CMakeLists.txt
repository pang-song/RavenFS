# tools/rfs_win —— rfs_admin 的 Windows 交叉编译工程（独立 CMake）
#
# 为什么是独立工程而不是根 CMakeLists 的 add_subdirectory：
#   · 根工程要编 mkfs/tests/audit，Windows 下多数目标没有意义；
#   · 交叉编译只编一个 exe，构建时间 ~10s；
#   · 根构建路径完全不受影响（Linux 构建不需要装 mingw 工具链）。
#
# 用法：
#   cmake -S tools/rfs_win -B build_win \
#         -DCMAKE_TOOLCHAIN_FILE=cmake/toolchain-mingw64.cmake
#   cmake --build build_win -j
#   → build_win/rfs_admin.exe
cmake_minimum_required(VERSION 3.16)
project(rfs_admin_win LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "Windows")
    message(FATAL_ERROR
        "本目录只用于 MinGW 交叉编译。请显式给工具链文件：\n"
        "  cmake -S tools/rfs_win -B build_win "
        "-DCMAKE_TOOLCHAIN_FILE=cmake/toolchain-mingw64.cmake")
endif()

set(RFS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../..")
get_filename_component(RFS_ROOT "${RFS_ROOT}" ABSOLUTE)

# ── Boost 头（Intrusive 是纯头文件库）─────────────────────────────
# 关键：**不能**把宿主 /usr/include 整个塞进 include 路径 ——
# 它会影子掉 mingw 的 stdint.h/stddef.h，uintptr_t 立刻冲突（实测）。
# 只暴露 boost/ 这一层，做法是在构建目录里建一个只含 boost 软链的 stage。
set(RFS_BOOST_INCLUDE "/usr/include" CACHE PATH "包含 boost/ 子目录的路径")
set(RFS_BOOST_STAGE "${CMAKE_BINARY_DIR}/boost_stage")
file(MAKE_DIRECTORY "${RFS_BOOST_STAGE}")
if(NOT EXISTS "${RFS_BOOST_STAGE}/boost")
    file(CREATE_LINK "${RFS_BOOST_INCLUDE}/boost" "${RFS_BOOST_STAGE}/boost" SYMBOLIC)
endif()
if(NOT EXISTS "${RFS_BOOST_STAGE}/boost/intrusive/set.hpp")
    message(FATAL_ERROR "找不到 boost/intrusive/set.hpp，请用 -DRFS_BOOST_INCLUDE=<路径> 指定")
endif()

# ── 核心静态库（源码清单与 juvenile_god/CMakeLists.txt 保持一致）──
# 注意：mdata_piece_cache_v2.cpp 不在该清单内（v2 头尚未启用），不编。
set(JG "${RFS_ROOT}/juvenile_god")
add_library(rfs_win_juvenile STATIC
    "${JG}/ravenfs_juvenile.cpp"
    "${JG}/fs_allocator.cpp"
    "${JG}/fs_allocator_router.cpp"
    "${JG}/dentry_walk_lookup.cpp"
    "${JG}/dentry_insert_delete.cpp"
    "${JG}/dentry_split.cpp"
    "${JG}/dentry_balance.cpp"
    "${JG}/extent_walk_lookup.cpp"
    "${JG}/extent_iterator.cpp"
    "${JG}/extent_split.cpp"
    "${JG}/extent_balance.cpp"
    "${JG}/extent_map_unmap.cpp"
    "${JG}/extent_rebuild.cpp"
    "${JG}/file_compact.cpp"
    "${JG}/root_dir.cpp"
    "${JG}/name_data_plane.cpp"
    "${JG}/name_data_freeranges.cpp"
    "${JG}/inode_cache.cpp"
    "${JG}/mdata_piece_cache.cpp"
    "${JG}/direct_file_ops.cpp"
    "${JG}/audit.cpp"
)

target_include_directories(rfs_win_juvenile
    PUBLIC  "${RFS_ROOT}/include"
            "${CMAKE_CURRENT_SOURCE_DIR}"        # win_compat.h / 平台声明
            "${CMAKE_CURRENT_SOURCE_DIR}/winposix"  # sys/mman.h, sys/ioctl.h, sys/sysmacros.h
            "${RFS_BOOST_STAGE}")                # 只含 boost/
target_compile_definitions(rfs_win_juvenile PUBLIC _FILE_OFFSET_BITS=64)
target_compile_options(rfs_win_juvenile PUBLIC
    -include "${CMAKE_CURRENT_SOURCE_DIR}/win_compat.h")

# ── 工具本体 ─────────────────────────────────────────────────────
add_executable(rfs_admin_win
    "${RFS_ROOT}/tools/rfs_admin/rfs_admin.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/win_platform.cpp"
    "${RFS_ROOT}/tests/cpu_id_stub.cpp"          # get_processor_id() weak 桩
)
set_target_properties(rfs_admin_win PROPERTIES OUTPUT_NAME rfs_admin)
target_link_libraries(rfs_admin_win PRIVATE rfs_win_juvenile)
# 警告只开在本工具自己的翻译单元上；核心库按 Linux 构建的同一口径编译，
# 不额外加 -Wall（else 会淹没大量 packed-member 既有告警）。
target_compile_options(rfs_admin_win PRIVATE -Wall -Wextra)

# 全静态：不依赖 libgcc_s / libstdc++-6.dll。
# -s 去符号表：1.5MB 单文件（对比未 strip 的 13.7MB）。
target_link_options(rfs_admin_win PRIVATE
    -static -static-libgcc -static-libstdc++ -s)
