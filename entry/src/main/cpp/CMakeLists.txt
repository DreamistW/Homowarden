cmake_minimum_required(VERSION 3.5)
project(homowarden LANGUAGES C CXX)

add_subdirectory(${CMAKE_CURRENT_SOURCE_DIR}/../../../../third_party/zbar ${CMAKE_CURRENT_BINARY_DIR}/zbar)
add_library(qrscanner SHARED qrscanner.cpp)
target_compile_features(qrscanner PRIVATE cxx_std_17)
target_compile_options(qrscanner PRIVATE -Wall -Wextra)
target_link_options(qrscanner PRIVATE -Wl,--no-undefined)
target_link_libraries(qrscanner PRIVATE zbar libace_napi.z.so)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

include_directories(${NATIVERENDER_ROOT_PATH})
add_library(homowardencrypto SHARED napi_init.cpp)
target_link_libraries(homowardencrypto PUBLIC libace_napi.z.so libohcrypto.so)
